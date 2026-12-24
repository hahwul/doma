+++
title = "Search & stats"
description = "Substring search across paths and tags, plus the stats summary."
weight = 6
+++

## Search

```bash
doma list <query>
```

Case-insensitive substring match across the canonical path, the basename, and every active tag name:

```bash
doma list auth                # any path/tag containing "auth"
doma list -t crystal auth     # crystal-tagged AND containing "auth"
```

A matching path or basename appears even if its tags have expired. Tag names match only while the tag is active by default.

## Filter by tags and branch

```bash
doma list -t work --any-tag rust,web -x archived --branch main --paths
doma list --branch main --pick
```

The first command lists work projects on `main` with the `rust` or `web` tag, excluding archived projects. The second opens the picker for worktrees on `main` when several match in an interactive terminal. See [Choosing directories](../filters/) for the difference between `-t rust,web` and `--any-tag rust,web`.

## Glob filtering on tags

```bash
doma list -t 'work/*'                            # every tag like work/proj-a, work/proj-b
doma list -t 'work/**'                           # every tag under work/, any depth
doma list -t 'work*' --pick --first --by recent  # most-recent matching dir on stdout
```

`*`, `**`, and `?` in a tag argument switch matching from exact-equal to glob:

- `*` matches within one segment (doesn't cross `/`)
- `**` matches across `/`
- `?` matches a single non-`/` character

Quote the pattern to keep your shell from expanding it first.

## Listing tags

```bash
doma tags                     # every tag with a usage count
doma tags --all               # …including name tags (see below)
doma tags --names             # just the names (one per line, scriptable)
doma tags --tree              # group by `/` prefix
```

`tags` and `tags --tree` hide a tag when it applies to exactly one directory and matches that directory's basename. For example, an `api` tag used only on `~/work/api` is hidden whether you added it by hand or used `--auto-tag`. The footer shows how many tags were hidden. Pass `--all` to show them. `--names`, `-0`, `--json`, and `doma stats` include these tags by default.

`--tree` groups hierarchically:

```
work/    2
  ├─ proj-a    1
  └─ proj-b    1

crystal    3
home    1
```

## Stats

```bash
doma stats
```

- Total directories and total tags.
- Top tags by usage count (`--top N`).
- Most recently *added* paths (`--recent N`).
- Most recently *used* paths via `cd` frecency (`--used N`).

`--json` returns these statistics as JSON.
