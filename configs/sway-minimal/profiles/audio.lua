return {
  packages = {
    pacman = {
      "pipewire",
      "pipewire-pulse",
      "pipewire-alsa",
      "wireplumber",
    },
  },

  systemd = {
    global_user_enable = {
      "pipewire.service",
      "pipewire-pulse.service",
      "wireplumber.service",
    },
  },
}
