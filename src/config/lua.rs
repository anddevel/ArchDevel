use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use mlua::{Lua, LuaSerdeExt, Value};

use crate::config::{FileSpec, SystemConfig, SystemdSpec};

const MAX_OCTAL_FILE_MODE: u32 = 0o7777;
const SINGLE_PACKAGE_PLACEHOLDER: &str = "{pkg}";
const BATCH_PACKAGES_PLACEHOLDER: &str = "{pkgs}";
const MERGE_HELPER_LUA: &str = r#"
archdevel = archdevel or {}

local function is_array(candidate_table)
    if type(candidate_table) ~= "table" then
        return false
    end
    local key_count = 0
    for key, _ in pairs(candidate_table) do
        if type(key) ~= "number" or key < 1 or math.floor(key) ~= key then
            return false
        end
        key_count = key_count + 1
    end
    return key_count == #candidate_table
end

local function is_string_array(candidate_table)
    if not is_array(candidate_table) then
        return false
    end
    for index = 1, #candidate_table do
        if type(candidate_table[index]) ~= "string" then
            return false
        end
    end
    return true
end

local function deepcopy(original_value)
    if type(original_value) ~= "table" then
        return original_value
    end
    local cloned_table = {}
    for key, value in pairs(original_value) do
        cloned_table[key] = deepcopy(value)
    end
    return cloned_table
end

local function merge_string_arrays(first_array, second_array)
    local seen_values = {}
    local merged_array = {}
    for _, item in ipairs(first_array) do
        if not seen_values[item] then
            seen_values[item] = true
            table.insert(merged_array, item)
        end
    end
    for _, item in ipairs(second_array) do
        if not seen_values[item] then
            seen_values[item] = true
            table.insert(merged_array, item)
        end
    end
    return merged_array
end

local function merge_tables(destination_table, source_table, parent_key_name)
    for key, value in pairs(source_table) do
        local existing_value = destination_table[key]
        if existing_value == nil then
            destination_table[key] = deepcopy(value)
        elseif key == "users" and is_array(existing_value) and is_array(value) then
            local users_by_name = {}
            local user_order = {}
            for _, user_entry in ipairs(existing_value) do
                if type(user_entry) == "table" and type(user_entry.name) == "string" then
                    if not users_by_name[user_entry.name] then
                        table.insert(user_order, user_entry.name)
                        users_by_name[user_entry.name] = deepcopy(user_entry)
                    else
                        merge_tables(users_by_name[user_entry.name], user_entry, "user")
                    end
                end
            end
            for _, user_entry in ipairs(value) do
                if type(user_entry) == "table" and type(user_entry.name) == "string" then
                    if not users_by_name[user_entry.name] then
                        table.insert(user_order, user_entry.name)
                        users_by_name[user_entry.name] = deepcopy(user_entry)
                    else
                        merge_tables(users_by_name[user_entry.name], user_entry, "user")
                    end
                end
            end
            local merged_users = {}
            for _, username in ipairs(user_order) do
                table.insert(merged_users, users_by_name[username])
            end
            destination_table[key] = merged_users
        elseif type(existing_value) == "table" and type(value) == "table" then
            if is_string_array(existing_value) and is_string_array(value) then
                destination_table[key] = merge_string_arrays(existing_value, value)
            elseif is_array(existing_value) and is_array(value) then
                local merged_array = deepcopy(existing_value)
                for _, item in ipairs(value) do
                    table.insert(merged_array, deepcopy(item))
                end
                destination_table[key] = merged_array
            else
                if (parent_key_name == "files"
                    or existing_value.source ~= nil
                    or existing_value.content ~= nil
                    or existing_value.symlink ~= nil)
                    and (value.source ~= nil or value.content ~= nil or value.symlink ~= nil)
                then
                    existing_value.source = nil
                    existing_value.content = nil
                    existing_value.symlink = nil
                end
                merge_tables(existing_value, value, key)
            end
        else
            destination_table[key] = deepcopy(value)
        end
    end
    return destination_table
end

function archdevel.merge(...)
    local merged_result = {}
    local input_tables = { ... }
    for _, input_table in ipairs(input_tables) do
        if type(input_table) ~= "table" then
            error("archdevel.merge expects table arguments, got " .. type(input_table))
        end
        merge_tables(merged_result, input_table, nil)
    end
    return merged_result
end
"#;


