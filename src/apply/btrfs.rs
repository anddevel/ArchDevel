use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};

use crate::apply::lock::ApplyLock;
use crate::apply::ApplyOptions;
use crate::config::ReconcileMode;

pub const IN_TRANSACTION_ENV_VAR: &str = "ARCHDEVEL_IN_BTRFS_TRANSACTION";
const PROC_MOUNTS_PATH: &str = "/proc/mounts";
const TRANSACTION_LOCK_PATH: &str = "/run/archdevel-tx.lock";
const PACMAN_CACHE_DIRECTORY: &str = "/var/cache/pacman/pkg";
const CONTAINER_CONFIG_MOUNT_PATH: &str = "/var/tmp/archdevel-tx-config";
const CONTAINER_BINARY_STAGE_PATH: &str = "/var/tmp/archdevel-tx-bin";
const EXECUTABLE_BITS_MASK: u32 = 0o111;

struct SnapshotGuard {
    snapshot_path: PathBuf,
    cleanup_armed: bool,
}

impl SnapshotGuard {
    fn new(snapshot_path: PathBuf) -> Self {
        Self {
            snapshot_path,
            cleanup_armed: true,
        }
    }


    fn disarm(&mut self) {
        self.cleanup_armed = false;
    }
}

impl Drop for SnapshotGuard {
    fn drop(&mut self) {
        if self.cleanup_armed {
            eprintln!(
                "==> Discarding failed/incomplete Btrfs snapshot {}",
                self.snapshot_path.display()
            );
            let _ = Command::new("btrfs")
                .args(["subvolume", "delete"])
                .arg(&self.snapshot_path)
                .status();
        }
    }
}


pub fn in_btrfs_transaction() -> bool {
    std::env::var_os(IN_TRANSACTION_ENV_VAR).is_some_and(|env_value| env_value == "1")
}


pub fn is_root_btrfs(mounts_file_contents: &str) -> bool {
    for mount_line in mounts_file_contents.lines() {
        let mut mount_fields = mount_line.split_whitespace();
        let _device_path = mount_fields.next();
        let mount_point = mount_fields.next();
        let filesystem_type = mount_fields.next();
        if mount_point == Some("/") && filesystem_type == Some("btrfs") {
            return true;
        }
    }
    false
}


pub fn is_boot_separate_mount(mounts_file_contents: &str) -> bool {
    for mount_line in mounts_file_contents.lines() {
        let mut mount_fields = mount_line.split_whitespace();
        let _device_path = mount_fields.next();
        let mount_point = mount_fields.next();
        if matches!(mount_point, Some("/boot") | Some("/efi")) {
            return true;
        }
    }
    false
}


pub fn parse_subvolume_id(subvolume_show_output: &str) -> Option<u64> {
    for output_line in subvolume_show_output.lines() {
        let trimmed_line = output_line.trim();
        if let Some(subvolume_id_text) = trimmed_line.strip_prefix("Subvolume ID:") {
            return subvolume_id_text.trim().parse::<u64>().ok();
        }
    }
    None
}


fn find_in_path(binary_name: &str, path_env_value: Option<&std::ffi::OsStr>) -> bool {
    let Some(search_path_list) = path_env_value else {
        return false;
    };
    for search_directory in std::env::split_paths(search_path_list) {
        let candidate_binary_path = search_directory.join(binary_name);
        if let Ok(candidate_metadata) = fs::metadata(&candidate_binary_path) {
            if candidate_metadata.is_file()
                && (candidate_metadata.permissions().mode() & EXECUTABLE_BITS_MASK != 0)
            {
                return true;
            }
        }
    }
    false
}


fn ensure_binary_exists(binary_name: &str) -> Result<()> {
    if !find_in_path(binary_name, std::env::var_os("PATH").as_deref()) {
        bail!("--btrfs-transactional requires `{binary_name}` to be installed and in PATH");
    }
    Ok(())
}


