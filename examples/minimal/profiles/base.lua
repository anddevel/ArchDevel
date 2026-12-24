return {
  packages = {
    pacman = {
      "base",
      "linux",
      "linux-firmware",
      "networkmanager",
      "git",
      "vim",
    },
  },

  systemd = {
    enable = {
      "NetworkManager.service",
    },
  },
}
