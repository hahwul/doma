+++
title = "AI skill"
description = "The bundled SKILL.md teaches a coding agent when to query doma and when to skip it."
weight = 1
+++

[`skills/doma/SKILL.md`](https://github.com/hahwul/doma/blob/main/skills/doma/SKILL.md) describes how a coding agent can use doma. It follows the Claude Code skill format and uses Markdown with YAML front matter.

## What it teaches the agent

1. Use `doma list -t TAG --paths` to resolve requests such as "my Crystal projects" to a list of directories.
2. Use `--paths` for one path per line, `-0` for NUL-separated paths, or `--json` for metadata such as short IDs, tags, and timestamps.
3. Handle errors using [exit codes](../../reference/commands/#exit-codes). A list query with no matches still exits with code 0.
4. Use `doma run --json` to capture each directory's stdout, stderr, and exit code in input order, even with `--parallel`.
5. Pass paths directly to the agent's tools. Use `doma list --pick` to select one path and `doma list --paths` to return every match.
6. Use CLI commands that can run unattended. Bare `doma` and `doma tui` can wait for input in a terminal. Set `DOMA_NO_TUI=1` to make bare `doma` print help.
7. Use `add` and `mark` only when the user wants to track or bookmark a directory.
8. Ask before pruning entries, replacing the database, or permanently deleting entries. The agent needs the user's authorization even when a command such as `prune --gone` or `prune --expired` runs without a confirmation prompt.

## Install

The recommended path is [Vercel Skills](https://github.com/vercel-labs/skills):

```bash
npx skills add hahwul/doma
```

Restart your agent session after installing the skill.

To install manually, copy the skill from a local checkout or symlink it.

```bash
# copy into your agent's skill dir
cp -r skills/doma ~/.claude/skills/

# or symlink so updates land automatically
ln -s "$(pwd)/skills/doma" ~/.claude/skills/doma
```

The path above is for Claude Code. Substitute your agent's equivalent (e.g. `~/.codex/skills/`, project-local `.skills/`).

## Adapting for other agents

If your agent uses a different rules format, copy the table that maps user requests to doma commands into its rules file.
