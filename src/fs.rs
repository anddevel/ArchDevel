use std::fs::{self, Permissions};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::{chown, lchown, symlink, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{anyhow, bail, Context, Result};
use mlua::{Lua, Table, Value};

use crate::lua_host::{lua_err_pair, lua_ok_value};
use crate::process;

const TEMP_FILE_PREFIX: &str = ".archdevel-tmp-";
const VALIDATE_PATH_PLACEHOLDER: &str = "{path}";
const DEFAULT_FILE_MODE: u32 = 0o644;
static ATOMIC_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);


fn parse_mode_value(mode_value: Option<Value>) -> Result<Option<u32>> {
    match mode_value {
        None | Some(Value::Nil) => Ok(None),
        Some(Value::Integer(numeric_mode)) => {
            if !(0..=0o7777).contains(&numeric_mode) {
                bail!("mode out of range: {numeric_mode}");
            }
            Ok(Some(numeric_mode as u32))
        }
        Some(Value::String(mode_string)) => {
            let mode_text = mode_string.to_str().map_err(|error| anyhow!("{error}"))?;
            let parsed_mode = u32::from_str_radix(mode_text.trim(), 8)
                .with_context(|| format!("invalid octal mode: '{mode_text}'"))?;
            if parsed_mode > 0o7777 {
                bail!("mode out of range: '{mode_text}'");
            }
            Ok(Some(parsed_mode))
        }
        Some(other_value) => bail!("mode must be octal string or integer, got {}", other_value.type_name()),
    }
}


fn resolve_owner_ids(owner_value: Option<Value>) -> Result<Option<(u32, u32)>> {
    match owner_value {
        None | Some(Value::Nil) => Ok(None),
        Some(Value::String(username_value)) => {
            let username = username_value.to_str().map_err(|error| anyhow!("{error}"))?.to_string();
            let user_record = process::lookup_user_record(&username)?
                .with_context(|| format!("owner user not found: '{username}'"))?;
            Ok(Some((user_record.uid, user_record.gid)))
        }
        Some(Value::Table(owner_table)) => {
            let user_id: u32 = owner_table.get("uid").map_err(|error| anyhow!("invalid owner.uid: {error}"))?;
            let group_id: u32 = owner_table.get("gid").map_err(|error| anyhow!("invalid owner.gid: {error}"))?;
            Ok(Some((user_id, group_id)))
        }
        Some(other_value) => bail!("owner must be username string or {{uid, gid}} table, got {}", other_value.type_name()),
    }
}


fn unique_sibling_temp_path(target_path: &Path) -> Result<PathBuf> {
    let parent_directory = target_path
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let sequence_number = ATOMIC_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let temp_filename = format!("{TEMP_FILE_PREFIX}{}-{sequence_number}", std::process::id());
    Ok(parent_directory.join(temp_filename))
}


fn ensure_parent_directory(target_path: &Path, owner_ids: Option<(u32, u32)>) -> Result<()> {
    let Some(parent_directory) = target_path.parent().filter(|path| !path.as_os_str().is_empty()) else { return Ok(()) };
    let mut missing_directories: Vec<&Path> = parent_directory.ancestors().take_while(|dir| !dir.as_os_str().is_empty() && !dir.exists()).collect();
    missing_directories.reverse();
    fs::create_dir_all(parent_directory).with_context(|| format!("failed to create directory {}", parent_directory.display()))?;
    if let Some((user_id, group_id)) = owner_ids {
        for created_directory in missing_directories {
            chown(created_directory, Some(user_id), Some(group_id))?;
        }
    }
    Ok(())
}


fn run_validate_command(template_arguments: &[String], staged_path: &Path) -> Result<()> {
    if template_arguments.is_empty() {
        return Ok(());
    }
    let staged_path_text = staged_path.to_string_lossy();
    let expanded_arguments: Vec<String> = template_arguments
        .iter()
        .map(|argument| argument.replace(VALIDATE_PATH_PLACEHOLDER, &staged_path_text))
        .collect();
    let exit_status = Command::new(&expanded_arguments[0])
        .args(&expanded_arguments[1..])
        .status()
        .with_context(|| format!("failed to run validate_cmd '{}'", expanded_arguments[0]))?;
    if !exit_status.success() {
        bail!("validate_cmd '{}' failed with status {exit_status}", expanded_arguments[0]);
    }
    Ok(())
}


