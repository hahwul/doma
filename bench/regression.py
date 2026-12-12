"""Linux release-build guardrails for path projection and JSON memory use."""

import argparse
import os
from pathlib import Path
import resource
import sqlite3
import statistics
import subprocess
import tempfile
import time


def seed(db, count):
    # Generate rows in SQLite so the benchmark driver itself stays small.
    with sqlite3.connect(db) as conn:
        conn.execute("""
            WITH RECURSIVE seq(i) AS (
                SELECT 1 UNION ALL SELECT i + 1 FROM seq WHERE i < ?
            )
            INSERT INTO directories(id, short_id, path, basename, created_at)
            SELECT i, printf('%07x', i), '/bench/' || i, i, 1 FROM seq
        """, (count,))
        conn.executemany("INSERT INTO tags(id, name, created_at) VALUES (?, ?, 1)",
                         [(1, "work"), (2, "dev"), (3, "timed")])
        conn.execute("""
            INSERT INTO directory_tags(directory_id, tag_id, expires_at)
            SELECT d.id, t.id, CASE WHEN t.id = 3 THEN 4102444800 END
            FROM directories d CROSS JOIN tags t
        """)


def check(binary, home):
    env = {k: v for k, v in os.environ.items() if not k.startswith("DOMA_")}
    db = home / "doma.db"
    env.update(DOMA_HOME=str(home), DOMA_DB=str(db))

    def run(*args, output=subprocess.DEVNULL):
        start = time.monotonic()
        subprocess.run([binary, "list", *args], env=env, check=True,
                       stdout=output, timeout=30)
        return time.monotonic() - start

    run("--json")
    count = 100_000
    seed(db, count)
    cases = {"paths": ["--paths"], "tagged": ["-t", "work", "-0"], "json": ["--json"]}
    timings = {name: [] for name in cases}
    for name, args in cases.items():
        # Verify the warm-up output without loading it into the parent process.
        with tempfile.TemporaryFile() as out:
            run(*args, output=out)
            out.seek(0)
            token = {"paths": b"\n", "tagged": b"\0", "json": b"{"}[name]
            occurrences = sum(chunk.count(token) for chunk in iter(lambda: out.read(65536), b""))
            # Each JSON entry contains its own expirations object.
            assert occurrences == count * (2 if name == "json" else 1), name
    for _ in range(5):
        for name, args in cases.items():
            timings[name].append(run(*args))
    median = {name: statistics.median(values) for name, values in timings.items()}
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
    print("Median seconds", median, f"peak child RSS {peak:.1f} MiB")
    # Relative timings tolerate runner speed differences. A full tag read
    # for path-only output erases most of this margin.
    for name in ("paths", "tagged"):
        if median[name] >= 0.65 * median["json"]:
            raise SystemExit(f"{name} projection regressed relative to JSON")
    if peak > 64:
        raise SystemExit("listing peak RSS exceeded 64 MiB")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/doma"))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        check(args.binary.resolve(), Path(tmp).resolve())
