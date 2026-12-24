+++
title = "TTL & marks"
description = "Set an expiration for a tag or use mark to tag a directory for seven days."
weight = 3
+++

Tags are permanent by default. Set a time to live (TTL) when you want a temporary bookmark for a review or debugging session.

## Adding with a TTL

```bash
doma add . -t bookmark --ttl 7d
doma add . -t bookmark --ttl 30m
doma add . -t bookmark --ttl 2w
```

Write the duration as one number followed by a unit (`s`, `m`, `h`, `d`, or `w`).

`--tmp` is shorthand for `--ttl 7d`:

```bash
doma add . -t bookmark --tmp
```

With `add`, the TTL applies to the tags you name with `-t`. If doma adds a tag automatically from the basename, project type, or Git remote, it stores that tag without an expiration and clears any previous TTL on it.

## The `mark` shortcut

The most common case is "tag the current directory for a week":

```bash
doma mark bookmark
```

This is shorthand for `doma add . -t bookmark --tmp`. Pass several tag names to apply them together.

```bash
doma mark spike skim review
```

To mark a path other than the current directory, use `-p`:

```bash
doma mark -p ~/Projects/sandbox spike
```

For a custom lifetime, pass `--ttl`:

```bash
doma mark spike --ttl 4h
```

## Save a selection with `pin`

Each completed `doma run` replaces `@failed`. A dry run leaves it intact. Before running another command across your projects, save the current failures for later.

```bash
doma pin retry/build -t @failed --ttl 1d
doma run docs -- make check
doma run retry/build -- make test
```

You can also save the repositories that have uncommitted changes today. Preview the selection, then create a seven-day review tag.

```bash
doma pin review -t 'work/*' -t @dirty -x archived --dry-run
doma pin review -t 'work/*' -t @dirty -x archived
doma status review
```

The tag stays on those directories even after you commit the changes. Only tag membership is saved. Use a new name for each selection. An expired tag still reserves its name until you run `doma prune --expired`.

## What "expired" means

When a tag expires, doma hides that tag on the directory by default.

- `doma list -t TAG` doesn't show it.
- `doma list -t TAG --pick` (and the `doma cd TAG` shell wrapper that calls it) won't resolve via it.
- The directory itself is unaffected — if it has other (non-expired) tags, it still appears under those.

doma keeps expired tags until you prune them. List them with `--include-expired` or tag the directory again to set a new expiration.

```bash
doma list --include-expired
```

## Cleaning up

To physically remove every expired tag row:

```bash
doma prune --expired
```

This removes expired tags from their directories and deletes tag names that are no longer used. The directories stay registered. Use `doma prune --gone` to remove entries for paths that no longer exist on disk.

## Re-tag semantics

Running `add` again sets a new expiration for the tag or clears the expiration if you omit the TTL.

```bash
doma add . -t bookmark --ttl 7d   # expires in 7 days
doma add . -t bookmark --tmp      # expires in 7 days (refreshed)
doma add . -t bookmark            # now permanent (expires_at cleared)
```

## When to use `mark` vs `add --ttl`

| Use case | Command |
|---|---|
| "I'll come back to this for the week" | `doma mark <name>` |
| "Bookmark these for a code review" | `cd` into each, `doma mark code-review` |
| "Keep this for two days" | `doma add . -t reading --ttl 2d` |
| "Track this project long-term" | `doma add . -t crystal` (no TTL) |

`mark` defaults to the current directory and a seven-day TTL. Use `-p` for a different path, `--ttl` for a different duration, or `add` for permanent tags.
