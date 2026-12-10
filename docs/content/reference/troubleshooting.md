+++
title = "Troubleshooting"
description = "Diagnose common problems with shell integration, tags, configuration, and snapshots."
weight = 4
+++

Run `doma doctor` to check which config and database files doma uses and whether the config loads.

```bash
doma doctor
```

## `doma cd` does nothing / "command not found"

`doma cd` needs the shell function installed by `doma setup install`. Install it and restart the shell.

```bash
doma setup install     # auto-append the wrapper to your rc file
exec $SHELL            # reload (or restart the terminal)
```

Run `type doma` to check that your shell loads it as a function. If the output shows the binary path, look for the `# >>> doma shell integration >>>` block in your shell's startup file.

## "DOMA_HOME points at a file" / similar config errors

Exit code 5 means doma's environment is misconfigured. The error message names exactly which variable and why:

```
✗ DOMA_HOME points at a file, not a directory: /etc/passwd
```

Correct the path or clear the variable with `unset DOMA_HOME` to use the default.

## `doma list` shows nothing after a path moved

If you moved a directory, update the registered path with `doma move /old /new` to keep its tags. If the directory was deleted, `doma list --check` marks it `[gone]`. Use `doma prune --gone` to move entries for missing paths to the trash for seven days.

If the directory is on a temporarily disconnected drive, reconnect it before pruning. Its entry becomes usable again when the path is accessible.

## "schema mismatch" or "version is higher than I understand" on import

You're importing a snapshot from a newer doma than you're running. Upgrade doma (`brew upgrade doma`, or fetch the latest release) and retry. Lower-version snapshots are always readable; only newer ones are refused.

## I deleted something I shouldn't have

```bash
doma trash list                  # what's recoverable
doma trash restore <short_id>    # bring it back
```

`doma rm <path>` and `doma prune --gone` keep removed entries in the trash for seven days by default. If you used `--hard`, recover the entry from a previous `doma export` if you have one.

## A tag I expected isn't matching

Common causes:

- **TTL elapsed.** Expired tags are hidden from `list` by default. Check with `doma list --include-expired`.
- **Glob vs exact match.** `-t work/auth` is an exact match; `-t 'work/*'` is a glob. `*` matches within one segment, `**` crosses `/`, `?` is a single non-`/` character.
- **Typo / case.** Tag matching is case-sensitive. `doma tags --names | grep -i ...` to confirm what's actually stored.

## Picker doesn't open in a script

With multiple matches and no terminal on stdin, the default selector exits with code 4. Narrow the filter to one match or pass `--first` to take the first result in sort order. When there are multiple matches, `--first` prints a warning to stderr unless you use `--quiet`. Use `--builtin` to force the interactive picker.

## Auto-tag silently skipped

`--auto-tag` tries to use the directory's basename. If the basename can't form a valid tag even after sanitization (e.g. `...`), doma skips it rather than erroring. Same for `--git-tag` when there's no `[remote "origin"]` in `.git/config`.

If you wanted that tag, add it explicitly with `-t TAG`.

## Database locked / "another doma is running"

doma uses SQLite WAL with `busy_timeout`, so concurrent reads from multiple shells work fine. A lock is released when the process holding it exits, so a persistent lock means some doma (or other SQLite client) is still running — find and stop it. **Don't delete `*.db-wal` / `*.db-shm`**: the `-wal` file can hold committed writes not yet copied into `doma.db`, and deleting it loses them. Running any doma command replays it; to fold it in explicitly, `sqlite3 ~/.config/doma/doma.db 'PRAGMA wal_checkpoint(TRUNCATE);'`.

## Reporting a bug

Include the output of `doma doctor` and `doma version` in the issue so maintainers can see which version, config, and database you used.

If you can reproduce the problem with a fresh database, use a temporary `DOMA_HOME` and `DOMA_DB`. Set both so the test also uses a separate trash file.

```bash
export DOMA_HOME=/tmp/doma-repro DOMA_DB=/tmp/doma-repro/doma.db
doma add /some/path -t test
doma list
```
