use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use anyhow::{bail, Result};

use crate::config::{FileSpec, SystemConfig, SystemdSpec};

const MAX_OCTAL_FILE_MODE: u32 = 0o7777;
const SINGLE_PACKAGE_PLACEHOLDER: &str = "{pkg}";
const BATCH_PACKAGES_PLACEHOLDER: &str = "{pkgs}";


fn resolve_file_spec(
    mut file_specification: FileSpec,
    config_directory: &Path,
    entry_label: &str,
) -> Result<FileSpec> {
    let source_kind_count = usize::from(file_specification.source.is_some())
        + usize::from(file_specification.content.is_some())
        + usize::from(file_specification.symlink.is_some());

    if source_kind_count != 1 {
        bail!(
            "file entry `{entry_label}` must specify exactly one of `source`, `content`, or `symlink`"
        );
    }

    if let Some(ref source_file_path) = file_specification.source {
        let resolved_source_path = if source_file_path.is_relative() {
            config_directory.join(source_file_path)
        } else {
            source_file_path.clone()
        };
        if !resolved_source_path.is_file() {
            bail!(
                "file entry `{entry_label}` source not found or is not a file: {}",
                resolved_source_path.display()
            );
        }
        file_specification.source = Some(resolved_source_path);
    }

    if let Some(ref mode_text) = file_specification.mode {
        match u32::from_str_radix(mode_text, 8) {
            Ok(parsed_mode) if parsed_mode <= MAX_OCTAL_FILE_MODE => {}
            Ok(_) => bail!(
                "file entry `{entry_label}` has out-of-range octal mode `{mode_text}` (max 7777)"
            ),
            Err(_) => bail!("file entry `{entry_label}` has invalid octal mode `{mode_text}`"),
        }
    }

    if file_specification.symlink.is_some() && !file_specification.validate_cmd.is_empty() {
        bail!("file entry `{entry_label}` cannot set `validate_cmd` on a symlink entry");
    }

    Ok(file_specification)
}


fn validate_username(username: &str) -> Result<()> {
    if username.trim().is_empty() {
        bail!("user entry has empty `name`");
    }
    if username.starts_with('-')
        || username
            .chars()
            .any(|character| character.is_whitespace() || character == ':' || character == '/')
    {
        bail!(
            "invalid user name `{username}` (must not start with `-` or contain whitespace, `:`, or `/`)"
        );
    }
    Ok(())
}


fn validate_package_name(package_name: &str, scope_label: &str) -> Result<()> {
    if package_name.trim().is_empty() {
        bail!("empty package name in `{scope_label}`");
    }
    if package_name.starts_with('-') || package_name.chars().any(char::is_whitespace) {
        bail!(
            "invalid package name `{package_name}` in `{scope_label}` (must not start with `-` or contain whitespace)"
        );
    }
    Ok(())
}


fn check_systemd_conflicts(systemd_specification: &SystemdSpec, scope_label: &str) -> Result<()> {
    let enabled_unit_names: BTreeSet<&str> = systemd_specification
        .enable
        .iter()
        .chain(systemd_specification.enable_boot_only.iter())
        .map(String::as_str)
        .collect();
    for unit_name in systemd_specification
        .disable
        .iter()
        .chain(systemd_specification.disable_boot_only.iter())
    {
        if enabled_unit_names.contains(unit_name.as_str()) {
            bail!(
                "contradictory {scope_label} declaration: `{unit_name}` is in both enable and disable lists"
            );
        }
    }
    let global_enabled_unit_names: BTreeSet<&str> = systemd_specification
        .global_user_enable
        .iter()
        .map(String::as_str)
        .collect();
    for unit_name in &systemd_specification.global_user_disable {
        if global_enabled_unit_names.contains(unit_name.as_str()) {
            bail!(
                "contradictory {scope_label} declaration: `{unit_name}` is in both global_user_enable and global_user_disable"
            );
        }
    }
    Ok(())
}


