+++
title = "Git status"
description = "See the working-tree state of every repo under a tag at a glance."
weight = 5
+++

```bash
doma status [<tag>] [-t TAG]... [--any-tag TAGS] [-x TAG]... [--branch NAME] [--dirty] [--jobs N] [--json]
```

`status` reports the branch, commits ahead of or behind upstream, changed paths, stash entries, and last commit age for each matching Git repository.

```
$ doma status work
/Users/me/work/api      ✔ clean  main  ↑2  2h ago
/Users/me/work/web      ● 3 dirty  feat/x  ↓1 ↑4  ≡2 stashed  3d ago
/Users/me/work/docs     ✗ not a git repo
/Users/me/work/legacy   ✗ gone

4 repos · 1 dirty · 1 ahead · 1 gone
```

With no filters, doma checks every registered directory. Use one positional tag or glob such as `doma status 'work/*'`. Add `-t` to require more tags.

## Filter by branch and tags

```bash
doma status --branch main
doma status work --any-tag rust,web -x archived --branch main --dirty
```

The first command shows only worktrees on the exact branch `main`. The second narrows the report to dirty work projects tagged `rust` or `web`, excluding archived projects. See [Choosing directories](../filters/) for the full set of filters.

For scripts, `doma status --branch main --json` returns `[]` if no worktree is on `main`. If a tag filter such as `--any-tag rust,web` matches no registered directory, doma exits 3 before applying the branch filter.

## What each column means

| Column | Meaning |
|---|---|
| `✔ clean` | git repo, nothing uncommitted |
| `● N dirty` | N changed paths (modified + untracked + conflicts) |
| `✗ not a git repo` | tracked, on disk, but no git working tree |
| `✗ gone` | path no longer exists — run `doma prune --gone` |
| branch | current branch, or `(detached)` for a detached HEAD |
| `↓N ↑M` | N commits behind / M ahead of upstream (omitted when in sync or no upstream) |
| `≡N stashed` | N stash entries (omitted when none; needs git 2.35+) |
| `3d ago` | age of the last commit on `HEAD` |

## Just the dirty ones

```bash
doma status work --dirty
```

`--dirty` shows only repositories with uncommitted changes.

Use `@dirty` to pass the same filter to `run` or `list`.

```bash
doma run work -t @dirty -- git stash
doma list -t @dirty --paths
```

The other git sets select the same way:

```bash
doma run @ahead -- git push            # ahead of its upstream (a branch with no upstream isn't a member)
doma run work -t @behind -- git pull   # behind as of the last fetch (doma never fetches)
doma status @unreleased                # commits since the latest tag — what's waiting on a release
```

`@unreleased` measures from the nearest tag reachable from `HEAD`; a repo that has never been tagged isn't in it.

## Fresh ahead/behind

`status` compares each branch against the local copy of its upstream ref. Fetch the matching repositories first if you need current ahead and behind counts.

```bash
doma run work --parallel --no-header -- git fetch -q && doma status work
```

## Speed

doma checks repositories in parallel with `git status` and `git log -1`. It defaults to one worker per CPU. Set `--jobs N` to limit concurrency on slow disks or when checking many repositories.

```bash
doma status --jobs 4
```

`status` needs `git` on `PATH` and exits with an error if it cannot find it.
Repository checks disable Git's file-system monitor. Git still reads repository configuration, so run checks in repositories you trust.

## Scripting

```bash
doma status work --json | jq -r '.[] | select(.dirty > 0) | .path'
```

The JSON form carries the full breakdown per entry — `branch`, `upstream`, `ahead`, `behind`, `modified`, `staged`, `unstaged`, `untracked`, `conflicts`, `dirty`, `clean`, `stash`, `last_commit_at` (epoch seconds, `null` before the first commit), plus `exists`/`git` flags for non-repo and missing paths.
