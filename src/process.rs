use std::collections::BTreeSet;
use std::fs;
use std::io::{ErrorKind, Write};
use std::process::{Command, Stdio};

use anyhow::{anyhow, Context, Result};
use mlua::{Lua, MultiValue, Table, Value};

use crate::lua_host::{lua_err_pair, lua_ok_value};

const PROC_STATUS_PATH: &str = "/proc/self/status";
const PASSWD_PATH: &str = "/etc/passwd";
const GROUP_PATH: &str = "/etc/group";
const RUNUSER_BINARY: &str = "runuser";
const STRIPPED_USER_ENV_VARS: &[&str] = &[
    "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
];

#[derive(Debug, Clone)]
pub struct UserRecord {
    pub name: String,
    pub uid: u32,
    pub gid: u32,
    pub home: String,
    pub shell: String,
    pub groups: Vec<String>,
}


pub fn lookup_user_record(username: &str) -> Result<Option<UserRecord>> {
    let passwd_text = fs::read_to_string(PASSWD_PATH)
        .with_context(|| format!("failed to read {PASSWD_PATH}"))?;
    let mut matched_record = None;
    for line in passwd_text.lines() {
        let fields: Vec<&str> = line.split(':').collect();
        if fields.len() >= 7 && fields[0] == username {
            let user_id = fields[2].parse::<u32>().with_context(|| format!("invalid uid for '{username}'"))?;
            let group_id = fields[3].parse::<u32>().with_context(|| format!("invalid gid for '{username}'"))?;
            matched_record = Some((user_id, group_id, fields[5].to_string(), fields[6].to_string()));
            break;
        }
    }
    let Some((uid, gid, home, shell)) = matched_record else {
        return Ok(None);
    };

    let mut group_names = BTreeSet::new();
    match fs::read_to_string(GROUP_PATH) {
        Ok(group_text) => {
            for line in group_text.lines() {
                let fields: Vec<&str> = line.split(':').collect();
                if fields.len() < 4 {
                    continue;
                }
                let matches_primary_gid = fields[2].parse::<u32>().ok() == Some(gid);
                let matches_member_list = fields[3].split(',').any(|member| member == username);
                if matches_primary_gid || matches_member_list {
                    group_names.insert(fields[0].to_string());
                }
            }
        }
        Err(read_error) if read_error.kind() == ErrorKind::NotFound => {}
        Err(read_error) => {
            return Err(read_error).with_context(|| format!("failed to read {GROUP_PATH}"));
        }
    }

    Ok(Some(UserRecord {
        name: username.to_string(),
        uid,
        gid,
        home,
        shell,
        groups: group_names.into_iter().collect(),
    }))
}


pub fn current_effective_uid() -> Result<u32> {
    let status_text = fs::read_to_string(PROC_STATUS_PATH)
        .with_context(|| format!("failed to read {PROC_STATUS_PATH}"))?;
    for line in status_text.lines() {
        if let Some(uid_values) = line.strip_prefix("Uid:") {
            let effective_token = uid_values
                .split_whitespace()
                .nth(1)
                .context("missing effective UID field in /proc/self/status")?;
            return effective_token.parse::<u32>().context("invalid effective UID value");
        }
    }
    Err(anyhow!("Uid line not found in {PROC_STATUS_PATH}"))
}


