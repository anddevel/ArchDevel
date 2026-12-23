# archdevel Design Specification

`archdevel` is a single-binary declarative configuration engine for Arch Linux / CachyOS written in Rust with an embedded **Lua 5.4** runtime (`mlua`, vendored). It does not pin package versions, since rolling Arch/CachyOS upstreams do not guarantee pinned package history.

## 1. Execution & Privilege Model

- `archdevel apply` **runs as `root`**.
- System-level operations (`/etc` files, `/etc/pacman.conf`, `useradd`/`usermod`/`userdel`, `pacman`, system `systemctl`) execute directly as `root`.
- Per-user operations (`$HOME` dotfiles, `systemctl --user`, and backends with `as_user = true` such as Lua-configured AUR helpers) drop privileges via `runuser -u <user> -- ...`.
- **Primary user:** Backends setting `as_user = true` execute as the **first declared user** in `users`. AUR support is defined in Lua (not hardcoded in Rust), so users who do not want an AUR helper do not need one.

## 2. Reconciliation Modes

The reconciliation mode is declared in Lua (`mode = "additive"` or `mode = "strict"`) and can be overridden on the CLI via `--mode`:

- **`additive` (default):** Install declared packages, create/update declared users, deploy declared files, enable/disable declared systemd units. Never removes undeclared packages, users, services, or files.
- **`strict`:** Additionally removes:
  - explicitly installed `pacman` packages not declared in `packages.pacman` (and undeclared packages for custom backends that define `list_cmd` and `remove_cmd`),
  - previously managed users dropped from `users`,
  - previously managed files dropped from `files`,
  - previously managed systemd units dropped from `systemd.enable`.

## 3. Configuration File Priority & Conflicts

- Prefer global configuration under `/etc` wherever applications support it (including declaring `/etc/pacman.conf` directly).
- Fall back to per-user files declared under `user.files` (paths relative to `$HOME`, or absolute) when an application has no global configuration.
- When a target file already exists with different content (or is a symlink pointing elsewhere), `archdevel` prints a unified diff and prompts interactively:
  - `[o]verwrite` — replace the existing file
  - `[b]ackup` — move the existing file to `<path>.bak` and write the new file
  - `[s]kip` — leave the existing file untouched
  - `[d]iff` — redisplay the unified diff
- Each file entry supports:
  - `validate_cmd` (command template with `{path}` substitution) executed against a same-directory staged temp file *before* atomic `rename()` into place.
  - `on_change` commands that run only when that file was actually created or modified.
- All file operations are binary-safe (raw bytes), preserve existing file modes when `mode` is omitted, and resolve real primary `uid:gid` from `/etc/passwd` when chowning user files.

## 4. State Tracking & Locking

`archdevel` persists state atomically at `/var/lib/archdevel/state.json` (configurable via `--state`) **incrementally after each completed apply phase** so interrupted runs still reflect resources that already changed:

```json
{
  "managed_users": [],
  "managed_files": [],
  "managed_services": [],
  "managed_packages": {}
}
```

An exclusive lockfile (`/run/archdevel.lock`, or `<state>.lock` for custom `--state` paths) prevents overlapping `apply` invocations and recovers stale lockfiles automatically.

State tracks what `archdevel` itself owns so removals in `strict` mode can safely distinguish managed users, files, and services from untouched system resources.

## 4b. Safety Failsafes, Partial Upgrades & Transactional Mode

- **Strict-mode package failsafe:** `archdevel` detects installed kernels via `pacman -Qoq /usr/lib/modules/*/vmlinuz` and refuses to remove `base` or the last remaining kernel without a replacement kernel declared in `packages.pacman`.
- **User lockout failsafe:** Refuses to remove `root` or the active `SUDO_USER` in strict mode.
- **Two-phase package staging & offline cache reinstall:** Pacman installs run `pacman -Sw` first to download/verify packages before installing. If offline (or passed `--offline`), `archdevel` resolves the latest matching archives from `/var/cache/pacman/pkg/` and installs via `pacman -U`.
- **Partial upgrades:** Allowed for system recovery, with an explicit warning banner before and after apply whenever `pacman -Qu` reports outdated packages.
- **Opt-in Btrfs transactional apply (`--btrfs-transactional`):** On Btrfs roots, snapshots `/` into a writable subvolume, runs `apply` inside it via `systemd-nspawn` (without `systemctl --now`), deletes the snapshot on failure, or switches the default subvolume on success (unless `--btrfs-no-switch`).
- **Fail-fast probes & hook transparency:** Failed `pacman` or backend `list_cmd` probes abort immediately (only `NotFound` on backend binaries is tolerated for bootstrapping). `archdevel diff` displays all `on_change` and `post_apply` commands before confirmation.

