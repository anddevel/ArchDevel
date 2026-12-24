# Reference Configurations

Minimal reference configurations demonstrating declarative management and custom extensibility in `archdevel` (`minicore`).

## `examples/minimal/`

A clean declarative starter split into `init.lua`, `profiles/base.lua`, and `files/etc/motd`. Demonstrates:

- `archdevel.merge(...)` with a profile module
- `mode = "additive"`
- `packages.pacman` and an optional `backends.aur` template (`paru`, `as_user = true`, `uses_pacman_db = true`)
- `users` with inline `$HOME` dotfiles
- Global `/etc` files using both `source` and `content`
- `systemd.enable` and `hooks.post_apply`

```bash
archdevel validate examples/minimal
archdevel diff examples/minimal --no-packages --no-pager
```

## `examples/cachyos/`

A bootable CachyOS sample configuration following CachyOS defaults, split into `init.lua`, `modules/hardware.lua`, `profiles/boot.lua`, `profiles/base.lua`, and `profiles/hyprland.lua`. Demonstrates:

- Dynamic CPU microarchitecture detection (`znver4`, `v4`, `v3`, `x86-64`) via `/lib/ld-linux-x86-64.so.2`, `gcc -march=native`, and `/proc/cpuinfo` fallback, generating `/etc/pacman.conf` with CachyOS defaults (`#CheckSpace`, `Color`, `ILoveCandy`, `VerbosePkgLists`, `DisableDownloadTimeout`, `ParallelDownloads = 10`, `DownloadUser = alpm`) in precedence order and selecting matching mirrorlist and CPU microcode packages (`intel-ucode` / `amd-ucode`). Override with `CACHYOS_CPU_TIER=znver4|v4|v3|x86-64`.
- CachyOS bootable kernel preset (`linux-cachyos`, `linux-cachyos-headers`, `linux-firmware`), Limine, and Btrfs/Snapper snapshot booting preserving full `/etc/limine-snapper-sync.conf` defaults (`TARGET_OS_NAME="CachyOS"`, `LIMIT_USAGE_PERCENT=85`, `MAX_SNAPSHOT_ENTRIES=auto`, `EXCLUDE_SNAPSHOT_ENTRIES="Windows*, windows*"`, `RESTORE_METHOD=replace`, `SNAPSHOT_FORMAT_CHOICE=2`). Auto-detects `dracut` (when `/etc/dracut.conf.d` exists, using AUR `limine-dracut-support` and `/etc/dracut.conf.d/10-cachyos.conf`) vs. `mkinitcpio` (`limine-mkinitcpio-hook`, `/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf` with `sd-btrfs-overlayfs`). Override with `CACHYOS_INITRAMFS=mkinitcpio|dracut`.
- Full CachyOS/Calamares `/etc/vconsole.conf` defaults (`KEYMAP=us`, `XKBLAYOUT=us`, `XKBMODEL=pc105`) and base services (`cachyos-settings`, `cachyos-hooks`, `cachyos-rate-mirrors`, `fish`, `paru`, `networkmanager`, `ufw`).
- CachyOS flagship Wayland WM profile (`profiles/hyprland.lua`) using `cachyos-hypr-noctalia` plus fixes for missing/ambiguous defaults (`hyprpolkitagent` + global user service, `xdg-desktop-portal-gtk` + `/etc/xdg/xdg-desktop-portal/hyprland-portals.conf`, `gnome-keyring`, `qt5-wayland`/`qt6-wayland`, `xdg-user-dirs`/`xdg-utils`, full PipeWire audio stack, and `greetd`/`greetd-tuigreet` launching `uwsm start -e -D Hyprland start-hyprland` via `archdevel.to_toml`).

```bash
archdevel validate examples/cachyos
archdevel diff examples/cachyos --no-packages --no-pager
CACHYOS_CPU_TIER=znver4 CACHYOS_INITRAMFS=mkinitcpio archdevel diff examples/cachyos --no-packages --no-pager
```

## `examples/custom-provider/`

Demonstrates both `minicore` extensibility mechanisms together:

1. **In-config custom provider (`providers.sysctl`):** Reconciles `/etc/sysctl.d/99-archdevel-example.conf` using `probe` / `plan` / `apply`, ordered `after = { "global_files" }` and `before = { "hooks" }`, with its own state slice.
2. **Stdlib module override (`lib/archdevel/providers/files.lua`):** Wraps `core.builtin("archdevel.providers.files")` via `ARCHDEVEL_LIB` to emit an audit warning whenever global files are scheduled to change.

```bash
archdevel validate examples/custom-provider
ARCHDEVEL_LIB=examples/custom-provider/lib archdevel validate examples/custom-provider
ARCHDEVEL_LIB=examples/custom-provider/lib archdevel diff examples/custom-provider --no-packages --no-pager
```
