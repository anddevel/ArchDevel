use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{bail, Context, Result};

const DEFAULT_STATE_FILE_PATH: &str = "/var/lib/archdevel/state.json";
const DEFAULT_RUN_LOCK_PATH: &str = "/run/archdevel.lock";
const RUN_DIRECTORY_PATH: &str = "/run";
const LOCK_ACQUIRE_MAX_ATTEMPTS: usize = 2;

static LOCK_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

pub struct ApplyLock {
    lock_file_path: PathBuf,
}


pub fn default_lock_path(state_file_path: &Path) -> PathBuf {
    if state_file_path == Path::new(DEFAULT_STATE_FILE_PATH)
        && Path::new(RUN_DIRECTORY_PATH).is_dir()
    {
        return PathBuf::from(DEFAULT_RUN_LOCK_PATH);
    }
    let mut lock_file_name = state_file_path.as_os_str().to_os_string();
    lock_file_name.push(".lock");
    PathBuf::from(lock_file_name)
}

impl ApplyLock {
    pub fn acquire(lock_file_path: &Path) -> Result<Self> {
        let parent_directory = lock_file_path.parent().unwrap_or_else(|| Path::new("."));
        if !parent_directory.as_os_str().is_empty() {
            fs::create_dir_all(parent_directory).with_context(|| {
                format!(
                    "failed to create lock directory {}",
                    parent_directory.display()
                )
            })?;
        }

        let current_process_id = std::process::id();
        let temp_sequence_number = LOCK_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let temp_directory = if parent_directory.as_os_str().is_empty() {
            Path::new(".")
        } else {
            parent_directory
        };
        let temp_lock_path = temp_directory.join(format!(
            ".archdevel.lock.{current_process_id}.{temp_sequence_number}.tmp"
        ));

        // Write PID into a temp file and hard-link atomically so the lockfile is never observed empty.
        {
            let mut temp_lock_file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp_lock_path)
                .with_context(|| {
                    format!("failed to create temp lock {}", temp_lock_path.display())
                })?;
            writeln!(temp_lock_file, "{current_process_id}").with_context(|| {
                format!("failed to write temp lock {}", temp_lock_path.display())
            })?;
            temp_lock_file.sync_all().with_context(|| {
                format!("failed to sync temp lock {}", temp_lock_path.display())
            })?;
        }

        let mut lock_acquired = false;
        for attempt_index in 0..LOCK_ACQUIRE_MAX_ATTEMPTS {
            match fs::hard_link(&temp_lock_path, lock_file_path) {
                Ok(()) => {
                    lock_acquired = true;
                    break;
                }
                Err(io_error) if io_error.kind() == io::ErrorKind::AlreadyExists => {
                    let raw_lock_contents =
                        fs::read_to_string(lock_file_path).unwrap_or_default();
                    let trimmed_pid_text = raw_lock_contents.trim();
                    if let Ok(existing_process_id) = trimmed_pid_text.parse::<u32>() {
                        if Path::new("/proc")
                            .join(existing_process_id.to_string())
                            .exists()
                        {
                            let _ = fs::remove_file(&temp_lock_path);
                            bail!(
                                "another archdevel apply process (PID {existing_process_id}) is already running (lock: {})",
                                lock_file_path.display()
                            );
                        }
                    }
                    if attempt_index == 0 {
                        // Stale lockfile from a dead process; remove and retry once.
                        let _ = fs::remove_file(lock_file_path);
                        continue;
                    }
                    let _ = fs::remove_file(&temp_lock_path);
                    bail!("could not acquire lockfile {}", lock_file_path.display());
                }
                Err(io_error) => {
                    let _ = fs::remove_file(&temp_lock_path);
                    return Err(io_error).with_context(|| {
                        format!("failed to acquire lockfile {}", lock_file_path.display())
                    });
                }
            }
        }

        let _ = fs::remove_file(&temp_lock_path);
        if !lock_acquired {
            bail!("could not acquire lockfile {}", lock_file_path.display());
        }
        Ok(Self {
            lock_file_path: lock_file_path.to_path_buf(),
        })
    }
}

impl Drop for ApplyLock {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.lock_file_path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn lock_acquire_contention_stale_recovery_and_drop() {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-lock-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        let test_lock_path = temporary_directory.join("test.lock");

        {
            let _held_lock =
                ApplyLock::acquire(&test_lock_path).expect("first lock should succeed");
            assert!(test_lock_path.exists());
            assert_eq!(
                fs::read_to_string(&test_lock_path).unwrap().trim(),
                std::process::id().to_string()
            );

            // Same live PID must trigger contention error.
            let contention_error = ApplyLock::acquire(&test_lock_path)
                .err()
                .expect("second lock must fail");
            assert!(contention_error.to_string().contains("already running"));
        }
        // Released on drop.
        assert!(!test_lock_path.exists());

        // Stale PID should be recovered automatically.
        fs::write(&test_lock_path, "99999999\n").unwrap();
        let _recovered_lock =
            ApplyLock::acquire(&test_lock_path).expect("stale lock should be recovered");
        assert_eq!(
            fs::read_to_string(&test_lock_path).unwrap().trim(),
            std::process::id().to_string()
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }
}
