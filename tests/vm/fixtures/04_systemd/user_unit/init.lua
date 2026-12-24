local user_unit_content = [[
[Unit]
Description=ArchDevel VM E2E user unit test

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo user-ran > %h/.adtest-user-systemd-ran'

[Install]
WantedBy=default.target
]]

return {
  mode = "additive",
  users = {
    {
      name = "adtest1",
      groups = { "wheel" },
      shell = "/bin/bash",
      create_home = true,
      files = {
        [".config/systemd/user/archdevel-user-test.service"] = {
          content = user_unit_content,
          mode = "0644",
          on_change = {
            "systemctl --machine=adtest1@.host --user daemon-reload",
          },
        },
      },
      systemd = {
        enable = { "archdevel-user-test.service" },
      },
    },
  },
}
