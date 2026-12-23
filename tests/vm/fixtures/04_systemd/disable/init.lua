local unit_content = [[
[Unit]
Description=ArchDevel VM E2E test unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo ran > /var/tmp/archdevel-systemd-ran'

[Install]
WantedBy=multi-user.target
]]

return {
  mode = "additive",
  files = {
    ["/etc/systemd/system/archdevel-test.service"] = {
      content = unit_content,
      mode = "0644",
      on_change = { "systemctl daemon-reload" },
    },
  },
  systemd = {
    disable = { "archdevel-test.service" },
  },
}
