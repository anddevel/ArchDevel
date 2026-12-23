pub mod btrfs;
pub mod files;
pub mod hooks;
pub mod lock;
pub mod packages;
pub mod privilege;
pub mod systemd;
pub mod users;

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::config::{ReconcileMode, SystemConfig};
use crate::diff::render::{display_plan, ColorMode};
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
    pub boot_only: bool,
    pub btrfs_transactional: bool,
    pub btrfs_snapshot_dir: PathBuf,
    pub btrfs_no_switch: bool,
    pub no_pager: bool,
    pub color_mode: ColorMode,
}


fn confirm_apply() -> Result<bool> {
    print!("\nApply these changes? [y/N] ");
    io::stdout().flush()?;
    let mut user_confirmation_input = String::new();
    io::stdin().read_line(&mut user_confirmation_input)?;
    Ok(matches!(
        user_confirmation_input.trim().to_ascii_lowercase().as_str(),
        "y" | "yes"
    ))
}


fn preflight_strict_package_check(diff_plan: &DiffPlan) -> Result<()> {
    if diff_plan.pacman_remove.is_empty() {
        return Ok(());
    }
    let live_installed_kernels = packages::detect_installed_kernels()?;
    let mut replacement_kernel_planned = false;
    for package_name in &diff_plan.pacman_install {
        if packages::package_looks_like_kernel_in_sync_db(package_name) {
            replacement_kernel_planned = true;
            break;
        }
    }
    packages::check_strict_removal_safety(
        &live_installed_kernels,
        &diff_plan.pacman_remove,
        replacement_kernel_planned,
    )
}


pub fn run_apply(
    system_config: &SystemConfig,
    initial_state: &State,
    config_input_path: &Path,
    state_file_path: &Path,
    apply_options: &ApplyOptions,
) -> Result<()> {
    privilege::ensure_root()?;

    let should_page_apply =
        !apply_options.no_pager && !apply_options.skip_confirm && io::stdin().is_terminal();

    // Opt-in Btrfs transactional mode snapshots `/` and re-runs apply inside nspawn.
    if apply_options.btrfs_transactional && !btrfs::in_btrfs_transaction() {
        let system_snapshot = SystemSnapshot::probe(system_config, initial_state)?;
        let diff_plan = compute_plan(system_config, initial_state, &system_snapshot);
        display_plan(&diff_plan, apply_options.color_mode, should_page_apply)?;
        if diff_plan.is_empty() {
            return Ok(());
        }
        preflight_strict_package_check(&diff_plan)?;
        if !apply_options.skip_confirm && !confirm_apply()? {
            println!("aborted.");
            return Ok(());
        }
        return btrfs::run_in_btrfs_transaction(
            config_input_path,
            state_file_path,
            system_config.mode,
            apply_options,
        );
    }

    let _apply_lock = lock::ApplyLock::acquire(&lock::default_lock_path(state_file_path))?;

    let system_snapshot = SystemSnapshot::probe(system_config, initial_state)?;
    let diff_plan = compute_plan(system_config, initial_state, &system_snapshot);
    display_plan(&diff_plan, apply_options.color_mode, should_page_apply)?;
    if diff_plan.is_empty() {
        return Ok(());
    }

    preflight_strict_package_check(&diff_plan)?;
    if !apply_options.skip_confirm && !confirm_apply()? {
        println!("aborted.");
        return Ok(());
    }

    let mut working_state = initial_state.clone();
    let is_strict_mode = system_config.mode == ReconcileMode::Strict;
    let detected_chroot_or_offline = systemd::is_chroot_or_no_systemd();
    let force_boot_only =
        apply_options.boot_only || btrfs::in_btrfs_transaction() || detected_chroot_or_offline;
    if detected_chroot_or_offline && !apply_options.boot_only && !btrfs::in_btrfs_transaction() {
        println!(
            "==> Detected chroot or non-systemd environment; managing systemd units in boot-only mode (skipping --now)."
        );
    }

    // 1. Global files (including /etc/pacman.conf) + global on_change hooks.
    apply_global_files(system_config, &mut working_state, state_file_path)?;

    // 2. Native pacman installs (before users so package-provided shells/groups exist).
    let partial_upgrade_detected =
        packages::apply_pacman_installs(&diff_plan, apply_options.offline)?;
    record_pacman_packages(system_config, &mut working_state, state_file_path)?;

    // 3. Users (create/update before user-scoped backend installs and dotfiles).
    apply_user_creates_and_updates(
        system_config,
        &diff_plan,
        &mut working_state,
        state_file_path,
    )?;

    // 4. Extra custom backend installs (including Lua-defined AUR helpers).
    packages::apply_extra_installs(system_config, &diff_plan)?;
    record_extra_packages(system_config, &mut working_state, state_file_path)?;

    // 5. User files ($HOME dotfiles) + user on_change hooks.
    apply_user_files(
        system_config,
        &system_snapshot,
        &mut working_state,
        state_file_path,
    )?;

    // 6. Disable systemd units BEFORE strict removals so removed users/packages still exist.
    disable_planned_services(
        &diff_plan,
        is_strict_mode,
        force_boot_only,
        &mut working_state,
        state_file_path,
    )?;

    // 7. Strict-mode removals (files -> packages with live kernel+base check -> users).
    apply_strict_removals(
        system_config,
        &system_snapshot,
        &diff_plan,
        is_strict_mode,
        &mut working_state,
        state_file_path,
    )?;

    // 8. Enable systemd units (system, global user, and per-user).
    enable_planned_services(
        system_config,
        &diff_plan,
        is_strict_mode,
        force_boot_only,
        &mut working_state,
        state_file_path,
    )?;

    // 9. Post-apply hooks.
    if !system_config.hooks.post_apply.is_empty() {
        hooks::run_hooks(&system_config.hooks.post_apply)?;
    }

    println!("==> State saved to {}", state_file_path.display());
    if partial_upgrade_detected {
        packages::warn_partial_upgrade_reminder();
    }
    Ok(())
}


