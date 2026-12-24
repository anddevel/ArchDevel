return {
    packages = {
        pacman = {
            "base",
            "base-devel",
            "cachyos-settings",
            "cachyos-hooks",
            "cachyos-rate-mirrors",
            "networkmanager",
            "sudo",
            "ufw",
            "fish",
            "cachyos-fish-config",
            "paru",
            "git",
            "curl",
        },
    },

    systemd = {
        enable = {
            "NetworkManager.service",
            "systemd-timesyncd.service",
            "systemd-resolved.service",
            "cachyos-rate-mirrors.timer",
            "ufw.service",
        },
    },
}
