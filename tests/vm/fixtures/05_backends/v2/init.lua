local config_dir = package.path:match("^([^;]+)/%?%.lua")
local pacman_keep = dofile(config_dir .. "/../../lib/pacman_keep.lua")

return {
  mode = "strict",
  users = {
    {
      name = "adtest1",
      groups = { "wheel" },
      shell = "/bin/bash",
      create_home = true,
    },
  },
  backends = {
    mockroot = {
      list_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "list" },
      install_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "install", "{pkg}" },
      remove_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "remove", "{pkg}" },
      as_user = false,
    },
    mockuser = {
      list_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "list" },
      install_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "install", "{pkg}" },
      remove_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "remove", "{pkg}" },
      as_user = true,
    },
  },
  packages = {
    pacman = pacman_keep(),
    extra = {
      mockroot = { "alpha" },
      mockuser = {},
    },
  },
}
