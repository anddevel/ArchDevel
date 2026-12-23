pub mod files;
pub mod hooks;
pub mod lock;
pub mod packages;
pub mod privilege;
pub mod systemd;
pub mod users;

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::config::{ReconcileMode, SystemConfig};
use crate::diff::render::render_plan;
use crate::diff::{
    compute_plan, resolve_user_target, DiffPlan, FileChangeKind, ServiceScope, SystemSnapshot,
    UserChangeKind,
};
use crate::state::State;

const DEFAULT_HOME_ROOT: &str = "/home";
const PACMAN_BACKEND_KEY: &str = "pacman";
const SYSTEM_SERVICE_PREFIX: &str = "system:";
const GLOBAL_USER_SERVICE_PREFIX: &str = "global-user:";
const USER_SERVICE_PREFIX: &str = "user:";

#[derive(Debug, Clone)]
pub struct ApplyOptions {
    pub skip_confirm: bool,
    pub offline: bool,
    pub no_packages: bool,
    pub boot_only: bool,
}


fn confirm_apply() -> Result<bool> {
    print!("\nApply these changes? [y/N] ");
    io::stdout().flush()?;
    let mut user_confirmation_input = String::new();
    io::stdin().read_line(&mut user_confirmation_input)?;
    Ok(matches!(user_confirmation_input.trim().to_ascii_lowercase().as_str(), "y" | "yes"))
}


fn preflight_strict_package_check(diff_plan: &DiffPlan) -> Result<()> {
    if diff_plan.pacman_remove.is_empty() {
        return Ok(());
    }
    let live_installed_kernels = packages::detect_installed_kernels()?;
    let replacement_kernel_planned = diff_plan
        .pacman_install
        .iter()
        .any(|package_name| packages::package_looks_like_kernel_in_sync_db(package_name));
    packages::check_strict_removal_safety(
        &live_installed_kernels,
        &diff_plan.pacman_remove,
        replacement_kernel_planned,
    )
}


fn clear_package_changes(diff_plan: &mut DiffPlan) {
    diff_plan.pacman_install.clear();
    diff_plan.pacman_remove.clear();
    diff_plan.pacman_mark_explicit.clear();
    diff_plan.pacman_mark_asdeps.clear();
    diff_plan.extra_install.clear();
    diff_plan.extra_remove.clear();
}


pub fn run_apply(
    system_config: &SystemConfig,
    initial_state: &State,
    state_file_path: &Path,
    apply_options: &ApplyOptions,
) -> Result<()> {
    privilege::ensure_root()?;
    let _apply_lock = lock::ApplyLock::acquire(&lock::default_lock_path(state_file_path))?;

    let system_snapshot = SystemSnapshot::probe(system_config, initial_state)?;
    let mut diff_plan = compute_plan(system_config, initial_state, &system_snapshot);
    if apply_options.no_packages {
        clear_package_changes(&mut diff_plan);
    }

    let should_run_system_upgrade = !apply_options.offline && !apply_options.no_packages;
    print!("{}", render_plan(&diff_plan));
    if should_run_system_upgrade {
        println!("==> Pacman upgrade: will stage `pacman -Syuw` and apply `pacman -Su`.");
    }
    if diff_plan.is_empty() && !should_run_system_upgrade {
        return Ok(());
    }
    if !apply_options.no_packages {
        preflight_strict_package_check(&diff_plan)?;
    }
    if !apply_options.skip_confirm && !confirm_apply()? {
        println!("aborted.");
        return Ok(());
    }

    let mut working_state = initial_state.clone();
    let is_strict_mode = system_config.mode == ReconcileMode::Strict;
    let detected_chroot_or_offline = systemd::is_chroot_or_no_systemd();
    let in_transaction = systemd::in_btrfs_transaction();
    let force_boot_only = apply_options.boot_only || in_transaction || detected_chroot_or_offline;
    if detected_chroot_or_offline && !apply_options.boot_only && !in_transaction {
        println!("==> Detected chroot or non-systemd environment; managing systemd units in boot-only mode (skipping --now).");
    }

    apply_global_files(system_config, &mut working_state, state_file_path)?;

    if !apply_options.no_packages {
        if packages::apply_pacman_installs(&diff_plan, apply_options)? {
            record_packages(
                &mut working_state,
                PACMAN_BACKEND_KEY,
                &system_config.packages.pacman,
                state_file_path,
            )?;
        }
    }

    apply_user_creates_and_updates(system_config, &diff_plan, &mut working_state, state_file_path)?;

    if !apply_options.no_packages {
        packages::apply_extra_installs(system_config, &diff_plan)?;
        for (backend_name, declared_packages) in &system_config.packages.extra {
            record_packages(&mut working_state, backend_name, declared_packages, state_file_path)?;
        }
    }

    apply_user_files(system_config, &system_snapshot, &mut working_state, state_file_path)?;
    disable_planned_services(&diff_plan, is_strict_mode, force_boot_only, &mut working_state, state_file_path)?;
    apply_strict_removals(system_config, &system_snapshot, &diff_plan, is_strict_mode, apply_options.no_packages, &mut working_state, state_file_path)?;
    enable_planned_services(system_config, &diff_plan, is_strict_mode, force_boot_only, &mut working_state, state_file_path)?;

    if !system_config.hooks.post_apply.is_empty() {
        hooks::run_hooks(&system_config.hooks.post_apply)?;
    }
    println!("==> State saved to {}", state_file_path.display());
    Ok(())
}


