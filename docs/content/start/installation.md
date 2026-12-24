+++
title = "Installation"
description = "Install doma via Homebrew, AUR, Snap, prebuilt binary, container, or from source."
weight = 1
+++

## Homebrew

macOS and Linux:

```bash
brew tap hahwul/doma
brew install doma
```

## AUR (Arch Linux)

The [`doma`](https://aur.archlinux.org/packages/doma) package tracks the latest tagged release and pulls the static x86_64 binary from GitHub:

```bash
# with an AUR helper
paru -S doma
# or
yay -S doma

# or manually
git clone https://aur.archlinux.org/doma.git
cd doma
makepkg -si
```

## Snap

```bash
sudo snap install doma
```

The snap ships with `home`, `removable-media`, and `network` plugs. If you want doma to read or tag paths outside `$HOME` (e.g. `/mnt`, `/media`), connect the removable-media plug after install:

```bash
sudo snap connect doma:removable-media
```

## From source

The project declares [Crystal](https://crystal-lang.org/) 1.20 or newer in `shard.yml`. Install Shards and the SQLite development headers as well.

```bash
git clone https://github.com/hahwul/doma.git
cd doma
shards install --frozen
shards build --release --no-debug --production
./bin/doma run --help
```

Run `./bin/doma` from the checkout to use this build. Running `doma` alone can still select an older installation.

## Prebuilt binaries

Each [release](https://github.com/hahwul/doma/releases) includes Linux and macOS binaries for x86_64 and arm64. The Linux binaries are statically linked with musl and SQLite.

`.deb`, `.rpm`, and `.apk` packages are published alongside the binaries:

```bash
# Debian / Ubuntu
sudo dpkg -i doma_X.Y.Z_amd64.deb

# RHEL / Fedora
sudo rpm -i doma-X.Y.Z.x86_64.rpm

# Alpine
sudo apk add --allow-untrusted doma-X.Y.Z-x86_64.apk
```

## Container

Multi-arch image at `ghcr.io/hahwul/doma`:

```bash
docker pull ghcr.io/hahwul/doma:latest
docker run --rm -it \
  -v "$HOME/.config/doma:/root/.config/doma" \
  ghcr.io/hahwul/doma list
```

The volume mount stores the database on the host so it persists across container runs.

## Verify the install

```bash
doma version
doma doctor
```

To check support for [directory filters](../../usage/filters/), look for `--any-tag` and `--branch` in `doma run --help`, `-t` and `-x` in `doma export --help`, and try `doma pin --help`. The v0.6.1 release predates these features. A build from `main` can report the same version until the next version bump.

`doma doctor` shows the paths doma uses, the configuration status, and the database size and record counts.

```
Paths
     home                 /Users/me/.config/doma
  ·  config               /Users/me/.config/doma/config.yml
  ✓  database             /Users/me/.config/doma/doma.db

Config
     status               not present (using defaults)

Database
     size                 52.0 KB
     directories          4
     tags                 4
     schema               v2
```

`✓` marks an existing file and `·` marks a missing one. If `config.yml` is missing, doma uses its defaults.
