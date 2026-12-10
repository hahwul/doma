+++
title = "Shell integration"
description = "Enable doma cd in Bash, Zsh, or Fish."
weight = 3
+++

`doma cd` is a shell function. It uses `doma list --pick` to select a directory, then calls `cd` in your current shell.

## One-shot install

```bash
doma setup install
```

`doma setup install` detects your shell from `$SHELL` and adds the initialization block to `~/.zshrc`, `~/.bashrc`, or `~/.config/fish/config.fish`. It skips the file if the block is already present.

Restart your shell or source the rc file, then:

```bash
doma cd crystal
```

## Manual install

`setup init` prints the wrapper to stdout:

```bash
# Bash / Zsh
eval "$(doma setup init zsh)"

# Fish
doma setup init fish | source
```

## Without the wrapper

For scripts and one-offs, use `list --pick` inline:

```bash
cd "$(doma list -t crystal --pick)"
```

`--pick` prints one path after a successful selection. With multiple matches, it opens the picker when stdin is a terminal. Without a terminal on stdin, it exits with code 4 by default. Pass `--first` to take the first match in sort order, which defaults to most recently used. If several paths match, `--first` also prints a warning to stderr.

## Uninstalling

The wrapper block is bracketed by sentinel comments:

```
# >>> doma shell integration >>>
…
# <<< doma shell integration <<<
```

Delete the entire block, including both comments, and restart your shell.
