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
  mode = "strict",
  users = {},
  packages = {
    pacman = pacman_keep(),
  },
  files = {
    ["/etc/systemd/system/archdevel-strict.service"] = {
      content = strict_unit,
      mode = "0644",
    },
  },
  systemd = {
    enable = {},
  },
}
