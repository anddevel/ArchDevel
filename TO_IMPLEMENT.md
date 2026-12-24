# Features to Implement in Lua Stdlib (`minicore`)

This document tracks every feature from the `main` branch that is intentionally **not** part of the `minicore` Rust kernel and should be implemented inside `stdlib/` (overridable Lua modules under `archdevel.*`).

## 1. Declarative Config Loader & Validation
- `init.lua` entrypoint evaluation with config-directory-relative `require(...)` and `archdevel.config_dir`.
- `archdevel.merge(...)` deep merge helper (recursive maps, deduplicated string arrays preserving order, `users` merged by `name`, mutually exclusive `source`/`content`/`symlink` override handling).
- `archdevel.dir_files(src_dir, dst_dir, opts)` built on `core.walk`.
- Schema validation and `validate` subcommand (mode, user fields, mutually exclusive file entries, octal mode syntax, backend command placeholders).

## 2. Diff Engine & Rendering
- Pure-Lua unified diff generator (or wrapper over `diff -u` via `core.exec`), intentionally excluded from the Rust core.
- `diff` subcommand comparing desired declarative config against probed live system and `state.json`.
- Plain-text plan renderer plus optional ANSI colorization and pager integration (`$ARCHDEVEL_PAGER` / `$PAGER` / `less -R -F`, respecting `NO_COLOR`).

## 3. State Tracking
- Persistent JSON state file (`/var/lib/archdevel/state.json`, configurable via `--state`) built on `core.read`, `core.write_atomic`, `core.to_json`, `core.from_json`, and `core.with_lock`.
- Tracks `managed_users`, `managed_files`, `managed_services`, and `managed_packages`.
- Incremental atomic saves after each completed apply phase.

## 4. Files Provider
- Global `/etc` files and per-user `$HOME` dotfiles (resolving real `home`, `uid`, `gid` via `core.user_info`).
- Binary-safe content comparison, symlink target comparison, and mode drift detection using `core.stat` and `core.read`.
- Atomic writes with mode preservation, `owner`, and pre-rename `validate_cmd` via `core.write_atomic` and `core.symlink_atomic`.
- Interactive conflict prompts (`[o]verwrite`, `[b]ackup` to `<path>.bak`, `[s]kip`, `[d]iff`).
- Strict-mode removal of dropped previously managed files via `core.remove`.
- Per-file `on_change` command execution only when a file actually changed.

## 5. Pacman Provider
- Local-DB (`pacman -Qi`) parser and strict-mode resolver (`Provides` matching, local groups, transitive `Depends On` BFS, `--asexplicit`/`--asdeps` install-reason flipping, orphan cascade).
- Full upgrade staging (`pacman -Syuw --needed --noconfirm [-- <installs>]`) followed by commit (`pacman -Su --needed --noconfirm [-- <installs>]`).
- Interactive failure fallback (`[c]ache`, `[s]kip`, `[a]bort`; abort under `--skip`).
- `--offline` cache reinstall resolving latest matching archives in `/var/cache/pacman/pkg/` (`pacman -U`).
- `--no-packages` flag to skip all package upgrades, installs, and removals.
- Strict-mode safety failsafe: detect installed kernels (`pacman -Qoq /usr/lib/modules/*/vmlinuz`) and refuse to remove `base` or the last remaining kernel without a declared replacement.

## 6. Extra Package Backends / AUR Providers
- Generic Lua provider interface replacing hardcoded `{pkg}` / `{pkgs}` backend templates (or supporting both).
- Privilege-dropped execution (`as_user = true`) via `core.exec(..., { as_user = primary_user })`.
- Coordination with `pacman` local DB (`uses_pacman_db = true`) for AUR helpers (`paru`, `yay`, `pikaur`, etc.).

## 7. Users Provider
- Create and update declared users (`useradd`, `usermod` for groups and shell, `create_home`).
- Strict-mode removal (`userdel`) of dropped managed users.
- User lockout failsafe refusing to remove `root` or active `SUDO_USER`.

## 8. Systemd Provider
- System (`enable`, `enable_boot_only`, `disable`, `disable_boot_only`), global user (`global_user_enable`, `global_user_disable`), and per-user units (`runuser -u <user> -- systemctl --user`).
- `--boot-only` flag suppressing `--now` (using `--root=/`).
- Automatic chroot, non-systemd, and Btrfs-transaction (`ARCHDEVEL_IN_BTRFS_TRANSACTION=1`) detection forcing boot-only mode.
- Strict-mode disabling of dropped previously managed units.

