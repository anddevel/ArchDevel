-- CachyOS flagship Wayland WM profile: Hyprland + Noctalia Shell + UWSM + greetd.
--
-- Note: `cachyos-hypr-noctalia` ships user dotfiles under /etc/skel/.config/{hypr,noctalia}.
-- Existing users upgrading from Noctalia v4 to v5 (or applying onto an existing home directory)
-- should refresh their dotfiles from /etc/skel/ or declare explicit overrides under `users[].files`.

local GREETD_CONFIG = {
    terminal = {
        vt = 1,
    },
    default_session = {
        command = "tuigreet --time --remember --remember-session --cmd 'uwsm start -e -D Hyprland start-hyprland'",
        user = "greeter",
    },
}

local HYPRLAND_PORTALS_CONFIG = {
    preferred = {
        default = "hyprland;gtk",
        ["org.freedesktop.impl.portal.FileChooser"] = "gtk",
    },
}

return {
    packages = {
        pacman = {
            -- Official CachyOS Hyprland + Noctalia preset (pulls hyprland, noctalia, uwsm,
            -- kitty, xdg-desktop-portal-hyprland, wl-clipboard, grim, slurp, hyprpicker,
            -- brightnessctl, ddcutil, adw-gtk-theme, qt6ct, nwg-look, fonts, etc.).
            "cachyos-hypr-noctalia",
            -- Fixes for missing or ambiguous defaults in cachyos-hypr-noctalia:
            -- 1. Polkit agent (omitted by cachyos-hypr-noctalia, breaks pkexec / GUI auth prompts).
            "hyprpolkitagent",
            -- 2. GTK portal backend (omitted, required for FileChooser/OpenURI without D-Bus timeouts).
            "xdg-desktop-portal-gtk",
            -- 3. Explicit org.freedesktop.secrets provider for deterministic unattended installs.
            "gnome-keyring",
            -- 4. Native Wayland Qt rendering and XDG helpers.
            "qt5-wayland",
            "qt6-wayland",
            "xdg-user-dirs",
            "xdg-utils",
            -- Complete PipeWire audio stack (not pulled in full by cachyos-hypr-noctalia).
            "pipewire",
            "pipewire-alsa",
            "pipewire-audio",
            "pipewire-pulse",
            "wireplumber",
            -- Login greeter.
            "greetd",
            "greetd-tuigreet",
        },
    },

    files = {
        ["/etc/greetd/config.toml"] = {
            mode = "0644",
            content = archdevel.to_toml(GREETD_CONFIG),
        },
        ["/etc/xdg/xdg-desktop-portal/hyprland-portals.conf"] = {
            mode = "0644",
            content = archdevel.to_ini(HYPRLAND_PORTALS_CONFIG),
        },
    },

    systemd = {
        enable = {
            "greetd.service",
        },
        global_user_enable = {
            "hyprpolkitagent.service",
        },
    },
}
