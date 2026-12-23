return {
  packages = {
    pacman = {
      "base",
      -- Swap to "linux-lts" if you prefer the long-term support kernel.
      "linux",
      "linux-firmware",
      "sudo",
      "networkmanager",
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
    },
    disable = {},
  },
}