/// Resolve a user-supplied config path (either `init.lua` or a directory containing it).
pub fn resolve_entrypoint(input_config_path: &Path) -> Result<(PathBuf, PathBuf)> {
    let entrypoint_path = if input_config_path.is_dir() {
        input_config_path.join("init.lua")
    } else {
        input_config_path.to_path_buf()
    };

    if !entrypoint_path.exists() {
        bail!("config entrypoint not found: {}", entrypoint_path.display());
    }

    let canonical_entrypoint_path = fs::canonicalize(&entrypoint_path)
        .with_context(|| format!("failed to canonicalize {}", entrypoint_path.display()))?;
    let config_directory = canonical_entrypoint_path
        .parent()
        .context("config entrypoint has no parent directory")?
        .to_path_buf();

    Ok((canonical_entrypoint_path, config_directory))
}


/// Evaluate a Lua 5.4 config entrypoint and return a validated `SystemConfig`.
pub fn load_config(input_config_path: &Path) -> Result<(SystemConfig, PathBuf)> {
    let (entrypoint_path, config_directory) = resolve_entrypoint(input_config_path)?;
    let lua_source_text = fs::read_to_string(&entrypoint_path)
        .with_context(|| format!("failed to read {}", entrypoint_path.display()))?;

    let lua_runtime = Lua::new();

    // Prepend config directory to package.path so require("profiles.base") works cleanly.
    {
        let lua_package_table: mlua::Table = lua_runtime
            .globals()
            .get("package")
            .map_err(|lua_error| anyhow::anyhow!("Lua global `package` table missing: {lua_error}"))?;
        let existing_package_path: String = lua_package_table.get("path").unwrap_or_default();
        let config_directory_text = config_directory.to_string_lossy();
        let updated_package_path = format!(
            "{config_directory_text}/?.lua;{config_directory_text}/?/init.lua;{existing_package_path}"
        );
        lua_package_table
            .set("path", updated_package_path)
            .map_err(|lua_error| {
                anyhow::anyhow!("failed to set Lua package.path: {lua_error}")
            })?;
    }

    lua_runtime
        .load(MERGE_HELPER_LUA)
        .set_name("archdevel:helpers")
        .exec()
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to initialize archdevel Lua helpers: {lua_error}")
        })?;

    register_dir_files_helper(&lua_runtime, &config_directory)?;
    crate::config::serialize::register_serializer_helpers(&lua_runtime)?;

    let chunk_display_name = entrypoint_path.to_string_lossy().into_owned();
    let evaluated_value: Value = lua_runtime
        .load(&lua_source_text)
        .set_name(&chunk_display_name)
        .eval()
        .map_err(|lua_error| {
            anyhow::anyhow!(
                "failed to evaluate Lua config {}: {lua_error}",
                entrypoint_path.display()
            )
        })?;

    if !matches!(evaluated_value, Value::Table(_)) {
        bail!(
            "config {} must return a table, got {:?}",
            entrypoint_path.display(),
            evaluated_value.type_name()
        );
    }

    let raw_system_config: SystemConfig = lua_runtime.from_value(evaluated_value).map_err(|lua_error| {
        anyhow::anyhow!(
            "failed to deserialize config {}: {lua_error}",
            entrypoint_path.display()
        )
    })?;

    let validated_system_config = normalize_and_validate(raw_system_config, &config_directory)?;

    Ok((validated_system_config, config_directory))
}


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


fn collect_dir_files(
    root_directory: &Path,
    current_directory: &Path,
) -> Result<Vec<(String, PathBuf)>> {
    let mut sorted_entries: Vec<_> = fs::read_dir(current_directory)
        .with_context(|| format!("failed to read directory {}", current_directory.display()))?
        .collect::<std::io::Result<Vec<_>>>()
        .with_context(|| format!("failed to list directory {}", current_directory.display()))?;
    sorted_entries.sort_by_key(|directory_entry| directory_entry.file_name());

    let mut collected_files = Vec::new();
    for directory_entry in sorted_entries {
        let entry_path = directory_entry.path();
        let entry_metadata = fs::symlink_metadata(&entry_path)
            .with_context(|| format!("failed to stat {}", entry_path.display()))?;
        let entry_file_type = entry_metadata.file_type();
        // Never recurse into symlinks to directories (avoids infinite symlink loops).
        if entry_file_type.is_symlink() {
            if fs::metadata(&entry_path).is_ok_and(|target_meta| target_meta.is_file()) {
                let relative_key = relative_slash_path(root_directory, &entry_path)?;
                collected_files.push((relative_key, entry_path));
            }
        } else if entry_file_type.is_dir() {
            collected_files.extend(collect_dir_files(root_directory, &entry_path)?);
        } else if entry_file_type.is_file() {
            let relative_key = relative_slash_path(root_directory, &entry_path)?;
            collected_files.push((relative_key, entry_path));
        }
    }
    Ok(collected_files)
}


