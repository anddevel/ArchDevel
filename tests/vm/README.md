# Local VM Testing Suite

End-to-end testing suite for `archdevel` inside a disposable local Arch Linux virtual machine (QEMU/KVM + cloud-init), plus `--ssh` support for running against any already-booted VM (libvirt, VirtualBox, etc.).

## Host Prerequisites

Check your machine:

```bash
./tests/vm/vm.sh check
```

On Arch Linux / CachyOS, install QEMU if missing:

```bash
sudo pacman -S qemu-base
```

Required tools for managed QEMU VMs:
- `qemu-system-x86_64`, `qemu-img`
- `ssh`, `scp`, `ssh-keygen`, `curl`, `python3`, `cargo`
- One cloud-init seed image generator: `cloud-localds`, `xorriso`, `genisoimage`, `mkisofs`, or `mkfs.vfat` + `mcopy` (`dosfstools` + `mtools`)
- `/dev/kvm` read/write (optional, strongly recommended; falls back to TCG emulation otherwise)

## Quickstart

Run the full automated suite (downloads & caches the Arch Linux cloud image on first run, boots a fresh COW overlay VM, builds and uploads `archdevel`, runs all E2E tests, and tears the VM down):

```bash
./tests/vm/run.sh
```

Useful flags:

```bash
# Skip tests requiring live pacman mirror access
./tests/vm/run.sh --offline

# Run a single test or subset matching a pattern
./tests/vm/run.sh --filter conflicts

# Keep the VM alive on failure for SSH debugging
./tests/vm/run.sh --keep-on-fail

# Reuse an already-running managed VM (faster iteration)
./tests/vm/run.sh --reuse --filter users

# Build and test the release binary
./tests/vm/run.sh --release

# Run against an existing VM over SSH (skips QEMU management)
./tests/vm/run.sh --ssh root@127.0.0.1:2222 --ssh-key ~/.ssh/id_ed25519
```

## Manual Interactive VM Testing

Use `tests/vm/vm.sh` to keep a disposable VM around while developing or trying `configs/simple`:

```bash
# Boot a fresh VM (headless)
./tests/vm/vm.sh up

# Boot a VM with virtual GPU for graphical sessions (4096 MB RAM default)
./tests/vm/vm.sh up --gui
# Or force a specific backend (auto | gtk | sdl | vnc)
./tests/vm/vm.sh up --display vnc

# Build archdevel and sync binary + configs/ + examples/ + tests/ into /opt/archdevel-test/
./tests/vm/vm.sh sync

# Open a root shell (or pass a single command)
./tests/vm/vm.sh ssh
# Inside the VM:
archdevel diff /opt/archdevel-test/configs/simple
archdevel apply /opt/archdevel-test/configs/simple

# Check status or view serial console logs
./tests/vm/vm.sh status
./tests/vm/vm.sh logs --follow

# Reset to a clean overlay disk from the cached base image
./tests/vm/vm.sh reset

# Shut down and remove runtime state (.vm-state/)
./tests/vm/vm.sh down
```

## Persistent Local VMs (`tests/vm/persistent.sh`)

To keep a permanent Arch Linux VM initialized from the same cached cloud image (`~/.cache/archdevel-vm/Arch-Linux-x86_64-cloudimg.qcow2`) without affecting the disposable test suite:

- Stored outside the repo at `~/.local/share/archdevel-vms/<name>/` (override with `ARCHDEVEL_PERSISTENT_VM_DIR`).
- Uses a **standalone** `disk.qcow2` created via `qemu-img convert` (no backing-file dependency on the image cache).
- `stop` preserves the disk, SSH keys, cloud-init seed, and config; `./tests/vm/run.sh` never touches it.

