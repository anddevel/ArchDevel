local base_profile = require("profiles.base")

return archdevel.merge(base_profile, {
  -- Start in "additive" mode. Override on the CLI with `--mode strict` once ready.
  mode = "additive",

  -- Users are reconciled in order; the first declared user runs `as_user = true` backends.
  users = {
    {
      name = "alice",
      groups = { "wheel" },
      shell = "/bin/bash",
      create_home = true,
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
    },
  },

  -- Optional AUR helper backend template (uncomment packages below when ready).
  backends = {
    aur = {
      install_cmd = { "paru", "-S", "--needed", "--noconfirm", "--", "{pkgs}" },
      as_user = true,
      uses_pacman_db = true,
    },
  },

  packages = {
    extra = {
      aur = {
        -- "paru-bin",
      },
    },
  },

  files = {
    ["/etc/motd"] = {
      source = "files/etc/motd",
      mode = "0644",
    },
    ["/etc/vconsole.conf"] = {
      content = "KEYMAP=us\n",
      mode = "0644",
    },
  },

  hooks = {
    post_apply = {
      "echo 'archdevel minimal apply complete'",
    },
  },
})