fn apply_global_files(
    system_config: &SystemConfig,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_file_paths: BTreeSet<String> =
        working_state.managed_files.iter().cloned().collect();
    let mut pending_on_change_hooks = Vec::new();

    for (target_path_string, file_specification) in &system_config.files {
        match files::apply_file(Path::new(target_path_string), file_specification, None)? {
            files::ApplyFileOutcome::Changed => {
                managed_file_paths.insert(target_path_string.clone());
                pending_on_change_hooks.extend(file_specification.on_change.iter().cloned());
            }
            files::ApplyFileOutcome::Unchanged => {
                managed_file_paths.insert(target_path_string.clone());
            }
            files::ApplyFileOutcome::Skipped => {}
        }
    }

    working_state.managed_files = files::collect_managed_files(&managed_file_paths);
    working_state.save(state_file_path)?;

    if !pending_on_change_hooks.is_empty() {
        hooks::run_hooks(&pending_on_change_hooks)?;
    }
    Ok(())
}


fn record_pacman_packages(
    system_config: &SystemConfig,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_pacman_packages: BTreeSet<String> = working_state
        .managed_packages
        .get(PACMAN_BACKEND_KEY)
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .collect();
    managed_pacman_packages.extend(system_config.packages.pacman.iter().cloned());
    working_state.managed_packages.insert(
        PACMAN_BACKEND_KEY.to_string(),
        managed_pacman_packages.into_iter().collect(),
    );
    working_state.save(state_file_path)
}


fn apply_user_creates_and_updates(
    system_config: &SystemConfig,
    diff_plan: &DiffPlan,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let user_specifications_by_name: BTreeMap<&str, _> = system_config
        .users
        .iter()
        .map(|user_specification| (user_specification.name.as_str(), user_specification))
        .collect();

    for user_change in &diff_plan.users {
        if user_change.kind != UserChangeKind::Remove {
            users::apply_user_change(
                user_change,
                user_specifications_by_name
                    .get(user_change.name.as_str())
                    .copied(),
            )?;
        }
    }

    let mut managed_usernames: BTreeSet<String> =
        working_state.managed_users.iter().cloned().collect();
    for user_specification in &system_config.users {
        managed_usernames.insert(user_specification.name.clone());
    }
    working_state.managed_users = managed_usernames.into_iter().collect();
    working_state.save(state_file_path)
}


fn record_extra_packages(
    system_config: &SystemConfig,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    for (backend_name, declared_packages) in &system_config.packages.extra {
        let mut managed_backend_packages: BTreeSet<String> = working_state
            .managed_packages
            .get(backend_name)
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .collect();
        managed_backend_packages.extend(declared_packages.iter().cloned());
        working_state.managed_packages.insert(
            backend_name.clone(),
            managed_backend_packages.into_iter().collect(),
        );
    }

    working_state.save(state_file_path)
}


fn apply_user_files(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_file_paths: BTreeSet<String> =
        working_state.managed_files.iter().cloned().collect();
    let mut pending_on_change_hooks = Vec::new();

    for user_specification in &system_config.users {
        let user_home_directory = crate::diff::lookup_user_home(&user_specification.name)
            .or_else(|| {
                system_snapshot
                    .users
                    .get(&user_specification.name)
                    .map(|existing_user| existing_user.home.clone())
            })
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for (relative_or_absolute_path, file_specification) in &user_specification.files {
            let resolved_target_path =
                resolve_user_target(&user_home_directory, relative_or_absolute_path);
            let resolved_target_string = resolved_target_path.to_string_lossy().into_owned();
            match files::apply_file(
                &resolved_target_path,
                file_specification,
                Some(&user_specification.name),
            )? {
                files::ApplyFileOutcome::Changed => {
                    managed_file_paths.insert(resolved_target_string);
                    pending_on_change_hooks.extend(file_specification.on_change.iter().cloned());
                }
                files::ApplyFileOutcome::Unchanged => {
                    managed_file_paths.insert(resolved_target_string);
                }
                files::ApplyFileOutcome::Skipped => {}
            }
        }
    }

    working_state.managed_files = files::collect_managed_files(&managed_file_paths);
    working_state.save(state_file_path)?;

    if !pending_on_change_hooks.is_empty() {
        hooks::run_hooks(&pending_on_change_hooks)?;
    }
    Ok(())
}


