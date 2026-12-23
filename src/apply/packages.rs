use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::privilege::run_as_user_status;
use crate::config::{BackendSpec, SystemConfig};
use crate::diff::{probe_outdated_packages, DiffPlan};

const PACMAN_CACHE_DIRECTORY: &str = "/var/cache/pacman/pkg";
const KERNEL_MODULES_DIRECTORY: &str = "/usr/lib/modules";
const BASE_META_PACKAGE_NAME: &str = "base";
const VALID_PACKAGE_EXTENSIONS: &[&str] = &["zst", "xz", "gz", "bz2", "lz4", "lzo", "Z"];
const SINGLE_PACKAGE_PLACEHOLDER: &str = "{pkg}";
const BATCH_PACKAGES_PLACEHOLDER: &str = "{pkgs}";


/// Intelligently detect installed kernel packages by inspecting `/usr/lib/modules/*/vmlinuz`
/// and querying `pacman -Qoq` for the owning package(s). Works across `linux`, `linux-lts`,
/// `linux-zen`, `linux-cachyos*`, `linux-tkg-*`, etc.
pub fn detect_installed_kernels() -> Result<BTreeSet<String>> {
    let modules_directory = Path::new(KERNEL_MODULES_DIRECTORY);
    if !modules_directory.is_dir() {
        return Ok(BTreeSet::new());
    }

    let mut vmlinuz_file_paths: Vec<PathBuf> = Vec::new();
    for directory_entry in
        fs::read_dir(modules_directory).context("failed to read /usr/lib/modules")?
    {
        let module_entry = directory_entry?;
        let candidate_kernel_path = module_entry.path().join("vmlinuz");
        if candidate_kernel_path.is_file() {
            vmlinuz_file_paths.push(candidate_kernel_path);
        }
    }

    if vmlinuz_file_paths.is_empty() {
        return Ok(BTreeSet::new());
    }

    let mut installed_kernel_packages: BTreeSet<String> = BTreeSet::new();
    for kernel_image_path in &vmlinuz_file_paths {
        let command_output = Command::new("pacman")
            .args(["-Qoq", "--"])
            .arg(kernel_image_path)
            .output()
            .with_context(|| {
                format!(
                    "failed to run `pacman -Qoq` on {}",
                    kernel_image_path.display()
                )
            })?;
        if command_output.status.success() {
            for output_line in String::from_utf8_lossy(&command_output.stdout).lines() {
                let package_name = output_line.trim();
                if !package_name.is_empty() {
                    installed_kernel_packages.insert(package_name.to_string());
                }
            }
        } else {
            eprintln!(
                "warning: ignoring unowned kernel image {} (not owned by a pacman package)",
                kernel_image_path.display()
            );
        }
    }
    Ok(installed_kernel_packages)
}


/// Heuristic check against the pacman sync DB for whether a package being installed
/// provides a Linux kernel (depends on both `kmod` and `initramfs`).
pub fn package_looks_like_kernel_in_sync_db(package_name: &str) -> bool {
    let Ok(command_output) = Command::new("pacman")
        .env("LC_ALL", "C")
        .args(["-Si", "--", package_name])
        .output()
    else {
        return false;
    };
    if !command_output.status.success() {
        return false;
    }
    let sync_info_text = String::from_utf8_lossy(&command_output.stdout);
    for info_line in sync_info_text.lines() {
        if let Some(depends_field) = info_line.strip_prefix("Depends On") {
            let depends_value = depends_field.trim_start_matches([' ', ':']);
            let dependency_tokens: Vec<&str> = depends_value.split_whitespace().collect();
            let depends_on_initramfs = dependency_tokens.iter().any(|dependency_token| {
                *dependency_token == "initramfs"
                    || dependency_token.starts_with("mkinitcpio")
                    || dependency_token.starts_with("dracut")
            });
            let depends_on_kmod = dependency_tokens
                .iter()
                .any(|dependency_token| {
                    *dependency_token == "kmod" || dependency_token.starts_with("kmod=")
                });
            if depends_on_initramfs && depends_on_kmod {
                return true;
            }
        }
    }
    false
}


