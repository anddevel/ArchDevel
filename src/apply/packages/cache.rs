use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

const VALID_PACKAGE_EXTENSIONS: &[&str] = &["zst", "xz", "gz", "bz2", "lz4", "lzo", "Z"];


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
