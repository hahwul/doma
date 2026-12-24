<div align="center">
  <img alt="doma Logo" src="docs/static/images/doma-wide.webp" width="500px;">
  <p>Directory tag manager — put your directories on the cutting board.</p>
</div>

<p align="center">
<a href="https://github.com/hahwul/doma/blob/main/CONTRIBUTING.md">
<img src="https://img.shields.io/badge/CONTRIBUTIONS-WELCOME-000000?style=for-the-badge&labelColor=black"></a>
<a href="https://github.com/hahwul/doma/releases">
<img src="https://img.shields.io/github/v/release/hahwul/doma?style=for-the-badge&color=black&labelColor=black&logo=web"></a>
<a href="https://crystal-lang.org">
<img src="https://img.shields.io/badge/Crystal-000000?style=for-the-badge&logo=crystal&logoColor=white"></a>
</p>

<p align="center">
  <a href="#installation">Installation</a> •
  <a href="#shell-integration">Shell integration</a> •
  <a href="#choosing-directories">Choosing directories</a> •
  <a href="#pipelines">Pipelines</a> •
  <a href="#ai-agents">AI agents</a> •
  <a href="#contributing">Contributing</a> •
  <a href="https://github.com/hahwul/doma/releases">Releases</a>
</p>

---

doma is a workbench for sets of project directories. Label your projects once (`crystal`, `work/proj-a`, `bookmark`), then operate on a whole label at a time: see which repos have uncommitted work, run a command in every one of them, and get per-directory results back.

```bash
doma add ~/Projects/my-app -t crystal -t web
doma status crystal            # branch, ahead/behind, dirty count for every crystal repo
doma run crystal -- shards build   # build them all; failures re-listed at the end
doma run crystal --parallel --json -- crystal spec | jq '.[] | select(.exit_code != 0)'
```

It is not a frecency jumper: doma never adds a directory on its own, and a directory only joins a set when you label it. Jumping is still there (`doma cd crystal`, or bare `doma` for the fuzzy finder), and so is `doma mark` for short-lived bookmarks.

<details>
<summary><strong>Features</strong></summary>

### Tagging
- Multiple tags per directory; tags are reusable across paths
- Auto-tag from basename, Git remote, and project type (`--auto-tag`, `--git-tag`, `--project-tag`: `shard.yml` → `crystal`, `Cargo.toml` → `rust`, …)
- Bulk onboarding: `doma add -r ~/Projects --project-tag` registers every git repo under a tree
- Dynamic sets next to tags, computed when you ask: `@failed` (what the last `run` failed on), `@dirty` (uncommitted changes), `@ahead` / `@behind` (vs upstream), `@unreleased` (commits since the latest tag) — `doma run @failed -- make test` retries only the failures, `doma status @unreleased` lists what's waiting on a release
- In `list`, `run`, and `status`, repeat `-t` to require all tags, use `--any-tag rust,web` to match either literal tag, and use `-x` to exclude (`run crystal -x archived -- …`, `status -t work -t api`, `list -x 'tmp*'`)
- Filter by the current Git branch with `--branch NAME` in `list`, `status`, and `run` (e.g. `doma run work --branch main -x @dirty -- git pull --ff-only`)
- Glob filter on tags (`list -t 'work/*'`, `run 'work/*' -- cmd`) — shell-style: `*` matches within one segment, `**` crosses `/`, `?` is a single non-`/` character
- Hierarchical tag display (`tags --tree`)
- TTL on tags: `--ttl 30m | 1h | 7d | 2w`, `--tmp` for the 7-day default, `mark` for the cwd + 7-day shortcut
- `doma pin retry/build -t @failed --ttl 1d` saves the current failures under a new temporary tag so you can retry them after other runs
- Stable 7-char `short_id` per directory — survives renames; usable via `rm <id>` and `trash restore <id>`

