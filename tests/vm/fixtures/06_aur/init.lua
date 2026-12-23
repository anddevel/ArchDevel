return {
  mode = "additive",
  users = {
    {
      name = "adtest1",
      groups = { "wheel" },
      shell = "/bin/bash",
      create_home = true,
    },
    {
      name = "adtest2",
      groups = {},
      shell = "/bin/bash",
      create_home = true,
    },
  },
  packages = {
    aur = { "adtest-aur-pkg" },
  },
}
