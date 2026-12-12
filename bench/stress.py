"""Linux integration checks for concurrent CLI processes. Uses a private home."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time


def move_during_prune(binary, env, home):
    """Pause prune after discovery by holding its external trash lock."""
    old, new = home / "original", home / "moved"
    old.mkdir()
    subprocess.run([binary, "add", old, "-t", "work"], env=env, check=True, timeout=10)
    old.rename(new)
    with (home / "trash.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with subprocess.Popen([binary, "prune", "--gone"], env=env) as proc:
            try:
                deadline = time.monotonic() + 10
                descriptors = Path(f"/proc/{proc.pid}/fd")
                while not any(fd.resolve() == Path(lock.name) for fd in descriptors.iterdir()):
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        raise AssertionError("prune did not reach the trash lock")
                    time.sleep(0.01)
                subprocess.run([binary, "move", old, new], env=env, check=True, timeout=10)
                fcntl.flock(lock, fcntl.LOCK_UN)
                assert proc.wait(timeout=10) == 0
            finally:
                if proc.poll() is None:
                    proc.kill()
    assert not (home / "trash.jsonl").exists(), "stale snapshot after move"
    return new


def exercise(binary, home, seconds):
    db = home / "doma.db"
    env = {k: v for k, v in os.environ.items() if not k.startswith("DOMA_")}
    env.update(DOMA_HOME=str(home), DOMA_DB=str(db))
    path = move_during_prune(binary, env, home)

    def call(*args):
        result = subprocess.run([binary, *args], env=env, capture_output=True, timeout=15)
        if result.returncode:
            raise AssertionError((args, result.returncode, result.stderr))
        return result.stdout

    assert call("list", "--paths") == os.fsencode(path) + b"\n"
    stop = time.monotonic() + seconds

    def worker(job):
        rounds = 0
        while rounds == 0 or time.monotonic() < stop:
            if job in ("a", "b"):
                call("add", path, "-t", job, "--ttl", "1h")
                call("rm", path, "-t", job)
            else:
                data = json.loads(call(job, "--json"))
                rows = data if job == "list" else data["entries"]
                assert len(rows) == 1 and rows[0]["path"] == str(path), rows
                row = rows[0]
                assert "work" in row["tags"]
                assert set(row["tags"]) - {"work"} == set(row.get("expirations", {})), row
            rounds += 1
        return rounds

    jobs = ["a", "b", "list", "export"]
    with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
        print("Completed rounds", dict(zip(jobs, pool.map(worker, jobs))))
    assert json.loads(call("list", "--json"))[0]["tags"] == ["work"]
    with sqlite3.connect(db) as conn:
        assert conn.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert not conn.execute("PRAGMA foreign_key_check").fetchall()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/doma"))
    parser.add_argument("--seconds", type=int, default=30)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        exercise(args.binary.resolve(), Path(tmp).resolve(), args.seconds)
