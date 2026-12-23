# Simple Headless Arch Linux Server (`configs/simple`)

Minimal vanilla Arch Linux headless/server configuration managed by `archdevel` in `additive` mode.

## What It Provisions

- **Base OS (`profiles/base.lua`):** `base`, `linux`, `linux-firmware`, `grub`, `efibootmgr`, `btrfs-progs`, `dosfstools`, `sudo`, and `networkmanager`; deploys standard `[core]`/`[extra]` `/etc/pacman.conf` and enables `NetworkManager.service` and `systemd-timesyncd.service`.
- **SSH (`profiles/ssh.lua`):** `openssh` and enables `sshd.service` with default settings (no firewall configured yet).
- **CLI Tools (`profiles/tools.lua`):** `bash-completion`, `git`, `curl`, `vim`, `tmux`, `htop`, and `rsync`.
- **Admin User (`init.lua`):** Creates `admin` with `/bin/bash`, home directory, groups `wheel` and `systemd-journal`, default Git config (`~/.config/git/config`), and password-prompted `wheel` sudo via `/etc/sudoers.d/10-wheel` (`0440`, validated before commit with `visudo -cf`).
- **Post-Apply Checks:** Sets `/etc/sudoers.d` permissions to `0750`.

## Usage

```bash
# Validate Lua config and inspect resolved summary
archdevel validate configs/simple

# Preview changes against the live system (read-only)
archdevel diff configs/simple

# Apply changes as root
sudo archdevel apply configs/simple
```

## Post-Apply First-Boot Step

`useradd` creates the `admin` account with a locked password. Before logging in or running `sudo` as `admin`, set a password:

```bash
sudo passwd admin
```

Optionally, add your SSH public key to `/home/admin/.ssh/authorized_keys` for key-based login.

## Optional: LTS Kernel

To use the long-term support kernel instead of the mainline kernel, replace `"linux"` with `"linux-lts"` in `profiles/base.lua`.
