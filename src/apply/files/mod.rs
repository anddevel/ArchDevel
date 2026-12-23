#[cfg(test)]
mod tests;

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::{self, BufRead, Write};
use std::os::unix::fs::{symlink, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{bail, Context, Result};

use crate::config::FileSpec;
use crate::diff::render::format_bytes_diff;
use crate::diff::{desired_file_bytes, lookup_user_ids};

const BACKUP_EXTENSION_SUFFIX: &str = ".bak";
const DEFAULT_NEW_FILE_MODE: u32 = 0o644;
const STAGED_TEMP_FILE_MODE: u32 = 0o600;
const PERMISSION_BITS_MASK: u32 = 0o7777;
const TEMP_FILE_MAX_ATTEMPTS: usize = 32;

static STAGED_TEMP_FILE_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApplyFileOutcome {
    Unchanged,
    Changed,
    Skipped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ConflictAction {
    Overwrite,
    Backup,
    Skip,
}

struct TempFileGuard {
    staged_file_path: PathBuf,
    cleanup_armed: bool,
}

impl TempFileGuard {
    fn new(staged_file_path: PathBuf) -> Self {
        Self {
            staged_file_path,
            cleanup_armed: true,
        }
    }


    fn disarm(&mut self) {
        self.cleanup_armed = false;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if self.cleanup_armed {
            let _ = fs::remove_file(&self.staged_file_path);
        }
    }
}


pub fn backup_path(target_path: &Path) -> PathBuf {
    let mut backup_file_name: OsString = target_path.as_os_str().to_os_string();
    backup_file_name.push(BACKUP_EXTENSION_SUFFIX);
    PathBuf::from(backup_file_name)
}


fn missing_ancestors(parent_directory: &Path) -> Vec<PathBuf> {
    let mut missing_directories = Vec::new();
    for ancestor_directory in parent_directory.ancestors() {
        if ancestor_directory.as_os_str().is_empty() || ancestor_directory.exists() {
            break;
        }
        missing_directories.push(ancestor_directory.to_path_buf());
    }
    missing_directories.reverse();
    missing_directories
}


fn prompt_conflict_io<R: BufRead, W: Write>(
    target_path: &Path,
    old_bytes: &[u8],
    new_bytes: &[u8],
    input_reader: &mut R,
    output_writer: &mut W,
) -> Result<ConflictAction> {
    writeln!(
        output_writer,
        "conflict: {} differs from declared config",
        target_path.display()
    )?;
    write!(output_writer, "{}", format_bytes_diff(old_bytes, new_bytes))?;
    loop {
        write!(
            output_writer,
            "  [o]verwrite / [b]ackup / [s]kip / [d]iff? "
        )?;
        output_writer.flush()?;
        let mut user_response = String::new();
        let bytes_read = input_reader.read_line(&mut user_response)?;
        if bytes_read == 0 {
            bail!(
                "unexpected EOF while prompting for conflict on {}",
                target_path.display()
            );
        }
        match user_response.trim().to_ascii_lowercase().as_str() {
            "o" | "overwrite" => return Ok(ConflictAction::Overwrite),
            "b" | "backup" => return Ok(ConflictAction::Backup),
            "s" | "skip" => return Ok(ConflictAction::Skip),
            "d" | "diff" => {
                write!(output_writer, "{}", format_bytes_diff(old_bytes, new_bytes))?
            }
            _ => writeln!(output_writer, "  please enter o, b, s, or d")?,
        }
    }
}


fn prompt_conflict(
    target_path: &Path,
    old_bytes: &[u8],
    new_bytes: &[u8],
) -> Result<ConflictAction> {
    let stdin_handle = io::stdin();
    let mut stdin_reader = stdin_handle.lock();
    let stdout_handle = io::stdout();
    let mut stdout_writer = stdout_handle.lock();
    prompt_conflict_io(
        target_path,
        old_bytes,
        new_bytes,
        &mut stdin_reader,
        &mut stdout_writer,
    )
}


fn apply_mode(target_path: &Path, requested_mode: Option<&str>) -> Result<bool> {
    let Some(mode_text) = requested_mode else {
        return Ok(false);
    };
    let parsed_mode = u32::from_str_radix(mode_text, 8)
        .with_context(|| format!("invalid octal mode `{mode_text}` for {}", target_path.display()))?;
    let current_mode = fs::metadata(target_path)
        .with_context(|| format!("failed to stat {}", target_path.display()))?
        .permissions()
        .mode()
        & PERMISSION_BITS_MASK;
    if current_mode == parsed_mode {
        return Ok(false);
    }
    fs::set_permissions(target_path, fs::Permissions::from_mode(parsed_mode)).with_context(
        || format!("failed to chmod {} to {mode_text}", target_path.display()),
    )?;
    Ok(true)
}


fn apply_owner(
    target_path: &Path,
    owner_username: Option<&str>,
    no_dereference_symlink: bool,
) -> Result<()> {
    let Some(username) = owner_username else {
        return Ok(());
    };
    let ownership_spec = match lookup_user_ids(username) {
        Some((user_id, primary_group_id)) => format!("{user_id}:{primary_group_id}"),
        None => format!("{username}:"),
    };
    let mut chown_command = Command::new("chown");
    if no_dereference_symlink {
        chown_command.arg("-h");
    }
    let exit_status = chown_command
        .arg(&ownership_spec)
        .arg(target_path)
        .status()
        .with_context(|| format!("failed to chown {}", target_path.display()))?;
    if !exit_status.success() {
        bail!(
            "chown {ownership_spec} failed for {} with status {exit_status}",
            target_path.display()
        );
    }
    Ok(())
}


fn run_validate_cmd(command_template: &[String], staged_file_path: &Path) -> Result<()> {
    let staged_path_string = staged_file_path.to_string_lossy();
    let rendered_command: Vec<String> = command_template
        .iter()
        .map(|argument_part| argument_part.replace("{path}", &staged_path_string))
        .collect();
    let program_name = rendered_command
        .first()
        .context("validate_cmd template is empty")?;
    let program_arguments = &rendered_command[1..];
    let exit_status = Command::new(program_name)
        .args(program_arguments)
        .status()
        .with_context(|| format!("failed to run validate_cmd `{program_name}`"))?;
    if !exit_status.success() {
        bail!(
            "validate_cmd failed (status {exit_status}): {}",
            rendered_command.join(" ")
        );
    }
    Ok(())
}


fn create_staged_temp(
    target_path: &Path,
    desired_bytes: &[u8],
) -> Result<(PathBuf, TempFileGuard)> {
    let parent_directory = target_path.parent().unwrap_or_else(|| Path::new("."));
    let target_file_name = target_path
        .file_name()
        .map(|os_name| os_name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "file".to_string());
    let current_process_id = std::process::id();

    for _attempt_index in 0..TEMP_FILE_MAX_ATTEMPTS {
        let temp_sequence_number = STAGED_TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let staged_temp_path = parent_directory.join(format!(
            ".archdevel.{target_file_name}.{current_process_id}.{temp_sequence_number}.tmp"
        ));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(STAGED_TEMP_FILE_MODE)
            .open(&staged_temp_path)
        {
            Ok(mut staged_file) => {
                let cleanup_guard = TempFileGuard::new(staged_temp_path.clone());
                staged_file.write_all(desired_bytes).with_context(|| {
                    format!("failed to write staged file {}", staged_temp_path.display())
                })?;
                staged_file.sync_all().with_context(|| {
                    format!("failed to sync staged file {}", staged_temp_path.display())
                })?;
                return Ok((staged_temp_path, cleanup_guard));
            }
            Err(io_error) if io_error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(io_error) => {
                return Err(io_error).with_context(|| {
                    format!(
                        "failed to create staged temp file {}",
                        staged_temp_path.display()
                    )
                });
            }
        }
    }

    bail!(
        "could not allocate unique temp file for {} after {TEMP_FILE_MAX_ATTEMPTS} attempts",
        target_path.display()
    )
}


fn describe_symlink_target(target_path: &Path) -> String {
    let target_text = fs::read_link(target_path)
        .map(|target| target.display().to_string())
        .unwrap_or_else(|_| "<unreadable>".to_string());
    format!("<symlink -> {target_text}>")
}


fn apply_file_with_resolver<F>(
    target_path: &Path,
    file_specification: &FileSpec,
    owner_username: Option<&str>,
    mut conflict_resolver: F,
) -> Result<ApplyFileOutcome>
where
    F: FnMut(&Path, &[u8], &[u8]) -> Result<ConflictAction>,
{
    if let Some(parent_directory) = target_path.parent() {
        let directories_to_chown = missing_ancestors(parent_directory);
        if !parent_directory.as_os_str().is_empty() {
            fs::create_dir_all(parent_directory).with_context(|| {
                format!(
                    "failed to create parent dir {}",
                    parent_directory.display()
                )
            })?;
        }
        if owner_username.is_some() {
            for created_directory in directories_to_chown {
                apply_owner(&created_directory, owner_username, false)?;
            }
        }
    }

    if let Some(ref desired_symlink_target) = file_specification.symlink {
        if let Ok(existing_metadata) = fs::symlink_metadata(target_path) {
            if existing_metadata.is_dir() {
                bail!(
                    "target {} is a directory; refusing to replace with symlink",
                    target_path.display()
                );
            }
            if existing_metadata.file_type().is_symlink()
                && fs::read_link(target_path).ok().as_ref() == Some(desired_symlink_target)
            {
                apply_owner(target_path, owner_username, true)?;
                return Ok(ApplyFileOutcome::Unchanged);
            }
            let existing_description = if existing_metadata.file_type().is_symlink() {
                describe_symlink_target(target_path)
            } else {
                format!("<existing entry at {}>", target_path.display())
            };
            let desired_description =
                format!("<symlink -> {}>", desired_symlink_target.display());
            let selected_action = conflict_resolver(
                target_path,
                existing_description.as_bytes(),
                desired_description.as_bytes(),
            )?;
            match selected_action {
                ConflictAction::Skip => return Ok(ApplyFileOutcome::Skipped),
                ConflictAction::Backup => {
                    let backup_target_path = backup_path(target_path);
                    fs::rename(target_path, &backup_target_path)
                        .with_context(|| format!("failed to back up {}", target_path.display()))?;
                }
                ConflictAction::Overwrite => {
                    fs::remove_file(target_path)
                        .with_context(|| format!("failed to remove {}", target_path.display()))?;
                }
            }
        }
        symlink(desired_symlink_target, target_path).with_context(|| {
            format!(
                "failed to create symlink {} -> {}",
                target_path.display(),
                desired_symlink_target.display()
            )
        })?;
        apply_owner(target_path, owner_username, true)?;
        return Ok(ApplyFileOutcome::Changed);
    }

    let desired_bytes = desired_file_bytes(file_specification).with_context(|| {
        format!(
            "failed to load desired content for {}",
            target_path.display()
        )
    })?;

    let mut existing_file_mode: Option<u32> = None;
    let mut selected_conflict_action: Option<ConflictAction> = None;

    match fs::symlink_metadata(target_path) {
        Ok(existing_metadata) if existing_metadata.file_type().is_symlink() => {
            let existing_description = describe_symlink_target(target_path);
            let chosen_action =
                conflict_resolver(target_path, existing_description.as_bytes(), &desired_bytes)?;
            if chosen_action == ConflictAction::Skip {
                return Ok(ApplyFileOutcome::Skipped);
            }
            selected_conflict_action = Some(chosen_action);
        }
        Ok(existing_metadata) if existing_metadata.is_dir() => {
            bail!(
                "target {} is a directory; refusing to replace with file",
                target_path.display()
            );
        }
        Ok(existing_metadata) => {
            existing_file_mode = Some(existing_metadata.permissions().mode() & PERMISSION_BITS_MASK);
            let existing_bytes = fs::read(target_path).with_context(|| {
                format!("failed to read existing file {}", target_path.display())
            })?;
            if existing_bytes == desired_bytes {
                let mode_was_changed = apply_mode(target_path, file_specification.mode.as_deref())?;
                apply_owner(target_path, owner_username, false)?;
                return Ok(if mode_was_changed {
                    ApplyFileOutcome::Changed
                } else {
                    ApplyFileOutcome::Unchanged
                });
            }
            let chosen_action = conflict_resolver(target_path, &existing_bytes, &desired_bytes)?;
            if chosen_action == ConflictAction::Skip {
                return Ok(ApplyFileOutcome::Skipped);
            }
            selected_conflict_action = Some(chosen_action);
        }
        Err(_) => {}
    }

    // Stage into a same-directory temp file, apply mode/owner, validate, then atomically rename.
    let (staged_temp_path, mut temp_file_guard) = create_staged_temp(target_path, &desired_bytes)?;
    let desired_file_mode = if let Some(ref mode_text) = file_specification.mode {
        u32::from_str_radix(mode_text, 8).with_context(|| {
            format!(
                "invalid octal mode `{mode_text}` for {}",
                target_path.display()
            )
        })?
    } else {
        existing_file_mode.unwrap_or(DEFAULT_NEW_FILE_MODE)
    };
    fs::set_permissions(&staged_temp_path, fs::Permissions::from_mode(desired_file_mode))
        .with_context(|| format!("failed to chmod staged file {}", staged_temp_path.display()))?;
    apply_owner(&staged_temp_path, owner_username, false)?;

    if !file_specification.validate_cmd.is_empty() {
        run_validate_cmd(&file_specification.validate_cmd, &staged_temp_path).with_context(|| {
            format!(
                "refusing to commit {} because validation failed",
                target_path.display()
            )
        })?;
    }

    if selected_conflict_action == Some(ConflictAction::Backup) {
        let backup_target_path = backup_path(target_path);
        fs::rename(target_path, &backup_target_path)
            .with_context(|| format!("failed to back up {}", target_path.display()))?;
    }

    fs::rename(&staged_temp_path, target_path).with_context(|| {
        format!(
            "failed to atomically replace {} from {}",
            target_path.display(),
            staged_temp_path.display()
        )
    })?;
    temp_file_guard.disarm();

    Ok(ApplyFileOutcome::Changed)
}


/// Apply a single file spec and return whether it changed, stayed unchanged, or was skipped.
pub fn apply_file(
    target_path: &Path,
    file_specification: &FileSpec,
    owner_username: Option<&str>,
) -> Result<ApplyFileOutcome> {
    apply_file_with_resolver(target_path, file_specification, owner_username, prompt_conflict)
}


pub fn remove_file(target_path: &Path) -> Result<()> {
    if fs::symlink_metadata(target_path).is_ok() {
        fs::remove_file(target_path)
            .with_context(|| format!("failed to remove managed file {}", target_path.display()))?;
    }
    Ok(())
}


pub fn collect_managed_files(managed_file_set: &BTreeSet<String>) -> Vec<String> {
    managed_file_set.iter().cloned().collect()
}
