use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::privilege::run_as_user_output;
use crate::config::{ReconcileMode, SystemConfig};
use crate::diff::pacman::{parse_pacman_info, strip_version_constraint, PacmanPackageInfo};
use crate::diff::{resolve_user_target, ExistingUser, ProbedPath, ServiceScope, SystemSnapshot};
use crate::state::State;

const PASSWD_FILE_PATH: &str = "/etc/passwd";
const GROUP_FILE_PATH: &str = "/etc/group";
const DEFAULT_HOME_ROOT: &str = "/home";
const SYSTEM_SERVICE_PREFIX: &str = "system:";
const GLOBAL_USER_SERVICE_PREFIX: &str = "global-user:";
const USER_SERVICE_PREFIX: &str = "user:";
const OFFLINE_ROOT_FLAG: &str = "--root=/";
const PERMISSION_BITS_MASK: u32 = 0o7777;

impl SystemSnapshot {
    pub fn probe(system_config: &SystemConfig, persisted_state: &State) -> Result<Self> {
        let pacman_local_db = probe_pacman_local_db()?;
        let mut pacman_installed = BTreeSet::new();
        let mut pacman_explicit = BTreeSet::new();
        for info in pacman_local_db.values() {
            pacman_installed.insert(info.name.clone());
            if info.explicit {
                pacman_explicit.insert(info.name.clone());
            }
        }
        let pacman_sync_db = if should_probe_sync_db(system_config, &pacman_local_db) {
            probe_pacman_sync_db()
        } else {
            BTreeMap::new()
        };
        let outdated_packages = probe_outdated_packages();
        let backend_packages = probe_backends(system_config)?;
        let users = probe_users();

        let system_enabled_units = probe_system_units(system_config, persisted_state);
        let global_user_enabled_units = probe_global_user_units(system_config, persisted_state);
        let user_enabled_units = probe_user_units(system_config, persisted_state, &users);

        let paths = probe_all_paths(system_config, persisted_state, &users);

        Ok(Self {
            pacman_installed,
            pacman_explicit,
            pacman_local_db,
            pacman_sync_db,
            outdated_packages,
            backend_packages,
            users,
            system_enabled_units,
            global_user_enabled_units,
            user_enabled_units,
            paths,
        })
    }
}


pub fn probe_pacman_local_db() -> Result<BTreeMap<String, PacmanPackageInfo>> {
    let command_output = Command::new("pacman")
        .env("LC_ALL", "C")
        .arg("-Qi")
        .output()
        .context("failed to run `pacman -Qi`")?;
    if !command_output.status.success() {
        let stderr_message = String::from_utf8_lossy(&command_output.stderr);
        bail!(
            "`pacman -Qi` failed with status {}: {}",
            command_output.status,
            stderr_message.trim()
        );
    }
    Ok(parse_pacman_info(&String::from_utf8_lossy(
        &command_output.stdout,
    )))
}


fn should_probe_sync_db(
    system_config: &SystemConfig,
    local_db: &BTreeMap<String, PacmanPackageInfo>,
) -> bool {
    if system_config.mode == ReconcileMode::Strict {
        return true;
    }
    for entry in &system_config.packages.pacman {
        if !local_db.contains_key(strip_version_constraint(entry)) {
            return true;
        }
    }
    for (backend_name, package_list) in &system_config.packages.extra {
        if system_config
            .backends
            .get(backend_name)
            .is_some_and(|backend| backend.uses_pacman_db && backend.list_cmd.is_empty())
        {
            for entry in package_list {
                if !local_db.contains_key(strip_version_constraint(entry)) {
                    return true;
                }
            }
        }
    }
    false
}


/// Best-effort probe of the pacman sync database (`pacman -Si`) for resolving package groups,
/// virtual providers, and transitive dependencies of packages not yet installed.
/// Returns an empty map if the sync database is unavailable (e.g. offline or not yet synced).
pub fn probe_pacman_sync_db() -> BTreeMap<String, PacmanPackageInfo> {
    let Ok(command_output) = Command::new("pacman")
        .env("LC_ALL", "C")
        .arg("-Si")
        .output()
    else {
        return BTreeMap::new();
    };
    if !command_output.status.success() {
        return BTreeMap::new();
    }
    parse_pacman_info(&String::from_utf8_lossy(&command_output.stdout))
}


