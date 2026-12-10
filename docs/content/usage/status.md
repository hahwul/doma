+++
title = "Git status"
description = "See the working-tree state of every repo under a tag at a glance."
weight = 5
+++

```bash
doma status [<tag>]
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

With no tag, doma checks every registered directory. Pass a tag as a positional argument or with `-t` to narrow the list. Globs follow the same rules as `run` and `list`, as in `doma status 'work/*'`.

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
