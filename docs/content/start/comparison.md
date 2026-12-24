+++
title = "Comparison"
description = "How doma differs from multi-repo tools (mani, gita, myrepos) and from directory jumpers (zoxide, autojump, fzf)."
weight = 5
+++

doma, [mani](https://github.com/alajmo/mani), [gita](https://github.com/nosarthur/gita), and [myrepos](https://myrepos.branchable.com/) all run commands across multiple directories. In doma, you build a group by tagging directories as you register them. You can also select directories by current Git state or by which ones failed the last run.

## vs mani / gita / myrepos

Based on each project's own documentation at the time of writing.

| | doma | mani | gita | myrepos (`mr`) |
|---|---|---|---|---|
| Registering | CLI (`add`, `add -r`); no file to edit | `mani.yaml` you edit (`mani init` discovers repos) | CLI (`gita add`) | `.mrconfig` you edit, or `mr register` |
| Grouping | tags; `-t` repeats to AND, `--any-tag` allows one OR group, `-x` excludes, globs | tags; boolean `--tags-expr` (and / or / not) | groups, context | by directory and config file; no tags |
| Select by live state | yes — `--branch NAME` and dynamic sets (`@dirty`, `@failed`, `@ahead`, `@behind`, `@unreleased`) | no | no (state is shown, not selectable) | a per-repo `skip` hook; a retry queue for commands that failed offline |
| Run a command across the set | `run`, `--parallel --jobs N` | `exec`, `--parallel --forks N` | `shell`, `super` | `mr run`, `-j N` |
| Named, reusable tasks | no, by design | yes (`tasks:`) | yes (`cmds.json`) | yes (custom commands in config) |
| Status dashboard | `status` | no dedicated command (`exec … git status` as a table) | `gita ll` | `mr status` |
| Machine-readable results | `--json` on `list`, `tags`, `info`, `stats`, `status`, `run`, `pin`, `export` | table / markdown / html | not documented | not documented |
| Recreate the set on a new machine | `export --portable` + `import --clone` | `mani sync` | `gita freeze` + `gita clone -f` | `mr checkout`, `mr bootstrap` |
| Directories that aren't git repos | yes | yes (path-only projects) | git only | other VCSs (svn, hg, …) |
| Expiring labels | TTL tags, `mark`, `pin` | no | no | no |
| Interactive UI | finder for jumping / picking | `mani tui` | no | no |
| Runtime | single static binary | single binary | Python 3 | Perl script |

### Where the others are stronger

- **Shared configuration.** Teams can commit `mani.yaml` or `.mrconfig` to share a workspace definition. doma stores its directory list in a local SQLite database. Use [`export -t work --portable -o work.json`](../../usage/snapshots/#export-selected-directories) and `import work.json --clone` to recreate just the work projects on another machine.
- **Named tasks.** All three let you define a command once and call it by name. With doma, pass the command to `run`. Keep reusable tasks in a shell script, `justfile`, or `Makefile`.
- **Tag expressions.** mani supports nested boolean expressions. doma combines repeated `-t` filters with one group of literal alternatives (`--any-tag`) and exclusions (`-x`).
- **Other version control systems.** myrepos drives svn, mercurial, and more. doma's `status` and its git-derived sets only understand git (its `run` works on any directory).

### Where doma is different

- **No file to maintain.** A directory joins a set the moment you `doma add . -t work`. There is no manifest to open, and `add -r ~/Projects --project-tag` labels a whole tree by project type.
- **Selecting by state.** `doma run @failed -- make test` runs tests in directories that failed the previous run. `doma run work -t @dirty -- git stash` stashes changes only in repositories tagged `work` that have uncommitted changes.
- **Scripting.** `list`, `tags`, `info`, `stats`, `status`, `run`, `pin` and `export` support `--json`. Scripts and [coding agents](../../ai/) can handle errors using [exit codes](../../reference/commands/#exit-codes). Some destructive commands require explicit confirmation in unattended sessions.
- **Labels that expire.** `doma mark spike` tags the current directory for a week. [`doma pin retry/build -t @failed --ttl 1d`](../../usage/ttl-and-marks/#save-a-selection-with-pin) saves the last run's failures for a day.
- **Any directory.** You can tag a directory, navigate to it, and run commands in it even if it has no Git repository.

### Which one

- **mani** — a team shares one workspace definition, new machines should clone everything from it, and you want named tasks.
- **gita** — the work is git-centric and you mostly want to delegate git subcommands to groups of repos.
- **myrepos** — a long-lived `~/.mrconfig`, several version control systems, per-repo custom commands.
- **doma** — the set is personal and changes often, you want to act on "whatever is dirty / failed / tagged X right now", or a script or agent needs structured results.

You can use both tools in the same workspace. For example, use `mani.yaml` to define which repositories to clone, then tag the local checkouts with doma.

## vs zoxide / autojump / z / fasd

Directory jumpers such as zoxide learn from `cd` and rank matches by how often and how recently you visit them. fasd tracks files as well as directories.

Use `z foo` to jump to a directory based on past visits. Use `doma cd <tag>` to find a tagged directory or `doma run <tag>` to run a command in the whole group. Each tool keeps its own list.

## vs fzf

fzf filters a list from stdin. Pipe your saved paths from `doma list --paths` into fzf, or use doma's built-in finder.

```bash
cd "$(doma list --paths | fzf)"   # fzf over doma-tracked directories
doma cd                           # or doma's built-in finder
```

## When you don't need doma

For a handful of directories, your shell or editor's project switcher may already be enough. Tags are useful when the same directories come up in several tasks.

- You run the same command across a group, such as `shards build` in every Crystal project.
- You want bookmarks that auto-expire (`mark spike` for the week).
- You want an [AI coding agent](../../ai/) to use your tags to find the directories for a task.
