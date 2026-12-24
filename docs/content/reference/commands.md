+++
title = "Commands"
description = "All doma subcommands at a glance."
weight = 1
+++

| Command | Purpose |
|---|---|
| `add [<path>]` | Register a path (defaults to `.`) with one or more tags. |
| `mark [-p <path>] <tag> ...` | Tag a directory with temporary (7-day) tags. Defaults to cwd. |
| `pin <new-tag> -t TAG` | Save matching directories under a new temporary tag. |
| `rm <path>` | Remove tag(s) from a path, or drop the path entirely. |
| `prune --gone\|--expired` | Bulk-delete entries whose path is missing, or tag rows past their TTL. |
| `move <old> <new>` | Move a registered path; tags carry over. |
| `tags` | List tags with usage counts (`--all` adds single-directory basename tags). |
| `rename <old> <new>` | Rename a tag, or merge into an existing one. |
| `list [<query>]` | List or search directories (`--pick` to resolve to one path). |
| `info [<path>]` | Show one entry's details (tags, TTLs, last-used). Defaults to cwd. |
| `stats` | Top tags + recently added/used paths. |
| `run <tag> -- <cmd>` | Run a command once per matching directory. |
| `status [<tag>]` | Check Git branches and working tree changes across matching directories. |
| `export` | Export all or selected directories (JSON or YAML). |
| `import <file>` | Load a snapshot (`--merge` or `--replace`). |
| `trash <action>` | Recover from `rm` or empty the soft-delete store. |
| `config <action>` | Read or write `config.yml` keys from the CLI. |
| `setup install` | Append the shell wrapper to your rc file. |
| `setup init <shell>` | Print the shell wrapper for manual install. |
| `setup completion <shell>` | Print a shell completion script. |
| `doctor` | Check the install (paths, config, DB). |
| `version` / `help` | Show version / help. |

See [Choosing directories](../../usage/filters/) to compare filters across `list`, `status`, `run`, `pin` and `export`. Run `doma setup install` to enable `doma cd <tag>` in your shell.

## Global flags

| Flag | Effect |
|---|---|
| `-q`, `--quiet` | Suppress success/info output (errors still print). |
| `-v`, `--verbose`, `--debug` | Print debug traces to stderr. |
| `--no-color` | Force color off. |
| `--color` | Force color on (defaults to TTY auto-detect). |

doma honors the `NO_COLOR` environment variable by default.

## `add`

```
doma add [<path> ...] [-r] [-t TAG ...] [--ttl DUR | --tmp]
                     [--auto-tag] [--git-tag] [--project-tag] [--dry-run] [--json]
```

- `-t TAG`: add a tag. Repeatable; comma-separated also works (`-t a,b`).
- `--ttl DUR`: tag expires after `DUR` (e.g. `30s`, `5m`, `1h`, `7d`, `2w`).
- `--tmp`: alias for `--ttl 7d`.
- `--auto-tag` / `--no-auto-tag`: include the basename as a tag.
- `--git-tag` / `--no-git-tag`: derive host and repo tags from `.git/config`.
- `--project-tag` / `--no-project-tag`: tag by project type from marker files (`shard.yml`→`crystal`, `Cargo.toml`→`rust`, `go.mod`→`go`, `package.json`→`node`, `pyproject.toml`/`setup.py`/`requirements.txt`→`python`, `Gemfile`→`ruby`, `mix.exs`→`elixir`, `pom.xml`/`build.gradle`→`java`, `build.gradle.kts`→`kotlin`, `Package.swift`→`swift`, `composer.json`→`php`, `CMakeLists.txt`→`cpp`). Config: `auto_tag.project`.
- `-r`, `--recursive`: register every git repo at or under each `<path>` instead of `<path>` itself. A repo is a leaf (nothing inside it is listed); hidden dirs, `node_modules`/`vendor`/`target`/`dist`/`build`, and symlinks aren't descended; at most 4 levels deep. A root with no repos exits 3.
- `-n`, `--dry-run`: resolve and print without writing.
- `--json`: structured output (array of results including `short_id` per path). `mark` forwards this flag. Useful for agents that want the stable ID immediately.

## `mark`

```
doma mark [-p PATH] (<tag> [<tag> ...] | -t TAG [-t TAG ...])
```

Equivalent to `doma add <path> -t TAG ... --tmp`. Path defaults to cwd; `-p PATH` marks elsewhere. 7-day TTL. Tags accept positional or `-t/--tag`; both forms may be mixed.

## `pin`

```
doma pin <new-tag> -t TAG [-t TAG ...] [-x TAG ...] [--ttl DUR] [--dry-run] [--json]
```

Save the current selection as a new tag for seven days or the duration given by `--ttl`. At least one `-t` is required. Each directory must match every `-t` and none of the `-x` selectors. Both flags accept tags, globs and dynamic sets.

Use `-n` or `--dry-run` to preview the paths. With `--json`, both preview and save return one object containing `tag`, `expires_at` (Unix seconds), `dry_run` and a sorted `paths` array.

