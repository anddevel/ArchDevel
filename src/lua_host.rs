use std::env;

use anyhow::{anyhow, Result};
use mlua::{Lua, LuaOptions, LuaSerdeExt, MultiValue, StdLib, Table, Value};
use serde_json::Value as JsonValue;

use crate::{fs, lock, process};

const GLOBAL_CORE_TABLE: &str = "core";
const STDLIB_ENV_VAR: &str = "ARCHDEVEL_LIB";
const BUILTIN_CACHE_KEY: &str = "__archdevel_builtin_cache";
const ENTRY_MODULE_NAME: &str = "archdevel.init";
const EMBEDDED_MODULES: &[(&str, &str)] = &[
    ("archdevel.init", include_str!("../stdlib/init.lua")),
    ("archdevel.args", include_str!("../stdlib/args.lua")),
    ("archdevel.merge", include_str!("../stdlib/merge.lua")),
    ("archdevel.serialize", include_str!("../stdlib/serialize.lua")),
    ("archdevel.config", include_str!("../stdlib/config.lua")),
    ("archdevel.state", include_str!("../stdlib/state.lua")),
    ("archdevel.diff_text", include_str!("../stdlib/diff_text.lua")),
    ("archdevel.pipeline", include_str!("../stdlib/pipeline.lua")),
    ("archdevel.render", include_str!("../stdlib/render.lua")),
    ("archdevel.providers.hooks", include_str!("../stdlib/providers/hooks.lua")),
    ("archdevel.providers.files", include_str!("../stdlib/providers/files.lua")),
    ("archdevel.providers.pacman", include_str!("../stdlib/providers/pacman.lua")),
    ("archdevel.providers.backends", include_str!("../stdlib/providers/backends.lua")),
    ("archdevel.providers.users", include_str!("../stdlib/providers/users.lua")),
    ("archdevel.providers.systemd", include_str!("../stdlib/providers/systemd.lua")),
    ("archdevel.starter", include_str!("../stdlib/starter.lua")),
    ("archdevel.btrfs_apply", include_str!("../stdlib/btrfs_apply.lua")),
];


pub fn lua_err_pair(lua_state: &Lua, message: impl AsRef<str>) -> mlua::Result<MultiValue> {
    let error_string = lua_state.create_string(message.as_ref())?;
    Ok(MultiValue::from_vec(vec![Value::Nil, Value::String(error_string)]))
}


pub fn lua_ok_value(value: Value) -> mlua::Result<MultiValue> {
    Ok(MultiValue::from_vec(vec![value]))
}


fn lookup_embedded_module(module_name: &str) -> Option<&'static str> {
    EMBEDDED_MODULES
        .iter()
        .find(|(embedded_name, _)| *embedded_name == module_name)
        .map(|(_, module_source)| *module_source)
}


fn install_embedded_searcher(lua_state: &Lua, library_directory: Option<&str>) -> Result<()> {
    let package_table: Table = lua_state.globals().get("package").map_err(|error| anyhow!("{error}"))?;
    if let Some(override_directory) = library_directory.filter(|text| !text.is_empty()) {
        let existing_package_path: String = package_table.get("path").unwrap_or_default();
        let updated_package_path = format!(
            "{override_directory}/?.lua;{override_directory}/?/init.lua;{existing_package_path}"
        );
        package_table.set("path", updated_package_path).map_err(|error| anyhow!("{error}"))?;
    }

    let searchers_table: Table = package_table.get("searchers").map_err(|error| anyhow!("{error}"))?;
    let embedded_searcher = lua_state
        .create_function(|lua_context, requested_name: String| {
            let Some(module_source) = lookup_embedded_module(&requested_name) else {
                let not_found = format!("\n\tno embedded archdevel module '{requested_name}'");
                return Ok(Value::String(lua_context.create_string(not_found)?));
            };
            let loader_function = lua_context
                .load(module_source)
                .set_name(format!("@builtin:{requested_name}"))
                .into_function()?;
            Ok(Value::Function(loader_function))
        })
        .map_err(|error| anyhow!("{error}"))?;
    let next_index = searchers_table.raw_len() + 1;
    searchers_table.raw_set(next_index, embedded_searcher).map_err(|error| anyhow!("{error}"))
}