```bash
# Create a permanent 30G standalone VM (default name: main, SSH port 2222)
./tests/vm/persistent.sh create --disk 30G --memory 4096 --cpus 2

# Start headless or with a GUI window
./tests/vm/persistent.sh start
./tests/vm/persistent.sh start --gui

# Build and upload archdevel + configs/ + examples/ into /opt/archdevel/
./tests/vm/persistent.sh sync

# Connect over SSH as root
./tests/vm/persistent.sh ssh

# Gracefully power off (preserves everything)
./tests/vm/persistent.sh stop

# Manage internal qcow2 snapshots (stop VM first to create/restore/delete)
./tests/vm/persistent.sh snapshot create clean-base
./tests/vm/persistent.sh snapshot list
./tests/vm/persistent.sh snapshot restore clean-base

# List or delete VMs
./tests/vm/persistent.sh list
./tests/vm/persistent.sh destroy --name main --yes
```

## E2E Test Scenarios

| # | Test | What it verifies |
|---|------|------------------|
| 01 | `01_bundled_configs_validate_and_diff` | Read-only `validate` and `diff` on `configs/simple`, `configs/sway-minimal`, and `examples/cachyos-minimal` |
| 02 | `02_non_root_refusal` | Non-root `validate` succeeds; non-root `apply` fails cleanly |
| 03 | `03_global_files_mode_drift_and_idempotency` | `archdevel.merge` file override, `source`/`content`/`symlink`, modes, `on_change` + `post_apply`, idempotency, mode-only drift remediation, default state path |
| 04 | `04_interactive_conflicts_and_symlink_safety` | `[y/N]` abort, `[s]kip` (including skip-safe state tracking), `[b]ackup` (`.conf.bak`), `[d]iff` + `[o]verwrite`, symlink-to-file overwrite safety |
| 05 | `05_users_and_nested_dotfiles` | `useradd`, `usermod` (group + shell), nested parent directory `chown`, `$HOME` and absolute user files, user `on_change` |
| 06 | `06_systemd_system_and_user_units` | System unit enable/start/idempotency/disable; user unit enablement via lingering when user dbus is available |
| 07 | `07_custom_backends` | Root and `as_user = true` custom package backends plus strict-mode `remove_cmd` |
| 08 | `08_aur_privilege_drop` | Lua-defined AUR backend (`uses_pacman_db = true`, `{pkgs}` batching) invoked via `runuser` as the **first** declared user |
| 09 | `09_strict_mode_pruning` | Strict-mode removal of dropped managed file, user, and systemd unit while preserving unmanaged files |
| 10 | `10_real_pacman_install_and_strict_remove` | Live `pacman` install of `tree`, idempotent diff, and strict-mode `pacman -Rns` removal (skipped with `--offline`) |
| 11 | `11_validate_cmd_and_binary_files` | Pre-commit `validate_cmd` abort (no live mutation, no `.bak`, no leftover `.tmp`), atomic commit, and binary file deployment |
| 12 | `12_diff_hooks_and_lockfile` | `diff` displays `[hooks]` (`on_change` / `post_apply`) and live PID lockfile blocks concurrent `apply` |
| 13 | `13_strict_base_and_kernel_failsafe` | Strict-mode failsafe refuses removing `base` or the last remaining kernel package |
| 14 | `14_offline_cache_reinstall` | Offline `--offline` reinstall of `tree` directly from `/var/cache/pacman/pkg/` |
| 15 | `15_btrfs_transactional` | On Btrfs roots, runs real `--btrfs-transactional --btrfs-no-switch` apply + failure snapshot cleanup; on non-Btrfs roots, verifies clean preflight refusal |
| 16 | `16_systemd_boot_only_and_global_user` | Boot-only system units (no `--now`), `systemctl --global` user units, bus-less per-user units, and `archdevel.dir_files` |
| 17 | `17_serializers_boot_only_and_init` | `archdevel.to_json`/`to_ini`/`to_toml` Lua serializers, `--boot-only` CLI flag suppressing `--now`, and read-only `archdevel init --with-systemd` validation |