## 9. Apply Orchestrator & Hooks
- `apply` subcommand with phase ordering (`global files` -> `pacman` -> `users` -> `extra backends` -> `user files` -> `disable services` -> `strict removals` -> `enable services` -> `post_apply`).
- Top-level `[y/N]` confirmation displaying planned diff and all `on_change` / `post_apply` hooks (bypassed with `--skip`).
- `--mode additive|strict` and `--state PATH` CLI flags parsed via `archdevel.args`.
- Root enforcement via `core.is_root()`.

## 10. Serializers & Companion Workflows
- Pure-Lua `to_ini` and `to_toml` serializers (previously `lua/serialize.lua`).
- `init` subcommand generating a starter Lua config from the live system (previously `scripts/archdevel-init.sh`).
- Btrfs snapshot + `systemd-nspawn` transactional apply wrapper/subcommand (previously `scripts/archdevel-btrfs-tx.sh`).

## 11. Example Configs & Integration / VM Tests
- Fresh example configs demonstrating declarative tables and custom Lua provider overrides.
- End-to-end integration and VM test suite covering the rebuilt `stdlib/`.

## Milestone 1 — Declarative Config Engine, Serializers & validate (zero system mutation, 100% host-testable)

stdlib/merge.lua (archdevel.merge), stdlib/serialize.lua (to_ini, to_toml), stdlib/config.lua (init.lua loader, archdevel.config_dir, archdevel.dir_files on core.walk, schema validation).
Wire archdevel validate <config> [--mode additive|strict] in stdlib/init.lua.
Add a lightweight Lua test suite (run via archdevel eval) for stdlib/ modules.

## Milestone 2 — State, Unified Diff, Composable Provider Pipeline & Renderer

stdlib/state.lua: atomic /var/lib/archdevel/state.json persistence + core.with_lock guard.
stdlib/diff_text.lua: unified diff in Lua (diff -u via core.exec + pure-Lua fallback).
stdlib/pipeline.lua: uniform composable provider contract ({ name, probe, plan, apply }) backing declarative tables while letting users add custom providers or wrap built-ins via core.builtin.
stdlib/render.lua: plain-text diff plan + optional ANSI color & pager (NO_COLOR, $ARCHDEVEL_PAGER/$PAGER).
Wire archdevel diff and archdevel apply skeleton in stdlib/init.lua.

## Milestone 3 — Local System Providers (files, users, systemd, hooks)

stdlib/providers/files.lua: global /etc + per-user $HOME, binary-safe diff, core.write_atomic/core.symlink_atomic, customizable conflict prompt ([o]verwrite/[b]ackup/[s]kip/[d]iff), strict removal, on_change hooks.
stdlib/providers/users.lua: useradd/usermod/userdel + root/SUDO_USER strict-mode lockout failsafe.
stdlib/providers/systemd.lua: system, global-user, per-user (as_user), immediate/*_boot_only, --boot-only, chroot/non-systemd/Btrfs-tx auto-detection.
stdlib/providers/hooks.lua: on_change + post_apply with diff preview.
Delivers full --no-packages dotfile/config/user/systemd applies end-to-end.

## Milestone 4 — Package Providers (pacman + Pluggable Backends / AUR)

stdlib/providers/pacman.lua: local-DB (pacman -Qi) parser & strict resolver (Provides, groups, transitive Depends On BFS, --asexplicit/--asdeps, orphans), -Syuw → -Su staging + interactive [c]ache/[s]kip/[a]bort fallback, --offline cache resolver, --no-packages, base & last-kernel failsafe.
stdlib/providers/backends.lua: generic extra package backends / Lua-native AUR providers (as_user, uses_pacman_db).

## Milestone 5 — Companion Subcommands, Reference Configs & New E2E Suite (Completed)

- [x] `stdlib/starter.lua`: `archdevel init <output-dir> [--leaf-only] [--with-systemd] [--force]` live-system starter config generator.
- [x] `stdlib/btrfs_apply.lua`: `archdevel btrfs-apply <config> [--snapshot-dir PATH] [--no-switch] [--console MODE] [apply flags...]` Btrfs snapshot + `systemd-nspawn` subcommand with `ARCHDEVEL_LIB` propagation and automatic rollback.
- [x] Reference configs in `examples/minimal/` (declarative starter) and `examples/custom-provider/` (in-config `providers.sysctl` + `ARCHDEVEL_LIB` wrapper over `core.builtin("archdevel.providers.files")`).
- [x] Host-side unit tests (`tests/stdlib/test_starter.lua`, `tests/stdlib/test_btrfs_apply.lua`, `tests/stdlib/test_examples.lua`), VM E2E tests (13–15 in `tests/vm/guest/run_suite.sh`), and CI validation steps.
