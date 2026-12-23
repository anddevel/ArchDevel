use std::fs;
use std::io::Cursor;

use super::*;


#[test]
fn strict_removal_failsafe_protects_base_and_last_kernel() {
    let kernels = BTreeSet::from(["linux-cachyos".into(), "linux-cachyos-lts".into()]);
    let both = vec!["linux-cachyos".into(), "linux-cachyos-lts".into()];
    assert!(check_strict_removal_safety(&kernels, &["base".into()], false).unwrap_err().to_string().contains("base"));
    check_strict_removal_safety(&kernels, &["linux-cachyos".into()], false).unwrap();
    assert!(check_strict_removal_safety(&kernels, &both, false).unwrap_err().to_string().contains("kernel"));
    check_strict_removal_safety(&kernels, &both, true).unwrap();
}


#[test]
fn expands_backend_commands_for_single_and_batch_placeholders() {
    let pkgs = vec!["alpha".into(), "beta".into()];
    let batch = vec!["helper".into(), "-S".into(), "--".into(), "{pkgs}".into()];
    assert_eq!(expand_backend_commands(&batch, &pkgs), vec![vec!["helper", "-S", "--", "alpha", "beta"]]);
    assert!(expand_backend_commands(&batch, &[]).is_empty());
    let single = vec!["flatpak".into(), "install".into(), "--app={pkg}".into()];
    assert_eq!(expand_backend_commands(&single, &pkgs), vec![vec!["flatpak", "install", "--app=alpha"], vec!["flatpak", "install", "--app=beta"]]);
}


#[test]
fn parses_and_resolves_cached_package_archives() {
    assert_eq!(parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar.zst"), Some(("tree".into(), "2.1.3-1".into())));
    assert_eq!(parse_pkg_archive_name("linux-cachyos-lts-6.12.1-2-x86_64_v3.pkg.tar.zst"), Some(("linux-cachyos-lts".into(), "6.12.1-2".into())));
    assert_eq!(parse_pkg_archive_name("tree-2.1.3-1-x86_64.pkg.tar"), Some(("tree".into(), "2.1.3-1".into())));
    for bad in ["tree-2.1.3-1-x86_64.pkg.tar.zst.sig", "tree-2.1.3-1-x86_64.pkg.tar.zst.part", "tree-2.1.3-1-x86_64.pkg.tar.zst.tmp", "bad.tar.gz"] {
        assert_eq!(parse_pkg_archive_name(bad), None);
    }

    let cache_dir = std::env::temp_dir().join(format!("archdevel-cache-test-{}", std::process::id()));
    let _ = fs::remove_dir_all(&cache_dir);
    fs::create_dir_all(&cache_dir).unwrap();
    for name in ["git-2.45.0-1-x86_64.pkg.tar.zst", "git-2.46.0-1-x86_64.pkg.tar.zst", "git-2.46.0-1-x86_64.pkg.tar.zst.sig", "git-2.99.0-1-x86_64.pkg.tar.zst.part", "git-lfs-3.5.1-1-x86_64.pkg.tar.zst"] {
        fs::write(cache_dir.join(name), b"").unwrap();
    }
    assert_eq!(resolve_cached_packages(&cache_dir, &["git".into()]).unwrap(), vec![cache_dir.join("git-2.46.0-1-x86_64.pkg.tar.zst")]);
    assert!(resolve_cached_packages(&cache_dir, &["git".into(), "missing-pkg".into()]).unwrap_err().to_string().contains("missing-pkg"));
    let _ = fs::remove_dir_all(&cache_dir);
}


#[test]
fn upgrade_args_and_fallback_prompt() {
    assert_eq!(build_pacman_upgrade_arguments("-Syuw", &[]), vec!["-Syuw", "--needed", "--noconfirm"]);
    assert_eq!(build_pacman_upgrade_arguments("-Su", &["git".into(), "vim".into()]), vec!["-Su", "--needed", "--noconfirm", "--", "git", "vim"]);

    let mut out = Vec::new();
    assert_eq!(prompt_upgrade_fallback_io(true, &mut Cursor::new(b"x\nc\n"), &mut out).unwrap(), UpgradeFallbackAction::Cache);
    assert!(String::from_utf8_lossy(&out).contains("please enter c, s, or a"));
    out.clear();
    assert_eq!(prompt_upgrade_fallback_io(false, &mut Cursor::new(b"c\nskip\n"), &mut out).unwrap(), UpgradeFallbackAction::Skip);
    assert!(String::from_utf8_lossy(&out).contains("please enter s or a"));
    assert_eq!(prompt_upgrade_fallback_io(true, &mut Cursor::new(b"a\n"), &mut Vec::new()).unwrap(), UpgradeFallbackAction::Abort);
    assert!(prompt_upgrade_fallback_io(true, &mut Cursor::new(b""), &mut Vec::new()).is_err());
}