/// Refuse strict-mode removals that would uninstall `base` or the last remaining kernel.
pub fn check_strict_removal_safety(
    installed_kernel_packages: &BTreeSet<String>,
    removal_package_list: &[String],
    replacement_kernel_planned: bool,
) -> Result<()> {
    if removal_package_list
        .iter()
        .any(|package_name| package_name == BASE_META_PACKAGE_NAME)
    {
        bail!(
            "safety failsafe: refusing to remove `base` package in strict mode (declare \"base\" in packages.pacman)"
        );
    }

    if !installed_kernel_packages.is_empty() {
        let removal_package_set: BTreeSet<&str> =
            removal_package_list.iter().map(String::as_str).collect();
        let remaining_kernel_count = installed_kernel_packages
            .iter()
            .filter(|kernel_package_name| {
                !removal_package_set.contains(kernel_package_name.as_str())
            })
            .count();
        if remaining_kernel_count == 0 && !replacement_kernel_planned {
            let kernel_names: Vec<&str> = installed_kernel_packages
                .iter()
                .map(String::as_str)
                .collect();
            bail!(
                "safety failsafe: refusing to remove all installed kernel package(s) ({}) without a replacement kernel declared in packages.pacman",
                kernel_names.join(", ")
            );
        }
    }

    Ok(())
}


/// Parse an Arch package archive filename like `linux-cachyos-lts-6.12.1-1-x86_64.pkg.tar.zst`
/// into `(package_name, "pkgver-pkgrel")`. Rejects `.sig`, `.part`, `.tmp`, and other incomplete files.
pub fn parse_pkg_archive_name(archive_filename: &str) -> Option<(String, String)> {
    let archive_stem = if let Some(uncompressed_stem) = archive_filename.strip_suffix(".pkg.tar") {
        uncompressed_stem
    } else {
        let marker_index = archive_filename.find(".pkg.tar.")?;
        let compression_extension = &archive_filename[marker_index + ".pkg.tar.".len()..];
        if !VALID_PACKAGE_EXTENSIONS.contains(&compression_extension) {
            return None;
        }
        &archive_filename[..marker_index]
    };
    let mut name_parts = archive_stem.rsplitn(4, '-');
    let _architecture = name_parts.next()?;
    let package_release = name_parts.next()?;
    let package_version = name_parts.next()?;
    let package_name = name_parts.next()?;
    if package_name.is_empty() || package_version.is_empty() || package_release.is_empty() {
        return None;
    }
    Some((
        package_name.to_string(),
        format!("{package_version}-{package_release}"),
    ))
}


fn compare_pkg_versions(first_version: &str, second_version: &str) -> Ordering {
    if let Ok(command_output) = Command::new("vercmp")
        .args([first_version, second_version])
        .output()
    {
        if command_output.status.success() {
            if let Ok(comparison_result) = String::from_utf8_lossy(&command_output.stdout)
                .trim()
                .parse::<i32>()
            {
                return comparison_result.cmp(&0);
            }
        }
    }
    first_version.cmp(second_version)
}


/// Find the latest cached archive in `cache_directory` for every requested package name.
pub fn resolve_cached_packages(
    cache_directory: &Path,
    requested_packages: &[String],
) -> Result<Vec<PathBuf>> {
    if !cache_directory.is_dir() {
        bail!(
            "pacman package cache directory does not exist: {}",
            cache_directory.display()
        );
    }

    let wanted_package_set: BTreeSet<&str> =
        requested_packages.iter().map(String::as_str).collect();
    let mut newest_archive_by_package: BTreeMap<String, (String, PathBuf)> = BTreeMap::new();

    for directory_entry in fs::read_dir(cache_directory).with_context(|| {
        format!(
            "failed to read pacman cache dir {}",
            cache_directory.display()
        )
    })? {
        let cache_entry = directory_entry?;
        let entry_file_name = cache_entry.file_name();
        let entry_file_name_string = entry_file_name.to_string_lossy();
        let Some((package_name, package_version)) =
            parse_pkg_archive_name(&entry_file_name_string)
        else {
            continue;
        };
        if !wanted_package_set.contains(package_name.as_str()) {
            continue;
        }
        let archive_full_path = cache_entry.path();
        match newest_archive_by_package.get(&package_name) {
            Some((current_best_version, _))
                if compare_pkg_versions(&package_version, current_best_version)
                    != Ordering::Greater => {}
            _ => {
                newest_archive_by_package
                    .insert(package_name, (package_version, archive_full_path));
            }
        }
    }

    let mut resolved_archive_paths = Vec::with_capacity(requested_packages.len());
    let mut missing_package_names = Vec::new();
    for package_name in requested_packages {
        if let Some((_, archive_path)) = newest_archive_by_package.get(package_name) {
            resolved_archive_paths.push(archive_path.clone());
        } else {
            missing_package_names.push(package_name.as_str());
        }
    }

    if !missing_package_names.is_empty() {
        bail!(
            "offline cache reinstall missing package(s) in {}: {}",
            cache_directory.display(),
            missing_package_names.join(", ")
        );
    }

    Ok(resolved_archive_paths)
}


