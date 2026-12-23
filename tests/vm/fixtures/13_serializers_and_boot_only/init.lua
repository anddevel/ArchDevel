local serialize = dofile(archdevel.config_dir .. "/../../../../lua/serialize.lua")

local bootonly_flag_unit = [[
[Unit]
Description=ArchDevel VM E2E --boot-only flag unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo ran > /var/tmp/archdevel-flag-bootonly-ran'

[Install]
WantedBy=multi-user.target
]]

return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/serialized.json"] = {
      mode = "0644",
      content = archdevel.to_json({
        app = "archdevel",
        enabled = true,
        count = 2,
      }),
    },
    ["/etc/archdevel-test/serialized.ini"] = {
      mode = "0644",
      content = serialize.to_ini({
        main = {
          font = "monospace:size=11",
          item = { "alpha", "beta" },
        },
      }),
    },
    ["/etc/archdevel-test/serialized.toml"] = {
      mode = "0644",
      content = serialize.to_toml({
        terminal = {
          vt = 1,
        },
        default_session = {
          command = "sway",
          user = "admin",
        },
      }),
    },
    ["/etc/systemd/system/archdevel-flag-bootonly.service"] = {
      content = bootonly_flag_unit,
      mode = "0644",
      on_change = { "systemctl daemon-reload" },
    },
  },
  systemd = {
    enable = { "archdevel-flag-bootonly.service" },
  },
}