fn register_builtin_loader(lua_state: &Lua, core_table: &Table) -> Result<()> {
    let cache_table = lua_state.create_table().map_err(|error| anyhow!("{error}"))?;
    lua_state
        .set_named_registry_value(BUILTIN_CACHE_KEY, cache_table)
        .map_err(|error| anyhow!("{error}"))?;

    let builtin_function = lua_state
        .create_function(|lua_context, module_name: String| {
            let builtin_cache: Table = lua_context.named_registry_value(BUILTIN_CACHE_KEY)?;
            let cached_value: Value = builtin_cache.get(module_name.as_str())?;
            if !matches!(cached_value, Value::Nil) {
                return lua_ok_value(cached_value);
            }
            let Some(module_source) = lookup_embedded_module(&module_name) else {
                return lua_err_pair(lua_context, format!("unknown embedded module: {module_name}"));
            };
            let loaded_result = lua_context
                .load(module_source)
                .set_name(format!("@builtin:{module_name}"))
                .eval::<Value>();
            match loaded_result {
                Ok(evaluated_value) => {
                    let stored_value = if matches!(evaluated_value, Value::Nil) {
                        Value::Boolean(true)
                    } else {
                        evaluated_value
                    };
                    builtin_cache.set(module_name, stored_value.clone())?;
                    lua_ok_value(stored_value)
                }
                Err(lua_error) => lua_err_pair(lua_context, lua_error.to_string()),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;
    core_table.set("builtin", builtin_function).map_err(|error| anyhow!("{error}"))
}


fn register_json_helpers(lua_state: &Lua, core_table: &Table) -> Result<()> {
    let to_json_function = lua_state
        .create_function(|lua_context, (input_value, pretty_flag): (Value, Option<bool>)| {
            let json_value: JsonValue = match lua_context.from_value(input_value) {
                Ok(converted) => converted,
                Err(convert_error) => return lua_err_pair(lua_context, convert_error.to_string()),
            };
            let serialized = if pretty_flag.unwrap_or(false) {
                serde_json::to_string_pretty(&json_value).map(|mut text| {
                    text.push('\n');
                    text
                })
            } else {
                serde_json::to_string(&json_value)
            };
            match serialized {
                Ok(json_text) => lua_ok_value(Value::String(lua_context.create_string(json_text)?)),
                Err(serialize_error) => lua_err_pair(lua_context, serialize_error.to_string()),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;

    let from_json_function = lua_state
        .create_function(|lua_context, json_text: String| {
            let parsed_value: JsonValue = match serde_json::from_str(&json_text) {
                Ok(value) => value,
                Err(parse_error) => return lua_err_pair(lua_context, parse_error.to_string()),
            };
            match lua_context.to_value(&parsed_value) {
                Ok(lua_value) => lua_ok_value(lua_value),
                Err(convert_error) => lua_err_pair(lua_context, convert_error.to_string()),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;

    core_table.set("to_json", to_json_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("from_json", from_json_function).map_err(|error| anyhow!("{error}"))
}


pub fn build_lua_runtime_with_lib_dir(
    program_name: &str,
    cli_arguments: &[String],
    library_directory: Option<&str>,
) -> Result<Lua> {
    // Load safe standard libraries (omitting `debug`) while keeping native C `.so` loading enabled.
    let lua_state = unsafe { Lua::unsafe_new_with(StdLib::ALL_SAFE, LuaOptions::default()) };
    install_embedded_searcher(&lua_state, library_directory)?;

    let core_table = lua_state.create_table().map_err(|error| anyhow!("{error}"))?;
    core_table.set("version", env!("CARGO_PKG_VERSION")).map_err(|error| anyhow!("{error}"))?;
    core_table.set("program", program_name).map_err(|error| anyhow!("{error}"))?;

    let arguments_table = lua_state.create_table().map_err(|error| anyhow!("{error}"))?;
    for (index, argument_text) in cli_arguments.iter().enumerate() {
        arguments_table.raw_set(index + 1, argument_text.as_str()).map_err(|error| anyhow!("{error}"))?;
    }
    core_table.set("args", arguments_table).map_err(|error| anyhow!("{error}"))?;

    register_builtin_loader(&lua_state, &core_table)?;
    register_json_helpers(&lua_state, &core_table)?;
    fs::register_fs_primitives(&lua_state, &core_table)?;
    process::register_process_primitives(&lua_state, &core_table)?;
    lock::register_lock_primitives(&lua_state, &core_table)?;

    lua_state.globals().set(GLOBAL_CORE_TABLE, core_table).map_err(|error| anyhow!("{error}"))?;
    Ok(lua_state)
}


pub fn run_cli_with_lib_dir(
    program_name: &str,
    cli_arguments: &[String],
    library_directory: Option<&str>,
) -> Result<i32> {
    let lua_state = build_lua_runtime_with_lib_dir(program_name, cli_arguments, library_directory)?;
    let require_function: mlua::Function = lua_state.globals().get("require").map_err(|error| anyhow!("{error}"))?;
    let entry_module: Table = require_function.call(ENTRY_MODULE_NAME).map_err(|error| anyhow!("{error}"))?;
    let main_function: mlua::Function = entry_module.get("main").map_err(|error| anyhow!("{error}"))?;
    let core_table: Table = lua_state.globals().get(GLOBAL_CORE_TABLE).map_err(|error| anyhow!("{error}"))?;
    let arguments_table: Table = core_table.get("args").map_err(|error| anyhow!("{error}"))?;
    let return_value: Value = main_function.call(arguments_table).map_err(|error| anyhow!("{error}"))?;
    match return_value {
        Value::Integer(exit_code) => Ok(exit_code as i32),
        Value::Number(exit_number) => Ok(exit_number as i32),
        Value::Boolean(false) => Ok(1),
        _ => Ok(0),
    }
}


pub fn run_cli(program_name: &str, cli_arguments: &[String]) -> Result<i32> {
    let library_override = env::var(STDLIB_ENV_VAR).ok();
    run_cli_with_lib_dir(program_name, cli_arguments, library_override.as_deref())
}