fn resolve_user_home_directory(username: &str, system_snapshot: &SystemSnapshot) -> PathBuf {
    crate::diff::lookup_user_home(username)
        .or_else(|| system_snapshot.users.get(username).map(|user| user.home.clone()))
        .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(username))
}


fn apply_file_entries<'a>(
    entries: impl Iterator<Item = (PathBuf, &'a crate::config::FileSpec, Option<&'a str>)>,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_file_paths: BTreeSet<String> = working_state.managed_files.iter().cloned().collect();
    let mut pending_on_change_hooks = Vec::new();
    for (target_path, file_specification, owner_username) in entries {
        let outcome = files::apply_file(&target_path, file_specification, owner_username)?;
        if outcome != files::ApplyFileOutcome::Skipped {
            managed_file_paths.insert(target_path.to_string_lossy().into_owned());
        }
        if outcome == files::ApplyFileOutcome::Changed {
            pending_on_change_hooks.extend(file_specification.on_change.iter().cloned());
        }
    }
    working_state.managed_files = files::collect_managed_files(&managed_file_paths);
    working_state.save(state_file_path)?;
    if !pending_on_change_hooks.is_empty() {
        hooks::run_hooks(&pending_on_change_hooks)?;
    }
    Ok(())
}


fn apply_global_files(system_config: &SystemConfig, working_state: &mut State, state_file_path: &Path) -> Result<()> {
    let entries = system_config
        .files
        .iter()
        .map(|(path_string, spec)| (PathBuf::from(path_string), spec, None));
    apply_file_entries(entries, working_state, state_file_path)
}


fn apply_user_files(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut resolved_entries = Vec::new();
    for user_specification in &system_config.users {
        let home_directory = resolve_user_home_directory(&user_specification.name, system_snapshot);
        for (raw_target, file_specification) in &user_specification.files {
            resolved_entries.push((
                resolve_user_target(&home_directory, raw_target),
                file_specification,
                Some(user_specification.name.as_str()),
            ));
        }
    }
    apply_file_entries(resolved_entries.into_iter(), working_state, state_file_path)
}


fn record_packages(
    working_state: &mut State,
    backend_name: &str,
    declared_packages: &[String],
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_packages: BTreeSet<String> = working_state
        .managed_packages
        .get(backend_name)
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .collect();
    managed_packages.extend(declared_packages.iter().cloned());
    working_state
        .managed_packages
        .insert(backend_name.to_string(), managed_packages.into_iter().collect());
    working_state.save(state_file_path)
}


fn apply_user_creates_and_updates(
    system_config: &SystemConfig,
    diff_plan: &DiffPlan,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let users_by_name: BTreeMap<&str, _> = system_config.users.iter().map(|user| (user.name.as_str(), user)).collect();
    for user_change in &diff_plan.users {
        if user_change.kind != UserChangeKind::Remove {
            users::apply_user_change(user_change, users_by_name.get(user_change.name.as_str()).copied())?;
        }
    }
    let mut managed_usernames: BTreeSet<String> = working_state.managed_users.iter().cloned().collect();
    managed_usernames.extend(system_config.users.iter().map(|user| user.name.clone()));
    working_state.managed_users = managed_usernames.into_iter().collect();
    working_state.save(state_file_path)
}


fn service_state_key(service_scope: &ServiceScope, unit_name: &str) -> String {
    match service_scope {
        ServiceScope::System => format!("{SYSTEM_SERVICE_PREFIX}{unit_name}"),
        ServiceScope::GlobalUser => format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}"),
        ServiceScope::User(username) => format!("{USER_SERVICE_PREFIX}{username}:{unit_name}"),
    }
}


