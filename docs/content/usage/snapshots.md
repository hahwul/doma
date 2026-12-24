+++
title = "Snapshots"
description = "Export and import doma's database — for backup, version control, or moving to a new machine."
weight = 8
+++

doma stores its state in SQLite. To back up your directory list and tags, commit them to version control, or copy them to another machine, export a snapshot. Each snapshot contains one JSON or YAML document.

## Export

```bash
doma export --json                     # to stdout
doma export --yaml                     # YAML form
doma export --json -o doma.json        # to a file (atomic write)
doma export --portable -o doma.json    # for another machine (see below)
```

When `-o` writes a regular file, doma gives the snapshot owner-only permissions. For a filename starting with a dash, use `--output=--backup.json`. If you omit the filename in `doma export -o --exclude=private`, doma exits 2 before writing anything.

The output:

```json
{
  "version": 2,
  "generated_at": 1733000000,
  "entries": [
    { "path": "/Users/me/Projects/doma", "basename": "doma", "tags": ["crystal", "cli"] }
  ]
}
```

### Export selected directories

To move only active work projects to another machine, filter the snapshot by tag.

```bash
doma export -t work -x archived --portable -o work.json
doma export -t 'work/**' -t api --yaml -o apis.yaml
```

Each directory must match every `-t` pattern and none of the `-x` patterns. You can repeat either flag or separate patterns with commas. With only `-x`, the snapshot includes untagged directories. Filters accept literal names and [tag globs](../search-and-stats/#glob-filtering-on-tags). Expired tags never match.

`export` cannot filter directly by a dynamic set. To export work projects with uncommitted changes, [pin the selection](../ttl-and-marks/#save-a-selection-with-pin) under a fresh tag first.

```bash
doma pin review/dirty -t work -t @dirty --ttl 1d &&
  doma export -t review/dirty -o review.json
```

The `&&` prevents an empty selection or a name conflict from exporting an older tag. The snapshot includes the temporary tag and its original deadline.

The snapshot keeps **all active tags and their expiration times** on each selected directory. Check the tags and any portable remote URLs before sharing it. If no directory matches the filters, doma exits with code 3 and leaves an existing `-o` file untouched. Shell redirection with `>` truncates the file before doma starts.

Use `doma import work.json` to merge the selected entries into another database. Using `--replace` deletes all existing registrations, including those outside the selection.

### Portable snapshots

A plain export records absolute paths. Use `--portable` to make paths under your home directory reusable on another machine and to include Git remote URLs.

```json
{ "path": "~/Projects/doma", "basename": "doma", "tags": ["crystal", "cli"],
  "remote": "git@github.com:me/doma.git" }
```

- doma writes paths under your home directory as `~/…`. On import, `~` resolves to the importing user's home directory.
- For a primary Git checkout, doma stores its `origin` URL in `remote` and strips embedded credentials. It omits `remote` for linked worktrees, submodules, subdirectories, and repositories with a relative origin path. After cloning the primary checkout, use `git worktree add` or `git submodule update` to recreate worktrees or submodules.

Older doma versions that support the snapshot schema can import these files and ignore `remote`.

## Import

```bash
doma import doma.json                  # merge with existing data
doma import doma.json --replace        # wipe DB first, then import
```

The whole import runs in one transaction. With `--replace`, an invalid entry aborts the import and preserves the existing database.

`--replace` requires `--yes` when stdin isn't a TTY:

```bash
doma import doma.json --replace --yes
```

Import registers entries even when their directories are missing. Run `doma list --check` to see those paths marked `[gone]`. A merge import warns about and skips entries with invalid tags or paths that are neither absolute nor home-relative.

### Cloning what's missing

```bash
doma import doma.json --clone             # register, then git clone what isn't on disk
doma import doma.json --clone --dry-run   # show what would be cloned
```

After import, doma clones entries that have a `remote` and a missing or empty destination. It clones them one at a time, with parent paths first. If a destination starts resolving to a different path during import, doma treats that clone as failed. For each failure, doma reports it, skips entries nested under that path, and continues with the others. The command exits with code 1 and keeps the imported entries registered.

Without `--clone`, import tells you how many entries could have been cloned.

`--clone` runs `git clone` on URLs taken from the file, so only use it with a snapshot you trust. (doma keeps git's command-running `ext::` transport disabled for these clones, but a URL can still point anywhere.)

## Use cases

### Backup before a risky operation

```bash
doma export --json -o ~/doma-backup-$(date +%F).json
```

### Version-control your tagging

Commit a portable snapshot into a dotfiles repo. Re-apply on a fresh checkout:

```bash
doma export --portable -o ~/dotfiles/doma.json
doma import ~/dotfiles/doma.json --replace --yes --clone
```

### Move to a new machine

```bash
doma export --portable -o doma.json       # old machine
doma import doma.json --clone             # new machine: labels + repositories
```

### Diff two snapshots

```bash
diff <(doma export --json) doma-yesterday.json
```

## Schema versioning

The `version` field identifies the snapshot schema. If a snapshot uses a newer schema, upgrade doma before importing it. Older schemas remain readable.
