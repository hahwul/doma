+++
title = "Bulk run"
description = "Execute a command in every directory under a tag, sequentially or in parallel."
weight = 4
+++

```bash
doma run (<tag> | -t TAG | --any-tag TAGS)... [-x TAG]... [--branch NAME] -- <command> [args...]
```

Use `--` to separate doma's options from the command and its arguments. Supply a positional tag, `-t` or `--any-tag`. A branch or an exclusion alone is insufficient.

```bash
doma run --any-tag rust,web -x archived --dry-run -- make test
```

This previews one run per directory tagged `rust`, `web` or both, skipping archived directories. Add `-t work` to require the `work` tag as well. See [Choosing directories](../filters/).

## Limit a run to a Git branch

```bash
doma run work --branch main -- make test
```

`--branch` matches an exact local branch name. doma checks each worktree when selecting targets and again just before starting its command. If the second check fails, doma skips the command, reports exit code 126 for that directory, and keeps the path in `@failed`. Repeat `--branch` on retries because `@failed` stores paths only.

The check does not lock the worktree. Avoid switching branches during a run.

## Sequential (default)

```bash
doma run crystal -- shards build
```

doma prints a header before each command and its exit status when it finishes.

```
▶ /Users/me/Projects/doma
…build output…
✓ /Users/me/Projects/doma (exit 0)

▶ /Users/me/Projects/sandbox
…
✗ /Users/me/Projects/sandbox (exit 1)

1 ok · 1 failed
  ✗ /Users/me/Projects/sandbox (exit 1)
```

When a run targets multiple directories, doma prints a summary to stderr and lists the failures again. With `--no-header`, the summary appears only if a command failed or the run was interrupted. `-q` suppresses it. With `--json`, each result includes its own exit code.

## Retry what failed (`@failed`)

Use `@failed` to retry the directories that did not pass. A dry run or a run with no targets (exit 3) leaves the previous retry list intact. Check the paths before retrying, especially if another terminal uses the same `DOMA_HOME`.

```bash
doma list -t @failed --paths
doma run @failed --branch main --dry-run -- make test
```

The list includes directories skipped by `--fail-fast`. **A retry with matching targets replaces the entire list.** For example, if two projects failed and only one is on `main`, a successful retry on `main` clears `@failed` even though the other project never ran. To keep both paths for a day, [save them with pin](../ttl-and-marks/#save-a-selection-with-pin) before retrying.

```bash
doma pin retry/build -t @failed --ttl 1d
```

Once you have checked the targets and saved any paths you need, retry on the original branch.

```bash
doma run @failed --branch main -- make test
```

## Dynamic sets

doma also checks Git state when you select by one of these built-in sets.

- `@dirty` selects repositories with uncommitted changes.
- `@ahead` and `@behind` compare a branch to its upstream as of the last fetch. Both require an upstream branch.
- `@unreleased` selects repositories with commits since the nearest tag reachable from `HEAD`.

Use these selectors with `-t` or `-x` in `list`, `run`, `status` and `pin`. For example, `doma run work -t @dirty -- git stash` runs only in repositories tagged `work` that have uncommitted changes.

## Per-directory environment

Each command runs in the selected directory and receives these environment variables.

| Variable | Value |
|---|---|
| `DOMA_PATH` | the directory (also the child's cwd) |
| `DOMA_NAME` | its basename |
| `DOMA_ID` | its 7-char `short_id` |
| `DOMA_TAGS` | its active tags, comma-separated |

```bash
doma run crystal -- sh -c 'tar czf "/tmp/backup/$DOMA_NAME.tgz" .'
doma run 'work/*' -- sh -c 'echo "$DOMA_ID $DOMA_TAGS"'
```

## Parallel

```bash
doma run crystal --parallel -- shards build
```

`--jobs N` limits how many commands run at once. The default is the number of CPUs. doma reports each directory's exit status as it finishes and prints a summary at the end.

## Machine-readable results (`--json`)

Parallel commands can write to the terminal at the same time. Use `--json` to capture stdout, stderr, and the exit code separately for each directory.

```bash
doma run crystal --parallel --json -- shards build
```

```json
[{"path":"/Users/me/Projects/doma","exit_code":0,"stdout":"…\n","stderr":"","dry_run":false},
 {"path":"/Users/me/Projects/sandbox","exit_code":1,"stdout":"","stderr":"…\n","dry_run":false}]
```

Results are sorted by path, like `doma list -t TAG --paths`, even when commands finish out of order. To list the directories that failed, filter by `exit_code`.

```bash
doma run crystal --json -- shards build | jq -r '.[] | select(.exit_code != 0) | .path'
```

doma saves `@failed` before writing JSON, so a reader that exits early leaves the latest retry list intact. Large sweeps use a private temporary file once captured data exceeds a shared 1 MiB budget. Allow space in `TMPDIR` for the combined output. If writing a capture fails, doma reports exit code 126 for that directory and adds it to `@failed`. Check for side effects before retrying, since the command itself may have completed.

Details:

- The process exit code is unchanged: 0 if every directory succeeded, 1 if any failed.
- A missing directory gets a result with `exit_code: 127` and a message in `stderr`.
- In sequential runs, `--fail-fast` ends the array at the first failure, including a failed branch check.
- stdin is closed for every command.

## Preview the target set (`--dry-run`)

```bash
doma run 'work/*' --dry-run -- rm -rf node_modules
```

`--dry-run` prints the selected paths to stdout and a summary to stderr without running the command. Use it to check the matches before running a destructive command. Add `--json` for a preview such as `[{"path":…,"dry_run":true}]`.

## Failure handling

```bash
doma run crystal --fail-fast -- crystal spec
```

`--fail-fast` halts the loop on the first non-zero exit (sequential only — parallel always runs every directory to completion). doma's exit code reflects the failure, and the tally counts the directories it never reached as `skipped`.

### Interrupting a sweep

Ctrl-C stops doma from starting more commands. If a running command handles Ctrl-C and keeps running, doma waits for it to finish. doma prints the summary and exits with status 130. It adds interrupted and skipped directories to `@failed` so you can resume with `doma run @failed -- <cmd>`. A second Ctrl-C exits immediately and still records `@failed`.

## When to reach for `run` vs a manual loop

Use `doma run` when the operation is a single shell command and per-directory logic is uniform.

Use `doma list -t TAG --paths | while read` when you need per-directory inspection or want to feed paths into another tool. See [Pipelines](../pipelines/).
