return {
  packages = {
    pacman = {
      "base",
      "base-devel",
      "linux-cachyos",
      "linux-cachyos-headers",
      -- Bootloader (swap to your preferred bootloader, e.g. systemd-boot or limine).
      "grub",
      "efibootmgr",
      -- Filesystem utilities (swap/add e.g. e2fsprogs or xfsprogs to match your mounts).
      "btrfs-progs",
      "dosfstools",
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