/// Advisory check for packages that have newer versions in the sync DB.
/// Returns an empty list if `pacman -Qu` exits 1 (up to date) or cannot run.
pub fn probe_outdated_packages() -> Vec<String> {
    let Ok(command_output) = Command::new("pacman")
        .env("LC_ALL", "C")
        .arg("-Qu")
        .output()
    else {
        return Vec::new();
    };
    if !command_output.status.success() {
        return Vec::new();
    }

    let mut outdated_packages = Vec::new();
    for output_line in String::from_utf8_lossy(&command_output.stdout).lines() {
        let trimmed_line = output_line.trim();
        if !trimmed_line.is_empty() {
            outdated_packages.push(trimmed_line.to_string());
        }
    }
    outdated_packages
}


fn is_not_found_error(error: &anyhow::Error) -> bool {
    for error_cause in error.chain() {
        if let Some(io_error) = error_cause.downcast_ref::<std::io::Error>() {
            if io_error.kind() == std::io::ErrorKind::NotFound {
                return true;
            }
        }
    }
    false
}


fn probe_backends(
    system_config: &SystemConfig,
) -> Result<BTreeMap<String, BTreeSet<String>>> {
    let mut packages_by_backend = BTreeMap::new();

    for (backend_name, backend_specification) in &system_config.backends {
        if backend_specification.list_cmd.is_empty() {
            continue;
        }
        let program_name = &backend_specification.list_cmd[0];
        let program_arguments = &backend_specification.list_cmd[1..];

        let command_result = if backend_specification.as_user {
            match system_config.primary_user() {
                Some(target_username) => {
                    run_as_user_output(target_username, program_name, program_arguments)
                }
                None => continue,
            }
        } else {
            Command::new(program_name)
                .args(program_arguments)
                .output()
                .with_context(|| {
                    format!("failed to invoke backend `{backend_name}` list_cmd `{program_name}`")
                })
        };

        match command_result {
            Ok(command_output) if command_output.status.success() => {
                let mut backend_package_set = BTreeSet::new();
                for output_line in String::from_utf8_lossy(&command_output.stdout).lines() {
                    let package_name = output_line.trim();
                    if !package_name.is_empty() {
                        backend_package_set.insert(package_name.to_string());
                    }
                }
                packages_by_backend.insert(backend_name.clone(), backend_package_set);
            }
            Ok(command_output) => {
                let stderr_message = String::from_utf8_lossy(&command_output.stderr);
                if backend_specification.as_user
                    && stderr_message.contains("No such file or directory")
                {
                    eprintln!(
                        "warning: backend `{backend_name}` command `{program_name}` not found; treating as empty"
                    );
                    continue;
                }
                bail!(
                    "backend `{backend_name}` list_cmd `{program_name}` failed with status {}: {}",
                    command_output.status,
                    stderr_message.trim()
                );
            }
            Err(command_error) if is_not_found_error(&command_error) => {
                eprintln!(
                    "warning: backend `{backend_name}` command `{program_name}` not found; treating as empty"
                );
            }
            Err(command_error)
                if backend_specification.as_user
                    && command_error.to_string().contains("without root privileges") =>
            {
                eprintln!(
                    "warning: backend `{backend_name}` requires running as `{}` (re-run diff with sudo for exact results)",
                    system_config.primary_user().unwrap_or("<user>")
                );
            }
            Err(command_error) => return Err(command_error),
        }
    }

    Ok(packages_by_backend)
}


fn probe_users() -> BTreeMap<String, ExistingUser> {
    let mut supplementary_groups_by_user: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut group_name_by_gid: BTreeMap<String, String> = BTreeMap::new();

    if let Ok(group_file_contents) = fs::read_to_string(GROUP_FILE_PATH) {
        for group_line in group_file_contents.lines() {
            let group_fields: Vec<&str> = group_line.split(':').collect();
            if group_fields.len() < 4 {
                continue;
            }
            let group_name = group_fields[0];
            group_name_by_gid.insert(group_fields[2].to_string(), group_name.to_string());
            for member_name in group_fields[3].split(',') {
                let trimmed_member_name = member_name.trim();
                if !trimmed_member_name.is_empty() {
                    supplementary_groups_by_user
                        .entry(trimmed_member_name.to_string())
                        .or_default()
                        .insert(group_name.to_string());
                }
            }
        }
    }

    let mut discovered_users = BTreeMap::new();
    if let Ok(passwd_file_contents) = fs::read_to_string(PASSWD_FILE_PATH) {
        for passwd_line in passwd_file_contents.lines() {
            let passwd_fields: Vec<&str> = passwd_line.split(':').collect();
            if passwd_fields.len() < 7 {
                continue;
            }
            let username = passwd_fields[0].to_string();
            let mut user_groups = supplementary_groups_by_user
                .remove(&username)
                .unwrap_or_default();
            if let Some(primary_group_name) = group_name_by_gid.get(passwd_fields[3]) {
                user_groups.insert(primary_group_name.clone());
            }
            discovered_users.insert(
                username,
                ExistingUser {
                    home: PathBuf::from(passwd_fields[5]),
                    shell: passwd_fields[6].to_string(),
                    groups: user_groups,
                },
            );
        }
    }
    discovered_users
}