An empty selection exits 3. If the name already exists or a selected registration moves or disappears during the operation, the command exits 4 and creates no tag. See [TTL and marks](../../usage/ttl-and-marks/) for examples.

## `rm`

```
doma rm <path> [<path> ...] [-t TAG ...] [--hard]
```

- `<path>` alone: drop the path and all its tags (snapshotted to trash by default).
- `<path> -t TAG`: untag.
- `--hard`: skip the trash and delete permanently.

## `prune`

```
doma prune (--gone | --expired) [--hard]
```

- `--gone`: remove entries whose path no longer exists (snapshotted to trash for 7 days; recover with `doma trash list` / `doma trash restore <id>`).
- `--expired`: Remove expired tag assignments and delete any tag names that are no longer used.
- `--hard`: skip the trash on `--gone`.

The two flags are mutually exclusive.

## `list`

```
doma list [<query>] [-t TAG]... [--any-tag TAGS] [-x TAG]... [--branch NAME] [--by path|recent|tag]
                    [--check] [--include-expired]
                    [--json] [--paths] [-0]
                    [--pick [--first | --builtin] [--query Q]]
```

- `<query>`: substring match across path/basename/tag.
- `-t TAG`: exact tag (or glob if `*` / `?` is present). Repeat to AND.
- `--any-tag TAGS` requires at least one listed tag. Pass one comma-separated group of literal tags, such as `--any-tag rust,web`. Combine with `-t` and `-x`. The same option works with `run` and `status`.
- `-x TAG`, `--exclude TAG`: drop directories carrying TAG (glob ok). Repeatable.
- `--branch NAME` keeps only Git worktrees on the exact local branch. It works on its own and with `--pick`.
- `--by`: sort/group key.
  - `path` (default): alphabetical by path.
  - `recent` (aliases: `used`, `recency`): most-recently-used first.
  - `tag`: group output under per-tag headers. Entries with multiple tags appear under each; entries with no active tags collect under `(no tags)` at the end. Notes:
    - Incompatible with `--pick`.
    - With `--json`, the result is an object keyed by tag name (`""` for untagged) instead of a flat array.
    - With `--paths` / `-0`, paths are emitted in tag-sorted order with duplicates collapsed.
    - Only **active** tags create headers — TTL-expired tags are hidden unless `--include-expired` is set, so an entry whose only tags have expired falls into `(no tags)` by default.
    - Combining with `-t TAG` filters which entries appear, but each surviving entry still renders under every tag it carries (not only `TAG`).
- `--check`: annotate entries whose path is gone with `[gone]`.
- `--include-expired`: include tag rows whose TTL has elapsed.
- `--json` / `--paths` / `-0`: machine-readable forms (see [Pipelines](../../usage/pipelines/)). JSON rows carry `short_id`, `path`, `basename`, `tags`, `created_at`, and `last_used_at` (epoch seconds; `last_used_at` is `0` when the entry has never been picked), plus `expirations` for TTL'd tags and `exists` under `--check`.
- `--pick`: resolve to a single path on stdout. `--first` for deterministic auto-pick, `--builtin` to force the picker even off-TTY.

## `info`

```
doma info [<path-or-short-id>] [--json]
```

Defaults to `.`. Accepts either a path or a short_id (full or unique prefix). Prints short_id, canonical path, tags (with TTL or `~expired` suffix), `created_at`, `last_used_at`, and an `exists` check. Exits 3 when not registered. If the entry is in the trash, surfaces the trash short_id and a restore hint.

With `--json`, stdout contains a JSON object. A match has `"found": true`. A missing or ambiguous match has `"found": false` and includes the input, error, and hint. The command exits with code 3 for a missing entry or code 2 for an ambiguous bare name.

## `run`

```
doma run (<tag> | -t TAG | --any-tag TAGS)... [-x TAG]... [--branch NAME] [--fail-fast] [--parallel [--jobs N]] [--no-header]
                          [-n | --dry-run] [--json] -- <cmd> [args...]
```

Separate the command with `--`. Use `--fail-fast` for sequential runs. A positional tag, `-t` or `--any-tag` is required. Use `-x` to exclude directories. Both `-t` and `-x` accept repeated or comma-separated values.

