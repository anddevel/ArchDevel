use super::*;
use crate::config::{BackendSpec, PackageSpec};
use crate::diff::compute_plan;
use crate::state::State;


fn pkg(name: &str, explicit: bool, groups: &[&str], provides: &[&str], depends: &[&str]) -> PacmanPackageInfo {
    PacmanPackageInfo {
        name: name.to_string(),
        explicit,
        groups: groups.iter().map(|s| s.to_string()).collect(),
        provides: provides.iter().map(|s| s.to_string()).collect(),
        depends: depends.iter().map(|s| s.to_string()).collect(),
    }
}


fn snapshot_from_local(local_pkgs: Vec<PacmanPackageInfo>) -> SystemSnapshot {
    let mut snapshot = SystemSnapshot::default();
    for info in local_pkgs {
        snapshot.pacman_local_db.insert(info.name.clone(), info);
    }
    snapshot
}


fn strict_config(pacman: &[&str]) -> SystemConfig {
    SystemConfig {
        mode: ReconcileMode::Strict,
        packages: PackageSpec { pacman: pacman.iter().map(|s| s.to_string()).collect(), ..Default::default() },
        ..Default::default()
    }
}


#[test]
fn parses_pacman_info_with_wrapped_lines_and_repo_priority() {
    let raw = "\
Name            : rust
Groups          : None
Provides        : cargo  rustfmt
Depends On      : bash  curl
              libcurl.so=4-64  glibc>=2.39
Install Reason  : Installed as a dependency for another package

Name            : foo
Groups          : mygrp  othergrp
Provides        : virtual-foo=1.0-1
Depends On      : bar

Name            : foo
Groups          : ignored
Provides        : ignored
Depends On      : baz
";
    let parsed = parse_pacman_info(raw);
    assert_eq!(parsed.len(), 2);
    assert!(!parsed["rust"].explicit && parsed["rust"].groups.is_empty());
    assert_eq!(parsed["rust"].provides, vec!["cargo", "rustfmt"]);
    assert_eq!(parsed["rust"].depends, vec!["bash", "curl", "libcurl.so=4-64", "glibc>=2.39"]);
    assert_eq!(parsed["foo"].groups, vec!["mygrp", "othergrp"]);
    assert_eq!(parsed["foo"].depends, vec!["bar"]);
}


#[test]
fn strict_demotes_deps_promotes_declared_and_resolves_provides_and_groups() {
    let snapshot = snapshot_from_local(vec![
        pkg("base", true, &[], &[], &["glibc", "pacman"]),
        pkg("glibc", false, &[], &[], &[]),
        pkg("pacman", false, &[], &[], &["curl"]),
        pkg("git", true, &[], &[], &["curl", "libcurl.so=4-64"]),
        pkg("curl", true, &[], &["libcurl.so=4-64"], &["openssl"]),
        pkg("openssl", true, &[], &[], &["glibc"]),
        pkg("rust", false, &[], &["cargo"], &[]),
        pkg("iptables-nft", true, &[], &["iptables"], &[]),
        pkg("xorg-server", true, &["xorg"], &[], &[]),
        pkg("htop", true, &[], &[], &["libnl"]),
        pkg("libnl", true, &[], &[], &["glibc"]),
    ]);
    let plan = compute_plan(&strict_config(&["base", "git", "rust", "cargo", "iptables", "xorg"]), &State::default(), &snapshot);
    assert!(plan.pacman_install.is_empty());
    assert_eq!(plan.pacman_mark_explicit, vec!["rust"]);
    assert_eq!(plan.pacman_mark_asdeps, vec!["curl", "openssl"]);
    assert_eq!(plan.pacman_remove, vec!["htop", "libnl"]);
}


#[test]
fn live_required_installed_ambiguous_provider_and_orphan_cascade() {
    let snapshot = snapshot_from_local(vec![
        pkg("base", true, &[], &[], &[]),
        pkg("new-app", true, &[], &[], &["mid-lib"]),
        pkg("mid-lib", false, &[], &[], &["already-explicit-lib"]),
        pkg("already-explicit-lib", true, &[], &[], &[]),
        pkg("firefox", true, &[], &[], &["ttf-font"]),
        pkg("ttf-dejavu", true, &[], &["ttf-font"], &[]),
        pkg("noto-fonts", true, &[], &["ttf-font"], &[]),
        pkg("orphan-app", false, &[], &[], &["explicit-lib"]),
        pkg("explicit-lib", true, &[], &[], &[]),
    ]);
    let config = strict_config(&["base", "new-app", "firefox", "ttf-dejavu"]);
    let live_required = compute_live_required_installed(&config, &snapshot.pacman_local_db);
    assert!(live_required.contains("mid-lib") && live_required.contains("already-explicit-lib"));
    assert!(!live_required.contains("noto-fonts"));
    let plan = compute_plan(&config, &State::default(), &snapshot);
    assert_eq!(plan.pacman_mark_asdeps, vec!["already-explicit-lib"]);
    assert_eq!(plan.pacman_remove, vec!["explicit-lib", "noto-fonts", "orphan-app"]);
}


#[test]
fn protects_pacman_dependencies_of_uses_pacman_db_backends() {
    let snapshot = snapshot_from_local(vec![
        pkg("base", true, &[], &[], &[]),
        pkg("aur-app", true, &[], &[], &["gtk3"]),
        pkg("gtk3", true, &[], &[], &[]),
    ]);
    let mut config = strict_config(&["base"]);
    config.backends.insert("aur".into(), BackendSpec { install_cmd: vec!["paru".into(), "-S".into(), "{pkgs}".into()], as_user: true, uses_pacman_db: true, ..Default::default() });
    config.packages.extra.insert("aur".into(), vec!["aur-app".into()]);
    let plan = compute_plan(&config, &State::default(), &snapshot);
    assert!(plan.pacman_install.is_empty() && plan.extra_install.is_empty() && plan.pacman_remove.is_empty());
    assert_eq!(plan.pacman_mark_asdeps, vec!["gtk3"]);
}
