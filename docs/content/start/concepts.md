+++
title = "Concepts"
description = "How doma stores directory paths, applies tags, tracks recency, and handles removals."
weight = 4
+++

## The unit is the path

doma stores one record per canonical absolute directory path. The record has a short ID and timestamps and can have multiple tags. Removing a tag leaves the directory registered. Removing the record removes all its tags from the database.

```
path: /Users/me/Projects/doma
  ├─ tags: crystal, cli
  ├─ short_id: 0dc0db9          ← stable handle that survives renames
  ├─ created_at, last_used_at
  └─ exists?: true
```

doma expands `~`, resolves symlinks, and removes trailing slashes before storing a path. If your home directory is `/Users/me`, both `doma add ~/dotfiles` and `doma add /Users/me/dotfiles` refer to the same record.

## Tags are many-to-many

A directory can have several tags, and a tag can apply to several directories. Tags are stored as flat names. `doma tags --tree` displays names such as `work/proj-a` grouped by their slash-separated prefixes.

```
crystal     →  /a/proj-1, /a/proj-2, /b/sandbox
work/auth   →  /work/auth-svc
work/billing→  /work/billing-svc
```

## Frecency

Selecting a directory with `doma list --pick` or `doma cd` updates its `last_used_at` timestamp.

- The picker lists recently used directories first by default.
- `doma list --by recent` lists directories in that same order.
- `doma stats` shows the most recent selections under **Most used**.

## TTL: tags can expire

Use a time to live (TTL) for temporary tags such as `bookmark` or `code-review`. When the TTL expires, queries skip that tag on that directory by default. The directory and its other tags stay registered.

```bash
doma add . -t bookmark --ttl 7d   # bookmark expires in 7 days
doma mark spike                   # shorthand: cwd, 7-day TTL
```

Adding the tag again with a TTL resets its expiration. Adding it without a TTL makes it permanent. See [TTL & marks](../../usage/ttl-and-marks/).

## Soft delete

`doma rm <path>` and `doma prune --gone` save removed records in `<DOMA_HOME>/trash.jsonl` for seven days. If you removed the wrong entry or pruned entries while an external drive was unplugged, find them with `doma trash list` and restore each entry with `doma trash restore <id>`. Pass `--hard` to skip the trash.

If doma stops during a deletion or restore, the next trash operation checks `trash.pending` against a commit marker in SQLite and finishes recovery. Keep the pending file in place. If you share a home across databases, run `doma trash list` with the original `DOMA_DB` and `DOMA_HOME` to complete recovery before switching databases.

## Path source for the rest of your shell

Use `doma list` to pass registered paths to shell scripts or other tools.

```bash
doma list -t TAG --paths    # newline-separated, for `while read` / xargs
doma list -t TAG -0         # NUL-separated, safe for paths with spaces
doma list -t TAG --json     # structured: short_id, path, tags, expirations
doma list -t TAG --pick     # exactly one path on stdout
```

`doma cd` uses `--pick` to select one directory. Scripts and [coding agents](../../ai/) can use `--paths` to get all directories with a given tag.

## Where data lives

doma stores its SQLite database at `~/.config/doma/doma.db` by default. Set `DOMA_DB` to use a different database. The optional YAML config is at `~/.config/doma/config.yml` by default. Databases that use the same `DOMA_HOME` share `<DOMA_HOME>/trash.jsonl`. doma applies schema migrations when it opens the database.

Run `doma doctor` to see the current home, config, and database paths.

## Related tools and workflows

For automatic tracking based on directory visits, see the [comparison with zoxide and similar tools](../comparison/). Your shell handles project initialization and environment setup. To transfer your local database entries to another machine, use [snapshots](../../usage/snapshots/).

## Next

- [Quickstart](../quickstart/) — five-minute hands-on tour
- [Comparison](../comparison/) — vs mani / gita / myrepos, and vs zoxide / fzf
- [Tagging directories](../../usage/tagging/) — auto-tags, git remote derivation, glob filters
