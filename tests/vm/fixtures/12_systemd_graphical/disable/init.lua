local bootonly_unit = [[
[Unit]
Description=ArchDevel VM E2E boot-only system unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo ran > /var/tmp/archdevel-bootonly-ran'

[Install]
WantedBy=multi-user.target
]]

local global_user_unit = [[
[Unit]
Description=ArchDevel VM E2E global user unit

[Service]
Type=oneshot
ExecStart=/bin/true

[Install]
WantedBy=default.target
]]

return {
  mode = "additive",
  users = {
    {
      name = "adnobus",
      groups = {},
      shell = "/bin/bash",
      create_home = true,
      files = archdevel.dir_files("files/home", ".", { mode = "0644" }),
      systemd = {
        disable_boot_only = { "archdevel-nobus.service" },
      },
    },
  },
  files = {
    ["/etc/systemd/system/archdevel-bootonly.service"] = {
      content = bootonly_unit,
      mode = "0644",
      on_change = { "systemctl daemon-reload" },
    },
    ["/etc/systemd/user/archdevel-global-user.service"] = {
      content = global_user_unit,
      mode = "0644",
    },
  },
  systemd = {
    disable_boot_only = { "archdevel-bootonly.service" },
    global_user_disable = { "archdevel-global-user.service" },
  },
}
