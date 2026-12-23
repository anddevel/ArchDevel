#[cfg(test)]
mod tests;

#[allow(unused_imports)]
pub use crate::config::validate::validate_backend_command_template;

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use mlua::{Lua, LuaSerdeExt, Value};
use serde_json::Value as JsonValue;

use crate::config::validate::normalize_and_validate;
use crate::config::SystemConfig;

const GLOBAL_TABLE_NAME: &str = "archdevel";
const MERGE_HELPER_LUA: &str = r#"
archdevel = archdevel or {}
local function is_array(candidate_table)
    if type(candidate_table) ~= "table" then return false end
    local key_count = 0
    for key, _ in pairs(candidate_table) do
        if type(key) ~= "number" or key < 1 or math.floor(key) ~= key then return false end
        key_count = key_count + 1
    end
    return key_count == #candidate_table
end
local function is_string_array(candidate_table)
    if not is_array(candidate_table) then return false end
    for index = 1, #candidate_table do
        if type(candidate_table[index]) ~= "string" then return false end
    end
    return true
end
local function deepcopy(original_value)
    if type(original_value) ~= "table" then return original_value end
    local cloned_table = {}
    for key, value in pairs(original_value) do cloned_table[key] = deepcopy(value) end
    return cloned_table
end
local function merge_string_arrays(first_array, second_array)
    local seen, merged = {}, {}
    for _, list in ipairs({ first_array, second_array }) do
        for _, item in ipairs(list) do
            if not seen[item] then seen[item] = true; table.insert(merged, item) end
        end
    end
    return merged
end
local function merge_tables(destination_table, source_table, parent_key_name)
    for key, value in pairs(source_table) do
        local existing_value = destination_table[key]
        if existing_value == nil then
            destination_table[key] = deepcopy(value)
        elseif key == "users" and is_array(existing_value) and is_array(value) then
            local users_by_name, user_order = {}, {}
            for _, user_list in ipairs({ existing_value, value }) do
                for _, user_entry in ipairs(user_list) do
                    if type(user_entry) == "table" and type(user_entry.name) == "string" then
                        if not users_by_name[user_entry.name] then
                            table.insert(user_order, user_entry.name)
                            users_by_name[user_entry.name] = deepcopy(user_entry)
                        else
                            merge_tables(users_by_name[user_entry.name], user_entry, "user")
                        end
                    end
                end
            end
            local merged_users = {}
            for _, username in ipairs(user_order) do table.insert(merged_users, users_by_name[username]) end
            destination_table[key] = merged_users
        elseif type(existing_value) == "table" and type(value) == "table" then
            if is_string_array(existing_value) and is_string_array(value) then
                destination_table[key] = merge_string_arrays(existing_value, value)
            elseif is_array(existing_value) and is_array(value) then
                local merged = deepcopy(existing_value)
                for _, item in ipairs(value) do table.insert(merged, deepcopy(item)) end
                destination_table[key] = merged
            else
                if (parent_key_name == "files" or existing_value.source ~= nil or existing_value.content ~= nil or existing_value.symlink ~= nil)
                    and (value.source ~= nil or value.content ~= nil or value.symlink ~= nil)
                then
                    existing_value.source, existing_value.content, existing_value.symlink = nil, nil, nil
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
    for _, input_table in ipairs({ ... }) do
        if type(input_table) ~= "table" then error("archdevel.merge expects table arguments, got " .. type(input_table)) end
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
        .map_err(|lua_error| anyhow::anyhow!("failed to set Lua package.path: {lua_error}"))?;

    lua_runtime
        .load(MERGE_HELPER_LUA)
        .set_name("archdevel:helpers")
        .exec()
        .map_err(|lua_error| anyhow::anyhow!("failed to initialize archdevel Lua helpers: {lua_error}"))?;
    register_dir_files_helper(&lua_runtime, &config_directory)?;
    register_json_helper(&lua_runtime)?;

    let chunk_display_name = entrypoint_path.to_string_lossy().into_owned();
    let evaluated_value: Value = lua_runtime
        .load(&lua_source_text)
        .set_name(&chunk_display_name)
        .eval()
        .map_err(|lua_error| anyhow::anyhow!("failed to evaluate Lua config {}: {lua_error}", entrypoint_path.display()))?;
    if !matches!(evaluated_value, Value::Table(_)) {
        bail!("config {} must return a table, got {:?}", entrypoint_path.display(), evaluated_value.type_name());
    }
    let raw_system_config: SystemConfig = lua_runtime
        .from_value(evaluated_value)
        .map_err(|lua_error| anyhow::anyhow!("failed to deserialize config {}: {lua_error}", entrypoint_path.display()))?;
    Ok((normalize_and_validate(raw_system_config, &config_directory)?, config_directory))
}


