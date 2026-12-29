"""Linux CLI regression checks for large captures, broken pipes and trash recovery."""

import argparse
import json
import os
from pathlib import Path
import resource
import signal
import sqlite3
import statistics
import subprocess
import tempfile
import time


def limit_writes():
    # Force EFBIG in the spill file without consuming the runner's free space.
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (128 * 1024, 128 * 1024))


def check_runs(binary, env, home):
    paths = [home / f"repo-{i:02}" for i in range(64)]
    for path in paths:
        path.mkdir()
    subprocess.run([binary, "add", *paths, "-t", "large"], env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=10)
    options = ["--json", "--parallel", "--jobs", "2", "--"]
    run = [binary, "run", "large", *options]
    start = time.monotonic()
    with tempfile.TemporaryFile() as output:
        subprocess.run([*run, "sh", "-c", "yes x | head -c 1048576"], env=env,
                       stdout=output, check=True, timeout=30)
        # Each newline expands to two bytes on JSON serialization.
        assert output.tell() >= 96 * 1024 * 1024
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
    print(f"64 MiB parallel capture in {time.monotonic() - start:.2f}s, peak RSS {peak:.1f} MiB")
    assert peak < 64, "run retained the entire sweep in memory"

    # Seed a different failure so an old @failed file cannot pass the check.
    subprocess.run([binary, "add", *paths[:2], "-t", "pair"], env=env,
                   stdout=subprocess.DEVNULL, check=True, timeout=10)
    cmd = [binary, "run", "pair", *options, "sh", "-c"]
    result = subprocess.run([*cmd, 'test "$DOMA_NAME" != repo-00'], env=env,
                            capture_output=True, timeout=10)
    assert result.returncode == 1
    script = 'yes "$DOMA_NAME" | head -c 1048576; test "$DOMA_NAME" != repo-01'
    with subprocess.Popen([*cmd, script], env=env, stdout=subprocess.PIPE) as proc:
        assert proc.stdout.read(1) == b"["
        proc.stdout.close()
        assert proc.wait(timeout=10) in (-signal.SIGPIPE, 141)
    assert json.loads((home / "last_run.json").read_text()) == [str(paths[1])]

    # Both children exceed the memory limit. Keep draining after the first
    # write error so a child blocked on a full pipe cannot stall the sweep.
    result = subprocess.run([*cmd, "yes x | head -c 2097152"], env=env,
                            preexec_fn=limit_writes, capture_output=True, timeout=10)
    assert result.returncode == 1, result.stderr
    rows = json.loads(result.stdout)
    assert len(rows) == 2
    assert all(r["exit_code"] == 126 and "cannot capture" in r["stderr"] for r in rows)
    assert json.loads((home / "last_run.json").read_text()) == list(map(str, paths[:2]))
    assert not list(home.glob("doma-run-*.tmp"))


def check_kill(binary, env, home):
    path = home / "repo-00"
    # Hold the SQLite transaction open after the append without a timing
    # dependency on how quickly the CLI can fsync a small file.
    with sqlite3.connect(env["DOMA_DB"]) as conn:
        conn.execute("""
            CREATE TRIGGER delay_delete BEFORE DELETE ON directories BEGIN
                SELECT (WITH RECURSIVE delay(n) AS
                        (SELECT 1 UNION ALL SELECT n + 1 FROM delay WHERE n < 100000000)
                        SELECT max(n) FROM delay);
            END
        """)
        with subprocess.Popen([binary, "rm", path, "-y"], env=env) as proc:
            try:
                deadline = time.monotonic() + 10
                trash = home / "trash.jsonl"
                while not trash.exists() or not trash.stat().st_size:
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        raise AssertionError("rm never appended a snapshot")
                    time.sleep(0.005)
            finally:
                proc.kill()
                assert proc.wait(timeout=10) == -signal.SIGKILL
        assert (home / "trash.pending").exists()
        conn.execute("DROP TRIGGER delay_delete")
        assert conn.execute("SELECT 1 FROM directories WHERE path=?", (str(path),)).fetchone()
    result = subprocess.run([binary, "trash", "list", "--json"], env=env,
                            capture_output=True, check=True, timeout=10)
    assert json.loads(result.stdout) == []
    assert not (home / "trash.pending").exists()
    assert not trash.stat().st_size


