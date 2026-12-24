+++
title = "TTL & marks"
description = "Set an expiration, bookmark a directory with mark, or save a selection under a temporary tag with pin."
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

Use `pin` to give a group of registered directories a new tag. Supply at least one `-t`. You can combine tags, globs and dynamic sets with `-t` and `-x`. The default lifetime is seven days.

A run with matching targets replaces `@failed`. A dry run or a run with no matches leaves it intact. Preview the failures as JSON, then save them before running another command across your projects.

```bash
doma pin retry/build -t @failed --ttl 1d --dry-run --json
```

The preview returns `tag`, `expires_at` (Unix seconds), `dry_run` and sorted `paths` without creating a tag. Check the paths, then save. The `&&` starts the next run only if `pin` succeeds.

```bash
doma pin retry/build -t @failed --ttl 1d &&
  doma run docs -- make check
```

Saving evaluates the selection again. If no directories match, `pin` exits 3. If the name is taken, `pin` exits 4 and leaves the old tag intact. Choose another name for both the save and the retry.

After saving successfully, you can retry the original projects even if the docs check has replaced `@failed`.

```bash
doma run retry/build -- make test
```

You can also save the repositories that have uncommitted changes today. Preview the selection, then create a seven-day review tag.

```bash
doma pin review -t 'work/*' -t @dirty -x archived --dry-run
```

If the paths look right, save the tag and inspect its members.

```bash
doma pin review -t 'work/*' -t @dirty -x archived &&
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
| "Bookmark a directory elsewhere" | `doma mark -p ~/Projects/sandbox review` |
| "Keep this for two days" | `doma add . -t reading --ttl 2d` |
| "Track this project long-term" | `doma add . -t crystal` (no TTL) |

Use `mark` for one directory and `pin` for a group, such as `doma pin code-review -t work -t @dirty --ttl 2d`. Both default to seven days. Use `add` without a TTL for permanent tags.