Use `--branch NAME` with `list`, `run`, or `status` to keep only worktrees currently on that exact Git branch. Names are case-sensitive. Detached HEADs, missing directories, and non-repositories do not match. This filter requires Git and never switches branches or fetches. Unset `GIT_DIR`, `GIT_WORK_TREE`, and `GIT_COMMON_DIR` so Git checks each directory independently. Before launching each command, `run` [rechecks the branch](../../usage/run/#limit-a-run-to-a-git-branch). A failed check gives that directory exit code 126 and keeps its path in `@failed`.

For example, `doma run work --any-tag rust,web -x archived -- make test` runs once in each active work directory tagged rust, web or both. Pass `--any-tag` once, with literal tags only.

Positional tags on `run` and `status`, and the `-t` and `-x` filters on all three commands, accept glob patterns and dynamic sets. The available sets are `@failed` (directories that failed the last `doma run`), `@dirty` (git repos with uncommitted changes), `@ahead` (ahead of the upstream; a branch with no upstream is not a member), `@behind` (behind the upstream as of the last fetch — doma never fetches), and `@unreleased` (commits since the nearest tag; a repo with no tags is not a member). An unknown `@name` exits 2. Shell completion offers the sets after `-t`, `-x`, and the positional tag of `run` / `status`.

- `--jobs N`: cap concurrency under `--parallel` (default: CPU count).
- `--no-header`: Hide directory headers and success markers. Failures still appear on stderr.
- `-n` or `--dry-run` prints the targets without running the command or replacing `@failed`. With `--json`, each preview row contains only `path` and `dry_run`.
- `--json`: capture each directory's streams and emit one row per directory — `{"path", "exit_code", "stdout", "stderr", "dry_run"}` — in stable input order even under `--parallel`. Implies `--no-header`. See [Bulk run](../../usage/run/).

## `status`

```
doma status [<tag> | -t TAG]... [--any-tag TAGS] [-x TAG]... [--branch NAME] [--dirty] [--jobs N] [--json]
```

Without filters, `status` reports all registered paths, including missing directories and non-repositories. Combine `-t`, `--any-tag` and `-x` as in `run`. Use `--branch NAME` to keep only matching worktrees and `--dirty` to require uncommitted changes. Git probes run in parallel, with one worker per CPU by default. Use `--jobs N` to set a limit. See [Git status](../../usage/status/).

## `export` / `import`

```
doma export [-t TAG ...] [-x TAG ...] [--json | --yaml] [--portable] [-o FILE]
doma import <file> [--merge | --replace] [--clone] [-n | --dry-run] [-y | --yes]
```

Each directory must match all `-t` patterns and none of the `-x` patterns. Both flags accept repeated or comma-separated tags and globs. Export keeps all active tags and deadlines on matching directories. If no directory matches the filters, doma exits 3 and leaves an existing `-o` file untouched. See [Export selected directories](../../usage/snapshots/#export-selected-directories).

`--replace` without `--yes` requires a TTY confirmation.

`export --portable` writes `~/`-relative paths and each repo's `origin` URL; `import --clone` then `git clone`s entries that aren't on disk. See [Snapshots](../../usage/snapshots/).

## `trash`

```
doma trash list [--json]
doma trash restore <short_id> [--merge]
doma trash empty [--older DUR] [--json]
```

`rm <path>` writes to the trash by default — `trash list` shows what's recoverable (newest first). Use `--json` for machine-readable output (array of entries with `short_id`, `path`, `tags`, `deleted_at`, `expirations`, etc.). `trash restore` brings an entry back. Use `--merge` if the path is already re-registered with different tags. `empty` purges everything (optionally `--json` for `{"purged": N}`); `empty --older 7d` purges only old entries.

Anything older than 7 days is auto-pruned on the next trash op.

## `config`

```
doma config get <key>
doma config set <key> <value>
doma config unset <key>
doma config list
doma config edit
doma config path
```

Keys: `db_path`, `selector`, `auto_tag.basename`, `auto_tag.git` (see [Configuration](../config/) for what each does).

`set` / `unset` rewrite `config.yml` and don't preserve comments — use `config edit` to open the file in `$EDITOR` for hand-edits.

## `setup`

```
doma setup install [<shell>] [-y | --yes] [-n | --dry-run]
doma setup init <bash|zsh|fish>
doma setup completion <bash|zsh|fish>
```

## `doctor`

```
doma doctor
```

Reports paths (home / config / DB), config-file status, and database stats (directories, tags, missing-on-disk count, schema version).

## Exit codes

Use the exit code to handle failures in scripts. Error messages may change between releases.

| Code | Means | Typical cause |
|---|---|---|
| 0 | Success | `list -t X` matched nothing |
| 1 | Generic failure | unknown flag or command; `run` had at least one directory exit non-zero |
| 2 | Validation | invalid tag name, conflicting output flags, `add` given a non-directory |
| 3 | Not found | Unregistered path for `info` or `rm`, or no matches for `list --pick`, `run`, `pin` or filtered `export` |
| 4 | Conflict / ambiguous | `pin` name already exists, or `list --pick` matched several directories with no TTY and no `--first` |
| 5 | Config | unreadable or invalid `config.yml`, bad `DOMA_*` variable |
| 6 | Import | malformed snapshot file |
| 130 | Cancelled | Ctrl-C in an interactive picker |
| 141 | Broken pipe | the reader closed early, e.g. `doma list \| head -1` |

`doma list -t nothing` exits with code 0 when no directories match. It prints a note to stderr, or returns `[]` on stdout with `--json`. To check whether there are results, read the output.

`rm --hard`, `prune --gone --hard`, `import --replace`, and `trash empty` require confirmation. In a non-interactive session, they exit with code 1 unless you pass `-y` or `--yes`, or set `DOMA_YES=1`.
