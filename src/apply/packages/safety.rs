use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

const KERNEL_MODULES_DIRECTORY: &str = "/usr/lib/modules";
const BASE_META_PACKAGE_NAME: &str = "base";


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
