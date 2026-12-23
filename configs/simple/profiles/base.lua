return {
  packages = {
    pacman = {
      "base",
      -- Swap to "linux-lts" if you prefer the long-term support kernel.
      "linux",
      "linux-firmware",
      -- Bootloader (swap to your preferred bootloader, e.g. systemd-boot or limine).
      "grub",
      "efibootmgr",
      -- Filesystem utilities (swap/add e.g. e2fsprogs or xfsprogs to match your mounts).
      "btrfs-progs",
      "dosfstools",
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