pub fn run_in_btrfs_transaction(
    config_input_path: &Path,
    state_file_path: &Path,
    reconcile_mode: ReconcileMode,
    apply_options: &ApplyOptions,
) -> Result<()> {
    if in_btrfs_transaction() {
        bail!("refusing to nest --btrfs-transactional inside an active transaction");
    }

    let mounts_file_contents = fs::read_to_string(PROC_MOUNTS_PATH)
        .context("failed to read /proc/mounts to verify root filesystem")?;
    if !is_root_btrfs(&mounts_file_contents) {
        bail!(
            "--btrfs-transactional requires `/` to be mounted on a Btrfs filesystem (omit the flag for iterative live apply)"
        );
    }

    if is_boot_separate_mount(&mounts_file_contents) {
        eprintln!(
            "==> Warning: /boot (or /efi) is on a separate mountpoint and will NOT be snapshotted."
        );
        eprintln!(
            "    Kernel/initramfs updates inside the Btrfs snapshot won't be reflected on /boot automatically."
        );
    }

    ensure_binary_exists("btrfs")?;
    ensure_binary_exists("systemd-nspawn")?;

    // Acquire a host-only lock in /run (tmpfs, not snapshotted) so concurrent transactions cannot race.
    let _transaction_lock = ApplyLock::acquire(Path::new(TRANSACTION_LOCK_PATH))?;

    fs::create_dir_all(&apply_options.btrfs_snapshot_dir).with_context(|| {
        format!(
            "failed to create Btrfs snapshot directory {}",
            apply_options.btrfs_snapshot_dir.display()
        )
    })?;

    let unix_timestamp_seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let snapshot_directory_name = format!("tx-{unix_timestamp_seconds}-{}", std::process::id());
    let snapshot_path = apply_options
        .btrfs_snapshot_dir
        .join(snapshot_directory_name);

    println!(
        "==> Creating writable Btrfs snapshot at {}",
        snapshot_path.display()
    );
    let snapshot_exit_status = Command::new("btrfs")
        .args(["subvolume", "snapshot", "/"])
        .arg(&snapshot_path)
        .status()
        .context("failed to run `btrfs subvolume snapshot`")?;
    if !snapshot_exit_status.success() {
        bail!("btrfs subvolume snapshot failed with status {snapshot_exit_status}");
    }
    // Automatically delete snapshot on any early error before transaction completes.
    let mut snapshot_guard = SnapshotGuard::new(snapshot_path.clone());

    let canonical_config_path = fs::canonicalize(config_input_path).with_context(|| {
        format!(
            "failed to canonicalize config path {}",
            config_input_path.display()
        )
    })?;
    let (bind_source_directory, container_config_argument) = if canonical_config_path.is_dir() {
        (
            canonical_config_path,
            CONTAINER_CONFIG_MOUNT_PATH.to_string(),
        )
    } else {
        let config_parent_directory = canonical_config_path
            .parent()
            .context("config file has no parent directory")?
            .to_path_buf();
        let config_file_name = canonical_config_path
            .file_name()
            .context("config file has no file name")?
            .to_string_lossy()
            .into_owned();
        (
            config_parent_directory,
            format!("{CONTAINER_CONFIG_MOUNT_PATH}/{config_file_name}"),
        )
    };

    // Stage under /var/tmp (not /run, which systemd-nspawn replaces with a fresh tmpfs).
    let host_executable_path =
        std::env::current_exe().context("failed to locate current archdevel binary")?;
    let snapshot_temp_directory = snapshot_path.join("var/tmp");
    fs::create_dir_all(&snapshot_temp_directory).ok();
    let staged_binary_path = snapshot_temp_directory.join("archdevel-tx-bin");
    let config_mountpoint_path = snapshot_temp_directory.join("archdevel-tx-config");
    fs::create_dir_all(&config_mountpoint_path).ok();
    fs::copy(&host_executable_path, &staged_binary_path).with_context(|| {
        format!(
            "failed to copy {} into snapshot at {}",
            host_executable_path.display(),
            staged_binary_path.display()
        )
    })?;
    fs::set_permissions(&staged_binary_path, fs::Permissions::from_mode(0o755))
        .with_context(|| format!("failed to chmod {}", staged_binary_path.display()))?;

    let mut nspawn_command = Command::new("systemd-nspawn");
    nspawn_command
        .arg("-D")
        .arg(&snapshot_path)
        .args(["--as-pid2", "--register=no", "--console=pipe", "--quiet"])
        .arg(format!(
            "--bind-ro={}:{CONTAINER_CONFIG_MOUNT_PATH}",
            bind_source_directory.display()
        ));
    if Path::new(PACMAN_CACHE_DIRECTORY).is_dir() {
        nspawn_command.arg(format!(
            "--bind={PACMAN_CACHE_DIRECTORY}:{PACMAN_CACHE_DIRECTORY}"
        ));
    }
    nspawn_command
        .arg(format!("--setenv={IN_TRANSACTION_ENV_VAR}=1"))
        .arg(CONTAINER_BINARY_STAGE_PATH)
        .arg("apply")
        .arg(&container_config_argument)
        .arg("--skip")
        .arg("--mode")
        .arg(reconcile_mode.to_string())
        .arg("--state")
        .arg(state_file_path);
    if apply_options.offline {
        nspawn_command.arg("--offline");
    }
    if apply_options.boot_only {
        nspawn_command.arg("--boot-only");
    }

    println!(
        "==> Applying inside snapshot via systemd-nspawn ({})",
        snapshot_path.display()
    );
    let nspawn_status_result = nspawn_command
        .status()
        .context("failed to launch systemd-nspawn for transactional apply");
    let _ = fs::remove_file(&staged_binary_path);
    let _ = fs::remove_dir(&config_mountpoint_path);

    let nspawn_exit_status = nspawn_status_result?;
    if !nspawn_exit_status.success() {
        bail!(
            "transactional Btrfs apply failed (status {nspawn_exit_status}); live root was left untouched"
        );
    }
    snapshot_guard.disarm();

    let subvolume_show_output = Command::new("btrfs")
        .args(["subvolume", "show"])
        .arg(&snapshot_path)
        .output()
        .context("failed to inspect created Btrfs snapshot")?;
    if !subvolume_show_output.status.success() {
        bail!(
            "snapshot {} succeeded, but `btrfs subvolume show` failed",
            snapshot_path.display()
        );
    }
    let subvolume_show_text = String::from_utf8_lossy(&subvolume_show_output.stdout);
    let snapshot_subvolume_id = parse_subvolume_id(&subvolume_show_text).with_context(|| {
        format!(
            "could not parse Subvolume ID from `btrfs subvolume show {}`",
            snapshot_path.display()
        )
    })?;

    if apply_options.btrfs_no_switch {
        println!(
            "==> Transactional apply succeeded in {} (subvolume ID {snapshot_subvolume_id}).",
            snapshot_path.display()
        );
        println!("    Default subvolume unchanged (--btrfs-no-switch).");
        println!(
            "    To activate it manually: sudo btrfs subvolume set-default {snapshot_subvolume_id} /"
        );
        return Ok(());
    }

    let set_default_exit_status = Command::new("btrfs")
        .args([
            "subvolume",
            "set-default",
            &snapshot_subvolume_id.to_string(),
            "/",
        ])
        .status()
        .context("failed to run `btrfs subvolume set-default`")?;
    if !set_default_exit_status.success() {
        bail!(
            "btrfs subvolume set-default {snapshot_subvolume_id} / failed with status {set_default_exit_status}"
        );
    }

    println!(
        "==> Transactional apply succeeded! Default subvolume set to {snapshot_subvolume_id} ({}).",
        snapshot_path.display()
    );
    println!("    Reboot to activate the new snapshot.");
    println!("    Note: if your bootloader pins `rootflags=subvol=...`, update that boot entry.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn detects_btrfs_root_in_proc_mounts() {
        let btrfs_mounts_text = "\
proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0
/dev/nvme0n1p2 / btrfs rw,relatime,ssd,subvol=/@ 0 0
";
        assert!(is_root_btrfs(btrfs_mounts_text));

        let ext4_mounts_text = "\
/dev/vda1 / ext4 rw,relatime 0 0
";
        assert!(!is_root_btrfs(ext4_mounts_text));
    }


    #[test]
    fn parses_btrfs_subvolume_id() {
        let sample_show_output = "\
@snapshots/archdevel/tx-1700000000-42
\tName: \t\t\ttx-1700000000-42
\tUUID: \t\t\t11111111-2222-3333-4444-555555555555
\tSubvolume ID: \t\t279
\tGeneration: \t\t1024
";
        assert_eq!(parse_subvolume_id(sample_show_output), Some(279));
        assert_eq!(parse_subvolume_id("no id here\n"), None);
    }


    #[test]
    fn find_in_path_checks_executable_bit() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-path-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        let non_executable_file = temporary_directory.join("nope");
        fs::write(&non_executable_file, b"").unwrap();
        fs::set_permissions(&non_executable_file, fs::Permissions::from_mode(0o644)).unwrap();
        let executable_file = temporary_directory.join("yep");
        fs::write(&executable_file, b"").unwrap();
        fs::set_permissions(&executable_file, fs::Permissions::from_mode(0o755)).unwrap();

        let search_path_value = temporary_directory.as_os_str();
        assert!(!find_in_path("nope", Some(search_path_value)));
        assert!(find_in_path("yep", Some(search_path_value)));
        assert!(!find_in_path("missing", Some(search_path_value)));
        assert!(!find_in_path("yep", None));

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn detects_separate_boot_mount() {
        let mounts_with_boot =
            "/dev/nvme0n1p1 /boot vfat rw 0 0\n/dev/nvme0n1p2 / btrfs rw 0 0\n";
        let mounts_with_efi =
            "/dev/nvme0n1p1 /efi vfat rw 0 0\n/dev/nvme0n1p2 / btrfs rw 0 0\n";
        let unified_root_mounts = "/dev/vda2 / btrfs rw 0 0\n";
        assert!(is_boot_separate_mount(mounts_with_boot));
        assert!(is_boot_separate_mount(mounts_with_efi));
        assert!(!is_boot_separate_mount(unified_root_mounts));
    }
}
