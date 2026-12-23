use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::btrfs::in_btrfs_transaction;
use crate::apply::privilege::run_as_user_status;
use crate::diff::{ServiceChange, ServiceScope};

const OFFLINE_ROOT_FLAG: &str = "--root=/";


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


pub fn apply_service(service_change: &ServiceChange) -> Result<()> {
    let systemctl_action = if service_change.enable {
        "enable"
    } else {
        "disable"
    };
    let should_apply_now = service_change.now && !in_btrfs_transaction();

    match &service_change.scope {
        ServiceScope::System => {
            let mut systemctl_command = Command::new("systemctl");
            systemctl_command.arg(systemctl_action);
            if should_apply_now {
                systemctl_command.arg("--now");
            }
            systemctl_command.arg(&service_change.unit);
            let exit_status = systemctl_command.status().with_context(|| {
                format!(
                    "failed to run systemctl {systemctl_action} for {}",
                    service_change.unit
                )
            })?;
            if !exit_status.success() {
                let now_flag_label = if should_apply_now { " --now" } else { "" };
                bail!(
                    "systemctl {systemctl_action}{now_flag_label} {} failed with status {exit_status}",
                    service_change.unit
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
}
