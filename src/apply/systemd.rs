use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::privilege::run_as_user_status;
use crate::diff::{ServiceChange, ServiceScope};

const OFFLINE_ROOT_FLAG: &str = "--root=/";
const ROOT_DIRECTORY_PATH: &str = "/";
const PID1_ROOT_DIRECTORY_PATH: &str = "/proc/1/root";
const SYSTEMD_BOOTED_MARKER_PATH: &str = "/run/systemd/system";
const IN_BTRFS_TRANSACTION_ENV_VAR: &str = "ARCHDEVEL_IN_BTRFS_TRANSACTION";


pub fn in_btrfs_transaction() -> bool {
    std::env::var_os(IN_BTRFS_TRANSACTION_ENV_VAR).is_some_and(|env_value| env_value == "1")
}


fn is_different_root_identity(
    current_root_identity: (u64, u64),
    pid1_root_identity: (u64, u64),
) -> bool {
    current_root_identity != pid1_root_identity
}


pub fn is_running_in_chroot() -> bool {
    let Ok(current_root_metadata) = fs::metadata(ROOT_DIRECTORY_PATH) else {
        return false;
    };
    let Ok(pid1_root_metadata) = fs::metadata(PID1_ROOT_DIRECTORY_PATH) else {
        return false;
    };
    is_different_root_identity(
        (current_root_metadata.dev(), current_root_metadata.ino()),
        (pid1_root_metadata.dev(), pid1_root_metadata.ino()),
    )
}


pub fn is_chroot_or_no_systemd() -> bool {
    is_running_in_chroot() || !Path::new(SYSTEMD_BOOTED_MARKER_PATH).is_dir()
}


fn build_system_systemctl_arguments(
    systemctl_action: &str,
    unit_name: &str,
    should_apply_now: bool,
    use_offline_root: bool,
) -> Vec<String> {
    if use_offline_root {
        vec![
            OFFLINE_ROOT_FLAG.to_string(),
            systemctl_action.to_string(),
            unit_name.to_string(),
        ]
    } else if should_apply_now {
        vec![
            systemctl_action.to_string(),
            "--now".to_string(),
            unit_name.to_string(),
        ]
    } else {
        vec![systemctl_action.to_string(), unit_name.to_string()]
    }
}


fn build_busless_user_systemctl_arguments(
    systemctl_action: &str,
    unit_name: &str,
) -> Vec<String> {
    vec![
        "--user".to_string(),
        OFFLINE_ROOT_FLAG.to_string(),
        systemctl_action.to_string(),
        unit_name.to_string(),
    ]
}


pub fn apply_service(service_change: &ServiceChange, force_boot_only: bool) -> Result<()> {
    let systemctl_action = if service_change.enable {
        "enable"
    } else {
        "disable"
    };
    let detected_chroot_or_offline = is_chroot_or_no_systemd();
    let should_apply_now = service_change.now
        && !force_boot_only
        && !in_btrfs_transaction()
        && !detected_chroot_or_offline;
    let use_offline_root = detected_chroot_or_offline || in_btrfs_transaction();

    match &service_change.scope {
        ServiceScope::System => {
            let systemctl_arguments = build_system_systemctl_arguments(
                systemctl_action,
                &service_change.unit,
                should_apply_now,
                use_offline_root,
            );
            let exit_status = Command::new("systemctl")
                .args(&systemctl_arguments)
                .status()
                .with_context(|| {
                    format!(
                        "failed to run systemctl {systemctl_action} for {}",
                        service_change.unit
                    )
                })?;
            if !exit_status.success() {
                bail!(
                    "systemctl {} failed with status {exit_status}",
                    systemctl_arguments.join(" ")
                );
            }
        }
        ServiceScope::GlobalUser => {
            let exit_status = Command::new("systemctl")
                .args(["--global", systemctl_action, &service_change.unit])
                .status()
                .with_context(|| {
                    format!(
                        "failed to run systemctl --global {systemctl_action} for {}",
                        service_change.unit
                    )
                })?;
            if !exit_status.success() {
                bail!(
                    "systemctl --global {systemctl_action} {} failed with status {exit_status}",
                    service_change.unit
                );
            }
        }
        ServiceScope::User(target_username) => {
            if should_apply_now {
                let exit_status = Command::new("systemctl")
                    .args([
                        &format!("--machine={target_username}@.host"),
                        "--user",
                        systemctl_action,
                        "--now",
                        &service_change.unit,
                    ])
                    .status()
                    .with_context(|| {
                        format!(
                            "failed to run systemctl --user {systemctl_action} --now for {target_username}/{}",
                            service_change.unit
                        )
                    })?;
                if !exit_status.success() {
                    bail!(
                        "systemctl --machine={target_username}@.host --user {systemctl_action} --now {} failed with status {exit_status} (hint: if no login session is active, use `enable_boot_only` or top-level `global_user_enable`)",
                        service_change.unit
                    );
                }
            } else {
                // Passing --root=/ forces systemctl --user to manipulate unit symlinks directly on
                // disk without needing an active user D-Bus session.
                let systemctl_arguments = build_busless_user_systemctl_arguments(
                    systemctl_action,
                    &service_change.unit,
                );
                run_as_user_status(target_username, "systemctl", &systemctl_arguments)?;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn busless_user_systemctl_arguments_include_offline_root_flag() {
        assert_eq!(
            build_busless_user_systemctl_arguments("enable", "archdevel-nobus.service"),
            vec![
                "--user".to_string(),
                "--root=/".to_string(),
                "enable".to_string(),
                "archdevel-nobus.service".to_string(),
            ]
        );
        assert_eq!(
            build_busless_user_systemctl_arguments("disable", "archdevel-nobus.service"),
            vec![
                "--user".to_string(),
                "--root=/".to_string(),
                "disable".to_string(),
                "archdevel-nobus.service".to_string(),
            ]
        );
    }


    #[test]
    fn detects_chroot_root_identity_difference() {
        assert!(!is_different_root_identity((2049, 2), (2049, 2)));
        assert!(is_different_root_identity((2050, 2), (2049, 2)));
        assert!(is_different_root_identity((2049, 256), (2049, 2)));
    }


    #[test]
    fn builds_system_systemctl_arguments_for_live_boot_only_and_chroot() {
        assert_eq!(
            build_system_systemctl_arguments("enable", "sshd.service", true, false),
            vec![
                "enable".to_string(),
                "--now".to_string(),
                "sshd.service".to_string(),
            ]
        );
        assert_eq!(
            build_system_systemctl_arguments("enable", "greetd.service", false, false),
            vec!["enable".to_string(), "greetd.service".to_string()]
        );
        assert_eq!(
            build_system_systemctl_arguments("enable", "NetworkManager.service", false, true),
            vec![
                "--root=/".to_string(),
                "enable".to_string(),
                "NetworkManager.service".to_string(),
            ]
        );
    }
}
