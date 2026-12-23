use std::io::Cursor;

use super::*;


fn test_dir(test_name: &str) -> PathBuf {
    let temp_dir = std::env::temp_dir().join(format!("archdevel-{test_name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&temp_dir);
    fs::create_dir_all(&temp_dir).unwrap();
    temp_dir
}


#[test]
fn backup_path_missing_ancestors_and_prompt_conflict() {
    assert_eq!(backup_path(Path::new("/etc/pacman.conf")), PathBuf::from("/etc/pacman.conf.bak"));
    assert_eq!(backup_path(Path::new("/etc/sudoers.d/10-wheel")), PathBuf::from("/etc/sudoers.d/10-wheel.bak"));

    let temp_dir = test_dir("ancestors");
    let deep = temp_dir.join("a/b/c");
    assert_eq!(missing_ancestors(&deep), vec![temp_dir.join("a"), temp_dir.join("a/b"), deep]);
    let _ = fs::remove_dir_all(&temp_dir);

    let mut output = Vec::new();
    let action = prompt_conflict_io(Path::new("/etc/test.conf"), b"old\n", b"new\n", &mut Cursor::new(b"x\nd\nb\n"), &mut output).unwrap();
    assert_eq!(action, ConflictAction::Backup);
    assert!(String::from_utf8(output).unwrap().contains("please enter o, b, s, or d"));
    assert!(prompt_conflict_io(Path::new("/etc/test.conf"), b"old\n", b"new\n", &mut Cursor::new(b""), &mut Vec::new()).is_err());
}


#[test]
fn apply_file_handles_create_unchanged_chmod_skip_backup_and_symlink_replace() {
    let temp_dir = test_dir("apply-outcomes");
    let target = temp_dir.join("nested/dir/app.conf");
    let spec_v1 = FileSpec { content: Some("v1\n".into()), mode: Some("0644".into()), ..Default::default() };
    assert_eq!(apply_file_with_resolver(&target, &spec_v1, None, |_, _, _| panic!("unexpected prompt")).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(apply_file_with_resolver(&target, &spec_v1, None, |_, _, _| panic!("unexpected prompt")).unwrap(), ApplyFileOutcome::Unchanged);

    let spec_chmod = FileSpec { content: Some("v1\n".into()), mode: Some("0600".into()), ..Default::default() };
    assert_eq!(apply_file_with_resolver(&target, &spec_chmod, None, |_, _, _| panic!("unexpected prompt")).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(fs::metadata(&target).unwrap().permissions().mode() & PERMISSION_BITS_MASK, 0o600);

    let spec_v2 = FileSpec { content: Some("v2\n".into()), mode: Some("0644".into()), ..Default::default() };
    assert_eq!(apply_file_with_resolver(&target, &spec_v2, None, |_, _, _| Ok(ConflictAction::Skip)).unwrap(), ApplyFileOutcome::Skipped);
    assert_eq!(fs::read_to_string(&target).unwrap(), "v1\n");
    assert_eq!(apply_file_with_resolver(&target, &spec_v2, None, |_, _, _| Ok(ConflictAction::Backup)).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(fs::read_to_string(&target).unwrap(), "v2\n");
    assert_eq!(fs::read_to_string(backup_path(&target)).unwrap(), "v1\n");

    let real = temp_dir.join("real.txt");
    let link = temp_dir.join("link.txt");
    fs::write(&real, "keep\n").unwrap();
    symlink(&real, &link).unwrap();
    assert_eq!(apply_file_with_resolver(&link, &spec_v1, None, |_, old, _| {
        assert!(String::from_utf8_lossy(old).contains("symlink ->"));
        Ok(ConflictAction::Overwrite)
    }).unwrap(), ApplyFileOutcome::Changed);
    assert!(!fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
    assert_eq!(fs::read_to_string(&real).unwrap(), "keep\n");
    let _ = fs::remove_dir_all(&temp_dir);
}


#[test]
fn validate_cmd_blocks_commit_cleans_temp_and_handles_binary_files() {
    let temp_dir = test_dir("validate-binary");
    let target = temp_dir.join("sudoers.test");
    fs::write(&target, "original\n").unwrap();
    let validate_cmd = vec!["sh".into(), "-c".into(), "grep -q VALID_OK \"$1\"".into(), "sh".into(), "{path}".into()];

    let bad = FileSpec { content: Some("broken\n".into()), mode: Some("0440".into()), validate_cmd: validate_cmd.clone(), ..Default::default() };
    assert!(apply_file_with_resolver(&target, &bad, None, |_, _, _| Ok(ConflictAction::Backup)).unwrap_err().to_string().contains("validation failed"));
    assert_eq!(fs::read_to_string(&target).unwrap(), "original\n");
    assert!(!backup_path(&target).exists());
    assert!(fs::read_dir(&temp_dir).unwrap().flatten().all(|entry| !entry.file_name().to_string_lossy().ends_with(".tmp")));

    let good = FileSpec { content: Some("VALID_OK\n".into()), mode: Some("0640".into()), validate_cmd, ..Default::default() };
    assert_eq!(apply_file_with_resolver(&target, &good, None, |_, _, _| Ok(ConflictAction::Overwrite)).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(fs::metadata(&target).unwrap().permissions().mode() & PERMISSION_BITS_MASK, 0o640);

    let bin1 = temp_dir.join("b1.bin");
    let bin2 = temp_dir.join("b2.bin");
    let dest = temp_dir.join("dest.bin");
    fs::write(&bin1, [0x00, 0xff, 0xfe, 0x80]).unwrap();
    fs::write(&bin2, [0xde, 0xad, 0xbe, 0xef]).unwrap();
    let spec1 = FileSpec { source: Some(bin1), mode: Some("0644".into()), ..Default::default() };
    let spec2 = FileSpec { source: Some(bin2), mode: Some("0644".into()), ..Default::default() };
    assert_eq!(apply_file_with_resolver(&dest, &spec1, None, |_, _, _| panic!("create")).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(apply_file_with_resolver(&dest, &spec1, None, |_, _, _| panic!("unchanged")).unwrap(), ApplyFileOutcome::Unchanged);
    assert_eq!(apply_file_with_resolver(&dest, &spec2, None, |_, _, _| Ok(ConflictAction::Overwrite)).unwrap(), ApplyFileOutcome::Changed);
    assert_eq!(fs::read(&dest).unwrap(), vec![0xde, 0xad, 0xbe, 0xef]);
    let _ = fs::remove_dir_all(&temp_dir);
}
