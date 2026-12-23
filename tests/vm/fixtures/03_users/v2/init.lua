return {
  mode = "additive",
  users = {
    {
      name = "adtest1",
      groups = { "wheel", "audio" },
      shell = "/bin/sh",
      create_home = true,
      files = {
        [".config/adtest/sub/app.conf"] = {
          content = "user-v2=true\n",
          mode = "0600",
          on_change = {
            "echo user_file_v2 >> /var/tmp/archdevel-user-hooks.log",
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