## 5. Lua 5.4 DSL

An entrypoint `init.lua` returns a table matching:

- `mode`: `"additive" | "strict"`
- `users`: ordered array of `{ name, groups, shell, create_home, files, systemd }`
- `packages`: `{ pacman = {...}, extra = { [backend_name] = {...} } }`
- `backends`: map of custom backends `{ list_cmd = {...}, install_cmd = {...}, remove_cmd = {...}, as_user = bool, uses_pacman_db = bool }`
  - Commands support either `{pkg}` (one invocation per package) or standalone `{pkgs}` (single batched invocation). They cannot be mixed in the same command template.
  - Setting `uses_pacman_db = true` tells `diff` to coordinate with the `pacman` DB (so strict mode keeps declared packages and uses `pacman -Qq` when `list_cmd` is omitted) — ideal for Lua-defined AUR backends using `paru`, `yay`, `pikaur`, etc.
- `files`: map of absolute path -> `{ source | content | symlink, mode, validate_cmd, on_change }`
- `systemd`: `{ enable = {...}, enable_boot_only = {...}, disable = {...}, disable_boot_only = {...}, global_user_enable = {...}, global_user_disable = {...} }`
  - `enable` / `disable` apply with `--now` (except when `--boot-only`, chroot/non-systemd detection, or `--btrfs-transactional` is active, in which case `--root=/` is used without `--now`).
  - `enable_boot_only` / `disable_boot_only` omit `--now` (ideal for display managers like `greetd.service` and bus-less per-user units via `runuser -u <user> -- systemctl --user --root=/`).
  - `global_user_enable` / `global_user_disable` (top-level only) run `systemctl --global enable|disable` (ideal for `pipewire`, `wireplumber`, etc.).
- `hooks`: `{ post_apply = {...} }`

Global helpers under `archdevel`:
- `archdevel.merge(...)` deep-merges tables:
  - Nested maps are merged recursively.
  - String arrays are concatenated and deduplicated while preserving first-seen order.
  - The `users` array is merged by `user.name`, preserving first-seen order so the first declared user remains deterministic.
- `archdevel.dir_files(src_dir, dst_dir, opts)` recursively expands a directory of files into a `files`-compatible map (supporting optional `mode`, `on_change`, and `validate_cmd` in `opts`).
- `archdevel.to_json(value, opts)` serializes a Lua table/value to JSON (`opts.pretty` defaults to `true`).
- Pure-Lua INI and TOML serializers live in `lua/serialize.lua` (`to_ini`, `to_toml`) to keep the Rust engine under 5,000 gross SLOC.

`require(...)` resolves modules relative to the config directory containing `init.lua`.

## 6. CLI Commands

- `archdevel validate <config> [--mode additive|strict] [--state PATH]` — Evaluate and validate the Lua config, printing a summary.
- `archdevel diff <config> [--mode additive|strict] [--state PATH]` — Inspect the live system and state file and print a plain-text diff plan without mutating anything. (Color + pager live in `scripts/archdevel-diff.sh`.)
- `archdevel apply <config> [--skip] [--offline] [--no-packages] [--boot-only] [--mode additive|strict] [--state PATH]` — Print the diff plan (including hooks), prompt `[y/N]` (bypassed with `--skip`), stage `pacman -Syuw` and commit `pacman -Su` (with interactive `[c]ache` / `[s]kip` / `[a]bort` fallback on failure; skipped under `--no-packages` or replaced with cache `-U` under `--offline`), apply changes in order (`global files` -> `pacman upgrade/installs` -> `users (create/update)` -> `extra backend installs` -> `user files` -> `strict removals` -> `systemd` -> `hooks`), and save state incrementally after each phase. `--boot-only` suppresses `--now` on systemd units and is enabled automatically inside a chroot, non-systemd environment (`arch-chroot /mnt`), or when `ARCHDEVEL_IN_BTRFS_TRANSACTION=1` is set by `scripts/archdevel-btrfs-tx.sh`.
- Companion scripts under `scripts/`:
  - `scripts/archdevel-init.sh <output> [--leaf-only] [--with-systemd] [--force]` — Inspect the live system and write a starter Lua config directory (`init.lua` + `profiles/packages.lua`).
  - `scripts/archdevel-btrfs-tx.sh <config> [--snapshot-dir PATH] [--no-switch] [--state PATH] [-- <apply args>]` — Snapshot `/` on Btrfs and run `archdevel apply` inside `systemd-nspawn`.
  - `scripts/archdevel-diff.sh <diff args>` — ANSI colorizer and pager wrapper around `archdevel diff`.