fn write_atomic_inner(target_path: &Path, content_bytes: &[u8], options_table: Option<Table>) -> Result<()> {
    let requested_mode = match options_table.as_ref() {
        Some(table) => parse_mode_value(table.get::<Option<Value>>("mode").map_err(|error| anyhow!("{error}"))?)?,
        None => None,
    };
    let owner_ids = match options_table.as_ref() {
        Some(table) => resolve_owner_ids(table.get::<Option<Value>>("owner").map_err(|error| anyhow!("{error}"))?)?,
        None => None,
    };
    let validate_command: Vec<String> = match options_table.as_ref() {
        Some(table) => table.get::<Option<Vec<String>>>("validate_cmd").map_err(|error| anyhow!("{error}"))?.unwrap_or_default(),
        None => Vec::new(),
    };
    let backup_path: Option<String> = match options_table.as_ref() {
        Some(table) => table.get::<Option<String>>("backup_path").map_err(|error| anyhow!("{error}"))?,
        None => None,
    };
    ensure_parent_directory(target_path, owner_ids)?;

    let effective_mode = match requested_mode {
        Some(explicit_mode) => explicit_mode,
        None => match fs::symlink_metadata(target_path) {
            Ok(existing_metadata) if existing_metadata.file_type().is_file() => existing_metadata.mode() & 0o7777,
            _ => DEFAULT_FILE_MODE,
        },
    };

    let staged_temp_path = unique_sibling_temp_path(target_path)?;
    let write_outcome: Result<()> = (|| {
        let mut staged_file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged_temp_path)
            .with_context(|| format!("failed to create temp file {}", staged_temp_path.display()))?;
        staged_file.write_all(content_bytes)?;
        staged_file.sync_all()?;
        drop(staged_file);

        fs::set_permissions(&staged_temp_path, Permissions::from_mode(effective_mode))?;
        if let Some((user_id, group_id)) = owner_ids {
            chown(&staged_temp_path, Some(user_id), Some(group_id))?;
        }
        run_validate_command(&validate_command, &staged_temp_path)?;
        if let Some(ref backup_target) = backup_path {
            if fs::symlink_metadata(target_path).is_ok() {
                fs::rename(target_path, backup_target).with_context(|| format!("failed to back up {} to {backup_target}", target_path.display()))?;
            }
        }
        fs::rename(&staged_temp_path, target_path)
            .with_context(|| format!("failed to rename into {}", target_path.display()))
    })();

    if write_outcome.is_err() {
        let _ = fs::remove_file(&staged_temp_path);
    }
    write_outcome
}


fn symlink_atomic_inner(link_target: &str, link_path: &Path, options_table: Option<Table>) -> Result<()> {
    let owner_ids = match options_table.as_ref() {
        Some(table) => resolve_owner_ids(table.get::<Option<Value>>("owner").map_err(|error| anyhow!("{error}"))?)?,
        None => None,
    };
    let backup_path: Option<String> = match options_table.as_ref() {
        Some(table) => table.get::<Option<String>>("backup_path").map_err(|error| anyhow!("{error}"))?,
        None => None,
    };
    ensure_parent_directory(link_path, owner_ids)?;
    let staged_temp_path = unique_sibling_temp_path(link_path)?;
    let link_outcome: Result<()> = (|| {
        symlink(link_target, &staged_temp_path)
            .with_context(|| format!("failed to create temp symlink {}", staged_temp_path.display()))?;
        if let Some((user_id, group_id)) = owner_ids {
            lchown(&staged_temp_path, Some(user_id), Some(group_id))?;
        }
        if let Some(ref backup_target) = backup_path {
            if fs::symlink_metadata(link_path).is_ok() {
                fs::rename(link_path, backup_target).with_context(|| format!("failed to back up {} to {backup_target}", link_path.display()))?;
            }
        }
        fs::rename(&staged_temp_path, link_path)
            .with_context(|| format!("failed to rename symlink into {}", link_path.display()))
    })();
    if link_outcome.is_err() {
        let _ = fs::remove_file(&staged_temp_path);
    }
    link_outcome
}