fn execute_command(
    lua_context: &Lua,
    (arguments_table, options_table): (Table, Option<Table>),
) -> mlua::Result<MultiValue> {
    let mut command_arguments = Vec::new();
    for entry_result in arguments_table.sequence_values::<String>() {
        match entry_result {
            Ok(argument_string) => command_arguments.push(argument_string),
            Err(convert_error) => return lua_err_pair(lua_context, format!("exec argv must be strings: {convert_error}")),
        }
    }
    if command_arguments.is_empty() {
        return lua_err_pair(lua_context, "exec requires a non-empty argv array");
    }

    let as_user = match options_table.as_ref().map(|table| table.get::<Option<String>>("as_user")).transpose() {
        Ok(value) => value.flatten(),
        Err(convert_error) => return lua_err_pair(lua_context, format!("invalid as_user option: {convert_error}")),
    };
    let capture_output = match options_table.as_ref().map(|table| table.get::<Option<bool>>("capture")).transpose() {
        Ok(value) => value.flatten().unwrap_or(true),
        Err(convert_error) => return lua_err_pair(lua_context, format!("invalid capture option: {convert_error}")),
    };
    let working_directory = match options_table.as_ref().map(|table| table.get::<Option<String>>("cwd")).transpose() {
        Ok(value) => value.flatten(),
        Err(convert_error) => return lua_err_pair(lua_context, format!("invalid cwd option: {convert_error}")),
    };
    let stdin_bytes: Option<Vec<u8>> = match options_table.as_ref().map(|table| table.get::<Option<mlua::String>>("stdin")).transpose() {
        Ok(value) => value.flatten().map(|lua_bytes| lua_bytes.as_bytes().to_vec()),
        Err(convert_error) => return lua_err_pair(lua_context, format!("invalid stdin option: {convert_error}")),
    };

    let mut command_builder = if let Some(target_username) = as_user {
        let target_record = lookup_user_record(&target_username).ok().flatten();
        let already_target_user = target_record.as_ref().is_some_and(|record| current_effective_uid().ok() == Some(record.uid));
        if already_target_user {
            let mut builder = Command::new(&command_arguments[0]);
            builder.args(&command_arguments[1..]);
            builder
        } else {
            let mut builder = Command::new(RUNUSER_BINARY);
            builder.arg("-u").arg(&target_username).arg("--").args(&command_arguments);
            for stripped_variable in STRIPPED_USER_ENV_VARS {
                builder.env_remove(stripped_variable);
            }
            builder.env("USER", &target_username).env("LOGNAME", &target_username);
            if let Some(record) = target_record {
                builder.env("HOME", record.home);
            }
            builder
        }
    } else {
        let mut builder = Command::new(&command_arguments[0]);
        builder.args(&command_arguments[1..]);
        builder
    };

    if let Some(directory_text) = working_directory {
        command_builder.current_dir(directory_text);
    }
    if let Some(ref options) = options_table {
        if let Ok(Some(environment_table)) = options.get::<Option<Table>>("env") {
            for pair_result in environment_table.pairs::<String, String>() {
                match pair_result {
                    Ok((variable_name, variable_value)) => {
                        command_builder.env(variable_name, variable_value);
                    }
                    Err(convert_error) => return lua_err_pair(lua_context, format!("invalid env entry: {convert_error}")),
                }
            }
        }
    }

    command_builder.stdin(if stdin_bytes.is_some() { Stdio::piped() } else { Stdio::inherit() });
    command_builder.stdout(if capture_output { Stdio::piped() } else { Stdio::inherit() });
    command_builder.stderr(if capture_output { Stdio::piped() } else { Stdio::inherit() });

    let mut child_process = match command_builder.spawn() {
        Ok(spawned) => spawned,
        Err(spawn_error) => return lua_err_pair(lua_context, spawn_error.to_string()),
    };
    if let Some(input_payload) = stdin_bytes {
        if let Some(mut child_stdin) = child_process.stdin.take() {
            let _ = child_stdin.write_all(&input_payload);
        }
    }
    let process_output = match child_process.wait_with_output() {
        Ok(output) => output,
        Err(wait_error) => return lua_err_pair(lua_context, wait_error.to_string()),
    };

    let result_table = lua_context.create_table()?;
    result_table.set("code", process_output.status.code().unwrap_or(-1))?;
    result_table.set("stdout", lua_context.create_string(&process_output.stdout)?)?;
    result_table.set("stderr", lua_context.create_string(&process_output.stderr)?)?;
    lua_ok_value(Value::Table(result_table))
}


pub fn register_process_primitives(lua_state: &Lua, core_table: &Table) -> Result<()> {
    let is_root_function = lua_state
        .create_function(|_, ()| Ok(current_effective_uid().unwrap_or(u32::MAX) == 0))
        .map_err(|error| anyhow!("{error}"))?;

    let user_info_function = lua_state
        .create_function(|lua_context, username: String| match lookup_user_record(&username) {
            Ok(None) => lua_ok_value(Value::Nil),
            Ok(Some(record)) => {
                let info_table = lua_context.create_table()?;
                info_table.set("name", record.name)?;
                info_table.set("uid", record.uid)?;
                info_table.set("gid", record.gid)?;
                info_table.set("home", record.home)?;
                info_table.set("shell", record.shell)?;
                let groups_table = lua_context.create_table()?;
                for (index, group_name) in record.groups.iter().enumerate() {
                    groups_table.raw_set(index + 1, group_name.as_str())?;
                }
                info_table.set("groups", groups_table)?;
                lua_ok_value(Value::Table(info_table))
            }
            Err(lookup_error) => lua_err_pair(lua_context, lookup_error.to_string()),
        })
        .map_err(|error| anyhow!("{error}"))?;

    let exec_function = lua_state
        .create_function(execute_command)
        .map_err(|error| anyhow!("{error}"))?;

    core_table.set("is_root", is_root_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("user_info", user_info_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("exec", exec_function).map_err(|error| anyhow!("{error}"))
}
