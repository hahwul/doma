+++
title = "Navigation"
description = "Resolve a tagged directory to a single path with list --pick, then cd to it via the shell wrapper."
weight = 2
+++

`doma list --pick` selects one matching directory and prints its path to stdout. The [shell wrapper](../../start/shell-integration/) uses the same selection rules for `doma cd <tag>`.

## Select one directory

```bash
doma list -t crystal --pick     # one path on stdout (interactive if TTY)
doma list --pick                # browse every registered directory
doma list -t 'work/*' --pick    # glob-filtered set
```

Resolution rules:

- **Single match** → that path is printed.
- **Multiple matches + TTY** → built-in picker opens.
- **Multiple matches without a TTY** return exit code 4 by default. Pass `--first` or run `doma config set selector first` to pick the first result in sort order. The default order is most recently used first. When doma picks the first of several matches, it warns on stderr unless you use `--quiet`.
- **Zero matches** → exit code 3, NotFound error.

If a path such as `~/Downloads` is unregistered and nothing matches, doma suggests registering it with `doma add`.

## The picker

The picker uses the `doma tui` finder and shows only matching directories.

```
▌ /Users/me/Projects/doma         #cli #crystal
  /Users/me/Projects/sandbox      #crystal
  /Users/me/Projects/cr-utils     #crystal
3/3   ↑↓ move · enter pick · ^y copy · ? help · esc quit
›
```

- Type to fuzzy-filter; the `tag:` / `-tag:` / `id:` / `path:` operators work here too (`?` for help).
- ↑/↓ to move; Enter to pick; Esc / Ctrl-C to cancel.
- Order is recency-first (or `--by`) until you type.

## Skipping the picker

```bash
doma list -t crystal --pick --first       # most-recent without prompting
doma list -t crystal --pick --builtin     # force picker even off-TTY
doma list -t crystal --pick --query auth  # pre-filter the picker
```

## Frecency

Every successful `--pick` updates `last_used_at` on the chosen directory. This timestamp determines the order of the following results.

1. The picker's default order (most-recent first).
2. `doma list --by recent`.
3. The **Most used** section in `doma stats`.
