use super::*;
use crate::config::{BackendSpec, HooksSpec, PackageSpec, SystemConfig, SystemdSpec};
use crate::state::State;


fn make_service(unit: &str, scope: ServiceScope, enable: bool, now: bool) -> ServiceChange {
    ServiceChange { unit: unit.to_string(), scope, enable, now }
}


#[test]
fn additive_vs_strict_diff_and_dependency_retention() {
    let mut snapshot = SystemSnapshot::default();
    snapshot.insert_pacman_package("git", true);
    snapshot.insert_pacman_package("curl", false);
    snapshot.insert_pacman_package("unwanted", true);
    snapshot.users.insert("olduser".into(), ExistingUser { home: "/home/olduser".into(), shell: "/bin/bash".into(), groups: BTreeSet::new() });
    let state = State { managed_users: vec!["olduser".into()], ..Default::default() };
    let mut config = SystemConfig {
        mode: ReconcileMode::Additive,
        packages: PackageSpec { pacman: vec!["git".into(), "curl".into(), "neovim".into()], ..Default::default() },
        ..Default::default()
    };

    let additive = compute_plan(&config, &state, &snapshot);
    assert_eq!(additive.pacman_install, vec!["neovim"]);
    assert!(additive.pacman_remove.is_empty() && additive.users.is_empty());

    config.mode = ReconcileMode::Strict;
    let strict = compute_plan(&config, &state, &snapshot);
    assert_eq!(strict.pacman_remove, vec!["unwanted"]);
    assert_eq!(strict.users, vec![UserChange { name: "olduser".into(), kind: UserChangeKind::Remove }]);
}


#[test]
fn strict_mode_handles_uses_pacman_db_backends() {
    let mut snapshot = SystemSnapshot::default();
    for package_name in ["git", "helper-installed", "orphan", "backend-dropped"] {
        snapshot.insert_pacman_package(package_name, true);
    }
    snapshot.backend_packages.insert("custom_pacman".into(), BTreeSet::from(["backend-dropped".into()]));
    let backends = BTreeMap::from([
        ("aur".into(), BackendSpec { install_cmd: vec!["helper".into(), "{pkgs}".into()], as_user: true, uses_pacman_db: true, ..Default::default() }),
        ("custom_pacman".into(), BackendSpec { list_cmd: vec!["helper".into(), "-Qqm".into()], install_cmd: vec!["helper".into(), "{pkgs}".into()], remove_cmd: vec!["helper".into(), "-Rns".into(), "{pkgs}".into()], as_user: true, uses_pacman_db: true }),
    ]);
    let extra = BTreeMap::from([
        ("aur".into(), vec!["helper-installed".into(), "missing-pkg".into()]),
        ("custom_pacman".into(), Vec::new()),
    ]);
    let config = SystemConfig { mode: ReconcileMode::Strict, backends, packages: PackageSpec { pacman: vec!["git".into()], extra }, ..Default::default() };
    let plan = compute_plan(&config, &State::default(), &snapshot);
    assert!(plan.pacman_install.is_empty());
    assert_eq!(plan.extra_install.get("aur"), Some(&vec!["missing-pkg".into()]));
    assert_eq!(plan.extra_remove.get("custom_pacman"), Some(&vec!["backend-dropped".into()]));
    assert_eq!(plan.pacman_remove, vec!["orphan"]);
}


#[test]
fn diff_file_detects_mode_drift_symlink_replacement_and_strict_removal() {
    let mut snapshot = SystemSnapshot::default();
    snapshot.paths.insert("/etc/sudoers.d/10-wheel".into(), ProbedPath::File { bytes: b"same\n".to_vec(), mode: 0o644 });
    snapshot.paths.insert("/etc/app.conf".into(), ProbedPath::Symlink { target: "/etc/other.conf".into() });
    snapshot.paths.insert("/etc/stale.conf".into(), ProbedPath::Other);
    let files = BTreeMap::from([
        ("/etc/sudoers.d/10-wheel".into(), FileSpec { content: Some("same\n".into()), mode: Some("0440".into()), ..Default::default() }),
        ("/etc/app.conf".into(), FileSpec { content: Some("regular\n".into()), ..Default::default() }),
    ]);
    let state = State { managed_files: vec!["/etc/stale.conf".into(), "/etc/already-gone.conf".into()], ..Default::default() };
    let plan = compute_plan(&SystemConfig { mode: ReconcileMode::Strict, files, ..Default::default() }, &state, &snapshot);
    assert_eq!(plan.files.len(), 3);
    assert!(plan.files.contains(&FileChange { path: "/etc/sudoers.d/10-wheel".into(), owner: None, kind: FileChangeKind::Chmod { old: 0o644, new: 0o440 } }));
    assert!(plan.files.contains(&FileChange { path: "/etc/app.conf".into(), owner: None, kind: FileChangeKind::Update { old: b"<symlink -> /etc/other.conf>".to_vec(), new: b"regular\n".to_vec() } }));
    assert!(plan.files.contains(&FileChange { path: "/etc/stale.conf".into(), owner: None, kind: FileChangeKind::Remove }));
}


#[test]
fn plans_system_boot_only_global_user_and_strict_service_removals() {
    let mut snapshot = SystemSnapshot::default();
    snapshot.system_enabled_units.extend(["foo.service".into(), "bar.service".into()]);
    snapshot.global_user_enabled_units.insert("old-global.service".into());
    snapshot.user_enabled_units.insert("admin".into(), BTreeSet::from(["agent.service".into()]));
    let state = State {
        managed_services: vec!["system:foo.service".into(), "system:bar.service".into(), "system:off.service".into(), "global-user:old-global.service".into(), "user:admin:agent.service".into(), "user:admin:gone.service".into()],
        ..Default::default()
    };
    let config = SystemConfig {
        mode: ReconcileMode::Strict,
        systemd: SystemdSpec { enable_boot_only: vec!["greetd.service".into()], disable: vec!["foo.service".into()], global_user_enable: vec!["pipewire.service".into()], ..Default::default() },
        ..Default::default()
    };
    let plan = compute_plan(&config, &state, &snapshot);
    assert_eq!(plan.services, vec![
        make_service("greetd.service", ServiceScope::System, true, false),
        make_service("foo.service", ServiceScope::System, false, true),
        make_service("pipewire.service", ServiceScope::GlobalUser, true, false),
        make_service("bar.service", ServiceScope::System, false, true),
        make_service("old-global.service", ServiceScope::GlobalUser, false, false),
        make_service("agent.service", ServiceScope::User("admin".into()), false, true),
    ]);
}


#[test]
fn parses_systemctl_states_and_hooks_only_plan_is_empty() {
    use probe::parse_unit_enabled_state;
    for (input, expected) in [("enabled\n", Some(true)), ("enabled-runtime\n", Some(true)), ("linked\n", Some(true)), ("disabled\n", Some(false)), ("static\n", Some(false)), ("masked\n", Some(false)), ("not-found\n", Some(false)), ("weird\n", None)] {
        assert_eq!(parse_unit_enabled_state(input), expected);
    }
    let config = SystemConfig { hooks: HooksSpec { post_apply: vec!["echo done".into()] }, ..Default::default() };
    let plan = compute_plan(&config, &State::default(), &SystemSnapshot::default());
    assert!(plan.is_empty() && plan.post_apply_hooks == vec!["echo done"]);
}
