use std::collections::BTreeSet;
use std::path::PathBuf;

use crate::config::{FileSpec, ReconcileMode, SystemConfig, UserSpec};
use crate::diff::pacman;
use crate::diff::{
    desired_file_bytes, resolve_user_target, DiffPlan, FileChange, FileChangeKind, ProbedPath,
    ServiceChange, ServiceScope, SystemSnapshot, UserChange, UserChangeKind,
};
use crate::state::State;

const DEFAULT_HOME_ROOT: &str = "/home";
const SYSTEM_SERVICE_PREFIX: &str = "system:";
const GLOBAL_USER_SERVICE_PREFIX: &str = "global-user:";
const USER_SERVICE_PREFIX: &str = "user:";


fn diff_user(user_specification: &UserSpec, system_snapshot: &SystemSnapshot) -> Option<UserChange> {
    let Some(existing_user) = system_snapshot.users.get(&user_specification.name) else {
        return Some(UserChange { name: user_specification.name.clone(), kind: UserChangeKind::Create });
    };
    let add_groups: Vec<String> = user_specification
        .groups
        .iter()
        .filter(|group| !existing_user.groups.contains(*group))
        .cloned()
        .collect();
    let shell = user_specification
        .shell
        .as_ref()
        .filter(|desired| *desired != &existing_user.shell)
        .cloned();
    if add_groups.is_empty() && shell.is_none() {
        None
    } else {
        Some(UserChange { name: user_specification.name.clone(), kind: UserChangeKind::Update { add_groups, shell } })
    }
}


fn diff_file(
    target_path: PathBuf,
    owner: Option<String>,
    file_specification: &FileSpec,
    system_snapshot: &SystemSnapshot,
) -> Option<FileChange> {
    let existing_entry = system_snapshot.paths.get(&target_path).unwrap_or(&ProbedPath::Missing);
    if let Some(ref wanted_target) = file_specification.symlink {
        return match existing_entry {
            ProbedPath::Symlink { target } if target == wanted_target => None,
            ProbedPath::Symlink { target } => Some(FileChange { path: target_path, owner, kind: FileChangeKind::Symlink { old: Some(target.clone()), new: wanted_target.clone() } }),
            _ => Some(FileChange { path: target_path, owner, kind: FileChangeKind::Symlink { old: None, new: wanted_target.clone() } }),
        };
    }

    let desired_bytes = desired_file_bytes(file_specification).unwrap_or_default();
    match existing_entry {
        ProbedPath::Missing | ProbedPath::Other => Some(FileChange { path: target_path, owner, kind: FileChangeKind::Create }),
        ProbedPath::Symlink { target } => Some(FileChange {
            path: target_path,
            owner,
            kind: FileChangeKind::Update { old: format!("<symlink -> {}>", target.display()).into_bytes(), new: desired_bytes },
        }),
        ProbedPath::File { bytes, .. } if bytes != &desired_bytes => Some(FileChange {
            path: target_path,
            owner,
            kind: FileChangeKind::Update { old: bytes.clone(), new: desired_bytes },
        }),
        ProbedPath::File { mode, .. } => file_specification
            .mode
            .as_deref()
            .and_then(|text| u32::from_str_radix(text, 8).ok())
            .filter(|desired_mode| desired_mode != mode)
            .map(|desired_mode| FileChange { path: target_path, owner, kind: FileChangeKind::Chmod { old: *mode, new: desired_mode } }),
    }
}


pub fn compute_plan(system_config: &SystemConfig, persisted_state: &State, system_snapshot: &SystemSnapshot) -> DiffPlan {
    let mut diff_plan = DiffPlan { mode: system_config.mode, ..Default::default() };
    plan_users(system_config, persisted_state, system_snapshot, &mut diff_plan);
    pacman::plan_packages(system_config, system_snapshot, &mut diff_plan);
    plan_files(system_config, persisted_state, system_snapshot, &mut diff_plan);
    plan_services(system_config, persisted_state, system_snapshot, &mut diff_plan);
    diff_plan.post_apply_hooks = system_config.hooks.post_apply.clone();
    diff_plan
}


fn plan_users(system_config: &SystemConfig, persisted_state: &State, system_snapshot: &SystemSnapshot, diff_plan: &mut DiffPlan) {
    let mut declared_usernames = BTreeSet::new();
    for user_specification in &system_config.users {
        declared_usernames.insert(user_specification.name.as_str());
        if let Some(user_change) = diff_user(user_specification, system_snapshot) {
            diff_plan.users.push(user_change);
        }
    }
    if system_config.mode == ReconcileMode::Strict {
        for managed_username in &persisted_state.managed_users {
            if !declared_usernames.contains(managed_username.as_str()) && system_snapshot.users.contains_key(managed_username) {
                diff_plan.users.push(UserChange { name: managed_username.clone(), kind: UserChangeKind::Remove });
            }
        }
    }
}


