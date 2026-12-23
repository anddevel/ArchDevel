local config_dir = package.path:match("^([^;]+)/%?%.lua")
local pacman_keep = dofile(config_dir .. "/../../lib/pacman_keep.lua")

local strict_unit = [[
[Unit]
Description=ArchDevel VM E2E strict-mode test unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo strict-ran > /var/tmp/archdevel-strict-systemd-ran'

[Install]
WantedBy=multi-user.target
]]

return {
  mode = "additive",
  users = {
    {
      name = "adstrict",
      groups = {},
      shell = "/bin/bash",
      create_home = true,
    },
  },
  packages = {
    pacman = pacman_keep(),
  },
  files = {
    ["/etc/archdevel-test/strict-drop.conf"] = {
      content = "will-be-removed-in-strict-mode\n",
      mode = "0644",
    },
    ["/etc/systemd/system/archdevel-strict.service"] = {
      content = strict_unit,
      mode = "0644",
      on_change = { "systemctl daemon-reload" },
    },
  },
  systemd = {
    enable = { "archdevel-strict.service" },
  },
}
