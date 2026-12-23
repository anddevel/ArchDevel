-- Reusable AUR helper backend module (keeps AUR out of the Rust engine).
-- Usage: aur({ helper = "paru", packages = { "paru-bin" } })
return function(options)
  local helper = options.helper or "paru"
  local packages = options.packages or {}

  return {
    backends = {
      aur = {
        install_cmd = { helper, "-S", "--needed", "--noconfirm", "--", "{pkgs}" },
        as_user = true,
        uses_pacman_db = true,
      },
    },
    packages = {
      extra = {
        aur = packages,
      },
    },
  }
end
