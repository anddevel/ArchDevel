# archdevel `minicore` Design Specification

`archdevel` (`minicore`) is a single-binary Lua 5.4 host written in Rust with a hard **1,000 gross SLOC** cap across `src/**/*.rs` (including unit tests). All declarative Arch Linux policy belongs in the embedded, user-overridable Lua standard library (`stdlib/`).

## 1. Execution & CLI Model

- Rust performs **no CLI flag parsing** (no `clap`).
- On startup, Rust boots the Lua 5.4 VM, populates `core.args` with raw `argv[1..]`, loads `require("archdevel.init")`, calls `main(core.args)`, and exits with the returned integer status (`nil`/`true` -> `0`, `false` -> `1`).
- Typed flag parsing lives in Lua (`stdlib/args.lua` as `archdevel.args`).

## 2. Module Resolution & Overrides

Modules embedded from `stdlib/` live under the `archdevel.*` namespace:

1. `ARCHDEVEL_LIB` environment variable directory (prepended to `package.path` if set)
2. Standard `package.path` (allows per-config overrides)
3. Native C `.so` modules via `package.cpath` / `package.loadlib`
4. Embedded `stdlib/` modules compiled into the binary via `include_str!`

`core.builtin(module_name)` evaluates and caches the embedded module directly, allowing disk overrides to wrap built-ins without recursion.

## 3. Rust Microkernel FFI (`core.*`)

### Error Convention
- `core.exec`: returns `{ code, stdout, stderr }` on process exit (non-zero exit codes are data); returns `nil, err` on invalid arguments or spawn failure.
- `core.stat`, `core.user_info`: return `nil` when missing; return `nil, err` on OS/I/O error.
- All other functions return `value` (or `true`) on success, or `nil, err` on failure.

### Primitives
| Function | Behavior |
|---|---|
| `core.version` | Crate version string |
| `core.program` | Raw `argv[0]` |
| `core.args` | 1-indexed array of raw CLI arguments (`argv[1..]`) |
| `core.builtin(name)` | Load/cache original embedded `archdevel.*` module |
| `core.to_json(value, pretty)` | Serialize Lua value to JSON string |
| `core.from_json(text)` | Parse JSON string into Lua value |
| `core.stat(path)` | `symlink_metadata`: `{ kind, mode, uid, gid, size, target? }` or `nil` |
| `core.read(path)` | Read raw bytes as Lua string |
| `core.write_atomic(path, bytes, opts)` | Sibling temp write + sync + mode preservation/override + `owner` (`chown`) + `validate_cmd` (`{path}`) + atomic `rename` |
| `core.symlink_atomic(target, link, opts)` | Sibling temp symlink + optional `owner` (`lchown`) + atomic `rename` |
| `core.remove(path)` | Remove file, symlink, or empty directory (`NotFound` is a no-op) |
| `core.walk(dir)` | Recursively list entries (`{ relative, path, kind }`), sorted, never following symlinked directories |
| `core.realpath(path)` | Resolve canonical absolute path via `fs::canonicalize` (`nil, err` on failure) |
| `core.is_root()` | True when effective UID (from `/proc/self/status`) is `0` |
| `core.user_info(name)` | Lookup `/etc/passwd` + `/etc/group`: `{ name, uid, gid, home, shell, groups }` or `nil` |
| `core.exec(argv, opts)` | Direct `execvp` with optional `as_user` (`runuser`), `capture`, `stdin`, `env`, `cwd` |
| `core.with_lock(path, fn)` | Exclusive PID lockfile with stale `/proc/<pid>` recovery and RAII cleanup on Lua error |

Unified diff generation is intentionally excluded from Rust and tracked for `stdlib/` in [TO_IMPLEMENT.md](TO_IMPLEMENT.md).

## 4. Lua 5.4 Runtime Configuration

The VM is created with `unsafe { Lua::unsafe_new_with(StdLib::ALL_SAFE, LuaOptions::default()) }`, which loads standard Lua libraries without `debug` while keeping native C `.so` module loading enabled.

## 5. Dependencies

Only three crates: `mlua` (vendored Lua 5.4 + `serialize`), `serde_json`, and `anyhow`.