pub fn warn_partial_upgrade(outdated_packages: &[String]) {
    eprintln!();
    eprintln!("========================================================================");
    eprintln!(
        "WARNING: PARTIAL UPGRADE DETECTED ({} outdated package(s))",
        outdated_packages.len()
    );
    eprintln!("  Installing packages while the system is behind the sync database can");
    eprintln!("  cause library/ABI mismatches. This is allowed for system recovery,");
    eprintln!("  but please investigate why the system is out of date and run:");
    eprintln!("      sudo pacman -Syu");
    eprintln!("========================================================================");
    eprintln!();
}


pub fn warn_partial_upgrade_reminder() {
    eprintln!();
    eprintln!("==> Reminder: a partial upgrade occurred during this apply.");
    eprintln!("    Please investigate and run `sudo pacman -Syu` when recovery is complete.");
}


/// Phase: Install native pacman packages with `-Sw` preflight staging and offline cache fallback.
/// Returns `true` if a partial-upgrade condition was detected.
pub fn apply_pacman_installs(diff_plan: &DiffPlan, offline_mode: bool) -> Result<bool> {
    if diff_plan.pacman_install.is_empty() {
        return Ok(false);
    }

    let outdated_packages = probe_outdated_packages();
    let partial_upgrade_detected = !outdated_packages.is_empty();
    if partial_upgrade_detected {
        warn_partial_upgrade(&outdated_packages);
    }

    if offline_mode {
        println!(
            "==> Offline mode: resolving packages from {}...",
            PACMAN_CACHE_DIRECTORY
        );
        let cached_archive_paths = resolve_cached_packages(
            Path::new(PACMAN_CACHE_DIRECTORY),
            &diff_plan.pacman_install,
        )?;
        let mut upgrade_arguments = vec![
            "-U".to_string(),
            "--needed".to_string(),
            "--noconfirm".to_string(),
            "--".to_string(),
        ];
        for archive_path in cached_archive_paths {
            upgrade_arguments.push(archive_path.to_string_lossy().into_owned());
        }
        let exit_status = Command::new("pacman")
            .args(&upgrade_arguments)
            .status()
            .context("failed to run `pacman -U` for offline reinstall")?;
        if !exit_status.success() {
            bail!("offline `pacman -U` failed with status {exit_status}");
        }
        return Ok(partial_upgrade_detected);
    }

    // Two-phase staging: download and verify signatures/deps before installing.
    let mut download_stage_arguments = vec![
        "-Sw".to_string(),
        "--needed".to_string(),
        "--noconfirm".to_string(),
        "--".to_string(),
    ];
    download_stage_arguments.extend(diff_plan.pacman_install.iter().cloned());
    let download_stage_status = Command::new("pacman")
        .args(&download_stage_arguments)
        .status()
        .context("failed to run `pacman -Sw` preflight download")?;

    if !download_stage_status.success() {
        eprintln!(
            "==> Warning: `pacman -Sw` failed (status {download_stage_status}); attempting reinstall from local cache ({PACMAN_CACHE_DIRECTORY})..."
        );
        match resolve_cached_packages(
            Path::new(PACMAN_CACHE_DIRECTORY),
            &diff_plan.pacman_install,
        ) {
            Ok(cached_archive_paths) => {
                let mut upgrade_arguments = vec![
                    "-U".to_string(),
                    "--needed".to_string(),
                    "--noconfirm".to_string(),
                    "--".to_string(),
                ];
                for archive_path in cached_archive_paths {
                    upgrade_arguments.push(archive_path.to_string_lossy().into_owned());
                }
                let fallback_exit_status = Command::new("pacman")
                    .args(&upgrade_arguments)
                    .status()
                    .context("failed to run `pacman -U` cache fallback")?;
                if !fallback_exit_status.success() {
                    bail!("pacman cache fallback (`pacman -U`) failed with status {fallback_exit_status}");
                }
                return Ok(partial_upgrade_detected);
            }
            Err(cache_lookup_error) => {
                bail!(
                    "pacman download staging (`-Sw`) failed with status {download_stage_status}, and cache fallback also failed: {cache_lookup_error}"
                );
            }
        }
    }

    let mut install_arguments = vec![
        "-S".to_string(),
        "--needed".to_string(),
        "--noconfirm".to_string(),
        "--".to_string(),
    ];
    install_arguments.extend(diff_plan.pacman_install.iter().cloned());
    let install_exit_status = Command::new("pacman")
        .args(&install_arguments)
        .status()
        .context("failed to run `pacman -S`")?;
    if !install_exit_status.success() {
        bail!("pacman install failed with status {install_exit_status}");
    }

    Ok(partial_upgrade_detected)
}


