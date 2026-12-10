+++
title = "Environment"
description = "Environment variables doma honors."
weight = 3
+++

| Variable | Purpose | Default |
|---|---|---|
| `DOMA_HOME` | doma's config + state directory. | `~/.config/doma` |
| `DOMA_DB` | Path to the SQLite database. | `<DOMA_HOME>/doma.db` |
| `DOMA_CONFIG` | Path to `config.yml`. | `<DOMA_HOME>/config.yml` |
| `NO_COLOR` | If set to a non-empty value, disables ANSI colors. Honored by default; `--color` overrides. | unset |
| `COLUMNS` | Terminal width hint. Used by the picker for layout. | autodetected |
| `SHELL` | Read by `setup install` to pick the right rc file. | from process env |

doma expands `~` in `DOMA_HOME`, `DOMA_DB`, and `DOMA_CONFIG`.

```bash
DOMA_HOME=~/scratch-doma doma list   # works as expected
```

## Invalid paths

doma reports a configuration error if a variable points to the wrong type of path.

```
$ DOMA_HOME=/etc/passwd doma list
✗ DOMA_HOME points at a file, not a directory: /etc/passwd
```

```
$ DOMA_DB=/var doma list
✗ DOMA_DB points at a directory, not a file: /var
```

Both commands return exit code 5 for a configuration error.
