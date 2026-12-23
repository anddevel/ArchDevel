return {
  packages = {
    pacman = {
      "base",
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