fn collect_walk_entries(root_directory: &Path, current_directory: &Path, collected_entries: &mut Vec<(String, PathBuf, &'static str)>) -> Result<()> {
    let mut directory_entries: Vec<_> = fs::read_dir(current_directory)
        .with_context(|| format!("failed to read directory {}", current_directory.display()))?
        .collect::<std::io::Result<Vec<_>>>()?;
    directory_entries.sort_by_key(|entry| entry.file_name());
    for entry in directory_entries {
        let entry_path = entry.path();
        let file_type = fs::symlink_metadata(&entry_path)?.file_type();
        // Never recurse into symlinks pointing at directories (prevents infinite loops).
        if file_type.is_dir() {
            collect_walk_entries(root_directory, &entry_path, collected_entries)?;
        } else {
            let relative_path = entry_path.strip_prefix(root_directory)?;
            let slash_segments: Vec<String> = relative_path
                .components()
                .map(|component| component.as_os_str().to_string_lossy().into_owned())
                .collect();
            let entry_kind = if file_type.is_symlink() {
                "symlink"
            } else if file_type.is_file() {
                "file"
            } else {
                "other"
            };
            collected_entries.push((slash_segments.join("/"), entry_path, entry_kind));
        }
    }
    Ok(())
}


pub fn register_fs_primitives(lua_state: &Lua, core_table: &Table) -> Result<()> {
    let stat_function = lua_state
        .create_function(|lua_context, (target_path_text, follow_symlinks): (String, Option<bool>)| {
            let target_path = Path::new(&target_path_text);
            let metadata_result = if follow_symlinks.unwrap_or(false) { fs::metadata(target_path) } else { fs::symlink_metadata(target_path) };
            let metadata = match metadata_result {
                Ok(entry_metadata) => entry_metadata,
                Err(stat_error) if stat_error.kind() == ErrorKind::NotFound => return lua_ok_value(Value::Nil),
                Err(stat_error) => return lua_err_pair(lua_context, stat_error.to_string()),
            };
            let file_type = metadata.file_type();
            let entry_kind = if file_type.is_symlink() {
                "symlink"
            } else if file_type.is_file() {
                "file"
            } else if file_type.is_dir() {
                "dir"
            } else {
                "other"
            };
            let stat_table = lua_context.create_table()?;
            stat_table.set("kind", entry_kind)?;
            stat_table.set("mode", metadata.mode() & 0o7777)?;
            stat_table.set("uid", metadata.uid())?;
            stat_table.set("gid", metadata.gid())?;
            stat_table.set("size", metadata.len())?;
            stat_table.set("dev", metadata.dev())?;
            stat_table.set("ino", metadata.ino())?;
            if file_type.is_symlink() {
                if let Ok(target_buffer) = fs::read_link(target_path) {
                    stat_table.set("target", target_buffer.to_string_lossy().into_owned())?;
                }
            }
            lua_ok_value(Value::Table(stat_table))
        })
        .map_err(|error| anyhow!("{error}"))?;

    let read_function = lua_state
        .create_function(|lua_context, target_path_text: String| match fs::read(&target_path_text) {
            Ok(file_bytes) => lua_ok_value(Value::String(lua_context.create_string(&file_bytes)?)),
            Err(read_error) => lua_err_pair(lua_context, read_error.to_string()),
        })
        .map_err(|error| anyhow!("{error}"))?;

    let write_atomic_function = lua_state
        .create_function(|lua_context, (target_path_text, content_bytes, options_table): (String, mlua::String, Option<Table>)| {
            match write_atomic_inner(Path::new(&target_path_text), &content_bytes.as_bytes(), options_table) {
                Ok(()) => lua_ok_value(Value::Boolean(true)),
                Err(write_error) => lua_err_pair(lua_context, format!("{write_error:#}")),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;

    let symlink_atomic_function = lua_state
        .create_function(|lua_context, (link_target, link_path_text, options_table): (String, String, Option<Table>)| {
            match symlink_atomic_inner(&link_target, Path::new(&link_path_text), options_table) {
                Ok(()) => lua_ok_value(Value::Boolean(true)),
                Err(link_error) => lua_err_pair(lua_context, format!("{link_error:#}")),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;

    let remove_function = lua_state
        .create_function(|lua_context, target_path_text: String| {
            let target_path = Path::new(&target_path_text);
            let metadata = match fs::symlink_metadata(target_path) {
                Ok(entry_metadata) => entry_metadata,
                Err(remove_error) if remove_error.kind() == ErrorKind::NotFound => return lua_ok_value(Value::Boolean(true)),
                Err(remove_error) => return lua_err_pair(lua_context, remove_error.to_string()),
            };
            let remove_result = if metadata.file_type().is_dir() {
                fs::remove_dir(target_path)
            } else {
                fs::remove_file(target_path)
            };
            match remove_result {
                Ok(()) => lua_ok_value(Value::Boolean(true)),
                Err(remove_error) => lua_err_pair(lua_context, remove_error.to_string()),
            }
        })
        .map_err(|error| anyhow!("{error}"))?;

    let walk_function = lua_state
        .create_function(|lua_context, directory_text: String| {
            let root_directory = Path::new(&directory_text);
            let mut collected_entries = Vec::new();
            if let Err(walk_error) = collect_walk_entries(root_directory, root_directory, &mut collected_entries) {
                return lua_err_pair(lua_context, format!("{walk_error:#}"));
            }
            collected_entries.sort_by(|left, right| left.0.cmp(&right.0));
            let result_table = lua_context.create_table()?;
            for (index, (relative_key, absolute_path, entry_kind)) in collected_entries.into_iter().enumerate() {
                let entry_table = lua_context.create_table()?;
                entry_table.set("relative", relative_key)?;
                entry_table.set("path", absolute_path.to_string_lossy().into_owned())?;
                entry_table.set("kind", entry_kind)?;
                result_table.raw_set(index + 1, entry_table)?;
            }
            lua_ok_value(Value::Table(result_table))
        })
        .map_err(|error| anyhow!("{error}"))?;

    let realpath_function = lua_state
        .create_function(|lua_context, target_path_text: String| match fs::canonicalize(&target_path_text) {
            Ok(canonical_path) => {
                lua_ok_value(Value::String(lua_context.create_string(canonical_path.to_string_lossy().as_ref())?))
            }
            Err(canonicalize_error) => lua_err_pair(lua_context, canonicalize_error.to_string()),
        })
        .map_err(|error| anyhow!("{error}"))?;

    core_table.set("stat", stat_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("read", read_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("write_atomic", write_atomic_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("symlink_atomic", symlink_atomic_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("remove", remove_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("walk", walk_function).map_err(|error| anyhow!("{error}"))?;
    core_table.set("realpath", realpath_function).map_err(|error| anyhow!("{error}"))
}
