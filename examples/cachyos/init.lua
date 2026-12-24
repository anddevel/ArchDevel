local hardware_module = require("modules.hardware")
local boot_module = require("profiles.boot")
local base_profile = require("profiles.base")
local hyprland_profile = require("profiles.hyprland")

-- Detects CPU microarchitecture (znver4, v4, v3, x86-64) and vendor microcode.
-- Override on the environment with CACHYOS_CPU_TIER=znver4|v4|v3|x86-64.
local hardware_profile = hardware_module.build_config()

-- Auto-detects initramfs (dracut when /etc/dracut.conf.d exists, otherwise mkinitcpio).
-- Override on the environment with CACHYOS_INITRAMFS=mkinitcpio|dracut.
local boot_profile = boot_module.build_config()

-- Remove `hyprland_profile` below for a headless/boot-only CachyOS system.
return archdevel.merge(hardware_profile, boot_profile, base_profile, hyprland_profile, {
    -- Start in "additive" mode. Override on the CLI with `--mode strict` once ready.
    mode = "additive",

    -- Users are reconciled in order; the first declared user runs `as_user = true` backends.
    users = {
        {
            name = "cachy",
            groups = { "wheel" },
            shell = "/usr/bin/fish",
            create_home = true,
        },
    },

    -- Optional AUR helper backend template (uncomment packages below when ready).
    backends = {
        aur = {
            install_cmd = { "paru", "-S", "--needed", "--noconfirm", "--", "{pkgs}" },
            as_user = true,
            uses_pacman_db = true,
        },
    },

    packages = {
        extra = {
            aur = {
                -- "paru-bin",
            },
        },
    },

    files = {
        ["/etc/vconsole.conf"] = {
            content = "KEYMAP=us\nXKBLAYOUT=us\nXKBMODEL=pc105\n",
            mode = "0644",
        },
        -- Requires root to stat/diff because /etc/sudoers.d is mode 0750.
        -- Uncomment when running `sudo archdevel apply`.
        -- ["/etc/sudoers.d/10-wheel"] = {
        --     content = "%wheel ALL=(ALL:ALL) ALL\n",
        --     mode = "0440",
        --     validate_cmd = { "visudo", "-cf", "{path}" },
        -- },
    },
})
