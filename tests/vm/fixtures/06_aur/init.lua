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
  backends = {
    aur = {
      install_cmd = { "paru", "-S", "--needed", "--noconfirm", "--", "{pkgs}" },
      as_user = true,
      uses_pacman_db = true,
    },
  },
  packages = {
    extra = {
      aur = { "adtest-aur-pkg", "adtest-aur-pkg-two" },
    },
  },
}
