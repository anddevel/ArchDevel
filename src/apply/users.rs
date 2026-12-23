use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::config::UserSpec;
use crate::diff::{UserChange, UserChangeKind};

const ROOT_USER_NAME: &str = "root";
const SUDO_USER_ENV_VAR: &str = "SUDO_USER";


pub fn check_user_removal_safety(target_username: &str, active_sudo_user: Option<&str>) -> Result<()> {
    if target_username == ROOT_USER_NAME {
        bail!("safety failsafe: refusing to remove `root` user");
    }
    if let Some(sudo_caller_name) = active_sudo_user {
        if !sudo_caller_name.is_empty() && sudo_caller_name == target_username {
            bail!(
                "safety failsafe: refusing to remove active sudo user `{target_username}` (SUDO_USER)"
            );
        }
    }
    Ok(())
}


pub fn apply_user_change(
    user_change: &UserChange,
    user_specification: Option<&UserSpec>,
) -> Result<()> {
    match &user_change.kind {
        UserChangeKind::Create => {
            let specification =
                user_specification.context("missing UserSpec for user creation")?;
            let mut useradd_command = Command::new("useradd");
            if specification.create_home {
                useradd_command.arg("-m");
            }
            if let Some(ref login_shell) = specification.shell {
                useradd_command.args(["-s", login_shell]);
            }
            if !specification.groups.is_empty() {
                useradd_command.args(["-G", &specification.groups.join(",")]);
            }
            useradd_command.arg(&specification.name);
            let exit_status = useradd_command
                .status()
                .with_context(|| format!("failed to create user `{}`", specification.name))?;
            if !exit_status.success() {
                bail!(
                    "useradd failed for `{}` with status {exit_status}",
                    specification.name
                );
            }
        }
        UserChangeKind::Update { add_groups, shell } => {
            let mut usermod_command = Command::new("usermod");
            if !add_groups.is_empty() {
                usermod_command.args(["-aG", &add_groups.join(",")]);
            }
            if let Some(ref new_login_shell) = shell {
                usermod_command.args(["-s", new_login_shell]);
            }
            usermod_command.arg(&user_change.name);
            let exit_status = usermod_command
                .status()
                .with_context(|| format!("failed to update user `{}`", user_change.name))?;
            if !exit_status.success() {
                bail!(
                    "usermod failed for `{}` with status {exit_status}",
                    user_change.name
                );
            }
        }
        UserChangeKind::Remove => {
            let active_sudo_user = std::env::var(SUDO_USER_ENV_VAR).ok();
            check_user_removal_safety(&user_change.name, active_sudo_user.as_deref())?;
            let exit_status = Command::new("userdel")
                .arg(&user_change.name)
                .status()
                .with_context(|| format!("failed to remove user `{}`", user_change.name))?;
            if !exit_status.success() {
                bail!(
                    "userdel failed for `{}` with status {exit_status}",
                    user_change.name
                );
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn refuses_removing_root_or_active_sudo_user() {
        assert!(check_user_removal_safety("root", None).is_err());
        assert!(check_user_removal_safety("alice", Some("alice")).is_err());
        assert!(check_user_removal_safety("bob", Some("alice")).is_ok());
    }
}
