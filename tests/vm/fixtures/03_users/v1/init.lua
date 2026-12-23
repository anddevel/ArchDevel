return {
  mode = "additive",
  users = {
    {
      name = "adtest1",
      groups = { "wheel" },
      shell = "/bin/bash",
      create_home = true,
      files = {
        [".config/adtest/sub/app.conf"] = {
          content = "user-v1=true\n",
          mode = "0600",
          on_change = {
            "echo user_file_v1 >> /var/tmp/archdevel-user-hooks.log",
          },
        },
        ["/home/adtest1/.adtest_abs"] = {
          content = "abs-path-ok\n",
          mode = "0644",
        },
      },
    },
    {
      name = "adtest2",
      groups = {},
      shell = "/bin/bash",
      create_home = true,
    },
  },
}
