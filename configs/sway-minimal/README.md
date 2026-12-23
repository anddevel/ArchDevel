# Minimal Sway + greetd Graphical Spin (`configs/sway-minimal`)

Minimal vanilla Arch Linux Wayland desktop configuration powered by **Sway**, **greetd** (`tuigreet`), **PipeWire**, and **foot**.

## What It Provisions

- **Base OS (`profiles/base.lua`):** `base`, `linux`, `linux-firmware`, `grub`, `efibootmgr`, `btrfs-progs`, `dosfstools`, `sudo`, `networkmanager`, `openssh`, `git`, `vim`, `polkit`, `xdg-user-dirs`, `xdg-utils`; deploys `/etc/pacman.conf` and enables `NetworkManager.service`, `systemd-timesyncd.service`, and `sshd.service`.
- **Audio (`profiles/audio.lua`):** `pipewire`, `pipewire-pulse`, `pipewire-alsa`, `wireplumber`, enabled system-wide via `systemd.global_user_enable` (works before any user logs in).
- **Sway Session (`profiles/sway.lua`):** `sway`, `swaybg`, `swaylock`, `swayidle`, `foot`, `wmenu`, `wl-clipboard`, `grim`, `slurp`, `mesa`, `ttf-dejavu`, and `xdg-desktop-portal*`.
- **Display Manager (`profiles/greetd.lua`):** `greetd` + `greetd-tuigreet`, `/etc/greetd/config.toml` launching `sway`, enabled via `systemd.enable_boot_only` so applying never hijacks your active session.
- **Admin User & Dotfiles (`init.lua`):** Creates `admin` (`wheel`, `video`, `audio`, `input`, `systemd-journal`), deploys `files/home/` recursively via `archdevel.dir_files`, validates `/etc/sudoers.d/10-wheel` with `visudo -cf` before commit, and fixes `/etc/sudoers.d` permissions (`0750`).

## Usage

```bash
# Validate Lua config and inspect summary
archdevel validate configs/sway-minimal

# Preview changes (read-only)
archdevel diff configs/sway-minimal

# Apply changes as root
sudo archdevel apply configs/sway-minimal

# Set a password for admin before logging in via greetd
sudo passwd admin
```

## Testing in a Local GUI VM

```bash
# Check available QEMU display backends (install qemu-desktop for GTK/SDL window)
./tests/vm/vm.sh check

# Boot a disposable VM with virtual GPU (defaults to 4096 MB RAM)
./tests/vm/vm.sh up --gui

# Build and sync archdevel + configs into the VM
./tests/vm/vm.sh sync

# Apply configs/sway-minimal, set admin password, and reboot into greetd
./tests/vm/vm.sh ssh
# Inside the VM:
archdevel apply /opt/archdevel-test/configs/sway-minimal
passwd admin
reboot
```

If `qemu-desktop` is not installed, `vm.sh up --gui` falls back to VNC on `127.0.0.1:59xx` (and prints the address). Run `sudo pacman -S qemu-desktop` if you prefer a native GTK/SDL window.
