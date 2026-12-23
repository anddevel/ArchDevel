local base = require("profiles.base")
local ssh = require("profiles.ssh")
local tools = require("profiles.tools")

return archdevel.merge(base, ssh, tools, {
  mode = "additive",

  users = {
    {
      name = "admin",
      groups = { "wheel", "systemd-journal" },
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
      systemd = {
        enable = {},
        disable = {},
      },
    },
  },

  files = {
    ["/etc/sudoers.d/10-wheel"] = {
      source = "files/etc/sudoers.d/10-wheel",
      mode = "0440",
      validate_cmd = { "visudo", "-cf", "{path}" },
    },
  },

  hooks = {
    post_apply = {
      "chmod 0750 /etc/sudoers.d",
    },
  },
})
