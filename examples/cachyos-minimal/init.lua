local base = require("profiles.base")
local dev = require("profiles.dev")

return archdevel.merge(base, dev, {
  -- Toggle between "additive" (safe default) and "strict" (full-system pruning).
  -- Can also be overridden on the CLI via `--mode strict`.
  mode = "additive",

  -- Users are reconciled in order; the FIRST declared user is used to run `paru`.
  users = {
    {
      name = "anddevel",
      groups = { "wheel", "audio", "video", "storage" },
      shell = "/bin/fish",
      create_home = true,
      -- Fallback to $HOME only for applications without a global /etc configuration.
      files = {
        [".config/git/config"] = {
          mode = "0644",
          content = [[
[init]
    defaultBranch = main
[pull]
    rebase = true
]],
        },
      },
      systemd = {
        enable = {},
        disable = {},
      },
    },
  },

  -- Pluggable alternate package backends (example: flatpak).
  backends = {
    flatpak = {
      list_cmd = { "flatpak", "list", "--app", "--columns=application" },
      install_cmd = { "flatpak", "install", "-y", "flathub", "{pkg}" },
      remove_cmd = { "flatpak", "uninstall", "-y", "{pkg}" },
      as_user = false,
    },
  },

  packages = {
    aur = {
      -- "paru-bin",
    },
    extra = {
      flatpak = {
        -- "org.mozilla.firefox",
      },
    },
  },

  -- Global configuration under /etc takes priority over $HOME dotfiles.
  files = {
    ["/etc/pacman.conf"] = {
      source = "files/etc/pacman.conf",
      mode = "0644",
      on_change = { "pacman -Sy" },
    },
  },

  hooks = {
    post_apply = {
      "echo 'archdevel apply complete'",
    },
  },
})