/// Phase: Install custom backend packages (including Lua-defined AUR helpers).
pub fn apply_extra_installs(
    system_config: &SystemConfig,
    diff_plan: &DiffPlan,
) -> Result<()> {
    for (backend_name, package_names) in &diff_plan.extra_install {
        let backend_specification = system_config
            .backends
            .get(backend_name)
            .with_context(|| format!("missing backend definition `{backend_name}`"))?;
        run_backend_packages(
            system_config,
            backend_specification,
            &backend_specification.install_cmd,
            package_names,
        )?;
    }

    Ok(())
}


/// Phase: Strict-mode package install-reason updates and removals
/// (re-verifies live kernel + `base` failsafe first).
pub fn apply_strict_package_removals(
    system_config: &SystemConfig,
    diff_plan: &DiffPlan,
) -> Result<()> {
    let mut mark_asdeps: BTreeSet<String> = diff_plan.pacman_mark_asdeps.iter().cloned().collect();
    let mut pacman_remove: Vec<String> = diff_plan.pacman_remove.clone();

    // If earlier install phases added pacman-DB packages whose dependencies were not known from
    // the sync DB during initial diff (e.g. AUR or offline packages), re-check the live local DB
    // so any newly-required package is demoted to `--asdeps` instead of removed.
    let installed_pacman_db_packages = !diff_plan.pacman_install.is_empty()
        || diff_plan.extra_install.keys().any(|backend_name| {
            system_config
                .backends
                .get(backend_name)
                .is_some_and(|backend| backend.uses_pacman_db)
        });
    if installed_pacman_db_packages && !pacman_remove.is_empty() {
        if let Ok(live_local_db) = crate::diff::probe::probe_pacman_local_db() {
            let live_required =
                crate::diff::pacman::compute_live_required_installed(system_config, &live_local_db);
            let mut filtered_remove = Vec::with_capacity(pacman_remove.len());
            for package_name in pacman_remove {
                if live_required.contains(&package_name) {
                    if live_local_db
                        .get(&package_name)
                        .is_some_and(|info| info.explicit)
                    {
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
        let mut explicit_arguments = vec![
            "-D".to_string(),
            "--asexplicit".to_string(),
            "--noconfirm".to_string(),
            "--".to_string(),
        ];
        explicit_arguments.extend(diff_plan.pacman_mark_explicit.iter().cloned());
        let exit_status = Command::new("pacman")
            .args(&explicit_arguments)
            .status()
            .context("failed to run `pacman -D --asexplicit`")?;
        if !exit_status.success() {
            bail!("pacman mark-explicit failed with status {exit_status}");
        }
    }

    if !mark_asdeps.is_empty() {
        let mut asdeps_arguments = vec![
            "-D".to_string(),
            "--asdeps".to_string(),
            "--noconfirm".to_string(),
            "--".to_string(),
        ];
        asdeps_arguments.extend(mark_asdeps.iter().cloned());
        let exit_status = Command::new("pacman")
            .args(&asdeps_arguments)
            .status()
            .context("failed to run `pacman -D --asdeps`")?;
        if !exit_status.success() {
            bail!("pacman mark-asdeps failed with status {exit_status}");
        }
    }

    let mut ran_pacman_db_extra_remove = false;
    for (backend_name, package_names) in &diff_plan.extra_remove {
        let backend_specification = system_config
            .backends
            .get(backend_name)
            .with_context(|| format!("missing backend definition `{backend_name}`"))?;
        if !backend_specification.uses_pacman_db || backend_specification.remove_cmd.is_empty() {
            continue;
        }
        run_backend_packages(
            system_config,
            backend_specification,
            &backend_specification.remove_cmd,
            package_names,
        )?;
        ran_pacman_db_extra_remove = true;
    }

    if ran_pacman_db_extra_remove && !pacman_remove.is_empty() {
        if let Ok(live_local_db) = crate::diff::probe::probe_pacman_local_db() {
            pacman_remove.retain(|package_name| live_local_db.contains_key(package_name));
        }
    }

    if !pacman_remove.is_empty() {
        let live_installed_kernels = detect_installed_kernels()?;
        check_strict_removal_safety(&live_installed_kernels, &pacman_remove, false)?;

        let mut remove_arguments = vec![
            "-Rns".to_string(),
            "--noconfirm".to_string(),
            "--".to_string(),
        ];
        remove_arguments.extend(pacman_remove.iter().cloned());
        let exit_status = Command::new("pacman")
            .args(&remove_arguments)
            .status()
            .context("failed to run `pacman -Rns`")?;
        if !exit_status.success() {
            bail!("pacman remove failed with status {exit_status}");
        }
    }

    for (backend_name, package_names) in &diff_plan.extra_remove {
        let backend_specification = system_config
            .backends
            .get(backend_name)
            .with_context(|| format!("missing backend definition `{backend_name}`"))?;
        if backend_specification.uses_pacman_db || backend_specification.remove_cmd.is_empty() {
            continue;
        }
        run_backend_packages(
            system_config,
            backend_specification,
            &backend_specification.remove_cmd,
            package_names,
        )?;
    }

    Ok(())
}


fn expand_backend_commands(
    command_template: &[String],
    package_names: &[String],
) -> Vec<Vec<String>> {
    if package_names.is_empty() {
        return Vec::new();
    }

    let uses_batch_placeholder = command_template
        .iter()
        .any(|argument_part| argument_part == BATCH_PACKAGES_PLACEHOLDER);
    if uses_batch_placeholder {
        let mut expanded_command = Vec::new();
        for argument_part in command_template {
            if argument_part == BATCH_PACKAGES_PLACEHOLDER {
                expanded_command.extend(package_names.iter().cloned());
            } else {
                expanded_command.push(argument_part.clone());
            }
        }
        return vec![expanded_command];
    }

    let mut expanded_commands = Vec::new();
    for package_name in package_names {
        let rendered_command: Vec<String> = command_template
            .iter()
            .map(|argument_part| argument_part.replace(SINGLE_PACKAGE_PLACEHOLDER, package_name))
            .collect();
        expanded_commands.push(rendered_command);
    }
    expanded_commands
}


fn run_backend_packages(
    system_config: &SystemConfig,
    backend_specification: &BackendSpec,
    command_template: &[String],
    package_names: &[String],
) -> Result<()> {
    let expanded_commands = expand_backend_commands(command_template, package_names);
    for rendered_command in expanded_commands {
        let program_name = rendered_command
            .first()
            .context("backend command template is empty")?;
        let program_arguments = &rendered_command[1..];

        if backend_specification.as_user {
            let target_username = system_config
                .primary_user()
                .context("backend sets as_user = true but no user is declared")?;
            run_as_user_status(target_username, program_name, program_arguments)?;
        } else {
            let exit_status = Command::new(program_name)
                .args(program_arguments)
                .status()
                .with_context(|| format!("failed to run backend command `{program_name}`"))?;
            if !exit_status.success() {
                bail!("backend command `{program_name}` failed with status {exit_status}");
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn strict_removal_failsafe_protects_base_and_last_kernel() {
        let mut installed_kernels = BTreeSet::new();
        installed_kernels.insert("linux-cachyos".to_string());
        installed_kernels.insert("linux-cachyos-lts".to_string());

        // Removing base is always blocked.
        let base_removal_error =
            check_strict_removal_safety(&installed_kernels, &["base".to_string()], false)
                .expect_err("must block base removal");
        assert!(base_removal_error.to_string().contains("base"));

        // Removing 1 of 2 kernels is allowed.
        check_strict_removal_safety(&installed_kernels, &["linux-cachyos".to_string()], false)
            .expect("removing one kernel when another remains should pass");

        // Removing ALL kernels without replacement is blocked.
        let both_kernels = vec!["linux-cachyos".to_string(), "linux-cachyos-lts".to_string()];
        let all_kernels_error =
            check_strict_removal_safety(&installed_kernels, &both_kernels, false)
                .expect_err("must block removing all kernels");
        assert!(all_kernels_error.to_string().contains("kernel"));

        // Removing ALL kernels WITH replacement planned is allowed.
        check_strict_removal_safety(&installed_kernels, &both_kernels, true)
            .expect("replacing kernel should be allowed");
    }


    #[test]
    fn expands_backend_commands_for_single_and_batch_placeholders() {
        let package_names = vec!["alpha".to_string(), "beta".to_string()];

        let batch_template = vec![
            "helper".to_string(),
            "-S".to_string(),
            "--".to_string(),
            "{pkgs}".to_string(),
        ];
        assert_eq!(
            expand_backend_commands(&batch_template, &package_names),
            vec![vec![
                "helper".to_string(),
                "-S".to_string(),
                "--".to_string(),
                "alpha".to_string(),
                "beta".to_string(),
            ]]
        );

        let single_template = vec![
            "flatpak".to_string(),
            "install".to_string(),
            "--app={pkg}".to_string(),
        ];
        assert_eq!(
            expand_backend_commands(&single_template, &package_names),
            vec![
                vec![
                    "flatpak".to_string(),
                    "install".to_string(),
                    "--app=alpha".to_string(),
                ],
                vec![
                    "flatpak".to_string(),
                    "install".to_string(),
                    "--app=beta".to_string(),
                ],
            ]
        );
        assert!(expand_backend_commands(&batch_template, &[]).is_empty());
    }


    #[test]
    fn parses_arch_package_archive_filenames() {
        assert_eq!(
            parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar.zst"),
            Some(("tree".to_string(), "2.1.3-1".to_string()))
        );
        assert_eq!(
            parse_pkg_archive_name("linux-cachyos-lts-6.12.1-2-x86_64_v3.pkg.tar.zst"),
            Some(("linux-cachyos-lts".to_string(), "6.12.1-2".to_string()))
        );
        assert_eq!(
            parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar.zst.sig"),
            None
        );
        assert_eq!(
            parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar.zst.part"),
            None
        );
        assert_eq!(
            parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar.zst.tmp"),
            None
        );
        assert_eq!(
            parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar"),
            Some(("tree".to_string(), "2.1.3-1".to_string()))
        );
        assert_eq!(parse_pkg_archive_name("not-a-package.tar.gz"), None);
    }


    #[test]
    fn resolves_latest_cached_package_without_prefix_collision() {
        let cache_directory =
            std::env::temp_dir().join(format!("archdevel-cache-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&cache_directory);
        fs::create_dir_all(&cache_directory).unwrap();

        fs::write(cache_directory.join("git-2.45.0-1-x86_64.pkg.tar.zst"), b"").unwrap();
        fs::write(cache_directory.join("git-2.46.0-1-x86_64.pkg.tar.zst"), b"").unwrap();
        fs::write(
            cache_directory.join("git-2.46.0-1-x86_64.pkg.tar.zst.sig"),
            b"",
        )
        .unwrap();
        fs::write(
            cache_directory.join("git-2.99.0-1-x86_64.pkg.tar.zst.part"),
            b"",
        )
        .unwrap();
        fs::write(
            cache_directory.join("git-lfs-3.5.1-1-x86_64.pkg.tar.zst"),
            b"",
        )
        .unwrap();

        let resolved_archives = resolve_cached_packages(&cache_directory, &["git".to_string()])
            .expect("git should resolve from cache");
        assert_eq!(
            resolved_archives,
            vec![cache_directory.join("git-2.46.0-1-x86_64.pkg.tar.zst")]
        );

        let missing_package_error = resolve_cached_packages(
            &cache_directory,
            &["git".to_string(), "missing-pkg".to_string()],
        )
        .expect_err("missing package should fail");
        assert!(missing_package_error.to_string().contains("missing-pkg"));

        let _ = fs::remove_dir_all(&cache_directory);
    }
}