fn plan_files(system_config: &SystemConfig, persisted_state: &State, system_snapshot: &SystemSnapshot, diff_plan: &mut DiffPlan) {
    let mut declared_file_paths = BTreeSet::new();
    let mut push_file = |target_path: PathBuf, owner: Option<String>, spec: &FileSpec| {
        declared_file_paths.insert(target_path.to_string_lossy().into_owned());
        if let Some(file_change) = diff_file(target_path, owner, spec, system_snapshot) {
            diff_plan.on_change_hooks.extend(spec.on_change.iter().cloned());
            diff_plan.files.push(file_change);
        }
    };

    for (target_path_string, file_specification) in &system_config.files {
        push_file(PathBuf::from(target_path_string), None, file_specification);
    }
    for user_specification in &system_config.users {
        let home_directory = system_snapshot
            .users
            .get(&user_specification.name)
            .map(|user| user.home.clone())
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for (raw_target, file_specification) in &user_specification.files {
            push_file(resolve_user_target(&home_directory, raw_target), Some(user_specification.name.clone()), file_specification);
        }
    }
    if system_config.mode == ReconcileMode::Strict {
        for managed_file_string in &persisted_state.managed_files {
            let managed_path = PathBuf::from(managed_file_string);
            if !declared_file_paths.contains(managed_file_string) && system_snapshot.path_exists(&managed_path) {
                diff_plan.files.push(FileChange { path: managed_path, owner: None, kind: FileChangeKind::Remove });
            }
        }
    }
}


fn plan_units(
    unit_names: &[String],
    service_scope: &ServiceScope,
    service_prefix: &str,
    enabled_unit_set: Option<&BTreeSet<String>>,
    enable: bool,
    apply_now: bool,
    seen_keys: &mut BTreeSet<String>,
    diff_plan: &mut DiffPlan,
) {
    for unit_name in unit_names {
        let service_key = format!("{service_prefix}{unit_name}");
        let is_enabled = enabled_unit_set.is_some_and(|unit_set| unit_set.contains(unit_name));
        let should_change = if enable {
            seen_keys.insert(service_key) && !is_enabled
        } else {
            is_enabled && seen_keys.insert(service_key)
        };
        if should_change {
            diff_plan.services.push(ServiceChange { unit: unit_name.clone(), scope: service_scope.clone(), enable, now: apply_now });
        }
    }
}


fn plan_services(system_config: &SystemConfig, persisted_state: &State, system_snapshot: &SystemSnapshot, diff_plan: &mut DiffPlan) {
    let mut declared_keys = BTreeSet::new();
    let mut disable_keys = BTreeSet::new();
    let system_enabled = Some(&system_snapshot.system_enabled_units);
    plan_units(&system_config.systemd.enable, &ServiceScope::System, SYSTEM_SERVICE_PREFIX, system_enabled, true, true, &mut declared_keys, diff_plan);
    plan_units(&system_config.systemd.enable_boot_only, &ServiceScope::System, SYSTEM_SERVICE_PREFIX, system_enabled, true, false, &mut declared_keys, diff_plan);
    plan_units(&system_config.systemd.disable, &ServiceScope::System, SYSTEM_SERVICE_PREFIX, system_enabled, false, true, &mut disable_keys, diff_plan);
    plan_units(&system_config.systemd.disable_boot_only, &ServiceScope::System, SYSTEM_SERVICE_PREFIX, system_enabled, false, false, &mut disable_keys, diff_plan);

    let global_enabled = Some(&system_snapshot.global_user_enabled_units);
    plan_units(&system_config.systemd.global_user_enable, &ServiceScope::GlobalUser, GLOBAL_USER_SERVICE_PREFIX, global_enabled, true, false, &mut declared_keys, diff_plan);
    plan_units(&system_config.systemd.global_user_disable, &ServiceScope::GlobalUser, GLOBAL_USER_SERVICE_PREFIX, global_enabled, false, false, &mut disable_keys, diff_plan);

    for user_specification in &system_config.users {
        let user_scope = ServiceScope::User(user_specification.name.clone());
        let user_prefix = format!("{USER_SERVICE_PREFIX}{}:", user_specification.name);
        let user_enabled = system_snapshot.user_enabled_units.get(&user_specification.name);
        plan_units(&user_specification.systemd.enable, &user_scope, &user_prefix, user_enabled, true, true, &mut declared_keys, diff_plan);
        plan_units(&user_specification.systemd.enable_boot_only, &user_scope, &user_prefix, user_enabled, true, false, &mut declared_keys, diff_plan);
        plan_units(&user_specification.systemd.disable, &user_scope, &user_prefix, user_enabled, false, true, &mut disable_keys, diff_plan);
        plan_units(&user_specification.systemd.disable_boot_only, &user_scope, &user_prefix, user_enabled, false, false, &mut disable_keys, diff_plan);
    }

    if system_config.mode != ReconcileMode::Strict {
        return;
    }
    for managed_key in &persisted_state.managed_services {
        if declared_keys.contains(managed_key) || disable_keys.contains(managed_key) {
            continue;
        }
        let candidate = if let Some(unit) = managed_key.strip_prefix(SYSTEM_SERVICE_PREFIX) {
            system_snapshot.system_enabled_units.contains(unit).then(|| (unit, ServiceScope::System, true))
        } else if let Some(unit) = managed_key.strip_prefix(GLOBAL_USER_SERVICE_PREFIX) {
            system_snapshot.global_user_enabled_units.contains(unit).then(|| (unit, ServiceScope::GlobalUser, false))
        } else if let Some((username, unit)) = managed_key.strip_prefix(USER_SERVICE_PREFIX).and_then(|rest| rest.split_once(':')) {
            system_snapshot
                .user_enabled_units
                .get(username)
                .is_some_and(|units| units.contains(unit))
                .then(|| (unit, ServiceScope::User(username.to_string()), true))
        } else {
            None
        };
        if let Some((unit_name, scope, now)) = candidate {
            diff_plan.services.push(ServiceChange { unit: unit_name.to_string(), scope, enable: false, now });
        }
    }
}
