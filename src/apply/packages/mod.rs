mod backends;
mod cache;
mod safety;
#[cfg(test)]
mod tests;

#[cfg(test)]
use backends::expand_backend_commands;
#[cfg(test)]
use cache::parse_pkg_archive_name;
pub use cache::resolve_cached_packages;
pub use safety::{
    check_strict_removal_safety, detect_installed_kernels, package_looks_like_kernel_in_sync_db,
};

use std::collections::BTreeSet;
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::ApplyOptions;
use crate::config::SystemConfig;
use crate::diff::DiffPlan;
use backends::run_backend_packages;

const PACMAN_CACHE_DIRECTORY: &str = "/var/cache/pacman/pkg";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum UpgradeFallbackAction {
    Cache,
    Skip,
    Abort,
}


fn build_pacman_upgrade_arguments(operation_flag: &str, packages_to_install: &[String]) -> Vec<String> {
    let mut command_arguments = vec![operation_flag.to_string(), "--needed".into(), "--noconfirm".into()];
    if !packages_to_install.is_empty() {
        command_arguments.push("--".into());
        command_arguments.extend(packages_to_install.iter().cloned());
    }
    command_arguments
}


fn run_pacman(arguments: &[String], context_message: &str, failure_label: &str) -> Result<()> {
    let exit_status = Command::new("pacman")
        .args(arguments)
        .status()
        .with_context(|| context_message.to_string())?;
    if !exit_status.success() {
        bail!("{failure_label} failed with status {exit_status}");
    }
    Ok(())
}


fn run_pacman_offline_upgrade(cached_archive_paths: &[PathBuf], context_message: &str, failure_label: &str) -> Result<()> {
    let mut arguments = vec!["-U".into(), "--needed".into(), "--noconfirm".into(), "--".into()];
    arguments.extend(cached_archive_paths.iter().map(|path| path.to_string_lossy().into_owned()));
    run_pacman(&arguments, context_message, failure_label)
}


fn prompt_upgrade_fallback_io<R: BufRead, W: Write>(
    has_packages_to_install: bool,
    input_reader: &mut R,
    output_writer: &mut W,
) -> Result<UpgradeFallbackAction> {
    loop {
        if has_packages_to_install {
            write!(output_writer, "  [c]ache fallback (-U) / [s]kip packages & continue / [a]bort? ")?;
        } else {
            write!(output_writer, "  [s]kip packages & continue / [a]bort? ")?;
        }
        output_writer.flush()?;
        let mut user_response = String::new();
        if input_reader.read_line(&mut user_response)? == 0 {
            bail!("unexpected EOF while prompting for pacman -Syu fallback");
        }
        match user_response.trim().to_ascii_lowercase().as_str() {
            "c" | "cache" if has_packages_to_install => return Ok(UpgradeFallbackAction::Cache),
            "s" | "skip" => return Ok(UpgradeFallbackAction::Skip),
            "a" | "abort" => return Ok(UpgradeFallbackAction::Abort),
            _ if has_packages_to_install => writeln!(output_writer, "  please enter c, s, or a")?,
            _ => writeln!(output_writer, "  please enter s or a")?,
        }
    }
}


fn handle_upgrade_failure(diff_plan: &DiffPlan, apply_options: &ApplyOptions, failure_description: &str) -> Result<bool> {
    eprintln!("==> Warning: {failure_description}");
    if apply_options.skip_confirm {
        bail!("{failure_description} (aborting under --skip)");
    }
    let stdin_handle = io::stdin();
    let stdout_handle = io::stdout();
    let action = prompt_upgrade_fallback_io(!diff_plan.pacman_install.is_empty(), &mut stdin_handle.lock(), &mut stdout_handle.lock())?;
    match action {
        UpgradeFallbackAction::Cache => {
            let archives = resolve_cached_packages(Path::new(PACMAN_CACHE_DIRECTORY), &diff_plan.pacman_install)?;
            run_pacman_offline_upgrade(&archives, "failed to run `pacman -U` cache fallback", "pacman cache fallback (`pacman -U`)")?;
            Ok(true)
        }
        UpgradeFallbackAction::Skip => {
            println!("==> Skipping pacman upgrade/installs and continuing apply.");
            Ok(false)
        }
        UpgradeFallbackAction::Abort => bail!("aborted after pacman -Syu failure"),
    }
}


