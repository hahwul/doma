+++
title = "Pipelines"
description = "Pass doma paths and tags to shell loops, xargs, and jq."
weight = 7
+++

## Output modes for `list`

| Flag | Output | Best for |
|---|---|---|
| `--paths` | one path per line | `while read`, `xargs`, `awk` |
| `-0` / `--print0` | NUL-separated paths | `xargs -0` (paths with spaces) |
| `--json` | structured JSON array | `jq`, scripts that need short_id / tags |
| (default) | aligned text with short_id + tags | humans |

`-0` implies `--paths`.

## Pipeline examples

### while-read loop

```bash
doma list -t crystal --paths | while read -r dir; do
  (cd "$dir" && git pull)
done
```

### NUL-safe xargs

```bash
doma list -t crystal -0 | xargs -0 -I{} sh -c 'cd "{}" && shards build'
```

### Filter with jq

```bash
doma list --json | jq -r '.[] | select(.tags | index("crystal")) | .path'
doma list --json | jq -r '.[] | "\(.short_id)\t\(.path)"'
```

### Top 5 by recency

```bash
doma list --by recent --paths | head -5
```

## Tags-only pipelines

```bash
doma tags --names                     # one tag per line
doma tags -0 | xargs -0 ...           # NUL-separated
doma tags --json | jq -r '.[] | select(.count > 5) | .name'
```

## Selecting paths in scripts

With multiple matches and no terminal on stdin, `doma list --pick` exits with code 4 by default. Narrow the filter to one directory or pass `--first` to select the first match in sort order. Use `--paths` to return every match.

Use [`doma run --json`](../run/) to capture stdout, stderr, and the exit code for each directory.
