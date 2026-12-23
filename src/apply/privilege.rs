use std::fs;
use std::process::{Command, Output};

use anyhow::{bail, Context, Result};

const PROC_SELF_STATUS_PATH: &str = "/proc/self/status";
const STRIPPED_USER_ENV_VARS: &[&str] = &[
    "XDG_RUNTIME_DIR",
    "DBUS_SESSION_BUS_ADDRESS",
    "XDG_CONFIG_HOME",
    "XDG_CACHE_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
];


/// Return the process's effective UID from `/proc/self/status` (no libc crate required).
pub fn effective_uid() -> Option<u32> {
    let status_content = fs::read_to_string(PROC_SELF_STATUS_PATH).ok()?;
    let uid_fields = status_content.lines().find_map(|line| line.strip_prefix("Uid:"))?;
    uid_fields.split_whitespace().nth(1)?.parse::<u32>().ok()
}


/// Verify effective UID is 0 using `/proc/self/status` (no libc crate required).
pub fn ensure_root() -> Result<()> {
    match effective_uid() {
        Some(0) => Ok(()),
        Some(_) => bail!("archdevel apply must be run as root (effective UID is not 0)"),
        None => bail!("could not determine effective UID from /proc/self/status"),
    }
}


fn is_already_user(target_username: &str) -> bool {
    let Some(current_uid) = effective_uid() else { return false };
    crate::diff::lookup_user_ids(target_username).is_some_and(|(target_uid, _gid)| target_uid == current_uid)
}


fn build_runuser_command(target_username: &str, program_name: &str, program_arguments: &[String]) -> Command {
    let mut runuser_command = Command::new("runuser");
    runuser_command.args(["-u", target_username, "--", program_name]).args(program_arguments);
    for environment_variable in STRIPPED_USER_ENV_VARS {
        runuser_command.env_remove(environment_variable);
    }
    runuser_command.env("USER", target_username).env("LOGNAME", target_username);
    if let Some(home_directory) = crate::diff::lookup_user_home(target_username) {
        runuser_command.env("HOME", home_directory);
    }
    runuser_command
}


fn build_target_user_command(target_username: &str, program_name: &str, program_arguments: &[String]) -> Result<Command> {
    if is_already_user(target_username) {
        let mut direct_command = Command::new(program_name);
        direct_command.args(program_arguments);
        Ok(direct_command)
    } else if effective_uid() == Some(0) {
        Ok(build_runuser_command(target_username, program_name, program_arguments))
    } else {
        bail!("cannot run `{program_name}` as user `{target_username}` without root privileges");
    }
}


/// Run a command as a non-root user using `runuser` (or directly if already that user).
pub fn run_as_user_status(target_username: &str, program_name: &str, program_arguments: &[String]) -> Result<()> {
    let exit_status = build_target_user_command(target_username, program_name, program_arguments)?
        .status()
        .with_context(|| format!("failed to invoke `{program_name}` as user `{target_username}`"))?;
    if !exit_status.success() {
        bail!("command `{program_name}` failed as user `{target_username}` with status {exit_status}");
    }
    Ok(())
}


/// Run a command as a non-root user using `runuser` (or directly if already that user), capturing output.
pub fn run_as_user_output(target_username: &str, program_name: &str, program_arguments: &[String]) -> Result<Output> {
    build_target_user_command(target_username, program_name, program_arguments)?
        .output()
        .with_context(|| format!("failed to invoke `{program_name}` as user `{target_username}`"))
}


/// Run a command as root via `sh -c`.
pub fn run_shell_hook(shell_command: &str) -> Result<()> {
    let exit_status = Command::new("sh")
        .args(["-c", shell_command])
        .status()
        .with_context(|| format!("failed to run hook `{shell_command}`"))?;
    if !exit_status.success() {
        bail!("hook `{shell_command}` exited with status {exit_status}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn runuser_command_strips_root_session_env_vars() {
        let built_command = build_runuser_command("alice", "systemctl", &["--user".into(), "is-enabled".into()]);
        let env_entries: Vec<_> = built_command.get_envs().collect();
        for stripped_var in STRIPPED_USER_ENV_VARS {
            assert!(env_entries.iter().any(|(key, value)| *key == std::ffi::OsStr::new(stripped_var) && value.is_none()));
        }
        assert!(env_entries.iter().any(|(key, value)| *key == std::ffi::OsStr::new("USER") && *value == Some(std::ffi::OsStr::new("alice"))));
    }
}