fn relative_slash_path(root_directory: &Path, full_path: &Path) -> Result<String> {
    let relative_path = full_path
        .strip_prefix(root_directory)
        .with_context(|| format!("failed to strip prefix {}", root_directory.display()))?;
    let mut path_segments = Vec::new();
    for path_component in relative_path.components() {
        path_segments.push(path_component.as_os_str().to_string_lossy().into_owned());
    }
    Ok(path_segments.join("/"))
}


fn register_dir_files_helper(lua_runtime: &Lua, config_directory: &Path) -> Result<()> {
    let captured_config_directory = config_directory.to_path_buf();
    let dir_files_function = lua_runtime
        .create_function(
            move |lua_state,
                  (source_directory_arg, destination_prefix_arg, options_table): (
                String,
                String,
                Option<mlua::Table>,
            )| {
                let source_directory_path = {
                    let candidate_path = PathBuf::from(&source_directory_arg);
                    if candidate_path.is_relative() {
                        captured_config_directory.join(candidate_path)
                    } else {
                        candidate_path
                    }
                };
                if !source_directory_path.is_dir() {
                    return Err(mlua::Error::external(format!(
                        "archdevel.dir_files: source directory not found: {}",
                        source_directory_path.display()
                    )));
                }

                let mut collected_files =
                    collect_dir_files(&source_directory_path, &source_directory_path)
                        .map_err(mlua::Error::external)?;
                collected_files
                    .sort_by(|first_entry, second_entry| first_entry.0.cmp(&second_entry.0));

                let option_mode: Option<Value> = options_table
                    .as_ref()
                    .and_then(|table| table.get("mode").ok());
                let option_on_change: Option<Value> = options_table
                    .as_ref()
                    .and_then(|table| table.get("on_change").ok());
                let option_validate_cmd: Option<Value> = options_table
                    .as_ref()
                    .and_then(|table| table.get("validate_cmd").ok());

                let trimmed_destination_prefix = destination_prefix_arg.trim_end_matches('/');
                let result_table = lua_state.create_table()?;
                for (relative_key, absolute_source_path) in collected_files {
                    let target_map_key = if trimmed_destination_prefix.is_empty()
                        || trimmed_destination_prefix == "."
                    {
                        relative_key
                    } else {
                        format!("{trimmed_destination_prefix}/{relative_key}")
                    };
                    let file_entry_table = lua_state.create_table()?;
                    file_entry_table.set(
                        "source",
                        absolute_source_path.to_string_lossy().into_owned(),
                    )?;
                    if let Some(ref mode_value) = option_mode {
                        if !matches!(mode_value, Value::Nil) {
                            file_entry_table.set("mode", mode_value.clone())?;
                        }
                    }
                    if let Some(ref on_change_value) = option_on_change {
                        if !matches!(on_change_value, Value::Nil) {
                            file_entry_table.set("on_change", on_change_value.clone())?;
                        }
                    }
                    if let Some(ref validate_cmd_value) = option_validate_cmd {
                        if !matches!(validate_cmd_value, Value::Nil) {
                            file_entry_table.set("validate_cmd", validate_cmd_value.clone())?;
                        }
                    }
                    result_table.set(target_map_key, file_entry_table)?;
                }
                Ok(result_table)
            },
        )
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to create archdevel.dir_files helper: {lua_error}")
        })?;

    let archdevel_global_table: mlua::Table = lua_runtime
        .globals()
        .get("archdevel")
        .map_err(|lua_error| anyhow::anyhow!("missing `archdevel` global table: {lua_error}"))?;
    archdevel_global_table
        .set("dir_files", dir_files_function)
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to register archdevel.dir_files: {lua_error}")
        })?;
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


