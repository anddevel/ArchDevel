return {
  packages = {
    pacman = {
      "openssh",
    },
  },

  systemd = {
    enable = {
      "sshd.service",
    },
  },
}