def check_short_write(binary, env, home):
    # A valid previous snapshot fills all but a few bytes of the quota.
    # The append must fail after a partial write, preserving that record.
    path = home / "repo-01"
    record = dict(deleted_at=int(time.time()), short_id="abcd001", path="/prior",
                  basename="prior", last_used_at=0, tags=["work"], expirations={})
    previous = json.dumps(record).encode().ljust(128 * 1024 - 8)
    trash = home / "trash.jsonl"
    trash.write_bytes(previous)
    result = subprocess.run([binary, "rm", path, "-y"], env=env, preexec_fn=limit_writes,
                            capture_output=True, timeout=10)
    assert result.returncode == 5, result.stderr
    assert trash.read_bytes() == previous
    assert not (home / "trash.pending").exists()
    with sqlite3.connect(env["DOMA_DB"]) as conn:
        assert conn.execute("SELECT 1 FROM directories WHERE path=?", (str(path),)).fetchone()


def check_partial_purge(binary, env, home):
    # A failed copy of the survivors must leave the original file intact.
    now = int(time.time())
    recent = dict(deleted_at=now, short_id="abc0001", path="/recent",
                  basename="recent", last_used_at=0, tags=["work"], expirations={})
    old = dict(recent, deleted_at=now - 7200, path="/older", short_id="abc0002")
    survivor = json.dumps(recent) + "\n"
    data = json.dumps(old) + "\n" + survivor * 1200
    trash = home / "trash.jsonl"
    trash.write_text(data)
    cmd = [binary, "trash", "empty", "--older", "1h", "--json", "-y"]
    result = subprocess.run(cmd, env=env, capture_output=True, timeout=10,
                            preexec_fn=limit_writes)
    assert result.returncode == 5, result.stderr
    assert trash.read_text() == data
    assert not list(home.glob(".doma-*.tmp"))
    result = subprocess.run(cmd, env=env, capture_output=True, check=True, timeout=10)
    assert json.loads(result.stdout) == {"purged": 1}
    assert trash.read_text() == survivor * 1200


def check_trash_memory(binary, env, home):
    trash = home / "trash.jsonl"
    now = int(time.time())
    size = 100_000
    with trash.open("w") as records:
        for i in range(size):
            print(json.dumps(dict(deleted_at=now - i, short_id=f"{i:07x}",
                                  path=f"/bench/{i}", basename=str(i), last_used_at=0,
                                  tags=["work"], expirations={})), file=records)
    for query in ("/bench/42", "000002a"):
        result = subprocess.run([binary, "info", query, "--json"], env=env,
                                capture_output=True, timeout=15)
        assert result.returncode == 3 and b"trash restore 000002a" in result.stdout, result
    # Appending a snapshot also scans the existing file for expired rows.
    subprocess.run([binary, "rm", home / "repo-02", "-y"], env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=15)
    # Bare restore must select the latest append without collecting
    # or sorting the 100k unrelated entries. Verify the committed row.
    subprocess.run([binary, "trash", "restore"], env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=15)
    with sqlite3.connect(env["DOMA_DB"]) as conn:
        assert conn.execute("SELECT 1 FROM directories WHERE path=?",
                            (str(home / "repo-02"),)).fetchone()
    result = subprocess.run([binary, "trash", "empty", "--json", "-y"], env=env,
                            check=True, capture_output=True, timeout=15)
    assert json.loads(result.stdout) == {"purged": size}
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
    print(f"Peak child RSS through scans of 100k trash records: {peak:.1f} MiB")
    assert peak < 64, "trash scan retained the entire file in memory"


def check_purge(binary, env, home):
    timings = []
    for size in (8000, 32000):
        now = int(time.time())
        data = "".join(json.dumps(dict(deleted_at=now - size + i, short_id=f"{i:07x}",
                       path=f"/bench/{i}", basename=str(i), last_used_at=0,
                       tags=["work"], expirations={})) + "\n" for i in range(size))
        samples = []
        for _ in range(3):
            (home / "trash.jsonl").write_text(data)
            start = time.monotonic()
            result = subprocess.run([binary, "trash", "empty", "--json", "-y"], env=env,
                                    check=True, capture_output=True, timeout=15)
            samples.append(time.monotonic() - start)
            assert json.loads(result.stdout) == {"purged": size}
        timings.append(statistics.median(samples))
    print("Median purge seconds for 8k and 32k records", timings)
    assert timings[1] < 8 * timings[0], "purge scaling regressed"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/doma"))
    binary = parser.parse_args().binary.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith("DOMA_")}
        env.update(DOMA_HOME=str(home), DOMA_DB=str(home / "doma.db"), TMPDIR=str(home))
        check_runs(binary, env, home)
        check_kill(binary, env, home)
        check_short_write(binary, env, home)
        check_partial_purge(binary, env, home)
        check_trash_memory(binary, env, home)
        check_purge(binary, env, home)
