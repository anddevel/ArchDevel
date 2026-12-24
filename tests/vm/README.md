# Local VM Testing Suite

End-to-end testing suite for `archdevel` (`minicore`) inside a disposable local Arch Linux virtual machine (QEMU/KVM + cloud-init), plus `--ssh` support for running against any already-booted VM (libvirt, VirtualBox, etc.).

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
# Run a single test or subset matching a pattern
./tests/vm/run.sh --filter conflicts

# Keep the VM alive on failure for SSH debugging
./tests/vm/run.sh --keep-on-fail

# Reuse an already-running managed VM (faster iteration)
./tests/vm/run.sh --reuse --filter users

# Build and test the release binary
./tests/vm/run.sh --release

# Skip tests requiring live pacman mirror access (forward-compatible for Milestone 4)
./tests/vm/run.sh --offline

# Run against an existing VM over SSH (skips QEMU management)
./tests/vm/run.sh --ssh root@127.0.0.1:2222 --ssh-key ~/.ssh/id_ed25519
```

## Manual Interactive VM Testing

Use `tests/vm/vm.sh` to keep a disposable VM around while developing:

```bash
# Boot a fresh VM (headless)
./tests/vm/vm.sh up

# Boot a VM with virtual GPU for graphical sessions (4096 MB RAM default)
./tests/vm/vm.sh up --gui
# Or force a specific backend (auto | gtk | sdl | vnc)
./tests/vm/vm.sh up --display vnc

# Build archdevel and sync binary + stdlib/ + tests/vm/ (and optional configs/examples/scripts) into /opt/archdevel-test/
./tests/vm/vm.sh sync

# Open a root shell (or pass a single command)
./tests/vm/vm.sh ssh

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

# Build and upload archdevel + stdlib/ + tests/vm/ (and optional configs/examples/scripts) into /opt/archdevel/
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

## E2E Test Scenarios (Milestones 1–5)

| # | Test | What it verifies |
|---|------|------------------|
| 01 | `01_non_root_refusal` | Non-root `validate` succeeds; non-root `apply` fails cleanly with `requires root privileges` |
| 02 | `02_global_files_mode_drift_and_idempotency` | `archdevel.merge` file override, `source`/`content`/`symlink`, modes, `on_change` + `post_apply`, v2 state schema, idempotent `diff --exit-code`, mode drift remediation, managed auto-overwrite |
| 03 | `03_interactive_conflicts_and_symlink_safety` | `[y/N]` abort, interactive `[s]kip` (no hook, not adopted), `--skip` auto-backup (`.conf.bak`), interactive `[d]iff` + `[o]verwrite`, symlink-to-file replacement safety |
| 04 | `04_users_and_nested_dotfiles` | `useradd`, additive `usermod` (group + shell), nested parent directory `chown`, relative `$HOME` dotfiles, user `on_change`, idempotent `diff` |
| 05 | `05_systemd_system_and_user_units` | System unit enable/start/idempotency/disable; per-user unit enablement via lingering when user D-Bus is active |
| 06 | `06_strict_mode_pruning_and_lockout_failsafe` | Strict-mode removal of dropped managed file, user, and systemd unit while preserving unmanaged files, plus `SUDO_USER` lockout failsafe in `diff`/`plan` |
| 07 | `07_validate_cmd_and_binary_files` | Pre-commit `validate_cmd` abort (live file untouched, no `.bak`, no leftover `.archdevel-tmp-*`), atomic backup + commit, binary file sha256 match, and UTF-8 safe `diff --json` |
| 08 | `08_diff_hooks_and_lockfile` | `diff` displays `== Planned Hooks ==` (`on_change` / `post_apply`) and live PID lockfile blocks concurrent `apply` |
| 09 | `09_systemd_boot_only_and_global_user` | Boot-only system units (no `--now`), `systemctl --global` user units, bus-less per-user units (`--user --root=/`), and `archdevel.dir_files` |
| 10 | `10_serializers_and_boot_only_flag` | Built-in `archdevel.to_json`, `archdevel.to_ini`, `archdevel.to_toml`, and `--boot-only` CLI flag suppressing `--now` |
| 11 | `11_custom_backends_and_lua_provider` | Root/as_user command-template backends, Lua-native backend callbacks, and strict-mode removals |
| 12 | `12_real_pacman_install_and_strict_remove` | Live `pacman` install, idempotent offline diff, online upgrade diff, and strict removal (skipped under `--offline`) |
| 13 | `13_init_live_system_config` | `archdevel init` live config generation (`--with-systemd`, `--leaf-only`), overwrite refusal without `--force`, and `validate`/`diff` on generated output |
| 14 | `14_btrfs_apply_transactional` | Non-Btrfs `/` refusal on ext4 VMs; on Btrfs `/`, snapshot isolation (`--no-switch`) and automatic snapshot deletion on failure |
| 15 | `15_custom_provider_and_stdlib_override` | `examples/custom-provider` (`providers.sysctl`) plus `ARCHDEVEL_LIB` override wrapping `core.builtin("archdevel.providers.files")` and idempotent re-diff |