fn probe_system_units(
    system_config: &SystemConfig,
    persisted_state: &State,
) -> BTreeSet<String> {
    let mut units_to_check = BTreeSet::new();
    for unit_name in system_config
        .systemd
        .enable
        .iter()
        .chain(system_config.systemd.enable_boot_only.iter())
        .chain(system_config.systemd.disable.iter())
        .chain(system_config.systemd.disable_boot_only.iter())
    {
        units_to_check.insert(unit_name.clone());
    }
    for managed_service_key in &persisted_state.managed_services {
        if let Some(unit_name) = managed_service_key.strip_prefix(SYSTEM_SERVICE_PREFIX) {
            units_to_check.insert(unit_name.to_string());
        }
    }

    let mut enabled_units = BTreeSet::new();
    for unit_name in units_to_check {
        if is_unit_enabled(&unit_name, &ServiceScope::System) {
            enabled_units.insert(unit_name);
        }
    }
    enabled_units
}


fn probe_global_user_units(
    system_config: &SystemConfig,
    persisted_state: &State,
) -> BTreeSet<String> {
    let mut units_to_check = BTreeSet::new();
    for unit_name in system_config
        .systemd
        .global_user_enable
        .iter()
        .chain(system_config.systemd.global_user_disable.iter())
    {
        units_to_check.insert(unit_name.clone());
    }
    for managed_service_key in &persisted_state.managed_services {
        if let Some(unit_name) = managed_service_key.strip_prefix(GLOBAL_USER_SERVICE_PREFIX) {
            units_to_check.insert(unit_name.to_string());
        }
    }

    let mut enabled_units = BTreeSet::new();
    for unit_name in units_to_check {
        if is_unit_enabled(&unit_name, &ServiceScope::GlobalUser) {
            enabled_units.insert(unit_name);
        }
    }
    enabled_units
}


fn probe_user_units(
    system_config: &SystemConfig,
    persisted_state: &State,
    existing_users: &BTreeMap<String, ExistingUser>,
) -> BTreeMap<String, BTreeSet<String>> {
    let mut units_to_check_by_user: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for user_specification in &system_config.users {
        let user_unit_set = units_to_check_by_user
            .entry(user_specification.name.clone())
            .or_default();
        for unit_name in user_specification
            .systemd
            .enable
            .iter()
            .chain(user_specification.systemd.enable_boot_only.iter())
            .chain(user_specification.systemd.disable.iter())
            .chain(user_specification.systemd.disable_boot_only.iter())
        {
            user_unit_set.insert(unit_name.clone());
        }
    }
    for managed_service_key in &persisted_state.managed_services {
        if let Some(user_and_unit) = managed_service_key.strip_prefix(USER_SERVICE_PREFIX) {
            if let Some((username, unit_name)) = user_and_unit.split_once(':') {
                units_to_check_by_user
                    .entry(username.to_string())
                    .or_default()
                    .insert(unit_name.to_string());
            }
        }
    }

    let mut enabled_units_by_user = BTreeMap::new();
    for (username, unit_names) in units_to_check_by_user {
        let mut enabled_units = BTreeSet::new();
        if existing_users.contains_key(&username) {
            let service_scope = ServiceScope::User(username.clone());
            for unit_name in unit_names {
                if is_unit_enabled(&unit_name, &service_scope) {
                    enabled_units.insert(unit_name);
                }
            }
        }
        enabled_units_by_user.insert(username, enabled_units);
    }
    enabled_units_by_user
}


fn probe_all_paths(
    system_config: &SystemConfig,
    persisted_state: &State,
    existing_users: &BTreeMap<String, ExistingUser>,
) -> BTreeMap<PathBuf, ProbedPath> {
    let mut probed_paths = BTreeMap::new();

    for target_path_string in system_config.files.keys() {
        let target_path = PathBuf::from(target_path_string);
        probed_paths.insert(target_path.clone(), probe_path(&target_path));
    }

    for user_specification in &system_config.users {
        let user_home_directory = existing_users
            .get(&user_specification.name)
            .map(|existing_user| existing_user.home.clone())
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for relative_or_absolute_path in user_specification.files.keys() {
            let resolved_target_path =
                resolve_user_target(&user_home_directory, relative_or_absolute_path);
            probed_paths.insert(
                resolved_target_path.clone(),
                probe_path(&resolved_target_path),
            );
        }
    }

    for managed_file_string in &persisted_state.managed_files {
        let managed_file_path = PathBuf::from(managed_file_string);
        if !probed_paths.contains_key(&managed_file_path) {
            probed_paths.insert(managed_file_path.clone(), probe_path(&managed_file_path));
        }
    }

    probed_paths
}


