local base = require("profiles.base")
local audio = require("profiles.audio")
local sway = require("profiles.sway")
local greetd = require("profiles.greetd")

return archdevel.merge(base, audio, sway, greetd, {
  mode = "additive",

  users = {
    {
      name = "admin",
      groups = { "wheel", "video", "audio", "input", "systemd-journal" },
      shell = "/bin/bash",
      create_home = true,
      files = archdevel.dir_files("files/home", ".", { mode = "0644" }),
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
