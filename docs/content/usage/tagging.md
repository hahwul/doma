+++
title = "Tagging directories"
description = "Add tags to directories, derive them automatically from basename or git remote, and manage them as your collection grows."
weight = 1
+++

## Basics

```bash
doma add /path/to/dir -t TAG [-t TAG ...]
```

Path defaults to `.`:

```bash
cd ~/Projects/doma
doma add -t crystal -t cli
```

To give several directories the same tag, pass their paths together.

```bash
doma add /a /b /c -t shared
```

If validation fails for one path, doma continues with the others, reports the failed path on stderr, and returns a nonzero exit code.

## Tag rules

A valid tag is `[A-Za-z0-9][A-Za-z0-9_.\-+:/]{0,63}` — starts with a letter or digit, 1–64 bytes, allows `_ . - + : /`. Whitespace and commas are rejected (commas are reserved as a CLI separator: `-t a,b,c` adds three tags).

`doma tags --tree` groups tags with a shared slash-separated prefix. For example, `work/proj-a` and `work/proj-b` appear under `work/`.

## Auto-derived tags

```bash
doma add . --auto-tag       # tag with the directory's basename
doma add . --git-tag        # tag with the git remote host + repo (if any)
doma add . --auto-tag --git-tag
doma add . --project-tag    # tag by project type: shard.yml → crystal, Cargo.toml → rust, …
```

`--git-tag` reads `.git/config`'s `[remote "origin"]` and derives a host tag (`github`, `gitlab`, `bitbucket`, `codeberg`, or the raw hostname for self-hosted) and the repo name.

doma cleans up auto-derived tags before adding them. For example, `.dotfiles` becomes `dotfiles`. If the result is invalid, doma skips that tag without a warning.

Defaults are configurable in [config](../../reference/config/).

## Registering a whole tree

```bash
doma add -r ~/Projects --project-tag -n    # preview
doma add -r ~/Projects --project-tag       # every git repo under ~/Projects, tagged by type
doma add -r ~/work -t work --git-tag       # flags apply to each repo found
```

`-r` registers the Git repositories at or below each supplied path. The search stops at each repository, so it skips submodules and other nested checkouts. It searches up to four levels deep and skips hidden directories, symlinks, and directories named `node_modules`, `vendor`, `target`, `dist`, or `build`.

## Re-tagging

`add` adds tags to the existing entry when the path is already registered.

```bash
doma add . -t alpha     # path now tagged: alpha
doma add . -t beta      # path now tagged: alpha, beta
```

To remove:

```bash
doma rm /path -t alpha   # untag
doma rm /path            # drop the path entirely (and all its tags)
```

## Renaming and merging

```bash
doma rename old-name new-name
```

If `new-name` already exists, doma merges the two tags in one transaction. Otherwise, it renames the tag.

## Moving paths

```bash
doma move /old/path /new/path
```

Tags carry over. If `/new/path` is already registered, doma merges the two entries. Use `--allow-missing` to register a destination that does not exist yet.

## Dry run

```bash
doma add . -t crystal --auto-tag --git-tag --dry-run
```

Resolves the tag set without writing.
