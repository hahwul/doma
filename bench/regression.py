"""Linux release-build guardrails for path projection and streaming output."""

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
        subprocess.run([binary, *args], env=env, check=True,
                       stdout=output, timeout=30)
        return time.monotonic() - start

    run("list", "--json")
    count = 100_000
    seed(db, count)
    # A small intersection exercises selection before tag hydration.
    rare = count // 1000
    with sqlite3.connect(db) as conn:
        conn.execute("INSERT INTO tags(id, name, created_at) VALUES (4, 'rare', 1)")
        conn.execute("""
            INSERT INTO directory_tags(directory_id, tag_id)
            SELECT id, 4 FROM directories WHERE id % 1000 = 0
        """)
    (home / "last_run.json").write_text('["/bench/42", "/bench/7"]')
    # Each fixture entry has one expiration object. Export adds a root
    # object. Count single-byte delimiters so chunks need no overlap.
    cases = {
        "paths": (["list", "--paths"], b"\n", count),
        "tagged": (["list", "-t", "work", "-0"], b"\0", count),
        "json": (["list", "--json"], b"{", count * 2),
        "any_tag": (["list", "--any-tag", "rare,missing", "--json"], b"{", rare * 2),
        "pair_paths": (["list", "-t", "work", "-t", "rare", "-0"], b"\0", rare),
        "intersection": (["list", "-t", "work", "-t", "rare", "--json"], b"{", rare * 2),
        "filtered": (["list", "-t", "work", "-x", "other", "-0"], b"\0", count),
        "text": (["list", "--check"], b"\n", count),
        "export": (["export", "--json"], b"{", count * 2 + 1),
        # Only /bench/<id> contains slashes, two per YAML entry.
        "yaml": (["export", "--yaml"], b"/", count * 2),
        "preview": (["run", "work", "--dry-run", "--json", "--", "true"], b"{", count),
        "glob": (["run", "w*", "--dry-run", "--json", "--", "true"], b"{", count),
        "retry": (["list", "-t", "@failed", "-t", "work", "-0"], b"\0", 2),
        "grouped": (["list", "--by", "tag", "-0"], b"\0", count),
        "filtered_groups": (["list", "--by", "tag", "-t", "work", "-0"], b"\0", count),
        "checked_groups": (["list", "--by", "tag", "--check"], b"\n", count * 3 + rare + 4),
        "pick": (["-q", "list", "--pick", "--first", "-t", "work"], b"\n", 1),
        "names": (["tags", "--names"], b"\n", 4),
    }
    timings = {name: [] for name in cases}
    for name, (args, token, expected) in cases.items():
        # Verify the warm-up output without loading it into the parent process.
        with tempfile.TemporaryFile() as out:
            run(*args, output=out)
            out.seek(0)
            occurrences = sum(chunk.count(token) for chunk in iter(lambda: out.read(65536), b""))
            assert occurrences == expected, name
    for _ in range(5):
        for name, (args, _, _) in cases.items():
            timings[name].append(run(*args))
    median = {name: statistics.median(values) for name, values in timings.items()}
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
    print("Median seconds", median, f"peak child RSS {peak:.1f} MiB")
    # Relative timings tolerate runner speed differences. A full tag read
    # for path-only or sparse output erases most of this margin.
    for name in ("paths", "tagged", "pair_paths", "any_tag", "intersection"):
        if median[name] >= 0.65 * median["json"]:
            raise SystemExit(f"{name} projection regressed relative to JSON")
    if peak > 64:
        raise SystemExit("peak child RSS exceeded 64 MiB")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/doma"))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        check(args.binary.resolve(), Path(tmp).resolve())
