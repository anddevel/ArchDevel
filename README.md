# archdevel (`minicore`)

A minimal single-binary **Rust microkernel (<= 1,000 gross SLOC including unit tests)** hosting an embedded, user-overridable **Lua 5.4** standard library (`stdlib/`).

> **Branch status:** `minicore` is a clean-slate rewrite separating low-level OS mechanism (Rust) from Arch Linux configuration policy (Lua). Higher-level features from `main` are tracked in [TO_IMPLEMENT.md](TO_IMPLEMENT.md).

## Architecture

- **Rust core (`src/`, <= 1,000 gross SLOC):** Zero CLI flag parsing, zero Arch-specific policy. Exposes minimal OS/safety primitives under the global `core` table, embeds `stdlib/*.lua` via `include_str!`, forwards raw `argv` to `archdevel.init.main(core.args)`, and exits with its return code.
- **Embedded Lua stdlib (`stdlib/`):** Loaded under `archdevel.*` via a disk-first searcher (`ARCHDEVEL_LIB` -> `package.path` -> `package.cpath` -> embedded `stdlib/`). Override modules can wrap the original built-in via `core.builtin("archdevel.<name>")`.
- **Lua runtime:** Loads all safe standard libraries (omitting `debug`) while keeping native C `.so` module loading (`package.loadlib` / `package.cpath`) available for advanced users.

## Quick Usage

```bash
# Build and run unit tests
cargo test --locked
cargo build --locked

# Built-in commands handled by stdlib/init.lua
cargo run --locked -- help
cargo run --locked -- version
cargo run --locked -- eval path/to/script.lua arg1 arg2

# Override embedded stdlib modules from disk
ARCHDEVEL_LIB=/path/to/custom-stdlib cargo run --locked -- help
```

## Repository Layout

- `src/` — Minimal Rust microkernel (`main.rs`, `lua_host.rs`, `fs.rs`, `process.rs`, `lock.rs`, `tests.rs`)
- `stdlib/` — Embedded Lua 5.4 stdlib (`init.lua`, `args.lua`)
- `DESIGN.md` — Microkernel design and `core.*` FFI specification
- `TO_IMPLEMENT.md` — Backlog of Arch configuration features to rebuild in `stdlib/`
- `LICENSE` — MIT License
