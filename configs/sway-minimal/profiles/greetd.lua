return {
  packages = {
    pacman = {
      "greetd",
      "greetd-tuigreet",
    },
  },

  files = {
    ["/etc/greetd/config.toml"] = {
      source = "files/etc/greetd/config.toml",
      mode = "0644",
    },
  },

  -- Enable for next boot only so applying never disrupts the active TTY/session.
  systemd = {
    enable_boot_only = {
      "greetd.service",
    },
  },
}
