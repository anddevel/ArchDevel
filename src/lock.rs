use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use mlua::{Function, Lua, MultiValue, Table};

use crate::lua_host::lua_err_pair;

const PROC_ROOT_PATH: &str = "/proc";

struct LockGuard {
    lock_file_path: PathBuf,
}

impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.lock_file_path);
    }
}


fn acquire_lock(lock_file_path: &Path) -> Result<LockGuard> {
    if let Some(parent_directory) = lock_file_path.parent().filter(|path| !path.as_os_str().is_empty()) {
        fs::create_dir_all(parent_directory)
            .with_context(|| format!("failed to create lock directory {}", parent_directory.display()))?;
    }

    for attempt_index in 0..2 {
        match OpenOptions::new().write(true).create_new(true).open(lock_file_path) {
            Ok(mut lock_file) => {
                writeln!(lock_file, "{}", std::process::id())
                    .with_context(|| format!("failed to write pid to {}", lock_file_path.display()))?;
                return Ok(LockGuard { lock_file_path: lock_file_path.to_path_buf() });
            }
            Err(open_error) if open_error.kind() == ErrorKind::AlreadyExists => {
                let recorded_pid = fs::read_to_string(lock_file_path)
                    .ok()
                    .and_then(|text| text.trim().parse::<u32>().ok());
                if let Some(holder_pid) = recorded_pid {
                    let proc_entry_path = Path::new(PROC_ROOT_PATH).join(holder_pid.to_string());
                    if proc_entry_path.exists() {
                        bail!("lock already held by pid {holder_pid}");
                    }
                }
                if attempt_index == 0 {
                    let _ = fs::remove_file(lock_file_path);
                } else {
                    bail!("failed to recover stale lock {}", lock_file_path.display());
                }
            }
            Err(open_error) => {
                return Err(open_error).with_context(|| format!("failed to create lock {}", lock_file_path.display()));
            }
        }
    }
    bail!("failed to acquire lock {}", lock_file_path.display())
}


pub fn register_lock_primitives(lua_state: &Lua, core_table: &Table) -> Result<()> {
    let with_lock_function = lua_state
        .create_function(|lua_context, (lock_path_text, callback_function): (String, Function)| {
            let _lock_guard = match acquire_lock(Path::new(&lock_path_text)) {
                Ok(guard) => guard,
                Err(lock_error) => return lua_err_pair(lua_context, format!("{lock_error:#}")),
            };
            callback_function.call::<MultiValue>(())
        })
        .map_err(|error| anyhow!("{error}"))?;
    core_table.set("with_lock", with_lock_function).map_err(|error| anyhow!("{error}"))
}