/// Stage a full system upgrade (`pacman -Syuw`) and commit it (`pacman -Su`) with declared installs.
pub fn apply_pacman_installs(diff_plan: &DiffPlan, apply_options: &ApplyOptions) -> Result<bool> {
    if apply_options.no_packages {
        return Ok(false);
    }
    if apply_options.offline {
        if diff_plan.pacman_install.is_empty() {
            return Ok(false);
        }
        println!("==> Offline mode: resolving packages from {PACMAN_CACHE_DIRECTORY}...");
        let archives = resolve_cached_packages(Path::new(PACMAN_CACHE_DIRECTORY), &diff_plan.pacman_install)?;
        run_pacman_offline_upgrade(&archives, "failed to run `pacman -U` for offline reinstall", "offline `pacman -U`")?;
        return Ok(true);
    }

    for (operation_flag, context_message) in [
        ("-Syuw", "failed to run `pacman -Syuw` preflight upgrade download"),
        ("-Su", "failed to run `pacman -Su`"),
    ] {
        let arguments = build_pacman_upgrade_arguments(operation_flag, &diff_plan.pacman_install);
        let exit_status = Command::new("pacman").args(&arguments).status().context(context_message)?;
        if !exit_status.success() {
            let failure_description = format!("`pacman {operation_flag}` failed with status {exit_status}");
            return handle_upgrade_failure(diff_plan, apply_options, &failure_description);
        }
    }
    Ok(true)
}


pub fn apply_extra_installs(system_config: &SystemConfig, diff_plan: &DiffPlan) -> Result<()> {
    for (backend_name, package_names) in &diff_plan.extra_install {
        let backend = system_config.backends.get(backend_name).with_context(|| format!("missing backend definition `{backend_name}`"))?;
        run_backend_packages(system_config, backend, &backend.install_cmd, package_names)?;
    }
    Ok(())
}


pub fn apply_strict_package_removals(system_config: &SystemConfig, diff_plan: &DiffPlan) -> Result<()> {
    let mut mark_asdeps: BTreeSet<String> = diff_plan.pacman_mark_asdeps.iter().cloned().collect();
    let mut pacman_remove: Vec<String> = diff_plan.pacman_remove.clone();
    let installed_pacman_db = !diff_plan.pacman_install.is_empty()
        || diff_plan.extra_install.keys().any(|name| system_config.backends.get(name).is_some_and(|backend| backend.uses_pacman_db));
    if installed_pacman_db && !pacman_remove.is_empty() {
        if let Ok(live_local_db) = crate::diff::probe::probe_pacman_local_db() {
            let live_required = crate::diff::pacman::compute_live_required_installed(system_config, &live_local_db);
            let mut filtered_remove = Vec::with_capacity(pacman_remove.len());
            for package_name in pacman_remove {
                if live_required.contains(&package_name) {
                    if live_local_db.get(&package_name).is_some_and(|info| info.explicit) {
                        mark_asdeps.insert(package_name);
                    }
                } else {
                    filtered_remove.push(package_name);
                }
            }
            pacman_remove = filtered_remove;
        }
    }

    if !diff_plan.pacman_mark_explicit.is_empty() {
        let mut arguments = vec!["-D".into(), "--asexplicit".into(), "--noconfirm".into(), "--".into()];
        arguments.extend(diff_plan.pacman_mark_explicit.iter().cloned());
        run_pacman(&arguments, "failed to run `pacman -D --asexplicit`", "pacman mark-explicit")?;
    }
    if !mark_asdeps.is_empty() {
        let mut arguments = vec!["-D".into(), "--asdeps".into(), "--noconfirm".into(), "--".into()];
        arguments.extend(mark_asdeps.iter().cloned());
        run_pacman(&arguments, "failed to run `pacman -D --asdeps`", "pacman mark-asdeps")?;
    }

    let mut ran_pacman_db_extra_remove = false;
    for (backend_name, package_names) in &diff_plan.extra_remove {
        let backend = system_config.backends.get(backend_name).with_context(|| format!("missing backend definition `{backend_name}`"))?;
        if backend.uses_pacman_db && !backend.remove_cmd.is_empty() {
            run_backend_packages(system_config, backend, &backend.remove_cmd, package_names)?;
            ran_pacman_db_extra_remove = true;
        }
    }
    if ran_pacman_db_extra_remove && !pacman_remove.is_empty() {
        if let Ok(live_local_db) = crate::diff::probe::probe_pacman_local_db() {
            pacman_remove.retain(|name| live_local_db.contains_key(name));
        }
    }
    if !pacman_remove.is_empty() {
        check_strict_removal_safety(&detect_installed_kernels()?, &pacman_remove, false)?;
        let mut arguments = vec!["-Rns".into(), "--noconfirm".into(), "--".into()];
        arguments.extend(pacman_remove.iter().cloned());
        run_pacman(&arguments, "failed to run `pacman -Rns`", "pacman remove")?;
    }
    for (backend_name, package_names) in &diff_plan.extra_remove {
        let backend = system_config.backends.get(backend_name).with_context(|| format!("missing backend definition `{backend_name}`"))?;
        if !backend.uses_pacman_db && !backend.remove_cmd.is_empty() {
            run_backend_packages(system_config, backend, &backend.remove_cmd, package_names)?;
        }
    }
    Ok(())
}