pub fn validate_backend_command_template(
    backend_name: &str,
    command_field_name: &str,
    command_template: &[String],
) -> Result<()> {
    let mut has_single_placeholder = false;
    let mut has_batch_placeholder = false;
    for argument_part in command_template {
        if argument_part.contains(SINGLE_PACKAGE_PLACEHOLDER) {
            has_single_placeholder = true;
        }
        if argument_part.contains(BATCH_PACKAGES_PLACEHOLDER) {
            if argument_part != BATCH_PACKAGES_PLACEHOLDER {
                bail!(
                    "`{{pkgs}}` must appear as a standalone argument in backend `{backend_name}` {command_field_name}"
                );
            }
            has_batch_placeholder = true;
        }
    }
    if has_single_placeholder && has_batch_placeholder {
        bail!(
            "backend `{backend_name}` {command_field_name} cannot mix `{{pkg}}` and `{{pkgs}}` placeholders"
        );
    }
    Ok(())
}


pub fn normalize_and_validate(
    mut system_config: SystemConfig,
    config_directory: &Path,
) -> Result<SystemConfig> {
    check_systemd_conflicts(&system_config.systemd, "systemd")?;

    let mut seen_usernames = BTreeSet::new();
    let mut normalized_users = Vec::with_capacity(system_config.users.len());
    for mut user_specification in system_config.users {
        validate_username(&user_specification.name)?;
        if !seen_usernames.insert(user_specification.name.clone()) {
            bail!("duplicate user declaration: `{}`", user_specification.name);
        }
        if !user_specification.systemd.global_user_enable.is_empty()
            || !user_specification.systemd.global_user_disable.is_empty()
        {
            bail!(
                "user `{}` cannot set `global_user_enable`/`global_user_disable` (declare them under top-level `systemd`)",
                user_specification.name
            );
        }
        check_systemd_conflicts(
            &user_specification.systemd,
            &format!("user:{}:systemd", user_specification.name),
        )?;
        let mut normalized_user_files = BTreeMap::new();
        for (target_path_key, file_specification) in user_specification.files {
            let entry_label = format!("user:{}:{target_path_key}", user_specification.name);
            normalized_user_files.insert(
                target_path_key,
                resolve_file_spec(file_specification, config_directory, &entry_label)?,
            );
        }
        user_specification.files = normalized_user_files;
        normalized_users.push(user_specification);
    }
    system_config.users = normalized_users;

    for package_name in &system_config.packages.pacman {
        validate_package_name(package_name, "packages.pacman")?;
    }
    for (backend_name, package_names) in &system_config.packages.extra {
        for package_name in package_names {
            validate_package_name(package_name, &format!("packages.extra.{backend_name}"))?;
        }
    }

    for backend_name in system_config.packages.extra.keys() {
        if !system_config.backends.contains_key(backend_name) {
            bail!(
                "packages.extra references unknown backend `{backend_name}` (define it under `backends`)"
            );
        }
    }

    for (backend_name, backend_specification) in &system_config.backends {
        if backend_specification.install_cmd.is_empty() {
            bail!("backend `{backend_name}` must define a non-empty `install_cmd`");
        }
        validate_backend_command_template(
            backend_name,
            "install_cmd",
            &backend_specification.install_cmd,
        )?;
        if !backend_specification.remove_cmd.is_empty() {
            validate_backend_command_template(
                backend_name,
                "remove_cmd",
                &backend_specification.remove_cmd,
            )?;
        }
        if backend_specification.as_user && system_config.primary_user().is_none() {
            bail!(
                "backend `{backend_name}` sets `as_user = true`, but no user is declared in `users`"
            );
        }
    }

    let mut normalized_global_files = BTreeMap::new();
    for (target_path_key, file_specification) in system_config.files {
        if !Path::new(&target_path_key).is_absolute() {
            bail!("global file target `{target_path_key}` must be an absolute path");
        }
        let resolved_file_specification =
            resolve_file_spec(file_specification, config_directory, &target_path_key)?;
        normalized_global_files.insert(target_path_key, resolved_file_specification);
    }
    system_config.files = normalized_global_files;

    Ok(system_config)
}