### Navigation & operations
- `tui` — full-screen fuzzy finder over your registered directories, and the default when you run `doma` with no subcommand. Fuzzy match on paths with match highlighting, narrow with a small query syntax (`tag:crystal`, `-tag:archived`, `id:0d`, `path:src`), register a directory with `Ctrl-A` or copy a path with `Ctrl-Y` without leaving it. Enter prints the path so the shell wrapper `cd`s into it
- `list --pick` resolves to a single path — with several matches it opens the same finder, scoped to them (no fzf dependency); the `doma cd <tag>` shell wrapper from `doma setup install` builds on it
- `run <tag> -- <cmd>` to execute a command in every tagged directory; `--parallel` (with `--jobs N`, default CPU count), `--fail-fast`, and `--dry-run` available. Each child sees `DOMA_PATH` / `DOMA_NAME` / `DOMA_ID` / `DOMA_TAGS`, and the sweep ends with an `ok · failed · skipped` tally that re-lists failures. Ctrl-C stops the sweep cleanly and leaves what didn't pass in `@failed`, so `doma run @failed -- …` resumes. `--json` captures each directory's stdout/stderr/exit code into its own row — in stable input order even under `--parallel`
- `status <tag>` for a one-glance git dashboard across a tagged set — branch, ahead/behind, dirty count, stashes, last-commit age; `--dirty` to show only repos with uncommitted work, `--json` for scripting
- `move` to follow a path that moved on disk; tags carry over
- `rename` to merge or relabel tags
- Recency tracking — most-used directories surface first in the finder and `list --by recent`
- Substring search across path / basename / tag (`doma list <query>`)
- Single-entry detail view (`doma info` defaults to cwd) — tags, TTLs, last-used, exists check
- Dead-path detection: `list --check`, `prune --gone`; expiry purge: `prune --expired`

### Pipelines & scripting
- `list -t TAG --paths` — newline-separated paths for `while read` / `xargs`
- `list -t TAG -0` — NUL-separated for `xargs -0`, safe for paths with spaces
- `list --json`, `tags --json`, `stats --json`, `status --json`, `run --json`, `pin --json`, `info --json`, `export --json|--yaml`
- Distinct exit codes per failure class (2 validation, 3 not found, 4 conflict, 5 config, 6 import) so callers branch on status rather than error text
- "Did you mean ..." hints (Levenshtein) for typos
- Output stays color-free when piped; SIGPIPE-safe

### Storage & safety
- SQLite-backed (WAL, foreign keys, busy_timeout) — handles concurrent doma calls across multiple shells
- Path canonicalization: `~`, symlinks, and trailing slashes all collapse to one stable key
- Transactional writes; atomic snapshot import/export
- Selective snapshots: `export -t work -x archived --portable -o work.json` keeps all active tags and deadlines on matching directories
- Portable snapshots: `export --portable` writes `~/`-relative paths plus each repo's origin URL, and `import --clone` rebuilds the set on another machine
- Schema migrations via `PRAGMA user_version` — old DBs upgrade transparently
- Strict tag validation; sanitized auto-tags so a `.dotfiles` repo doesn't break `--auto-tag`

### Distribution & integration
- Single static binary (musl + sqlite-static); no runtime dependencies
- Packaged for Homebrew, AUR, Snap, .deb, .rpm, .apk
- Multi-arch container image at `ghcr.io/hahwul/doma`
- CycloneDX SBOM published with every release
- Shell integration installer (`doma setup install`) for bash, zsh, fish
- AI skill for Claude / Cursor / etc. — see [skills/doma/SKILL.md](skills/doma/SKILL.md)

</details>

## Installation

### Homebrew

```bash
brew tap hahwul/doma
brew install doma
```

### From source

Use Crystal 1.20 or newer, Shards and the SQLite development headers.

```bash
git clone https://github.com/hahwul/doma.git
cd doma
shards install --frozen
shards build --release --no-debug --production
./bin/doma run --help
```

### Pre-built binaries

