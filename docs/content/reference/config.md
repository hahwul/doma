+++
title = "Configuration"
description = "Schema for ~/.config/doma/config.yml."
weight = 2
+++

doma reads `~/.config/doma/config.yml` on startup. Set `DOMA_CONFIG` to use another file. Every field has a default, so the file is optional. doma reports an error if it encounters an unknown key.

You can edit it by hand, or use [`doma config`](../commands/#config) to read and write keys from the CLI.

## Full schema

```yaml
# Where the SQLite database lives. Defaults to <home>/doma.db.
db_path: ~/.config/doma/doma.db

# Picker strategy.
# - auto    : for multiple matches, open the picker on a TTY or exit 4 without one.
# - builtin : force the picker for multiple matches, even without a TTY on stdin.
# - first   : always pick the first match (scriptable).
selector: auto

# Default behavior for tag derivation flags. CLI flags
# (--auto-tag / --no-auto-tag, --git-tag / --no-git-tag,
#  --project-tag / --no-project-tag) override.
auto_tag:
  basename: false
  git: false
  project: false   # shard.yml → crystal, Cargo.toml → rust, ...
```

## Where doma writes

| Path | Override env | Notes |
|---|---|---|
| `~/.config/doma/` | `DOMA_HOME` | Parent dir for everything else. |
| `~/.config/doma/doma.db` | `DOMA_DB` | SQLite database (WAL files: `.db-shm`, `.db-wal`). |
| `~/.config/doma/config.yml` | `DOMA_CONFIG` | This file. |
| `~/.config/doma/.cd-hint-shown` | — | Records whether doma already showed the shell setup hint. |

doma expands `~` in paths from environment variables and the configuration file.

## Migration

doma uses `PRAGMA user_version` to track the database schema. When a release needs a schema change, doma applies the migration the first time it opens the database.

The current schema version is reported under **Database** in `doma doctor`.
