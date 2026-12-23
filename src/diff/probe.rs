use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::privilege::run_as_user_output;
use crate::config::SystemConfig;
use crate::diff::pacman::{parse_pacman_info, PacmanPackageInfo};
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
        let backend_packages = probe_backends(system_config)?;
        let users = probe_users();
        let (system_enabled_units, global_user_enabled_units, user_enabled_units) =
            probe_all_units(system_config, persisted_state, &users);
        let paths = probe_all_paths(system_config, persisted_state, &users);
        Ok(Self {
            pacman_local_db,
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
        bail!("`pacman -Qi` failed with status {}: {}", command_output.status, String::from_utf8_lossy(&command_output.stderr).trim());
    }
    Ok(parse_pacman_info(&String::from_utf8_lossy(&command_output.stdout)))
}


fn is_not_found_error(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| cause.downcast_ref::<std::io::Error>().is_some_and(|io_error| io_error.kind() == std::io::ErrorKind::NotFound))
}


fn probe_backends(system_config: &SystemConfig) -> Result<BTreeMap<String, BTreeSet<String>>> {
    let mut packages_by_backend = BTreeMap::new();
    for (backend_name, backend_specification) in &system_config.backends {
        if backend_specification.list_cmd.is_empty() {
            continue;
        }
        let program_name = &backend_specification.list_cmd[0];
        let program_arguments = &backend_specification.list_cmd[1..];
        let command_result = if backend_specification.as_user {
            let Some(target_username) = system_config.primary_user() else { continue };
            run_as_user_output(target_username, program_name, program_arguments)
        } else {
            Command::new(program_name)
                .args(program_arguments)
                .output()
                .with_context(|| format!("failed to invoke backend `{backend_name}` list_cmd `{program_name}`"))
        };
        match command_result {
            Ok(command_output) if command_output.status.success() => {
                let installed: BTreeSet<String> = String::from_utf8_lossy(&command_output.stdout)
                    .lines()
                    .map(str::trim)
                    .filter(|line| !line.is_empty())
                    .map(str::to_string)
                    .collect();
                packages_by_backend.insert(backend_name.clone(), installed);
            }
            Ok(command_output) => {
                let stderr_message = String::from_utf8_lossy(&command_output.stderr);
                if backend_specification.as_user && stderr_message.contains("No such file or directory") {
                    eprintln!("warning: backend `{backend_name}` command `{program_name}` not found; treating as empty");
                    continue;
                }
                bail!("backend `{backend_name}` list_cmd `{program_name}` failed with status {}: {}", command_output.status, stderr_message.trim());
            }
            Err(error) if is_not_found_error(&error) => {
                eprintln!("warning: backend `{backend_name}` command `{program_name}` not found; treating as empty");
            }
            Err(error) if backend_specification.as_user && error.to_string().contains("without root privileges") => {
                eprintln!("warning: backend `{backend_name}` requires running as `{}` (re-run diff with sudo for exact results)", system_config.primary_user().unwrap_or("<user>"));
            }
            Err(error) => return Err(error),
        }
    }
    Ok(packages_by_backend)
}


fn probe_users() -> BTreeMap<String, ExistingUser> {
    let mut supplementary_groups_by_user: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut group_name_by_gid: BTreeMap<String, String> = BTreeMap::new();
    if let Ok(group_contents) = fs::read_to_string(GROUP_FILE_PATH) {
        for group_line in group_contents.lines() {
            let fields: Vec<&str> = group_line.split(':').collect();
            if fields.len() < 4 {
                continue;
            }
            group_name_by_gid.insert(fields[2].to_string(), fields[0].to_string());
            for member_name in fields[3].split(',').map(str::trim).filter(|name| !name.is_empty()) {
                supplementary_groups_by_user.entry(member_name.to_string()).or_default().insert(fields[0].to_string());
            }
        }
    }

    let mut discovered_users = BTreeMap::new();
    if let Ok(passwd_contents) = fs::read_to_string(PASSWD_FILE_PATH) {
        for passwd_line in passwd_contents.lines() {
            let fields: Vec<&str> = passwd_line.split(':').collect();
            if fields.len() < 7 {
                continue;
            }
            let username = fields[0].to_string();
            let mut groups = supplementary_groups_by_user.remove(&username).unwrap_or_default();
            if let Some(primary_group) = group_name_by_gid.get(fields[3]) {
                groups.insert(primary_group.clone());
            }
            discovered_users.insert(username, ExistingUser { home: PathBuf::from(fields[5]), shell: fields[6].to_string(), groups });
        }
    }
    discovered_users
}


fn filter_enabled_units(unit_names: BTreeSet<String>, service_scope: &ServiceScope) -> BTreeSet<String> {
    unit_names.into_iter().filter(|unit_name| is_unit_enabled(unit_name, service_scope)).collect()
}


