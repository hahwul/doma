+++
title = "Choosing directories"
description = "Combine tags, exclusions and Git branches in list, status and run. Save a selection with pin or export it as a snapshot."
weight = 1
+++

> These examples use features introduced in v0.7.0. [Check your installation](../../start/installation/#verify-the-install) or [build from source](../../start/installation/#from-source) if a command or flag is missing.

Suppose you want to test work projects tagged `rust` or `web`, skip archived projects, and stay on `main`. Start with the paths.

```bash
doma list -t work --any-tag rust,web -x archived --branch main --paths
```

| Tags on the directory | Current branch | Selected? |
|---|---|---|
| `work`, `rust` | `main` | Yes |
| `work`, `rust`, `web` | `main` | Yes, once |
| `work`, `web`, `archived` | `main` | No, excluded by `-x` |
| `web` | `main` | No, missing `work` |
| `work`, `rust` | `feature/login` | No, different branch |

## Combine filters

- **Require all** with `-t rust,web` or `-t rust -t web`. Both tags must be present.
- **Require at least one** with `--any-tag rust,web`. Pass this option once. It accepts literal tag names only.
- **Exclude any** with `-x archived,paused` or `-x archived -x paused`. Either tag removes the directory even if it matches every other filter.
- **Check the current branch** with `--branch main`. Pass one branch name per command. The name must match exactly, including case. Git must be on `PATH`. Missing directories, non-repositories and detached worktrees drop out. doma never checks out a branch or fetches for this filter.

By default, only active tags count. Use `list --include-expired` to inspect expired tags. Quote [glob patterns](../search-and-stats/#glob-filtering-on-tags) so your shell passes them to doma.

## Which commands accept each filter?

| Command | Tags and globs in `-t` / `-x` | Dynamic sets in `-t` / `-x` | `--any-tag` | `--branch` |
|---|---|---|---|---|
| [list](../search-and-stats/) | Yes | Yes | Yes | Yes |
| [status](../status/) | Yes | Yes | Yes | Yes |
| [run](../run/) | Yes | Yes | Yes | Yes |
| [pin](../ttl-and-marks/#save-a-selection-with-pin) | Yes | Yes | No | No |
| [export](../snapshots/#export-selected-directories) | Yes | No | No | No |

A bare word in `list` searches paths, basenames and tags. In `status` and `run`, you can supply one positional tag, glob or [dynamic set](../run/#dynamic-sets). For example, `doma list -t work` and `doma status work` use the same tag filter.

`list` and `status` can filter by branch alone. `run` needs a positional selector, `-t` or `--any-tag`. Check the working trees and preview the command.

```bash
doma status work --any-tag rust,web -x archived --branch main
doma run work --any-tag rust,web -x archived --branch main --dry-run -- make test
```

Once the paths look right, run the tests.

```bash
doma run work --any-tag rust,web -x archived --branch main -- make test
```

Each invocation evaluates the filters again. See [branch checks during a run](../run/#limit-a-run-to-a-git-branch) for what happens if a worktree changes while waiting.

## Keep the failures

If the run reports failures, check `doma list -t @failed --paths`. A preview or a run with no targets leaves the previous list intact. Choose an unused tag name and save the selection before starting another run. The export below runs only if `pin` succeeds.

```bash
doma pin retry/tests -t @failed --ttl 1d &&
  doma export -t retry/tests -o failures.json
```

If `pin` reports a name conflict, use a fresh tag name in `pin`, `export` and the retry below. The existing tag may refer to different projects.

The file contains every active tag and expiration on each selected directory. After a successful save, pass the branch filter again to retry on the original branch.

```bash
doma run retry/tests --branch main -- make test
```