Static Linux and macOS binaries are attached to every [release](https://github.com/hahwul/doma/releases). `.deb` / `.rpm` / `.apk` / `.snap` packages are published alongside.

### Container

```bash
docker pull ghcr.io/hahwul/doma:latest
docker run --rm -it -v "$HOME/.config/doma:/root/.config/doma" \
  ghcr.io/hahwul/doma list
```

## Shell integration

`doma cd` lives in a shell function rather than the binary — a child process can't change its parent shell's working directory. The function calls `doma list -t <tag> --pick` (the binary's single-pick primitive) and runs `cd` on the result. One-shot install:

```bash
doma setup install                    # auto-detects $SHELL, appends to your rc
exec $SHELL                           # or `source ~/.zshrc`
doma cd crystal                       # one match: cd; several: pick in the finder, then cd
doma                                  # bare doma opens the fuzzy finder, then cd
```

The wrapper also makes bare `doma` and `doma tui` `cd` into whatever you pick in the finder.

If you'd rather wire it manually:

```bash
eval "$(doma setup init zsh)"         # bash / zsh
doma setup init fish | source         # fish
```

Without the wrapper, the equivalent inline form works everywhere:

```bash
cd "$(doma list -t crystal --pick)"
```

## Choosing directories

> The [v0.6.1 release](https://github.com/hahwul/doma/releases/tag/v0.6.1) predates `--any-tag`, `--branch`, `pin` and filtered exports. If your installation lacks them, [build from source](#from-source). In the project checkout, use `./bin/doma` for the examples below.

Preview the work projects on `main` tagged `rust` or `web`, excluding archived projects.

```bash
doma run work --any-tag rust,web -x archived --branch main --dry-run -- make test
```

Check the paths, then run the tests. A project with both tags runs once.

```bash
doma run work --any-tag rust,web -x archived --branch main -- make test
```

If tests ran and failed, check `doma list -t @failed --paths` before saving the failures under a new tag. A run with no matching directories leaves the previous retry list intact. The export includes all active tags and expiration times on those directories.

```bash
doma pin retry/tests -t @failed --ttl 1d &&
  doma export -t retry/tests -o failures.json
```

Once `pin` succeeds, retry with `doma run retry/tests --branch main -- make test`. Repeat `--branch` because the tag only records membership.

See the [filter guide](https://doma.hahwul.com/usage/filters/) for supported options in `list`, `status`, `run`, `pin` and `export`.

## Pipelines

doma is designed to compose with the rest of your shell. A few common shapes:

```bash
# Update CI files across every Crystal project
doma list -t crystal --paths | while read -r d; do
  (cd "$d" && sed -i 's/crystal: 1.20/crystal: 1.21/' .github/workflows/*.yml)
done

# Repos under work/ with uncommitted changes
doma status 'work/*' --dirty

# Feed paths to tools that want them as arguments (paths-with-spaces safe)
doma list -t 'work/*' -0 | xargs -0 rg -l TODO

# Structured access via jq
doma list --json | jq -r '.[] | "\(.short_id)\t\(.path)\t\(.tags|join(","))"'

# Which tagged repos failed to build? (per-directory rows, parallel-safe)
doma run crystal --parallel --json -- shards build \
  | jq -r '.[] | select(.exit_code != 0) | .path'

# Ad-hoc bookmarks during a code review session
doma mark auth-review
# ... cd around ...
doma list -t auth-review --paths
```

## AI agents

doma ships a [Claude Code skill](skills/doma/SKILL.md) that teaches an agent when to query the database for a path list ("update CI for all my Crystal projects") and when to register or bookmark a directory ("track this", "remember this for later"). It also documents the pieces that make doma safe to drive unattended: the exit-code table, `run --json` for attributable per-directory results, and the guards that make destructive commands refuse to run without a TTY.

Install via [Vercel Skills](https://github.com/vercel-labs/skills):

```bash
npx skills add hahwul/doma
```

Or copy the file by hand into your agent's skill directory:

```bash
cp -r skills/doma ~/.claude/skills/
# or symlink so updates land automatically:
ln -s "$(pwd)/skills/doma" ~/.claude/skills/doma
```

## Contributing

doma is open-source and PRs are welcome. Please check [CONTRIBUTING.md](CONTRIBUTING.md) before sending a patch.

## Why "doma"?

Doma (도마) is the Korean word for **cutting board** — the workbench where ingredients are gathered, grouped, and chopped before going into the pan. doma aims to be the same kind of workbench for your directories: pull the ones you care about onto a single board, group them by category (`crystal`, `work/proj-a`, `bookmark`), and run bulk operations across the piles as if they were mise en place.
