return {
  packages = {
    pacman = {
      "base",
      "base-devel",
      "linux-cachyos",
      "linux-cachyos-headers",
      "networkmanager",
      "fish",
      "git",
      "curl",
      "sudo",
      "paru",
    },
  },

  systemd = {
    enable = {
      "NetworkManager.service",
    },
    disable = {},
  },
}