fn collect_declared_files(system_config: &SystemConfig, system_snapshot: &SystemSnapshot) -> BTreeSet<String> {
    let mut declared_file_paths: BTreeSet<String> = system_config.files.keys().cloned().collect();
    for user_specification in &system_config.users {
        let home_directory = resolve_user_home_directory(&user_specification.name, system_snapshot);
        for raw_target in user_specification.files.keys() {
            declared_file_paths.insert(resolve_user_target(&home_directory, raw_target).to_string_lossy().into_owned());
        }
    }
    declared_file_paths
}


fn collect_declared_services(system_config: &SystemConfig) -> BTreeSet<String> {
    let mut declared_service_keys = BTreeSet::new();
    for unit_name in system_config.systemd.enable.iter().chain(system_config.systemd.enable_boot_only.iter()) {
        declared_service_keys.insert(format!("{SYSTEM_SERVICE_PREFIX}{unit_name}"));
    }
    for unit_name in &system_config.systemd.global_user_enable {
        declared_service_keys.insert(format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}"));
    }
    for user_specification in &system_config.users {
        for unit_name in user_specification.systemd.enable.iter().chain(user_specification.systemd.enable_boot_only.iter()) {
            declared_service_keys.insert(format!("{USER_SERVICE_PREFIX}{}:{unit_name}", user_specification.name));
        }
    }
    declared_service_keys
}


fn disable_planned_services(
    diff_plan: &DiffPlan,
    is_strict_mode: bool,
    force_boot_only: bool,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_service_keys: BTreeSet<String> = working_state.managed_services.iter().cloned().collect();
    for service_change in &diff_plan.services {
        if !service_change.enable {
            systemd::apply_service(service_change, force_boot_only)?;
            if is_strict_mode {
                managed_service_keys.remove(&service_state_key(&service_change.scope, &service_change.unit));
            }
        }
    }
    working_state.managed_services = managed_service_keys.into_iter().collect();
    working_state.save(state_file_path)
}


fn apply_strict_removals(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    diff_plan: &DiffPlan,
    is_strict_mode: bool,
    skip_packages: bool,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_file_paths: BTreeSet<String> = working_state.managed_files.iter().cloned().collect();
    for file_change in &diff_plan.files {
        if file_change.kind == FileChangeKind::Remove {
            files::remove_file(&file_change.path)?;
            managed_file_paths.remove(&file_change.path.to_string_lossy().into_owned());
        }
    }
    if is_strict_mode {
        let declared_file_paths = collect_declared_files(system_config, system_snapshot);
        managed_file_paths.retain(|path_string| declared_file_paths.contains(path_string) || Path::new(path_string).exists());
        working_state.managed_files = files::collect_managed_files(&managed_file_paths);
        working_state.save(state_file_path)?;
    }
    if !skip_packages {
        packages::apply_strict_package_removals(system_config, diff_plan)?;
        if is_strict_mode {
            working_state.managed_packages.clear();
            working_state.managed_packages.insert(PACMAN_BACKEND_KEY.to_string(), system_config.packages.pacman.clone());
            for (backend_name, declared_packages) in &system_config.packages.extra {
                working_state.managed_packages.insert(backend_name.clone(), declared_packages.clone());
            }
        }
    }
    for user_change in &diff_plan.users {
        if user_change.kind == UserChangeKind::Remove {
            users::apply_user_change(user_change, None)?;
        }
    }
    if is_strict_mode {
        working_state.managed_users = system_config.users.iter().map(|user| user.name.clone()).collect();
    }
    working_state.save(state_file_path)
}


fn enable_planned_services(
    system_config: &SystemConfig,
    diff_plan: &DiffPlan,
    is_strict_mode: bool,
    force_boot_only: bool,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    for service_change in &diff_plan.services {
        if service_change.enable {
            systemd::apply_service(service_change, force_boot_only)?;
        }
    }
    let declared_service_keys = collect_declared_services(system_config);
    let managed_service_keys: BTreeSet<String> = if is_strict_mode {
        declared_service_keys
    } else {
        let mut combined: BTreeSet<String> = working_state.managed_services.iter().cloned().collect();
        combined.extend(declared_service_keys);
        combined
    };
    working_state.managed_services = managed_service_keys.into_iter().collect();
    working_state.save(state_file_path)
}
