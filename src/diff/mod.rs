pub mod probe;
pub mod render;

pub use probe::{lookup_user_home, lookup_user_ids, probe_outdated_packages};

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};

use crate::config::{FileSpec, ReconcileMode, SystemConfig, UserSpec};
use crate::state::State;

const DEFAULT_HOME_ROOT: &str = "/home";
const SYSTEM_SERVICE_PREFIX: &str = "system:";
const GLOBAL_USER_SERVICE_PREFIX: &str = "global-user:";
const USER_SERVICE_PREFIX: &str = "user:";

#[derive(Debug, Clone, Default)]
pub struct ExistingUser {
    pub home: PathBuf,
    pub shell: String,
    pub groups: BTreeSet<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbedPath {
    Missing,
    File { bytes: Vec<u8>, mode: u32 },
    Symlink { target: PathBuf },
    Other,
}

#[derive(Debug, Clone, Default)]
pub struct SystemSnapshot {
    pub pacman_installed: BTreeSet<String>,
    pub pacman_explicit: BTreeSet<String>,
    pub outdated_packages: Vec<String>,
    pub backend_packages: BTreeMap<String, BTreeSet<String>>,
    pub users: BTreeMap<String, ExistingUser>,
    pub system_enabled_units: BTreeSet<String>,
    pub global_user_enabled_units: BTreeSet<String>,
    pub user_enabled_units: BTreeMap<String, BTreeSet<String>>,
    pub paths: BTreeMap<PathBuf, ProbedPath>,
}

impl SystemSnapshot {
    pub fn is_pacman_installed(&self, package_name: &str) -> bool {
        self.pacman_installed.contains(package_name) || self.pacman_explicit.contains(package_name)
    }


