+++
title = "AI agents"
description = "How AI coding agents (Claude Code, Codex, Cursor, Gemini CLI, …) can use doma as a directory source."
weight = 4
+++

doma lets a coding agent look up project directories by the tags you've assigned to them.

## Find the projects for a request

> **You:** Update the Crystal version to 1.20 in CI for all my Crystal projects.

The agent checks which tag matches "Crystal projects", then lists directories with that tag.

```bash
$ doma tags --names | grep -i crystal
crystal

$ doma list -t crystal --paths
/Users/me/Projects/doma
/Users/me/Projects/sandbox
/Users/me/Projects/cr-utils
```

The agent can then edit the CI config in each returned directory. The same lookup works for requests such as "run tests across my work projects" or "open my most recently used Crystal repo".

## Installing the skill

See [AI skill](./skill/) for the bundled `SKILL.md`, what it teaches the agent, and how to install it for Claude Code or other agents.
