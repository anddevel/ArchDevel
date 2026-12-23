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
                format!(
                    "<symlink -> {}>",
                    fs::read_link(target_path)
                        .map(|existing_target| existing_target.display().to_string())
                        .unwrap_or_else(|_| "<unreadable>".to_string())
                )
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
            let existing_description = format!(
                "<symlink -> {}>",
                fs::read_link(target_path)
                    .map(|existing_target| existing_target.display().to_string())
                    .unwrap_or_else(|_| "<unreadable>".to_string())
            );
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

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use super::*;


    fn test_dir(test_name: &str) -> PathBuf {
        let temporary_directory =
            std::env::temp_dir().join(format!("archdevel-{test_name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temporary_directory);
        fs::create_dir_all(&temporary_directory).unwrap();
        temporary_directory
    }


    #[test]
    fn backup_path_appends_bak_preserving_extension() {
        assert_eq!(
            backup_path(Path::new("/etc/pacman.conf")),
            PathBuf::from("/etc/pacman.conf.bak")
        );
        assert_eq!(
            backup_path(Path::new("/etc/sudoers.d/10-wheel")),
            PathBuf::from("/etc/sudoers.d/10-wheel.bak")
        );
        assert_eq!(
            backup_path(Path::new("/home/admin/.bashrc")),
            PathBuf::from("/home/admin/.bashrc.bak")
        );
    }


    #[test]
    fn prompt_conflict_handles_valid_inputs_and_errors_on_eof() {
        let target_path = Path::new("/etc/test.conf");

        let mut output_buffer = Vec::new();
        let selected_action = prompt_conflict_io(
            target_path,
            b"old\n",
            b"new\n",
            &mut Cursor::new(b"x\nd\nb\n"),
            &mut output_buffer,
        )
        .expect("valid input after invalid and diff should succeed");
        assert_eq!(selected_action, ConflictAction::Backup);
        let rendered_output = String::from_utf8(output_buffer).unwrap();
        assert!(rendered_output.contains("please enter o, b, s, or d"));

        let mut eof_output_buffer = Vec::new();
        let eof_error = prompt_conflict_io(
            target_path,
            b"old\n",
            b"new\n",
            &mut Cursor::new(b""),
            &mut eof_output_buffer,
        )
        .expect_err("EOF must return an error instead of looping");
        assert!(eof_error.to_string().contains("unexpected EOF"));
    }


    #[test]
    fn missing_ancestors_returns_only_dirs_to_create() {
        let temporary_directory = test_dir("missing-ancestors");
        let deep_directory = temporary_directory.join("a/b/c");
        assert_eq!(
            missing_ancestors(&deep_directory),
            vec![
                temporary_directory.join("a"),
                temporary_directory.join("a/b"),
                temporary_directory.join("a/b/c")
            ]
        );
        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn apply_file_replaces_symlink_without_clobbering_target() {
        let temporary_directory = test_dir("symlink-replace");
        let real_target_path = temporary_directory.join("real.txt");
        let symlink_path = temporary_directory.join("managed.txt");
        fs::write(&real_target_path, "original target\n").unwrap();
        symlink(&real_target_path, &symlink_path).unwrap();

        let replacement_specification = FileSpec {
            content: Some("new managed content\n".to_string()),
            ..Default::default()
        };

        let apply_outcome =
            apply_file_with_resolver(&symlink_path, &replacement_specification, None, |_, old_bytes, _| {
                assert!(String::from_utf8_lossy(old_bytes).contains("symlink ->"));
                Ok(ConflictAction::Overwrite)
            })
            .expect("overwriting symlink with file should succeed");

        assert_eq!(apply_outcome, ApplyFileOutcome::Changed);
        assert!(!fs::symlink_metadata(&symlink_path)
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(
            fs::read_to_string(&symlink_path).unwrap(),
            "new managed content\n"
        );
        assert_eq!(
            fs::read_to_string(&real_target_path).unwrap(),
            "original target\n"
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn apply_file_handles_create_unchanged_chmod_backup_and_skip() {
        let temporary_directory = test_dir("apply-outcomes");
        let target_path = temporary_directory.join("nested/dir/app.conf");

        let specification_version_1 = FileSpec {
            content: Some("v1\n".to_string()),
            mode: Some("0644".to_string()),
            ..Default::default()
        };
        assert_eq!(
            apply_file_with_resolver(&target_path, &specification_version_1, None, |_, _, _| {
                panic!("create should not prompt")
            })
            .unwrap(),
            ApplyFileOutcome::Changed
        );
        assert_eq!(
            apply_file_with_resolver(&target_path, &specification_version_1, None, |_, _, _| {
                panic!("unchanged should not prompt")
            })
            .unwrap(),
            ApplyFileOutcome::Unchanged
        );

        let specification_chmod_only = FileSpec {
            content: Some("v1\n".to_string()),
            mode: Some("0600".to_string()),
            ..Default::default()
        };
        assert_eq!(
            apply_file_with_resolver(&target_path, &specification_chmod_only, None, |_, _, _| {
                panic!("mode-only change should not prompt")
            })
            .unwrap(),
            ApplyFileOutcome::Changed
        );
        assert_eq!(
            fs::metadata(&target_path).unwrap().permissions().mode() & PERMISSION_BITS_MASK,
            0o600
        );

        let specification_version_2 = FileSpec {
            content: Some("v2\n".to_string()),
            mode: Some("0644".to_string()),
            ..Default::default()
        };
        assert_eq!(
            apply_file_with_resolver(&target_path, &specification_version_2, None, |_, _, _| {
                Ok(ConflictAction::Skip)
            })
            .unwrap(),
            ApplyFileOutcome::Skipped
        );
        assert_eq!(fs::read_to_string(&target_path).unwrap(), "v1\n");

        assert_eq!(
            apply_file_with_resolver(&target_path, &specification_version_2, None, |_, _, _| {
                Ok(ConflictAction::Backup)
            })
            .unwrap(),
            ApplyFileOutcome::Changed
        );
        assert_eq!(fs::read_to_string(&target_path).unwrap(), "v2\n");
        assert_eq!(fs::read_to_string(backup_path(&target_path)).unwrap(), "v1\n");

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn validate_cmd_blocks_commit_and_cleans_up_temp_file() {
        let temporary_directory = test_dir("validate-cmd");
        let target_path = temporary_directory.join("sudoers.test");
        fs::write(&target_path, "original-valid\n").unwrap();

        let invalid_specification = FileSpec {
            content: Some("broken content\n".to_string()),
            mode: Some("0440".to_string()),
            validate_cmd: vec![
                "sh".to_string(),
                "-c".to_string(),
                "grep -q VALID_OK \"$1\"".to_string(),
                "sh".to_string(),
                "{path}".to_string(),
            ],
            ..Default::default()
        };

        let validation_error =
            apply_file_with_resolver(&target_path, &invalid_specification, None, |_, _, _| {
                Ok(ConflictAction::Backup)
            })
            .expect_err("invalid staged file must abort before commit");
        assert!(validation_error.to_string().contains("validation failed"));
        assert_eq!(
            fs::read_to_string(&target_path).unwrap(),
            "original-valid\n"
        );
        assert!(!backup_path(&target_path).exists());

        // No stray temp files left behind.
        let mut leftover_temp_files = Vec::new();
        for directory_entry in fs::read_dir(&temporary_directory).unwrap() {
            if let Ok(entry) = directory_entry {
                let entry_name = entry.file_name().to_string_lossy().into_owned();
                if entry_name.ends_with(".tmp") {
                    leftover_temp_files.push(entry_name);
                }
            }
        }
        assert!(
            leftover_temp_files.is_empty(),
            "leftover temp files: {leftover_temp_files:?}"
        );

        let valid_specification = FileSpec {
            content: Some("VALID_OK\n".to_string()),
            mode: Some("0640".to_string()),
            validate_cmd: vec![
                "sh".to_string(),
                "-c".to_string(),
                "grep -q VALID_OK \"$1\"".to_string(),
                "sh".to_string(),
                "{path}".to_string(),
            ],
            ..Default::default()
        };
        let apply_outcome =
            apply_file_with_resolver(&target_path, &valid_specification, None, |_, _, _| {
                Ok(ConflictAction::Overwrite)
            })
            .expect("valid staged file should commit");
        assert_eq!(apply_outcome, ApplyFileOutcome::Changed);
        assert_eq!(fs::read_to_string(&target_path).unwrap(), "VALID_OK\n");
        assert_eq!(
            fs::metadata(&target_path).unwrap().permissions().mode() & PERMISSION_BITS_MASK,
            0o640
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn binary_file_create_idempotent_and_overwrite() {
        let temporary_directory = test_dir("binary-file");
        let first_source_path = temporary_directory.join("b1.bin");
        let second_source_path = temporary_directory.join("b2.bin");
        let destination_path = temporary_directory.join("target.bin");
        fs::write(&first_source_path, [0x00, 0xff, 0xfe, 0x80]).unwrap();
        fs::write(&second_source_path, [0xde, 0xad, 0xbe, 0xef]).unwrap();

        let first_specification = FileSpec {
            source: Some(first_source_path),
            mode: Some("0644".to_string()),
            ..Default::default()
        };
        assert_eq!(
            apply_file_with_resolver(&destination_path, &first_specification, None, |_, _, _| {
                panic!("create should not prompt")
            })
            .unwrap(),
            ApplyFileOutcome::Changed
        );
        assert_eq!(
            apply_file_with_resolver(&destination_path, &first_specification, None, |_, _, _| {
                panic!("unchanged binary should not prompt")
            })
            .unwrap(),
            ApplyFileOutcome::Unchanged
        );

        let second_specification = FileSpec {
            source: Some(second_source_path),
            mode: Some("0644".to_string()),
            ..Default::default()
        };
        assert_eq!(
            apply_file_with_resolver(&destination_path, &second_specification, None, |_, _, _| {
                Ok(ConflictAction::Overwrite)
            })
            .unwrap(),
            ApplyFileOutcome::Changed
        );
        assert_eq!(
            fs::read(&destination_path).unwrap(),
            vec![0xde, 0xad, 0xbe, 0xef]
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }
}
