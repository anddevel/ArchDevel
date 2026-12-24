# archdevel

A minimal single-binary **Rust microkernel (<= 1,000 gross SLOC including unit tests)** hosting an embedded, user-overridable **Lua 5.4** standard library (`stdlib/`).

> **Architecture:** `archdevel` separates low-level OS mechanism (Rust) from Arch Linux configuration policy (Lua). All declarative config features, providers, and companion workflows live in `stdlib/`; see [TO_IMPLEMENT.md](TO_IMPLEMENT.md) for the completed feature checklist.

## Architecture

- **Rust core (`src/`, <= 1,000 gross SLOC):** Zero CLI flag parsing, zero Arch-specific policy. Exposes minimal OS/safety primitives under the global `core` table, embeds `stdlib/**/*.lua` via `include_str!`, forwards raw `argv` to `archdevel.init.main(core.args)`, and exits with its return code.
- **Embedded Lua stdlib (`stdlib/`):** Loaded under `archdevel.*` via a disk-first searcher (`ARCHDEVEL_LIB` -> `package.path` -> `package.cpath` -> embedded `stdlib/`). Override modules can wrap the original built-in via `core.builtin("archdevel.<name>")`.
- **Lua runtime:** Loads all safe standard libraries (omitting `debug`) while keeping native C `.so` module loading (`package.loadlib` / `package.cpath`) available for advanced users.

## Quick Usage

```bash
# Build and run Rust unit tests
cargo test --locked
cargo build --locked

# Run host-side Lua stdlib test suite
./target/debug/archdevel eval tests/stdlib/run.lua

# Validate, diff, and apply declarative configs
./target/debug/archdevel validate examples/minimal
./target/debug/archdevel diff examples/minimal --no-packages --no-pager
sudo ./target/debug/archdevel apply examples/minimal

# Generate a starter config from the live system
./target/debug/archdevel init /path/to/config --with-systemd --leaf-only

# Transactional Btrfs snapshot + systemd-nspawn apply
sudo ./target/debug/archdevel btrfs-apply /path/to/config --no-switch

# Evaluate arbitrary Lua scripts with the embedded archdevel stdlib
./target/debug/archdevel eval path/to/script.lua arg1 arg2

# Override embedded stdlib modules from disk
ARCHDEVEL_LIB=examples/custom-provider/lib ./target/debug/archdevel validate examples/custom-provider
```

## Subcommands

- `help` / `version` — Print CLI usage or version.
- `validate <config> [--mode additive|strict] [--json]` — Load and validate a declarative Lua config.
- `diff <config> [--mode ...] [--state PATH] [--offline] [--no-packages] [--color auto|always|never] [--no-pager] [--json] [--exit-code]` — Probe live state and render the planned diff.
- `apply <config> [--mode ...] [--state PATH] [--skip] [--offline] [--no-packages] [--boot-only] [--color ...] [--no-pager]` — Apply changes with locking, conflict prompts, and incremental atomic state checkpoints.
- `init <output-dir> [--leaf-only] [--with-systemd] [--force]` — Generate `init.lua` and `profiles/packages.lua` from the live Arch system.
- `btrfs-apply <config> [--snapshot-dir PATH] [--no-switch] [--console MODE] [apply flags...] [-- <apply-args...>]` — Apply inside a writable Btrfs snapshot via `systemd-nspawn` with automatic rollback on failure.
- `eval <script.lua> [args...]` — Execute a Lua script with `core.*` and `archdevel.*` available.

## Testing

- **Host-side:** `cargo test --locked && cargo build --locked && ./target/debug/archdevel eval tests/stdlib/run.lua`
- **Local VM E2E suite:** See [tests/vm/README.md](tests/vm/README.md) (`./tests/vm/run.sh` or `./tests/vm/run.sh --offline`).

## Repository Layout

- `src/` — Minimal Rust microkernel (`main.rs`, `lua_host.rs`, `fs.rs`, `process.rs`, `lock.rs`, `tests.rs`)
- `stdlib/` — Embedded Lua 5.4 stdlib (`init.lua`, `args.lua`, `config.lua`, `merge.lua`, `serialize.lua`, `state.lua`, `diff_text.lua`, `pipeline.lua`, `render.lua`, `starter.lua`, `btrfs_apply.lua`, and `providers/`)
- `examples/` — Reference configs (`minimal/` declarative starter, `cachyos/` bootable CachyOS preset with dynamic CPU repo detection, `custom-provider/` in-config provider + `ARCHDEVEL_LIB` override)
- `tests/stdlib/` — Host-side Lua unit tests
- `tests/vm/` — Disposable Arch Linux QEMU/KVM E2E test harness
- `DESIGN.md` — Microkernel design and `core.*` FFI specification
- `TO_IMPLEMENT.md` — Feature and milestone completion tracker
- `LICENSE` — MIT License
