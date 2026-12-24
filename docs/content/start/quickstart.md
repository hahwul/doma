+++
title = "Quickstart"
description = "Tag a directory, find it again, and run a command in every directory with the same tag."
weight = 2
+++

## 1. Tag a directory

```bash
cd ~/Projects/doma
doma add . -t crystal -t cli
```

`add` defaults to the current directory when you don't pass a path. Tags can repeat (`-t a -t b`) or be comma-separated (`-t a,b`).

## 2. List tracked directories

```bash
doma list
```

You'll see one line per directory:

```
0dc0db9  /Users/me/Projects/doma   #cli #crystal
```

Each line shows the directory's short ID, its absolute path with symlinks resolved, and its tags prefixed with `#`.

## 3. Check what you've tagged

```bash
doma info               # current directory's tags, TTLs, last-used
doma tags               # every tag with its usage count
```

`doma info` shows the tags for the current directory. Use `doma tags --tree` to group tags such as `work/proj-a` and `work/proj-b` under `work/`.

## 4. Jump back to it

```bash
doma cd crystal
```

If several directories match, type in the picker to filter them, use the arrow keys to move, and press Enter to select. Run `doma setup install` to enable `doma cd` in your shell. See [Shell integration](../shell-integration/).

## 5. Run a command in every matching directory

```bash
doma run crystal --parallel -- shards build
```

For custom loops, `doma list -t crystal --paths` gives you one path per line (use `-0` for NUL-separated output).

## 6. Mark something for the week

```bash
doma mark spike
```

`doma mark spike` is shorthand for `doma add . -t spike --tmp`. After seven days, the directory stops matching the `spike` tag in `doma list` by default.

## Where to go next

- [Shell integration](../shell-integration/) — enable `doma cd` in your shell
- [Tagging directories](../../usage/tagging/) — auto-tags, git remote derivation, glob filters
- [Choosing directories](../../usage/filters/) — combine tag and branch filters, save failures and export matching directories
- [Pipelines](../../usage/pipelines/) — use doma with `xargs` and `jq`