fn register_json_helper(lua_runtime: &Lua) -> Result<()> {
    let to_json_function = lua_runtime
        .create_function(|lua_context, (input_value, optional_options): (Value, Option<mlua::Table>)| {
            let json_value: JsonValue = lua_context.from_value(input_value)?;
            let pretty_print = optional_options
                .and_then(|table| table.get::<Option<bool>>("pretty").ok().flatten())
                .unwrap_or(true);
            let mut serialized = if pretty_print {
                serde_json::to_string_pretty(&json_value)
            } else {
                serde_json::to_string(&json_value)
            }
            .map_err(mlua::Error::external)?;
            if pretty_print {
                serialized.push('\n');
            }
            Ok(serialized)
        })
        .map_err(|lua_error| anyhow::anyhow!("failed to create archdevel.to_json: {lua_error}"))?;
    let archdevel_table: mlua::Table = lua_runtime
        .globals()
        .get(GLOBAL_TABLE_NAME)
        .map_err(|lua_error| anyhow::anyhow!("missing `archdevel` global table: {lua_error}"))?;
    archdevel_table
        .set("to_json", to_json_function)
        .map_err(|lua_error| anyhow::anyhow!("failed to register archdevel.to_json: {lua_error}"))
}


fn collect_dir_files(root_directory: &Path, current_directory: &Path) -> Result<Vec<(String, PathBuf)>> {
    let mut sorted_entries: Vec<_> = fs::read_dir(current_directory)
        .with_context(|| format!("failed to read directory {}", current_directory.display()))?
        .collect::<std::io::Result<Vec<_>>>()
        .with_context(|| format!("failed to list directory {}", current_directory.display()))?;
    sorted_entries.sort_by_key(|entry| entry.file_name());

    let mut collected_files = Vec::new();
    for directory_entry in sorted_entries {
        let entry_path = directory_entry.path();
        let file_type = fs::symlink_metadata(&entry_path)
            .with_context(|| format!("failed to stat {}", entry_path.display()))?
            .file_type();
        // Never recurse into symlinks to directories (avoids infinite symlink loops).
        if file_type.is_dir() {
            collected_files.extend(collect_dir_files(root_directory, &entry_path)?);
        } else if file_type.is_file() || (file_type.is_symlink() && fs::metadata(&entry_path).is_ok_and(|meta| meta.is_file())) {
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
    let segments: Vec<String> = relative_path
        .components()
        .map(|component| component.as_os_str().to_string_lossy().into_owned())
        .collect();
    Ok(segments.join("/"))
}


fn register_dir_files_helper(lua_runtime: &Lua, config_directory: &Path) -> Result<()> {
    let captured_config_directory = config_directory.to_path_buf();
    let dir_files_function = lua_runtime
        .create_function(move |lua_state, (source_arg, destination_arg, options_table): (String, String, Option<mlua::Table>)| {
            let candidate_path = PathBuf::from(&source_arg);
            let source_directory = if candidate_path.is_relative() {
                captured_config_directory.join(candidate_path)
            } else {
                candidate_path
            };
            if !source_directory.is_dir() {
                return Err(mlua::Error::external(format!("archdevel.dir_files: source directory not found: {}", source_directory.display())));
            }
            let mut collected_files = collect_dir_files(&source_directory, &source_directory).map_err(mlua::Error::external)?;
            collected_files.sort_by(|left, right| left.0.cmp(&right.0));
            let trimmed_prefix = destination_arg.trim_end_matches('/');
            let result_table = lua_state.create_table()?;
            for (relative_key, absolute_source_path) in collected_files {
                let map_key = if trimmed_prefix.is_empty() || trimmed_prefix == "." {
                    relative_key
                } else {
                    format!("{trimmed_prefix}/{relative_key}")
                };
                let entry_table = lua_state.create_table()?;
                entry_table.set("source", absolute_source_path.to_string_lossy().into_owned())?;
                if let Some(ref options) = options_table {
                    for option_name in ["mode", "on_change", "validate_cmd"] {
                        if let Ok(option_value) = options.get::<Value>(option_name) {
                            if !matches!(option_value, Value::Nil) {
                                entry_table.set(option_name, option_value)?;
                            }
                        }
                    }
                }
                result_table.set(map_key, entry_table)?;
            }
            Ok(result_table)
        })
        .map_err(|lua_error| anyhow::anyhow!("failed to create archdevel.dir_files helper: {lua_error}"))?;
    let archdevel_table: mlua::Table = lua_runtime
        .globals()
        .get(GLOBAL_TABLE_NAME)
        .map_err(|lua_error| anyhow::anyhow!("missing `archdevel` global table: {lua_error}"))?;
    archdevel_table
        .set("dir_files", dir_files_function)
        .map_err(|lua_error| anyhow::anyhow!("failed to register archdevel.dir_files: {lua_error}"))?;
    archdevel_table
        .set("config_dir", config_directory.to_string_lossy().into_owned())
        .map_err(|lua_error| anyhow::anyhow!("failed to set archdevel.config_dir: {lua_error}"))
}
