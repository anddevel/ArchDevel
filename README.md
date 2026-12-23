# archdevel

A Rust + embedded **Lua 5.4** declarative configuration engine for custom Arch Linux / CachyOS spins. Manage packages (`pacman`, `paru`, and pluggable backends like `flatpak`), users, `/etc` and `$HOME` configuration files, `systemd` units, and hooks from composable Lua modules.

## Quickstart (Fresh CachyOS Install)

Install the prebuilt binary as root:

```bash
curl -fsSL https://raw.githubusercontent.com/anddevel/ArchDevel/main/install.sh | sudo bash
```

Optional environment variables for `install.sh`:
- `ARCHDEVEL_REPO` — GitHub `owner/repo` (default: `anddevel/ArchDevel`)
- `ARCHDEVEL_VERSION` — release tag or `latest` (default: `latest`)

You can also pass a config path directly when running locally:

```bash
sudo ./install.sh examples/cachyos-minimal
```

## CLI Usage

```bash
# Validate Lua config and inspect resolved summary
archdevel validate examples/cachyos-minimal

# Preview changes against the live system (read-only)
archdevel diff examples/cachyos-minimal

# Apply changes (prompts [y/N] after printing the diff)
sudo archdevel apply examples/cachyos-minimal

# Override reconciliation mode or skip top-level confirmation
sudo archdevel apply examples/cachyos-minimal --mode strict --skip
```

## Building from Source

```bash
cargo build --release
cargo test
```

## Local VM Testing

Run the end-to-end test suite inside a disposable Arch Linux QEMU/KVM VM (or against an existing VM via `--ssh`):

```bash
./tests/vm/vm.sh check
./tests/vm/run.sh
```

See [tests/vm/README.md](tests/vm/README.md) for prerequisites, flags (`--offline`, `--filter`, `--keep-on-fail`, `--ssh`), and interactive VM commands.

## Repository Layout

- `src/` — Rust engine (`cli`, `config`, `state`, `diff`, `apply`)
- `configs/simple/` — Minimal vanilla Arch Linux headless server configuration
- `configs/sway-minimal/` — Minimal vanilla Arch Linux Sway + greetd graphical session configuration
- `examples/cachyos-minimal/` — Example modular CachyOS spin using `archdevel.merge`
- `tests/vm/` — Local QEMU/KVM VM lifecycle helper, Lua fixtures, and E2E test suite
- `install.sh` — Prebuilt binary bootstrap script for fresh CachyOS installs
- `DESIGN.md` — Architecture and DSL specification