fn probe_all_units(
    system_config: &SystemConfig,
    persisted_state: &State,
    existing_users: &BTreeMap<String, ExistingUser>,
) -> (BTreeSet<String>, BTreeSet<String>, BTreeMap<String, BTreeSet<String>>) {
    let mut system_units: BTreeSet<String> = system_config.systemd.enable.iter()
        .chain(&system_config.systemd.enable_boot_only)
        .chain(&system_config.systemd.disable)
        .chain(&system_config.systemd.disable_boot_only)
        .cloned()
        .collect();
    let mut global_user_units: BTreeSet<String> = system_config.systemd.global_user_enable.iter()
        .chain(&system_config.systemd.global_user_disable)
        .cloned()
        .collect();
    let mut user_units_map: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for user_specification in &system_config.users {
        user_units_map.entry(user_specification.name.clone()).or_default().extend(
            user_specification.systemd.enable.iter()
                .chain(&user_specification.systemd.enable_boot_only)
                .chain(&user_specification.systemd.disable)
                .chain(&user_specification.systemd.disable_boot_only)
                .cloned(),
        );
    }
    for managed_key in &persisted_state.managed_services {
        if let Some(unit_name) = managed_key.strip_prefix(SYSTEM_SERVICE_PREFIX) {
            system_units.insert(unit_name.to_string());
        } else if let Some(unit_name) = managed_key.strip_prefix(GLOBAL_USER_SERVICE_PREFIX) {
            global_user_units.insert(unit_name.to_string());
        } else if let Some((username, unit_name)) = managed_key.strip_prefix(USER_SERVICE_PREFIX).and_then(|rest| rest.split_once(':')) {
            user_units_map.entry(username.to_string()).or_default().insert(unit_name.to_string());
        }
    }

    let enabled_user_units = user_units_map
        .into_iter()
        .map(|(username, unit_names)| {
            let enabled = if existing_users.contains_key(&username) {
                filter_enabled_units(unit_names, &ServiceScope::User(username.clone()))
            } else {
                BTreeSet::new()
            };
            (username, enabled)
        })
        .collect();
    (
        filter_enabled_units(system_units, &ServiceScope::System),
        filter_enabled_units(global_user_units, &ServiceScope::GlobalUser),
        enabled_user_units,
    )
}


fn probe_all_paths(
    system_config: &SystemConfig,
    persisted_state: &State,
    existing_users: &BTreeMap<String, ExistingUser>,
) -> BTreeMap<PathBuf, ProbedPath> {
    let mut probed_paths = BTreeMap::new();
    for target_path_string in system_config.files.keys().chain(&persisted_state.managed_files) {
        let target_path = PathBuf::from(target_path_string);
        probed_paths.entry(target_path.clone()).or_insert_with(|| probe_path(&target_path));
    }
    for user_specification in &system_config.users {
        let home_directory = existing_users
            .get(&user_specification.name)
            .map(|user| user.home.clone())
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for raw_target in user_specification.files.keys() {
            let resolved_target = resolve_user_target(&home_directory, raw_target);
            probed_paths.insert(resolved_target.clone(), probe_path(&resolved_target));
        }
    }
    probed_paths
}


fn probe_path(target_path: &Path) -> ProbedPath {
    let Ok(metadata) = fs::symlink_metadata(target_path) else {
        return ProbedPath::Missing;
    };
    if metadata.file_type().is_symlink() {
        fs::read_link(target_path).map_or(ProbedPath::Other, |target| ProbedPath::Symlink { target })
    } else if metadata.is_file() {
        fs::read(target_path).map_or(ProbedPath::Other, |bytes| ProbedPath::File {
            bytes,
            mode: metadata.permissions().mode() & PERMISSION_BITS_MASK,
        })
    } else {
        ProbedPath::Other
    }
}


pub fn parse_unit_enabled_state(systemctl_stdout: &str) -> Option<bool> {
    match systemctl_stdout.lines().next()?.trim() {
        "enabled" | "enabled-runtime" | "linked" | "linked-runtime" => Some(true),
        "disabled" | "static" | "indirect" | "generated" | "masked" | "masked-runtime"
        | "not-found" | "alias" => Some(false),
        _ => None,
    }
}


fn is_unit_enabled(unit_name: &str, service_scope: &ServiceScope) -> bool {
    let command_output = match service_scope {
        ServiceScope::System => {
            let arguments: &[&str] = if crate::apply::systemd::is_chroot_or_no_systemd() {
                &[OFFLINE_ROOT_FLAG, "is-enabled", unit_name]
            } else {
                &["is-enabled", unit_name]
            };
            Command::new("systemctl").args(arguments).output().ok()
        }
        ServiceScope::GlobalUser => Command::new("systemctl").args(["--global", "is-enabled", unit_name]).output().ok(),
        ServiceScope::User(username) => {
            // Passing --user --root=/ inspects unit files on disk without needing a D-Bus session.
            run_as_user_output(username, "systemctl", &["--user".into(), OFFLINE_ROOT_FLAG.into(), "is-enabled".into(), unit_name.into()])
                .ok()
                .or_else(|| Command::new("systemctl").args([&format!("--machine={username}@.host"), "--user", "is-enabled", unit_name]).output().ok())
        }
    };
    let Some(output) = command_output else { return false };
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


fn find_passwd_line_fields(target_username: &str) -> Option<(Option<u32>, Option<u32>, PathBuf)> {
    let passwd_contents = fs::read_to_string(PASSWD_FILE_PATH).ok()?;
    for passwd_line in passwd_contents.lines() {
        let fields: Vec<&str> = passwd_line.split(':').collect();
        if fields.len() >= 7 && fields[0] == target_username {
            return Some((fields[2].parse().ok(), fields[3].parse().ok(), PathBuf::from(fields[5])));
        }
    }
    None
}


pub fn lookup_user_home(target_username: &str) -> Option<PathBuf> {
    Some(find_passwd_line_fields(target_username)?.2)
}


pub fn lookup_user_ids(target_username: &str) -> Option<(u32, u32)> {
    let (user_id, group_id, _home) = find_passwd_line_fields(target_username)?;
    Some((user_id?, group_id?))
}
