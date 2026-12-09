# mise & asdf Integration for stury

## mise (recommended — no plugin required)

`mise` installs `stury` directly from GitHub Releases via its built-in `github:` or `ubi:` backends:

```sh
mise use -g github:filip-41/stury@latest
# or pinned in a project:
mise use github:filip-41/stury@0.4.2
# or via the ubi backend:
mise use -g ubi:filip-41/stury
```

See [mise.toml](mise.toml) for a project-level configuration snippet.

## asdf plugin scripts

This directory also provides a complete `asdf` plugin skeleton (`bin/list-all`, `bin/download`, `bin/install`) that downloads verified GitHub Release tarballs (automatically choosing the static `musl` binary on Alpine / older-glibc Linux systems), checks `.sha256` sidecars, and installs both `bin/stury` and `share/man/man1/stury.1`.

To publish as a standalone `asdf-stury` plugin repository, place the `bin/` directory from here at the root of `https://github.com/filip-41/asdf-stury`, then users install with:

```sh
asdf plugin add stury https://github.com/filip-41/asdf-stury.git
asdf install stury latest
asdf global stury latest
```