fn normalize_and_validate(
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

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn loads_cachyos_minimal_example() {
        let example_directory =
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("examples/cachyos-minimal");
        let (system_config, _config_directory) =
            load_config(&example_directory).expect("example config should load");

        assert_eq!(system_config.primary_user(), Some("anddevel"));
        assert!(system_config.packages.pacman.contains(&"git".to_string()));
        assert!(system_config
            .packages
            .pacman
            .contains(&"neovim".to_string()));
        assert!(system_config.backends.contains_key("flatpak"));
        assert!(system_config.backends.contains_key("aur"));
        assert!(system_config.backends["aur"].uses_pacman_db);
        assert!(system_config.files.contains_key("/etc/pacman.conf"));
        let pacman_conf_spec = &system_config.files["/etc/pacman.conf"];
        assert!(pacman_conf_spec
            .source
            .as_ref()
            .expect("source path should be set")
            .is_absolute());
        assert_eq!(pacman_conf_spec.on_change, vec!["pacman -Sy"]);
    }


    #[test]
    fn loads_simple_server_config() {
        let config_directory = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("configs/simple");
        let (system_config, _resolved_directory) =
            load_config(&config_directory).expect("simple server config should load");

        assert_eq!(system_config.mode, crate::config::ReconcileMode::Additive);
        assert_eq!(system_config.users.len(), 1);
        assert_eq!(system_config.users[0].name, "admin");
        assert_eq!(system_config.users[0].shell.as_deref(), Some("/bin/bash"));
        assert!(system_config.users[0].create_home);
        assert!(system_config.users[0].groups.contains(&"wheel".to_string()));
        assert!(system_config.users[0]
            .groups
            .contains(&"systemd-journal".to_string()));

        for required_package in [
            "base",
            "linux",
            "linux-firmware",
            "sudo",
            "networkmanager",
            "openssh",
            "git",
            "vim",
        ] {
            assert!(
                system_config
                    .packages
                    .pacman
                    .contains(&required_package.to_string()),
                "missing pacman package `{required_package}`"
            );
        }

        for required_unit in [
            "NetworkManager.service",
            "systemd-timesyncd.service",
            "sshd.service",
        ] {
            assert!(
                system_config
                    .systemd
                    .enable
                    .contains(&required_unit.to_string()),
                "missing systemd unit `{required_unit}`"
            );
        }

        let pacman_conf_spec = system_config
            .files
            .get("/etc/pacman.conf")
            .expect("missing /etc/pacman.conf");
        assert_eq!(pacman_conf_spec.mode.as_deref(), Some("0644"));
        assert!(pacman_conf_spec
            .source
            .as_ref()
            .expect("pacman.conf source should be set")
            .exists());
        assert_eq!(pacman_conf_spec.on_change, vec!["pacman -Sy"]);

        let wheel_sudoers_spec = system_config
            .files
            .get("/etc/sudoers.d/10-wheel")
            .expect("missing /etc/sudoers.d/10-wheel");
        assert_eq!(wheel_sudoers_spec.mode.as_deref(), Some("0440"));
        assert!(wheel_sudoers_spec
            .source
            .as_ref()
            .expect("10-wheel source should be set")
            .exists());

        assert_eq!(
            wheel_sudoers_spec.validate_cmd,
            vec!["visudo", "-cf", "{path}"]
        );
        assert!(system_config
            .hooks
            .post_apply
            .contains(&"chmod 0750 /etc/sudoers.d".to_string()));
    }


    #[test]
    fn rejects_as_user_backend_without_user() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { backends = { aur = { install_cmd = { "paru", "-S", "{pkgs}" }, as_user = true } } }"#,
        )
        .unwrap();

        let load_error =
            load_config(&temporary_directory).expect_err("should fail without declared user");
        assert!(load_error.to_string().contains("as_user = true"));
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn rejects_invalid_backend_placeholders() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-backend-placeholders-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();

        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { backends = { bad = { install_cmd = { "tool", "{pkg}", "{pkgs}" } } } }"#,
        )
        .unwrap();
        let mixed_error =
            load_config(&temporary_directory).expect_err("should reject mixed placeholders");
        assert!(mixed_error.to_string().contains("cannot mix"));

        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { backends = { bad = { install_cmd = { "tool", "--pkg={pkgs}" } } } }"#,
        )
        .unwrap();
        let embedded_error =
            load_config(&temporary_directory).expect_err("should reject embedded {pkgs}");
        assert!(embedded_error.to_string().contains("standalone argument"));

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn merge_deduplicates_arrays_and_merges_users_by_name() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-merge-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return archdevel.merge(
  {
    packages = { pacman = { "git", "curl" } },
    users = { { name = "alice", groups = { "wheel" } } },
  },
  {
    packages = { pacman = { "curl", "vim" } },
    users = {
      { name = "alice", groups = { "wheel", "docker" }, shell = "/bin/zsh" },
      { name = "bob", groups = { "users" } },
    },
  }
)
"#,
        )
        .unwrap();

        let (system_config, _) =
            load_config(&temporary_directory).expect("merge config should load");
        assert_eq!(system_config.packages.pacman, vec!["git", "curl", "vim"]);
        assert_eq!(system_config.users.len(), 2);
        assert_eq!(system_config.primary_user(), Some("alice"));
        assert_eq!(system_config.users[0].groups, vec!["wheel", "docker"]);
        assert_eq!(system_config.users[0].shell.as_deref(), Some("/bin/zsh"));
        assert_eq!(system_config.users[1].name, "bob");
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn rejects_missing_source_file() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-missing-src-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return {
  files = {
    ["/etc/example.conf"] = { source = "files/does-not-exist.conf" },
  },
}
"#,
        )
        .unwrap();

        let load_error = load_config(&temporary_directory)
            .expect_err("should fail when source file is missing");
        assert!(load_error.to_string().contains("source not found"));
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn merge_overrides_file_source_with_content() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-file-override-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(temporary_directory.join("files")).unwrap();
        fs::write(temporary_directory.join("files/base.conf"), "from base\n").unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return archdevel.merge(
  {
    files = {
      ["/etc/example.conf"] = { source = "files/base.conf", mode = "0644" },
    },
  },
  {
    files = {
      ["/etc/example.conf"] = { content = "from overlay\n" },
    },
  }
)
"#,
        )
        .unwrap();

        let (system_config, _) = load_config(&temporary_directory)
            .expect("overlay content should override base source");
        let file_entry = &system_config.files["/etc/example.conf"];
        assert!(file_entry.source.is_none());
        assert_eq!(file_entry.content.as_deref(), Some("from overlay\n"));
        assert_eq!(file_entry.mode.as_deref(), Some("0644"));
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn dir_files_expands_recursively_and_supports_override() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-dir-files-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(temporary_directory.join("home/.config/sway")).unwrap();
        fs::create_dir_all(temporary_directory.join("home/.config/foot")).unwrap();
        fs::write(
            temporary_directory.join("home/.config/sway/config"),
            "sway\n",
        )
        .unwrap();
        fs::write(
            temporary_directory.join("home/.config/foot/foot.ini"),
            "foot\n",
        )
        .unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return {
  users = {
    {
      name = "alice",
      files = archdevel.merge(
        archdevel.dir_files("home", ".", { mode = "0644" }),
        {
          [".config/foot/foot.ini"] = { content = "override\n", mode = "0600" },
        }
      ),
    },
  },
}
"#,
        )
        .unwrap();

        let (system_config, _) =
            load_config(&temporary_directory).expect("dir_files config should load");
        let user_files = &system_config.users[0].files;
        assert_eq!(user_files.len(), 2);
        assert!(user_files[".config/sway/config"].source.is_some());
        assert_eq!(
            user_files[".config/sway/config"].mode.as_deref(),
            Some("0644")
        );
        assert!(user_files[".config/foot/foot.ini"].source.is_none());
        assert_eq!(
            user_files[".config/foot/foot.ini"].content.as_deref(),
            Some("override\n")
        );
        assert_eq!(
            user_files[".config/foot/foot.ini"].mode.as_deref(),
            Some("0600")
        );
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn rejects_global_user_units_under_user_spec() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-global-user-reject-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return {
  users = {
    {
      name = "alice",
      systemd = { global_user_enable = { "pipewire.service" } },
    },
  },
}
"#,
        )
        .unwrap();

        let load_error = load_config(&temporary_directory)
            .expect_err("global_user_enable must be rejected on user");
        assert!(load_error.to_string().contains("global_user_enable"));
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn loads_sway_minimal_config() {
        let config_directory =
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("configs/sway-minimal");
        let (system_config, _resolved_directory) =
            load_config(&config_directory).expect("sway-minimal config should load");

        assert_eq!(system_config.mode, crate::config::ReconcileMode::Additive);
        assert_eq!(system_config.primary_user(), Some("admin"));
        assert!(system_config.packages.pacman.contains(&"sway".to_string()));
        assert!(system_config
            .packages
            .pacman
            .contains(&"greetd".to_string()));
        assert!(system_config
            .packages
            .pacman
            .contains(&"pipewire".to_string()));
        assert!(system_config
            .systemd
            .enable_boot_only
            .contains(&"greetd.service".to_string()));
        assert!(system_config
            .systemd
            .global_user_enable
            .contains(&"pipewire.service".to_string()));
        assert!(system_config.users[0]
            .files
            .contains_key(".config/sway/config"));
        assert!(system_config.users[0]
            .files
            .contains_key(".config/foot/foot.ini"));
        assert_eq!(
            system_config.files["/etc/sudoers.d/10-wheel"].validate_cmd,
            vec!["visudo", "-cf", "{path}"]
        );
    }


    #[test]
    fn dir_files_ignores_directory_symlink_loops() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-symlink-loop-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(temporary_directory.join("tree/sub")).unwrap();
        fs::write(temporary_directory.join("tree/sub/file.txt"), "ok\n").unwrap();
        std::os::unix::fs::symlink(
            temporary_directory.join("tree"),
            temporary_directory.join("tree/sub/loop"),
        )
        .unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return {
  users = {
    {
      name = "alice",
      files = archdevel.dir_files("tree", ".", { mode = "0644" }),
    },
  },
}
"#,
        )
        .unwrap();

        let (system_config, _) =
            load_config(&temporary_directory).expect("symlink loop must not hang or fail");
        assert_eq!(system_config.users[0].files.len(), 1);
        assert!(system_config.users[0].files.contains_key("sub/file.txt"));
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn rejects_unsafe_modes_validate_on_symlink_bad_names_and_systemd_conflicts() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-validation-edge-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();

        // Out-of-range octal mode
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { files = { ["/etc/a"] = { content = "x", mode = "77777" } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("out-of-range"));

        // validate_cmd on symlink
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { files = { ["/etc/a"] = { symlink = "/etc/b", validate_cmd = { "true" } } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("symlink"));

        // Flag-like username
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { users = { { name = "-bad" } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("invalid user name"));

        // Colon in username
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { users = { { name = "a:b" } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("invalid user name"));

        // Flag-like package name
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { packages = { pacman = { "--overwrite" } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("invalid package name"));

        // Contradictory systemd enable + disable
        fs::write(
            temporary_directory.join("init.lua"),
            r#"return { systemd = { enable_boot_only = { "sshd.service" }, disable = { "sshd.service" } } }"#,
        )
        .unwrap();
        assert!(load_config(&temporary_directory)
            .unwrap_err()
            .to_string()
            .contains("contradictory"));

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn serializers_generate_file_contents_in_lua() {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-serializers-lua-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        fs::write(
            temporary_directory.join("init.lua"),
            r#"
return {
  files = {
    ["/etc/test/app.json"] = {
      content = archdevel.to_json({ name = "demo", enabled = true }),
    },
    ["/etc/test/app.compact.json"] = {
      content = archdevel.to_json({ name = "demo" }, { pretty = false }),
    },
    ["/etc/test/app.ini"] = {
      content = archdevel.to_ini({ main = { font = "monospace", tag = { "a", "b" } } }),
    },
    ["/etc/test/app.toml"] = {
      content = archdevel.to_toml({ terminal = { vt = 1 } }),
    },
  },
}
"#,
        )
        .unwrap();

        let (loaded_config, _config_dir) =
            load_config(&temporary_directory).expect("serializer config should load");
        let json_content = loaded_config.files["/etc/test/app.json"]
            .content
            .as_deref()
            .unwrap();
        assert!(json_content.contains("\"name\": \"demo\""));
        assert!(json_content.contains("\"enabled\": true"));

        let compact_content = loaded_config.files["/etc/test/app.compact.json"]
            .content
            .as_deref()
            .unwrap();
        assert_eq!(compact_content, "{\"name\":\"demo\"}");

        let ini_content = loaded_config.files["/etc/test/app.ini"]
            .content
            .as_deref()
            .unwrap();
        assert!(ini_content.contains("[main]\nfont = monospace\ntag = a\ntag = b\n"));

        let toml_content = loaded_config.files["/etc/test/app.toml"]
            .content
            .as_deref()
            .unwrap();
        assert_eq!(toml_content, "[terminal]\nvt = 1\n");

        let _ = fs::remove_dir_all(&temporary_directory);
    }
}
