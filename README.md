# archdevel

A single-binary declarative configuration engine for Arch Linux / CachyOS powered by Rust and embedded **Lua 5.4**. Manage packages (`pacman` and pluggable Lua-defined backends such as AUR helpers or `flatpak`), users, `/etc` and `$HOME` configuration files, `systemd` units, and hooks from composable Lua modules.

> **Status:** `v0.1.0` is an early release. Run `archdevel diff` first and test major changes in a disposable VM (`./tests/vm/run.sh`) before applying to a daily driver.

## Key Features & Safety

- **Embedded Lua 5.4 DSL:** Compose modular profiles with `archdevel.merge(...)`, deploy directory trees recursively with `archdevel.dir_files(...)`, generate JSON with `archdevel.to_json` (plus INI/TOML via [lua/serialize.lua](lua/serialize.lua)), and detect hardware conditionally via `/proc` and `/sys`.
- **Packages & Pluggable Backends:** Native `pacman` plus fully generic Lua-defined backends (`list_cmd`, `install_cmd`, `remove_cmd`, `as_user`, `uses_pacman_db`, `{pkg}`/`{pkgs}` batching). AUR helpers (`paru`, `yay`, `pikaur`, etc.) are configured in Lua — no AUR code is hardcoded in Rust, so users who don't want AUR don't need it.
- **Safe File Management:** Binary-safe deployment with unified diffs, interactive conflict prompts (`[o]verwrite`, `[b]ackup`, `[s]kip`, `[d]iff`), symlink safety, atomic same-directory staging, pre-commit `validate_cmd` checks, and `on_change` / `post_apply` hooks.
- **Live-System Failsafes:**
  - `strict` mode refuses to remove `base`, the last remaining kernel, `root`, or the active `SUDO_USER`.
  - Pacman applies stage a full system upgrade (`pacman -Syuw`) before committing (`pacman -Su`) with interactive fallback (`[c]ache`, `[s]kip`, `[a]bort`) on error, plus `--offline` cache reinstall and `--no-packages` for dotfile/config-only applies.
  - Exclusive lockfile and incremental state persistence (`/var/lib/archdevel/state.json`) keep interrupted runs accurate.
  - Transactional Btrfs snapshot applies live in the companion wrapper [scripts/archdevel-btrfs-tx.sh](scripts/archdevel-btrfs-tx.sh) to keep the Rust core under 5,000 SLOC.
- **Systemd Unit Management:** Supports immediate (`enable`/`disable`), boot-only (`enable_boot_only`/`disable_boot_only`, ideal for display managers), global user (`global_user_enable`/`global_user_disable`), and bus-less per-user units (`systemctl --user --root=/`).

## Quick Example (`init.lua`)

```lua
return archdevel.merge(
  require("profiles.base"),
  {
    mode = "additive",
    users = {
      {
        name = "admin",
        groups = { "wheel" },
        shell = "/bin/bash",
        create_home = true,
        files = archdevel.dir_files("files/home", ".", { mode = "0644" }),
      },
    },
    backends = {
      -- Optional: configure any AUR helper (paru, yay, pikaur, etc.) in Lua.
      aur = {
        install_cmd = { "paru", "-S", "--needed", "--noconfirm", "--", "{pkgs}" },
        as_user = true,
        uses_pacman_db = true,
      },
    },
    packages = {
      pacman = { "git", "curl", "vim" },
      extra = {
        aur = {
          -- "yay-bin",
        },
      },
    },
    files = {
      ["/etc/sudoers.d/10-wheel"] = {
        source = "files/etc/sudoers.d/10-wheel",
        mode = "0440",
        validate_cmd = "visudo -cf {path}",
      },
    },
    systemd = {
      enable = { "NetworkManager.service" },
      enable_boot_only = { "greetd.service" },
      global_user_enable = { "pipewire.service", "wireplumber.service" },
    },
  }
)
```

See [configs/simple/](configs/simple/), [configs/sway-minimal/](configs/sway-minimal/), and [examples/cachyos-minimal/](examples/cachyos-minimal/) for complete working configs.

## Quickstart

Install the prebuilt binary as root (verifies the release `.sha256` checksum automatically before installing):

```bash
curl -fsSL https://raw.githubusercontent.com/anddevel/ArchDevel/main/install.sh | sudo bash
```

Optional environment variables for `install.sh`:
- `ARCHDEVEL_REPO` — GitHub `owner/repo` (default: `anddevel/ArchDevel`)
- `ARCHDEVEL_VERSION` — release tag or `latest` (default: `latest`)
- `ARCHDEVEL_TARGET` — release asset target (default: `archlinux-x86_64`)

You can also pass a config path directly when running locally:

```bash
sudo ./install.sh examples/cachyos-minimal
```

## CLI Usage

```bash
# Generate a starter Lua config from the current system (companion script)
./scripts/archdevel-init.sh my-config

# Validate Lua config and inspect resolved summary
archdevel validate examples/cachyos-minimal

# Preview changes against the live system (read-only plain diff)
archdevel diff examples/cachyos-minimal

# Preview with ANSI color + pager (companion script)
./scripts/archdevel-diff.sh examples/cachyos-minimal

# Apply changes (prompts [y/N] after printing the diff and hooks)
sudo archdevel apply examples/cachyos-minimal

# Override reconciliation mode or skip top-level confirmation
sudo archdevel apply examples/cachyos-minimal --mode strict --skip

# Reinstall cached packages without network access
sudo archdevel apply examples/cachyos-minimal --offline

# Apply files, users, and systemd units only (skip all package upgrades/installs/removals)
sudo archdevel apply examples/cachyos-minimal --no-packages

# Enable/disable units on disk without --now (also auto-enabled in arch-chroot /mnt)
sudo archdevel apply examples/cachyos-minimal --boot-only

# Apply inside an isolated Btrfs snapshot (companion wrapper; requires Btrfs root + systemd-nspawn)
sudo ./scripts/archdevel-btrfs-tx.sh examples/cachyos-minimal
```

## Building from Source

```bash
cargo build --release --locked
cargo test --locked
```

## Local VM Testing

Run the 17-scenario end-to-end test suite inside a disposable Arch Linux QEMU/KVM VM (or against an existing VM via `--ssh`):

```bash
./tests/vm/vm.sh check
./tests/vm/run.sh
```

See [tests/vm/README.md](tests/vm/README.md) for prerequisites, flags (`--offline`, `--filter`, `--keep-on-fail`, `--ssh`), and interactive GUI/headless VM commands.

## Repository Layout

- `src/` — Lean Rust engine capped at **5,000 gross SLOC** (`cli`, `config`, `state`, `diff`, `apply`)
- `scripts/` — Companion shell wrappers (`archdevel-init.sh`, `archdevel-btrfs-tx.sh`, `archdevel-diff.sh`)
- `lua/` — Pure Lua helpers (`serialize.lua` for INI and TOML generation)
- `configs/simple/` — Minimal vanilla Arch Linux headless server configuration
- `configs/sway-minimal/` — Minimal vanilla Arch Linux Sway + greetd graphical session configuration
- `examples/cachyos-minimal/` — Example modular CachyOS spin using `archdevel.merge`
- `tests/vm/` — Local QEMU/KVM VM lifecycle helper, Lua fixtures, and E2E test suite
- `install.sh` — Prebuilt binary bootstrap script with SHA-256 verification
- `DESIGN.md` — Architecture and DSL specification
- `LICENSE` — MIT License

## License

Licensed under the [MIT License](LICENSE).