fn probe_path(target_path: &Path) -> ProbedPath {
    let Ok(path_metadata) = fs::symlink_metadata(target_path) else {
        return ProbedPath::Missing;
    };

    if path_metadata.file_type().is_symlink() {
        match fs::read_link(target_path) {
            Ok(symlink_target) => ProbedPath::Symlink {
                target: symlink_target,
            },
            Err(_) => ProbedPath::Other,
        }
    } else if path_metadata.is_file() {
        match fs::read(target_path) {
            Ok(file_bytes) => ProbedPath::File {
                bytes: file_bytes,
                mode: path_metadata.permissions().mode() & PERMISSION_BITS_MASK,
            },
            Err(_) => ProbedPath::Other,
        }
    } else {
        ProbedPath::Other
    }
}


pub fn parse_unit_enabled_state(systemctl_stdout: &str) -> Option<bool> {
    let state_word = systemctl_stdout.lines().next()?.trim();
    match state_word {
        "enabled" | "enabled-runtime" | "linked" | "linked-runtime" => Some(true),
        "disabled" | "static" | "indirect" | "generated" | "masked" | "masked-runtime"
        | "not-found" | "alias" => Some(false),
        _ => None,
    }
}


fn is_unit_enabled(unit_name: &str, service_scope: &ServiceScope) -> bool {
    let command_output = match service_scope {
        ServiceScope::System => {
            if crate::apply::systemd::is_chroot_or_no_systemd() {
                Command::new("systemctl")
                    .args([OFFLINE_ROOT_FLAG, "is-enabled", unit_name])
                    .output()
                    .ok()
            } else {
                Command::new("systemctl")
                    .args(["is-enabled", unit_name])
                    .output()
                    .ok()
            }
        }
        ServiceScope::GlobalUser => Command::new("systemctl")
            .args(["--global", "is-enabled", unit_name])
            .output()
            .ok(),
        ServiceScope::User(username) => {
            // Passing --user --root=/ inspects unit files on disk directly, working even when the
            // user has no active D-Bus session.
            run_as_user_output(
                username,
                "systemctl",
                &[
                    "--user".to_string(),
                    OFFLINE_ROOT_FLAG.to_string(),
                    "is-enabled".to_string(),
                    unit_name.to_string(),
                ],
            )
            .ok()
            .or_else(|| {
                Command::new("systemctl")
                    .args([
                        &format!("--machine={username}@.host"),
                        "--user",
                        "is-enabled",
                        unit_name,
                    ])
                    .output()
                    .ok()
            })
        }
    };

    let Some(output) = command_output else {
        return false;
    };
    let stdout_text = String::from_utf8_lossy(&output.stdout);
    if let Some(enabled_state) = parse_unit_enabled_state(&stdout_text) {
        return enabled_state;
    }

    let stderr_text = String::from_utf8_lossy(&output.stderr);
    if stdout_text.trim().is_empty()
        && (stderr_text.contains("No such file")
            || stderr_text.contains("not-found")
            || stderr_text.contains("could not be found")
            || stderr_text.contains("Failed to connect to bus"))
    {
        return false;
    }
    output.status.success()
}


pub fn lookup_user_home(target_username: &str) -> Option<PathBuf> {
    let passwd_file_contents = fs::read_to_string(PASSWD_FILE_PATH).ok()?;
    for passwd_line in passwd_file_contents.lines() {
        let passwd_fields: Vec<&str> = passwd_line.split(':').collect();
        if passwd_fields.len() >= 7 && passwd_fields[0] == target_username {
            return Some(PathBuf::from(passwd_fields[5]));
        }
    }
    None
}


pub fn lookup_user_ids(target_username: &str) -> Option<(u32, u32)> {
    let passwd_file_contents = fs::read_to_string(PASSWD_FILE_PATH).ok()?;
    for passwd_line in passwd_file_contents.lines() {
        let passwd_fields: Vec<&str> = passwd_line.split(':').collect();
        if passwd_fields.len() >= 7 && passwd_fields[0] == target_username {
            let user_id = passwd_fields[2].parse::<u32>().ok()?;
            let primary_group_id = passwd_fields[3].parse::<u32>().ok()?;
            return Some((user_id, primary_group_id));
        }
    }
    None
}
