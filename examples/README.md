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

## `examples/custom-provider/`

Demonstrates both `minicore` extensibility mechanisms together:

1. **In-config custom provider (`providers.sysctl`):** Reconciles `/etc/sysctl.d/99-archdevel-example.conf` using `probe` / `plan` / `apply`, ordered `after = { "global_files" }` and `before = { "hooks" }`, with its own state slice.
2. **Stdlib module override (`lib/archdevel/providers/files.lua`):** Wraps `core.builtin("archdevel.providers.files")` via `ARCHDEVEL_LIB` to emit an audit warning whenever global files are scheduled to change.

```bash
archdevel validate examples/custom-provider
ARCHDEVEL_LIB=examples/custom-provider/lib archdevel validate examples/custom-provider
ARCHDEVEL_LIB=examples/custom-provider/lib archdevel diff examples/custom-provider --no-packages --no-pager
```