fn service_state_key(service_scope: &ServiceScope, unit_name: &str) -> String {
    match service_scope {
        ServiceScope::System => format!("{SYSTEM_SERVICE_PREFIX}{unit_name}"),
        ServiceScope::GlobalUser => format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}"),
        ServiceScope::User(username) => format!("{USER_SERVICE_PREFIX}{username}:{unit_name}"),
    }
}


fn collect_declared_files(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
) -> BTreeSet<String> {
    let mut declared_file_paths: BTreeSet<String> = system_config.files.keys().cloned().collect();
    for user_specification in &system_config.users {
        let user_home_directory = crate::diff::lookup_user_home(&user_specification.name)
            .or_else(|| {
                system_snapshot
                    .users
                    .get(&user_specification.name)
                    .map(|existing_user| existing_user.home.clone())
            })
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOME_ROOT).join(&user_specification.name));
        for relative_or_absolute_path in user_specification.files.keys() {
            declared_file_paths.insert(
                resolve_user_target(&user_home_directory, relative_or_absolute_path)
                    .to_string_lossy()
                    .into_owned(),
            );
        }
    }
    declared_file_paths
}


fn collect_declared_services(system_config: &SystemConfig) -> BTreeSet<String> {
    let mut declared_service_keys = BTreeSet::new();
    for unit_name in system_config
        .systemd
        .enable
        .iter()
        .chain(system_config.systemd.enable_boot_only.iter())
    {
        declared_service_keys.insert(format!("{SYSTEM_SERVICE_PREFIX}{unit_name}"));
    }
    for unit_name in &system_config.systemd.global_user_enable {
        declared_service_keys.insert(format!("{GLOBAL_USER_SERVICE_PREFIX}{unit_name}"));
    }
    for user_specification in &system_config.users {
        for unit_name in user_specification
            .systemd
            .enable
            .iter()
            .chain(user_specification.systemd.enable_boot_only.iter())
        {
            declared_service_keys.insert(format!(
                "{USER_SERVICE_PREFIX}{}:{unit_name}",
                user_specification.name
            ));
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
    let mut managed_service_keys: BTreeSet<String> =
        working_state.managed_services.iter().cloned().collect();

    for service_change in &diff_plan.services {
        if !service_change.enable {
            systemd::apply_service(service_change, force_boot_only)?;
            if is_strict_mode {
                managed_service_keys
                    .remove(&service_state_key(&service_change.scope, &service_change.unit));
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
    working_state: &mut State,
    state_file_path: &Path,
) -> Result<()> {
    let mut managed_file_paths: BTreeSet<String> =
        working_state.managed_files.iter().cloned().collect();
    for file_change in &diff_plan.files {
        if file_change.kind == FileChangeKind::Remove {
            files::remove_file(&file_change.path)?;
            managed_file_paths.remove(&file_change.path.to_string_lossy().into_owned());
        }
    }
    if is_strict_mode {
        let declared_file_paths = collect_declared_files(system_config, system_snapshot);
        managed_file_paths.retain(|managed_path_string| {
            declared_file_paths.contains(managed_path_string)
                || Path::new(managed_path_string).exists()
        });
        working_state.managed_files = files::collect_managed_files(&managed_file_paths);
        working_state.save(state_file_path)?;
    }

    packages::apply_strict_package_removals(system_config, diff_plan)?;
    if is_strict_mode {
        working_state.managed_packages.clear();
        working_state.managed_packages.insert(
            PACMAN_BACKEND_KEY.to_string(),
            system_config.packages.pacman.clone(),
        );
        for (backend_name, declared_packages) in &system_config.packages.extra {
            working_state
                .managed_packages
                .insert(backend_name.clone(), declared_packages.clone());
        }
    }

    for user_change in &diff_plan.users {
        if user_change.kind == UserChangeKind::Remove {
            users::apply_user_change(user_change, None)?;
        }
    }
    if is_strict_mode {
        working_state.managed_users = system_config
            .users
            .iter()
            .map(|user_specification| user_specification.name.clone())
            .collect();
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
        let mut combined_service_keys: BTreeSet<String> =
            working_state.managed_services.iter().cloned().collect();
        combined_service_keys.extend(declared_service_keys);
        combined_service_keys
    };
    working_state.managed_services = managed_service_keys.into_iter().collect();
    working_state.save(state_file_path)
}
