+++
title = "Recipes"
description = "Examples for updating repositories, bookmarking reviews, and backing up tags."
weight = 9
+++

## Monday morning: pull every active project

```bash
doma run work -- git -C . fetch --all --prune
doma run work --parallel -- git pull --ff-only
```

Fetch updates in each repository, then pull in parallel. If a branch cannot fast-forward, the summary lists that repository as a failure.

To update only clean worktrees currently on `main`, preview the selection first.

```bash
doma run work --branch main -x @dirty --dry-run -- git pull --ff-only
```

Check the paths before updating the repositories.

```bash
doma run work --branch main -x @dirty -- git pull --ff-only
```

Each command checks the current branch again. Neither switches branches.

## Bookmark a PR's checkout for the review window

```bash
gh pr checkout 1234
doma mark review-1234              # cwd, 7-day TTL
# … review, comment, push fixes …
doma rm . -t review-1234           # done; entry stays if you have other tags
```

For a longer review, use `doma add . -t review-1234 --ttl 30d`. Running the command again gives the tag another 30 days.

## "What did I tag for the spike last week?"

```bash
doma list -t spike --include-expired --by recent
```

`--include-expired` shows expired tags that `prune --expired` has yet to remove.

## Periodic cleanup (cron / launchd / systemd timer)

Back up the database entries before removing expired tags and entries for missing paths.

```bash
#!/usr/bin/env bash
set -euo pipefail

snap_dir="${HOME}/.doma-snapshots"
mkdir -p "$snap_dir"
doma export --json -o "${snap_dir}/$(date +%F).json"

doma prune --expired -y
doma prune --gone -y                # snapshotted to trash; recoverable for 7d
```

Schedule the script with cron, launchd, or a systemd timer. If cleanup removes an entry you still need, you can recover it from the exported snapshot.

## Project-bootstrap: tag on `cd`

If you want any directory you `cd` into and that contains `.doma-tags` to auto-register, add this to your shell rc *after* `doma setup install`:

```bash
chpwd_doma_autoadd() {
  local f="$PWD/.doma-tags"
  [ -f "$f" ] || return
  local tags
  tags=$(tr '\n' ',' < "$f" | sed 's/,$//')
  doma add . -t "$tags" >/dev/null 2>&1
}
# zsh:
autoload -U add-zsh-hook
add-zsh-hook chpwd chpwd_doma_autoadd
chpwd_doma_autoadd
```

Add a `.doma-tags` file with one tag per line. Commit it if you want the same tags on other checkouts that use the hook.

## Snapshot to a dotfiles repo

Commit a snapshot in your dotfiles repository so you can import it on a new machine.

```bash
# in your dotfiles repo
doma export --json -o ./doma.json
git add doma.json && git commit -m "doma: refresh snapshot"

# on a new machine
doma import ./doma.json --replace --yes
```

doma registers paths even if they are missing on the new machine. Run `doma list --check` to find entries marked `[gone]`.

## Pick a project to open in your editor

```bash
doma list -t crystal --pick --by recent | xargs -I{} code {}
```

`--pick` resolves to one path (interactive picker if more than one match), recency-first. Swap `code` for `cursor`, `subl`, `idea`, etc.

In zsh, you can save the command as a function.

```bash
function dcode() { code "$(doma list -t "${1:-}" --pick --by recent)" }
dcode crystal
```

## Cross-tag pipelines

"Every Crystal repo that I also marked as work":

```bash
doma list -t crystal -t work --paths
```

Repeat `-t` to require every given tag. Use `-x` to exclude a tag. To require at least one of several literal tags, pass `--any-tag` once. The same options work with `run` and `status`.

Run once per work directory tagged `rust`, `web` or both, skipping archived directories.

```bash
doma run work --any-tag rust,web -x archived -- make test
```

Combine exclusions with tag patterns as needed.

```bash
doma run crystal -x archived -- shards update
doma status 'work/*' -x 'work/legacy*' --dirty
```

## Run only on dirs that still build

```bash
doma list -t crystal --paths | while read -r d; do
  cd "$d" || continue
  shards check >/dev/null 2>&1 || continue
  doma add . -t buildable --tmp     # 7d TTL bookmark
done
doma list -t buildable
```

The `buildable` tag expires seven days after the last successful check that tagged the directory.

## Backup before a risky import

```bash
doma export --json -o ~/doma-pre-restore-$(date +%s).json
doma import some-snapshot.json --replace --yes
```

To restore the backup, pass its exact filename to `doma import` with `--replace --yes`.

## Find entries for missing paths

```bash
doma list --check | grep '\[gone\]'
```

`--check` reports missing paths. Check whether an external drive is disconnected before removing entries with `doma prune --gone`.