    pub fn path_exists(&self, target_path: &Path) -> bool {
        !matches!(
            self.paths.get(target_path),
            None | Some(ProbedPath::Missing)
        )
    }
}


pub fn resolve_user_target(user_home_directory: &Path, relative_or_absolute_path: &str) -> PathBuf {
    let candidate_path = Path::new(relative_or_absolute_path);
    if candidate_path.is_absolute() {
        candidate_path.to_path_buf()
    } else {
        user_home_directory.join(candidate_path)
    }
}


pub fn desired_file_bytes(file_specification: &FileSpec) -> Result<Vec<u8>> {
    if let Some(ref inline_content) = file_specification.content {
        Ok(inline_content.as_bytes().to_vec())
    } else if let Some(ref source_file_path) = file_specification.source {
        fs::read(source_file_path)
            .with_context(|| format!("failed to read source file {}", source_file_path.display()))
    } else {
        bail!("file spec specifies neither `content` nor `source`")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileChangeKind {
    Create,
    Update { old: Vec<u8>, new: Vec<u8> },
    Chmod { old: u32, new: u32 },
    Symlink { old: Option<PathBuf>, new: PathBuf },
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileChange {
    pub path: PathBuf,
    pub owner: Option<String>,
    pub kind: FileChangeKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UserChangeKind {
    Create,
    Update {
        add_groups: Vec<String>,
        shell: Option<String>,
    },
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserChange {
    pub name: String,
    pub kind: UserChangeKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServiceScope {
    System,
    GlobalUser,
    User(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceChange {
    pub unit: String,
    pub scope: ServiceScope,
    pub enable: bool,
    pub now: bool,
}

#[derive(Debug, Clone, Default)]
pub struct DiffPlan {
    pub mode: ReconcileMode,
    pub users: Vec<UserChange>,
    pub pacman_install: Vec<String>,
    pub pacman_remove: Vec<String>,
    pub extra_install: BTreeMap<String, Vec<String>>,
    pub extra_remove: BTreeMap<String, Vec<String>>,
    pub files: Vec<FileChange>,
    pub services: Vec<ServiceChange>,
    pub on_change_hooks: Vec<String>,
    pub post_apply_hooks: Vec<String>,
    pub partial_upgrade_count: usize,
}

impl DiffPlan {
    pub fn is_empty(&self) -> bool {
        self.users.is_empty()
            && self.pacman_install.is_empty()
            && self.pacman_remove.is_empty()
            && self
                .extra_install
                .values()
                .all(|package_list| package_list.is_empty())
            && self
                .extra_remove
                .values()
                .all(|package_list| package_list.is_empty())
            && self.files.is_empty()
            && self.services.is_empty()
    }
}


fn diff_user(user_specification: &UserSpec, system_snapshot: &SystemSnapshot) -> Option<UserChange> {
    let Some(existing_user) = system_snapshot.users.get(&user_specification.name) else {
        return Some(UserChange {
            name: user_specification.name.clone(),
            kind: UserChangeKind::Create,
        });
    };

    let mut groups_to_add = Vec::new();
    for declared_group in &user_specification.groups {
        if !existing_user.groups.contains(declared_group) {
            groups_to_add.push(declared_group.clone());
        }
    }

    let shell_change = match user_specification.shell {
        Some(ref desired_shell) if desired_shell != &existing_user.shell => {
            Some(desired_shell.clone())
        }
        _ => None,
    };

    if groups_to_add.is_empty() && shell_change.is_none() {
        None
    } else {
        Some(UserChange {
            name: user_specification.name.clone(),
            kind: UserChangeKind::Update {
                add_groups: groups_to_add,
                shell: shell_change,
            },
        })
    }
}


fn diff_file(
    target_path: PathBuf,
    owner_username: Option<String>,
    file_specification: &FileSpec,
    system_snapshot: &SystemSnapshot,
) -> Option<FileChange> {
    let existing_entry = system_snapshot
        .paths
        .get(&target_path)
        .unwrap_or(&ProbedPath::Missing);

    if let Some(ref wanted_symlink_target) = file_specification.symlink {
        return match existing_entry {
            ProbedPath::Symlink { target } if target == wanted_symlink_target => None,
            ProbedPath::Symlink { target } => Some(FileChange {
                path: target_path,
                owner: owner_username,
                kind: FileChangeKind::Symlink {
                    old: Some(target.clone()),
                    new: wanted_symlink_target.clone(),
                },
            }),
            _ => Some(FileChange {
                path: target_path,
                owner: owner_username,
                kind: FileChangeKind::Symlink {
                    old: None,
                    new: wanted_symlink_target.clone(),
                },
            }),
        };
    }

    let desired_bytes = desired_file_bytes(file_specification).unwrap_or_default();
    match existing_entry {
        ProbedPath::Missing | ProbedPath::Other => Some(FileChange {
            path: target_path,
            owner: owner_username,
            kind: FileChangeKind::Create,
        }),
        ProbedPath::Symlink { target } => Some(FileChange {
            path: target_path,
            owner: owner_username,
            kind: FileChangeKind::Update {
                old: format!("<symlink -> {}>", target.display()).into_bytes(),
                new: desired_bytes,
            },
        }),
        ProbedPath::File { bytes, .. } if bytes != &desired_bytes => Some(FileChange {
            path: target_path,
            owner: owner_username,
            kind: FileChangeKind::Update {
                old: bytes.clone(),
                new: desired_bytes,
            },
        }),
        ProbedPath::File { mode, .. } => {
            if let Some(ref mode_text) = file_specification.mode {
                if let Ok(desired_mode) = u32::from_str_radix(mode_text, 8) {
                    if *mode != desired_mode {
                        return Some(FileChange {
                            path: target_path,
                            owner: owner_username,
                            kind: FileChangeKind::Chmod {
                                old: *mode,
                                new: desired_mode,
                            },
                        });
                    }
                }
            }
            None
        }
    }
}


pub fn compute_plan(
    system_config: &SystemConfig,
    persisted_state: &State,
    system_snapshot: &SystemSnapshot,
) -> DiffPlan {
    let mut diff_plan = DiffPlan {
        mode: system_config.mode,
        ..Default::default()
    };

    plan_users(system_config, persisted_state, system_snapshot, &mut diff_plan);
    plan_packages(system_config, system_snapshot, &mut diff_plan);
    plan_files(system_config, persisted_state, system_snapshot, &mut diff_plan);
    plan_services(system_config, persisted_state, system_snapshot, &mut diff_plan);

    diff_plan.post_apply_hooks = system_config.hooks.post_apply.clone();
    diff_plan.partial_upgrade_count = if diff_plan.pacman_install.is_empty() {
        0
    } else {
        system_snapshot.outdated_packages.len()
    };

    diff_plan
}


fn plan_users(
    system_config: &SystemConfig,
    persisted_state: &State,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    let mut declared_usernames = BTreeSet::new();
    for user_specification in &system_config.users {
        declared_usernames.insert(user_specification.name.as_str());
        if let Some(user_change) = diff_user(user_specification, system_snapshot) {
            diff_plan.users.push(user_change);
        }
    }

    if system_config.mode == ReconcileMode::Strict {
        for managed_username in &persisted_state.managed_users {
            if !declared_usernames.contains(managed_username.as_str())
                && system_snapshot.users.contains_key(managed_username)
            {
                diff_plan.users.push(UserChange {
                    name: managed_username.clone(),
                    kind: UserChangeKind::Remove,
                });
            }
        }
    }
}


fn plan_packages(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    // Backends with `uses_pacman_db = true` install into the pacman DB (e.g. AUR helpers), so
    // strict mode must retain their declared packages and avoid removing the same package twice.
    let mut declared_pacman_db_packages = BTreeSet::new();
    for package_name in &system_config.packages.pacman {
        declared_pacman_db_packages.insert(package_name.as_str());
        if !system_snapshot.is_pacman_installed(package_name) {
            diff_plan.pacman_install.push(package_name.clone());
        }
    }

    for (backend_name, desired_package_list) in &system_config.packages.extra {
        let backend_specification = system_config.backends.get(backend_name);
        let backend_uses_pacman_db =
            backend_specification.is_some_and(|backend| backend.uses_pacman_db);
        if backend_uses_pacman_db {
            for package_name in desired_package_list {
                declared_pacman_db_packages.insert(package_name.as_str());
            }
        }
    }

    let mut extra_removed_pacman_db_packages = BTreeSet::new();
    for (backend_name, desired_package_list) in &system_config.packages.extra {
        let backend_specification = system_config.backends.get(backend_name);
        let uses_pacman_db_directly = backend_specification
            .is_some_and(|backend| backend.uses_pacman_db && backend.list_cmd.is_empty());
        let installed_package_set = system_snapshot.backend_packages.get(backend_name);
        let mut desired_package_set = BTreeSet::new();
        let mut packages_to_install = Vec::new();
        for package_name in desired_package_list {
            desired_package_set.insert(package_name.as_str());
            let already_installed = if uses_pacman_db_directly {
                system_snapshot.is_pacman_installed(package_name)
            } else {
                installed_package_set.is_some_and(|package_set| package_set.contains(package_name))
            };
            if !already_installed {
                packages_to_install.push(package_name.clone());
            }
        }
        if !packages_to_install.is_empty() {
            diff_plan
                .extra_install
                .insert(backend_name.clone(), packages_to_install);
        }

        if system_config.mode == ReconcileMode::Strict {
            let Some(backend_specification) = backend_specification else {
                continue;
            };
            if backend_specification.remove_cmd.is_empty() {
                continue;
            }
            if let Some(installed_set) = installed_package_set {
                let mut packages_to_remove = Vec::new();
                for installed_package_name in installed_set {
                    if !desired_package_set.contains(installed_package_name.as_str()) {
                        if backend_specification.uses_pacman_db {
                            extra_removed_pacman_db_packages
                                .insert(installed_package_name.as_str());
                        }
                        packages_to_remove.push(installed_package_name.clone());
                    }
                }
                if !packages_to_remove.is_empty() {
                    diff_plan
                        .extra_remove
                        .insert(backend_name.clone(), packages_to_remove);
                }
            }
        }
    }

    if system_config.mode == ReconcileMode::Strict {
        for explicit_package_name in &system_snapshot.pacman_explicit {
            if !declared_pacman_db_packages.contains(explicit_package_name.as_str())
                && !extra_removed_pacman_db_packages.contains(explicit_package_name.as_str())
            {
                diff_plan.pacman_remove.push(explicit_package_name.clone());
            }
        }
    }
}


fn plan_files(
    system_config: &SystemConfig,
    persisted_state: &State,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    let mut declared_file_paths = BTreeSet::new();

    for (target_path_string, file_specification) in &system_config.files {
        declared_file_paths.insert(target_path_string.clone());
        if let Some(file_change) = diff_file(
            PathBuf::from(target_path_string),
            None,
            file_specification,
            system_snapshot,
        ) {
            diff_plan
                .on_change_hooks
                .extend(file_specification.on_change.iter().cloned());
            diff_plan.files.push(file_change);
        }
    }

    for user_specification in &system_config.users {
        let user_home_directory = system_snapshot
            .users
            .get(&user_specification.name)
            .map(|existing_user| existing_user.home.clone())
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for (relative_or_absolute_path, file_specification) in &user_specification.files {
            let resolved_target_path =
                resolve_user_target(&user_home_directory, relative_or_absolute_path);
            declared_file_paths.insert(resolved_target_path.to_string_lossy().into_owned());
            if let Some(file_change) = diff_file(
                resolved_target_path,
                Some(user_specification.name.clone()),
                file_specification,
                system_snapshot,
            ) {
                diff_plan
                    .on_change_hooks
                    .extend(file_specification.on_change.iter().cloned());
                diff_plan.files.push(file_change);
            }
        }
    }

    if system_config.mode == ReconcileMode::Strict {
        for managed_file_string in &persisted_state.managed_files {
            if !declared_file_paths.contains(managed_file_string) {
                let managed_file_path = PathBuf::from(managed_file_string);
                if system_snapshot.path_exists(&managed_file_path) {
                    diff_plan.files.push(FileChange {
                        path: managed_file_path,
                        owner: None,
                        kind: FileChangeKind::Remove,
                    });
                }
            }
        }
    }
}


fn plan_services(
    system_config: &SystemConfig,
    persisted_state: &State,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    let mut declared_service_keys = BTreeSet::new();
    let mut planned_disable_keys = BTreeSet::new();

    // System units
    for unit_name in &system_config.systemd.enable {
        let service_key = format!("{SYSTEM_SERVICE_PREFIX}{unit_name}");
        if declared_service_keys.insert(service_key)
            && !system_snapshot.system_enabled_units.contains(unit_name)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::System,
                enable: true,
                now: true,
            });
        }
    }
    for unit_name in &system_config.systemd.enable_boot_only {
        let service_key = format!("{SYSTEM_SERVICE_PREFIX}{unit_name}");
        if declared_service_keys.insert(service_key)
            && !system_snapshot.system_enabled_units.contains(unit_name)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::System,
                enable: true,
                now: false,
            });
        }
    }
    for unit_name in &system_config.systemd.disable {
        let service_key = format!("{SYSTEM_SERVICE_PREFIX}{unit_name}");
        if system_snapshot.system_enabled_units.contains(unit_name)
            && planned_disable_keys.insert(service_key)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::System,
                enable: false,
                now: true,
            });
        }
    }
    for unit_name in &system_config.systemd.disable_boot_only {
        let service_key = format!("{SYSTEM_SERVICE_PREFIX}{unit_name}");
        if system_snapshot.system_enabled_units.contains(unit_name)
            && planned_disable_keys.insert(service_key)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::System,
                enable: false,
                now: false,
            });
        }
    }

    // Global user units (systemctl --global)
    for unit_name in &system_config.systemd.global_user_enable {
        let service_key = format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}");
        if declared_service_keys.insert(service_key)
            && !system_snapshot.global_user_enabled_units.contains(unit_name)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::GlobalUser,
                enable: true,
                now: false,
            });
        }
    }
    for unit_name in &system_config.systemd.global_user_disable {
        let service_key = format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}");
        if system_snapshot.global_user_enabled_units.contains(unit_name)
            && planned_disable_keys.insert(service_key)
        {
            diff_plan.services.push(ServiceChange {
                unit: unit_name.clone(),
                scope: ServiceScope::GlobalUser,
                enable: false,
                now: false,
            });
        }
    }

    // Per-user units
    for user_specification in &system_config.users {
        let enabled_user_units = system_snapshot
            .user_enabled_units
            .get(&user_specification.name);
        for unit_name in &user_specification.systemd.enable {
            let service_key =
                format!("{USER_SERVICE_PREFIX}{}:{unit_name}", user_specification.name);
            if declared_service_keys.insert(service_key)
                && !enabled_user_units.is_some_and(|unit_set| unit_set.contains(unit_name))
            {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.clone(),
                    scope: ServiceScope::User(user_specification.name.clone()),
                    enable: true,
                    now: true,
                });
            }
        }
        for unit_name in &user_specification.systemd.enable_boot_only {
            let service_key =
                format!("{USER_SERVICE_PREFIX}{}:{unit_name}", user_specification.name);
            if declared_service_keys.insert(service_key)
                && !enabled_user_units.is_some_and(|unit_set| unit_set.contains(unit_name))
            {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.clone(),
                    scope: ServiceScope::User(user_specification.name.clone()),
                    enable: true,
                    now: false,
                });
            }
        }
        for unit_name in &user_specification.systemd.disable {
            let service_key =
                format!("{USER_SERVICE_PREFIX}{}:{unit_name}", user_specification.name);
            if enabled_user_units.is_some_and(|unit_set| unit_set.contains(unit_name))
                && planned_disable_keys.insert(service_key)
            {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.clone(),
                    scope: ServiceScope::User(user_specification.name.clone()),
                    enable: false,
                    now: true,
                });
            }
        }
        for unit_name in &user_specification.systemd.disable_boot_only {
            let service_key =
                format!("{USER_SERVICE_PREFIX}{}:{unit_name}", user_specification.name);
            if enabled_user_units.is_some_and(|unit_set| unit_set.contains(unit_name))
                && planned_disable_keys.insert(service_key)
            {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.clone(),
                    scope: ServiceScope::User(user_specification.name.clone()),
                    enable: false,
                    now: false,
                });
            }
        }
    }

    if system_config.mode != ReconcileMode::Strict {
        return;
    }

    for managed_service_key in &persisted_state.managed_services {
        if declared_service_keys.contains(managed_service_key)
            || planned_disable_keys.contains(managed_service_key)
        {
            continue;
        }
        if let Some(unit_name) = managed_service_key.strip_prefix(SYSTEM_SERVICE_PREFIX) {
            if system_snapshot.system_enabled_units.contains(unit_name) {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.to_string(),
                    scope: ServiceScope::System,
                    enable: false,
                    now: true,
                });
            }
        } else if let Some(unit_name) = managed_service_key.strip_prefix(GLOBAL_USER_SERVICE_PREFIX)
        {
            if system_snapshot
                .global_user_enabled_units
                .contains(unit_name)
            {
                diff_plan.services.push(ServiceChange {
                    unit: unit_name.to_string(),
                    scope: ServiceScope::GlobalUser,
                    enable: false,
                    now: false,
                });
            }
        } else if let Some(user_and_unit) = managed_service_key.strip_prefix(USER_SERVICE_PREFIX) {
            if let Some((username, unit_name)) = user_and_unit.split_once(':') {
                if system_snapshot
                    .user_enabled_units
                    .get(username)
                    .is_some_and(|unit_set| unit_set.contains(unit_name))
                {
                    diff_plan.services.push(ServiceChange {
                        unit: unit_name.to_string(),
                        scope: ServiceScope::User(username.to_string()),
                        enable: false,
                        now: true,
                    });
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{PackageSpec, SystemdSpec};


    #[test]
    fn additive_vs_strict_diff_for_packages_and_users() {
        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot.pacman_explicit.insert("git".to_string());
        system_snapshot
            .pacman_explicit
            .insert("unwanted".to_string());
        system_snapshot.users.insert(
            "olduser".to_string(),
            ExistingUser {
                home: PathBuf::from("/home/olduser"),
                shell: "/bin/bash".to_string(),
                groups: BTreeSet::new(),
            },
        );

        let persisted_state = State {
            managed_users: vec!["olduser".to_string()],
            ..Default::default()
        };

        let mut system_config = SystemConfig {
            mode: ReconcileMode::Additive,
            packages: PackageSpec {
                pacman: vec!["git".to_string(), "neovim".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let additive_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
        assert_eq!(additive_plan.pacman_install, vec!["neovim"]);
        assert!(additive_plan.pacman_remove.is_empty());
        assert!(additive_plan.users.is_empty());

        system_config.mode = ReconcileMode::Strict;
        let strict_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
        assert_eq!(strict_plan.pacman_install, vec!["neovim"]);
        assert_eq!(strict_plan.pacman_remove, vec!["unwanted"]);
        assert_eq!(strict_plan.users.len(), 1);
        assert_eq!(strict_plan.users[0].name, "olduser");
        assert_eq!(strict_plan.users[0].kind, UserChangeKind::Remove);
    }


    #[test]
    fn strict_mode_handles_uses_pacman_db_backends() {
        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot.pacman_explicit.insert("git".to_string());
        system_snapshot
            .pacman_explicit
            .insert("helper-installed".to_string());
        system_snapshot
            .pacman_explicit
            .insert("orphan".to_string());
        system_snapshot
            .pacman_explicit
            .insert("backend-dropped".to_string());

        let mut backends = BTreeMap::new();
        backends.insert(
            "aur".to_string(),
            crate::config::BackendSpec {
                install_cmd: vec!["helper".to_string(), "-S".to_string(), "{pkgs}".to_string()],
                as_user: true,
                uses_pacman_db: true,
                ..Default::default()
            },
        );
        backends.insert(
            "custom_pacman".to_string(),
            crate::config::BackendSpec {
                list_cmd: vec!["helper".to_string(), "-Qqm".to_string()],
                install_cmd: vec!["helper".to_string(), "-S".to_string(), "{pkgs}".to_string()],
                remove_cmd: vec!["helper".to_string(), "-Rns".to_string(), "{pkgs}".to_string()],
                as_user: true,
                uses_pacman_db: true,
            },
        );
        let mut custom_installed = BTreeSet::new();
        custom_installed.insert("backend-dropped".to_string());
        system_snapshot
            .backend_packages
            .insert("custom_pacman".to_string(), custom_installed);

        let mut extra_packages = BTreeMap::new();
        extra_packages.insert(
            "aur".to_string(),
            vec!["helper-installed".to_string(), "missing-pkg".to_string()],
        );
        extra_packages.insert("custom_pacman".to_string(), Vec::new());

        let system_config = SystemConfig {
            mode: ReconcileMode::Strict,
            backends,
            packages: PackageSpec {
                pacman: vec!["git".to_string()],
                extra: extra_packages,
            },
            ..Default::default()
        };

        let diff_plan = compute_plan(&system_config, &State::default(), &system_snapshot);
        assert!(diff_plan.pacman_install.is_empty());
        assert_eq!(
            diff_plan.extra_install.get("aur"),
            Some(&vec!["missing-pkg".to_string()])
        );
        assert_eq!(
            diff_plan.extra_remove.get("custom_pacman"),
            Some(&vec!["backend-dropped".to_string()])
        );
        assert_eq!(diff_plan.pacman_remove, vec!["orphan"]);
    }


    #[test]
    fn pacman_dependency_installed_is_not_reinstalled() {
        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot.pacman_installed.insert("curl".to_string());

        let system_config = SystemConfig {
            mode: ReconcileMode::Additive,
            packages: PackageSpec {
                pacman: vec!["curl".to_string(), "vim".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let diff_plan = compute_plan(&system_config, &State::default(), &system_snapshot);
        assert_eq!(diff_plan.pacman_install, vec!["vim"]);
    }


    #[test]
    fn diff_file_detects_mode_drift_symlink_replacement_and_strict_removal() {
        let chmod_target_path = PathBuf::from("/etc/sudoers.d/10-wheel");
        let symlink_target_path = PathBuf::from("/etc/app.conf");
        let stale_file_path = PathBuf::from("/etc/stale.conf");

        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot.paths.insert(
            chmod_target_path.clone(),
            ProbedPath::File {
                bytes: b"same\n".to_vec(),
                mode: 0o644,
            },
        );
        system_snapshot.paths.insert(
            symlink_target_path.clone(),
            ProbedPath::Symlink {
                target: PathBuf::from("/etc/other.conf"),
            },
        );
        system_snapshot
            .paths
            .insert(stale_file_path.clone(), ProbedPath::Other);

        let mut declared_files = BTreeMap::new();
        declared_files.insert(
            "/etc/sudoers.d/10-wheel".to_string(),
            FileSpec {
                content: Some("same\n".to_string()),
                mode: Some("0440".to_string()),
                ..Default::default()
            },
        );
        declared_files.insert(
            "/etc/app.conf".to_string(),
            FileSpec {
                content: Some("regular\n".to_string()),
                ..Default::default()
            },
        );

        let persisted_state = State {
            managed_files: vec![
                "/etc/stale.conf".to_string(),
                "/etc/already-gone.conf".to_string(),
            ],
            ..Default::default()
        };
        let system_config = SystemConfig {
            mode: ReconcileMode::Strict,
            files: declared_files,
            ..Default::default()
        };

        let diff_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
        assert_eq!(diff_plan.files.len(), 3);
        assert!(diff_plan.files.contains(&FileChange {
            path: chmod_target_path,
            owner: None,
            kind: FileChangeKind::Chmod {
                old: 0o644,
                new: 0o440,
            },
        }));
        assert!(diff_plan.files.contains(&FileChange {
            path: symlink_target_path,
            owner: None,
            kind: FileChangeKind::Update {
                old: b"<symlink -> /etc/other.conf>".to_vec(),
                new: b"regular\n".to_vec(),
            },
        }));
        assert!(diff_plan.files.contains(&FileChange {
            path: stale_file_path,
            owner: None,
            kind: FileChangeKind::Remove,
        }));
    }


    #[test]
    fn strict_mode_disables_only_enabled_managed_services_without_duplicates() {
        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot
            .system_enabled_units
            .insert("foo.service".to_string());
        system_snapshot
            .system_enabled_units
            .insert("bar.service".to_string());
        let mut enabled_admin_units = BTreeSet::new();
        enabled_admin_units.insert("agent.service".to_string());
        system_snapshot
            .user_enabled_units
            .insert("admin".to_string(), enabled_admin_units);

        let persisted_state = State {
            managed_services: vec![
                "system:foo.service".to_string(),
                "system:bar.service".to_string(),
                "system:already-off.service".to_string(),
                "user:admin:agent.service".to_string(),
                "user:admin:gone.service".to_string(),
            ],
            ..Default::default()
        };
        let system_config = SystemConfig {
            mode: ReconcileMode::Strict,
            systemd: SystemdSpec {
                enable: vec![],
                disable: vec!["foo.service".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let diff_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
        assert_eq!(
            diff_plan.services,
            vec![
                ServiceChange {
                    unit: "foo.service".to_string(),
                    scope: ServiceScope::System,
                    enable: false,
                    now: true,
                },
                ServiceChange {
                    unit: "bar.service".to_string(),
                    scope: ServiceScope::System,
                    enable: false,
                    now: true,
                },
                ServiceChange {
                    unit: "agent.service".to_string(),
                    scope: ServiceScope::User("admin".to_string()),
                    enable: false,
                    now: true,
                },
            ]
        );
    }


    #[test]
    fn plans_boot_only_and_global_user_units() {
        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot
            .global_user_enabled_units
            .insert("old-global.service".to_string());

        let persisted_state = State {
            managed_services: vec!["global-user:old-global.service".to_string()],
            ..Default::default()
        };
        let system_config = SystemConfig {
            mode: ReconcileMode::Strict,
            systemd: SystemdSpec {
                enable_boot_only: vec!["greetd.service".to_string()],
                global_user_enable: vec!["pipewire.service".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let diff_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
        assert_eq!(
            diff_plan.services,
            vec![
                ServiceChange {
                    unit: "greetd.service".to_string(),
                    scope: ServiceScope::System,
                    enable: true,
                    now: false,
                },
                ServiceChange {
                    unit: "pipewire.service".to_string(),
                    scope: ServiceScope::GlobalUser,
                    enable: true,
                    now: false,
                },
                ServiceChange {
                    unit: "old-global.service".to_string(),
                    scope: ServiceScope::GlobalUser,
                    enable: false,
                    now: false,
                },
            ]
        );
    }


    #[test]
    fn parses_systemctl_is_enabled_states() {
        use probe::parse_unit_enabled_state;
        assert_eq!(parse_unit_enabled_state("enabled\n"), Some(true));
        assert_eq!(parse_unit_enabled_state("enabled-runtime\n"), Some(true));
        assert_eq!(parse_unit_enabled_state("linked\n"), Some(true));
        assert_eq!(parse_unit_enabled_state("disabled\n"), Some(false));
        assert_eq!(parse_unit_enabled_state("static\n"), Some(false));
        assert_eq!(parse_unit_enabled_state("masked\n"), Some(false));
        assert_eq!(parse_unit_enabled_state("not-found\n"), Some(false));
        assert_eq!(parse_unit_enabled_state("unexpected\n"), None);
    }


    #[test]
    fn hooks_only_plan_is_still_empty() {
        let system_config = SystemConfig {
            hooks: crate::config::HooksSpec {
                post_apply: vec!["echo done".to_string()],
            },
            ..Default::default()
        };
        let diff_plan = compute_plan(&system_config, &State::default(), &SystemSnapshot::default());
        assert!(diff_plan.is_empty());
        assert_eq!(diff_plan.post_apply_hooks, vec!["echo done"]);
    }
}
