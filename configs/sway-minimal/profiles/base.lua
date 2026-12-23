return {
  packages = {
    pacman = {
      "base",
      "linux",
      "linux-firmware",
      "sudo",
      "networkmanager",
      "openssh",
      "git",
      "vim",
      "polkit",
      "xdg-user-dirs",
      "xdg-utils",
    },
  },

  files = {
    ["/etc/pacman.conf"] = {
      source = "files/etc/pacman.conf",
      mode = "0644",
      on_change = { "pacman -Sy" },
    },
  },

  systemd = {
    enable = {
      "NetworkManager.service",
      "systemd-timesyncd.service",
      "sshd.service",
    },
  },
}
