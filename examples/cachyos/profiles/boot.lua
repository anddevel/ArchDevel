local boot_module = {}

local INITRAMFS_MKINITCPIO = "mkinitcpio"
local INITRAMFS_DRACUT = "dracut"
local INITRAMFS_ENV_VAR = "CACHYOS_INITRAMFS"
local DRACUT_CONF_DIR = "/etc/dracut.conf.d"

local VALID_INITRAMFS = {
    mkinitcpio = true,
    dracut = true,
}

local LIMINE_SNAPPER_SYNC_CONF = [[
# Managed by archdevel (examples/cachyos)
# Preserves CachyOS defaults for limine-snapper-sync.
TARGET_OS_NAME="CachyOS"
LIMIT_USAGE_PERCENT=85
MAX_SNAPSHOT_ENTRIES=auto
EXCLUDE_SNAPSHOT_ENTRIES="Windows*, windows*"
RESTORE_METHOD=replace
SNAPSHOT_FORMAT_CHOICE=2
]]

local MKINITCPIO_OVERLAY_CONF = [[
# Managed by archdevel (examples/cachyos)
# Enables writable overlayfs when booting read-only Btrfs snapshots from Limine.
# Switch to `btrfs-overlayfs` if your mkinitcpio.conf uses legacy busybox `udev` hooks.
HOOKS+=(sd-btrfs-overlayfs)
]]

local DRACUT_CACHYOS_CONF = [[
hostonly="yes"
hostonly_cmdline="no"

compress="zstd"

add_dracutmodules+=" tpm2-tss systemd btrfs "

omit_dracutmodules+=" network cifs nfs nbd iscsi fcoe multipath mdraid dmraid "
]]


function boot_module.detect_initramfs(options_table)
    local probe_options = options_table or {}
    local explicit_initramfs = probe_options.initramfs
    if explicit_initramfs == nil or explicit_initramfs == "" then
        local environment_initramfs = os.getenv(INITRAMFS_ENV_VAR)
        if environment_initramfs ~= nil and environment_initramfs ~= "" then
            explicit_initramfs = environment_initramfs
        end
    end

    if explicit_initramfs ~= nil and explicit_initramfs ~= "" then
        if not VALID_INITRAMFS[explicit_initramfs] then
            error(
                "invalid CachyOS initramfs '" .. tostring(explicit_initramfs)
                .. "' (expected one of: mkinitcpio, dracut)"
            )
        end
        return explicit_initramfs
    end

    local dracut_dir_exists = probe_options.dracut_dir_exists
    if dracut_dir_exists == nil then
        dracut_dir_exists = core ~= nil
            and type(core.stat) == "function"
            and core.stat(DRACUT_CONF_DIR) ~= nil
    end

    if dracut_dir_exists then
        return INITRAMFS_DRACUT
    end
    return INITRAMFS_MKINITCPIO
end


function boot_module.build_config(options_table)
    local initramfs_mode = boot_module.detect_initramfs(options_table)
    local pacman_packages = {
        -- Kernel and firmware (CachyOS default).
        "linux-cachyos",
        "linux-cachyos-headers",
        "linux-firmware",
        -- Bootloader.
        "limine",
        "efibootmgr",
        -- Btrfs and Snapper snapshot booting.
        "btrfs-progs",
        "dosfstools",
        "snapper",
        "cachyos-snapper-support",
        "limine-snapper-sync",
    }
    local extra_packages = {}
    local managed_files = {
        ["/etc/limine-snapper-sync.conf"] = {
            mode = "0644",
            content = LIMINE_SNAPPER_SYNC_CONF,
        },
    }

    if initramfs_mode == INITRAMFS_DRACUT then
        table.insert(pacman_packages, "dracut")
        -- AUR package providing limine-entry-tool and 91btrfs-snapshot-overlay dracut module.
        extra_packages.aur = { "limine-dracut-support" }
        managed_files["/etc/dracut.conf.d/10-cachyos.conf"] = {
            mode = "0644",
            content = DRACUT_CACHYOS_CONF,
            on_change = { "limine-update" },
        }
    else
        table.insert(pacman_packages, "limine-mkinitcpio-hook")
        table.insert(pacman_packages, "mkinitcpio")
        managed_files["/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf"] = {
            mode = "0644",
            content = MKINITCPIO_OVERLAY_CONF,
            on_change = { "mkinitcpio -P" },
        }
    end

    return {
        packages = {
            pacman = pacman_packages,
            extra = extra_packages,
        },

        files = managed_files,

        systemd = {
            enable = {
                "limine-snapper-sync.service",
                "snapper-cleanup.timer",
                "fstrim.timer",
            },
        },
    }
end


return boot_module
