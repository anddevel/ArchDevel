use super::*;


fn make_temp_dir(test_name: &str) -> PathBuf {
    let temp_dir = std::env::temp_dir().join(format!("archdevel-{test_name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&temp_dir);
    fs::create_dir_all(&temp_dir).unwrap();
    temp_dir
}


fn load_inline_lua(temp_dir: &Path, lua_source: &str) -> Result<SystemConfig> {
    fs::write(temp_dir.join("init.lua"), lua_source).unwrap();
    load_config(temp_dir).map(|(config, _)| config)
}


#[test]
fn loads_bundled_configs() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let (example, _) = load_config(&manifest_dir.join("examples/cachyos-minimal")).expect("cachyos-minimal");
    assert_eq!(example.primary_user(), Some("anddevel"));
    assert!(example.backends["aur"].uses_pacman_db && example.backends.contains_key("flatpak"));
    assert!(example.files["/etc/pacman.conf"].source.as_ref().unwrap().is_absolute());

    let (simple, _) = load_config(&manifest_dir.join("configs/simple")).expect("simple");
    assert_eq!(simple.primary_user(), Some("admin"));
    assert!(simple.packages.pacman.contains(&"base".to_string()) && simple.systemd.enable.contains(&"sshd.service".to_string()));
    assert_eq!(simple.files["/etc/sudoers.d/10-wheel"].validate_cmd, vec!["visudo", "-cf", "{path}"]);

    let (sway, _) = load_config(&manifest_dir.join("configs/sway-minimal")).expect("sway-minimal");
    assert!(sway.systemd.enable_boot_only.contains(&"greetd.service".to_string()));
    assert!(sway.systemd.global_user_enable.contains(&"pipewire.service".to_string()));
    assert!(sway.users[0].files.contains_key(".config/sway/config"));
}


#[test]
fn merge_deduplicates_arrays_merges_users_and_overrides_file_source() {
    let temp_dir = make_temp_dir("merge");
    fs::create_dir_all(temp_dir.join("files")).unwrap();
    fs::write(temp_dir.join("files/base.conf"), "from base\n").unwrap();
    let config = load_inline_lua(&temp_dir, r#"
return archdevel.merge(
  { packages = { pacman = { "git", "curl" } }, users = { { name = "alice", groups = { "wheel" } } },
    files = { ["/etc/a.conf"] = { source = "files/base.conf", mode = "0644" } } },
  { packages = { pacman = { "curl", "vim" } }, users = { { name = "alice", groups = { "wheel", "docker" }, shell = "/bin/zsh" }, { name = "bob" } },
    files = { ["/etc/a.conf"] = { content = "overlay\n" } } }
)"#).expect("merge config should load");
    assert_eq!(config.packages.pacman, vec!["git", "curl", "vim"]);
    assert_eq!(config.primary_user(), Some("alice"));
    assert_eq!(config.users[0].groups, vec!["wheel", "docker"]);
    assert_eq!(config.users[0].shell.as_deref(), Some("/bin/zsh"));
    assert!(config.files["/etc/a.conf"].source.is_none());
    assert_eq!(config.files["/etc/a.conf"].content.as_deref(), Some("overlay\n"));
    assert_eq!(config.files["/etc/a.conf"].mode.as_deref(), Some("0644"));
    let _ = fs::remove_dir_all(&temp_dir);
}


#[test]
fn dir_files_expands_supports_override_and_skips_symlink_loops() {
    let temp_dir = make_temp_dir("dir-files");
    fs::create_dir_all(temp_dir.join("home/.config/sway")).unwrap();
    fs::create_dir_all(temp_dir.join("home/.config/foot")).unwrap();
    fs::write(temp_dir.join("home/.config/sway/config"), "sway\n").unwrap();
    fs::write(temp_dir.join("home/.config/foot/foot.ini"), "foot\n").unwrap();
    std::os::unix::fs::symlink(temp_dir.join("home"), temp_dir.join("home/.config/loop")).unwrap();
    let config = load_inline_lua(&temp_dir, r#"
return { users = { { name = "alice", files = archdevel.merge(
  archdevel.dir_files("home", ".", { mode = "0644" }),
  { [".config/foot/foot.ini"] = { content = "override\n", mode = "0600" } }
) } } }"#).expect("dir_files config should load");
    let user_files = &config.users[0].files;
    assert_eq!(user_files.len(), 2);
    assert!(user_files[".config/sway/config"].source.is_some());
    assert_eq!(user_files[".config/sway/config"].mode.as_deref(), Some("0644"));
    assert_eq!(user_files[".config/foot/foot.ini"].content.as_deref(), Some("override\n"));
    assert_eq!(user_files[".config/foot/foot.ini"].mode.as_deref(), Some("0600"));
    let _ = fs::remove_dir_all(&temp_dir);
}


#[test]
fn rejects_invalid_configs() {
    let temp_dir = make_temp_dir("validation");
    let cases = [
        (r#"return { backends = { aur = { install_cmd = { "paru", "-S", "{pkgs}" }, as_user = true } } }"#, "as_user = true"),
        (r#"return { backends = { bad = { install_cmd = { "tool", "{pkg}", "{pkgs}" } } } }"#, "cannot mix"),
        (r#"return { backends = { bad = { install_cmd = { "tool", "--pkg={pkgs}" } } } }"#, "standalone argument"),
        (r#"return { files = { ["/etc/a"] = { source = "missing.conf" } } }"#, "source not found"),
        (r#"return { files = { ["/etc/a"] = { content = "x", mode = "77777" } } }"#, "out-of-range"),
        (r#"return { files = { ["/etc/a"] = { symlink = "/etc/b", validate_cmd = { "true" } } } }"#, "symlink"),
        (r#"return { users = { { name = "-bad" } } }"#, "invalid user name"),
        (r#"return { users = { { name = "a:b" } } }"#, "invalid user name"),
        (r#"return { users = { { name = "alice", systemd = { global_user_enable = { "pipewire.service" } } } } }"#, "global_user_enable"),
        (r#"return { packages = { pacman = { "--overwrite" } } }"#, "invalid package name"),
        (r#"return { systemd = { enable_boot_only = { "sshd.service" }, disable = { "sshd.service" } } }"#, "contradictory"),
    ];
    for (lua_source, expected_error) in cases {
        let error_text = load_inline_lua(&temp_dir, lua_source).unwrap_err().to_string();
        assert!(error_text.contains(expected_error), "expected `{expected_error}` in `{error_text}`");
    }
    let _ = fs::remove_dir_all(&temp_dir);
}


#[test]
fn to_json_and_lua_serialize_module_work() {
    let temp_dir = make_temp_dir("serializers");
    let serialize_module = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("lua/serialize.lua");
    let lua_source = format!(r#"
local serialize = dofile("{}")
return {{
  files = {{
    ["/etc/a.json"] = {{ content = archdevel.to_json({{ name = "demo", enabled = true }}) }},
    ["/etc/b.json"] = {{ content = archdevel.to_json({{ name = "demo" }}, {{ pretty = false }}) }},
    ["/etc/a.ini"] = {{ content = serialize.to_ini({{ main = {{ font = "monospace", tag = {{ "a", "b" }} }} }}) }},
    ["/etc/a.toml"] = {{ content = serialize.to_toml({{ terminal = {{ vt = 1 }}, servers = {{ {{ host = "a" }} }} }}) }},
  }},
}}"#, serialize_module.display());
    let config = load_inline_lua(&temp_dir, &lua_source).expect("serializer config should load");
    assert!(config.files["/etc/a.json"].content.as_deref().unwrap().contains("\"name\": \"demo\""));
    assert_eq!(config.files["/etc/b.json"].content.as_deref(), Some("{\"name\":\"demo\"}"));
    assert_eq!(config.files["/etc/a.ini"].content.as_deref(), Some("[main]\nfont = monospace\ntag = a\ntag = b\n"));
    assert_eq!(config.files["/etc/a.toml"].content.as_deref(), Some("[terminal]\nvt = 1\n\n[[servers]]\nhost = \"a\"\n"));
    let _ = fs::remove_dir_all(&temp_dir);
}
