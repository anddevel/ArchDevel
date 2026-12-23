use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fmt::Write as _;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

const PASSWD_FILE_PATH: &str = "/etc/passwd";
const GROUP_FILE_PATH: &str = "/etc/group";
const MINIMUM_HUMAN_USER_ID: u32 = 1000;
const MAXIMUM_HUMAN_USER_ID: u32 = 65534;
const EXECUTABLE_BITS_MASK: u32 = 0o111;
const DEFAULT_AUR_HELPER: &str = "paru";
const KNOWN_AUR_HELPERS: &[&str] = &["paru", "yay", "pikaur", "trizen"];
const DISPLAY_MANAGER_UNITS: &[&str] = &[
    "greetd.service",
    "sddm.service",
    "gdm.service",
    "lightdm.service",
    "ly.service",
    "lxdm.service",
];
const INIT_FILE_NAME: &str = "init.lua";
const PROFILES_DIRECTORY_NAME: &str = "profiles";
const PACKAGES_PROFILE_FILE_NAME: &str = "packages.lua";

#[derive(Debug, Clone)]
pub struct InitOptions {
    pub output_directory: PathBuf,
    pub leaf_only: bool,
    pub with_systemd: bool,
    pub force: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveredUser {
    pub name: String,
    pub shell: String,
    pub groups: Vec<String>,
}

#[derive(Debug, Clone, Default)]
pub struct InitSnapshot {
    pub native_packages: Vec<String>,
    pub foreign_packages: Vec<String>,
    pub aur_helper: Option<String>,
    pub users: Vec<DiscoveredUser>,
    pub enabled_services: Vec<String>,
    pub boot_only_services: Vec<String>,
}


fn query_pacman_packages(pacman_query_flag: &str) -> Result<Vec<String>> {
    let command_output = Command::new("pacman")
        .env("LC_ALL", "C")
        .arg(pacman_query_flag)
        .output()
        .with_context(|| format!("failed to run `pacman {pacman_query_flag}`"))?;

    let stdout_text = String::from_utf8_lossy(&command_output.stdout);
    let stderr_text = String::from_utf8_lossy(&command_output.stderr);

    if !command_output.status.success() {
        // Pacman exits 1 with no output when a query matches zero packages (e.g. no AUR packages).
        if stdout_text.trim().is_empty() && stderr_text.trim().is_empty() {
            return Ok(Vec::new());
        }
        bail!(
            "`pacman {pacman_query_flag}` failed with status {}: {}",
            command_output.status,
            stderr_text.trim()
        );
    }

    let mut package_set: BTreeSet<String> = BTreeSet::new();
    for output_line in stdout_text.lines() {
        let package_name = output_line.trim();
        if !package_name.is_empty() {
            package_set.insert(package_name.to_string());
        }
    }

    let mut sorted_packages: Vec<String> = Vec::new();
    for package_name in package_set {
        sorted_packages.push(package_name);
    }
    Ok(sorted_packages)
}


fn detect_aur_helper() -> Option<String> {
    let path_variable = env::var_os("PATH")?;
    let search_directories: Vec<PathBuf> = env::split_paths(&path_variable).collect();

    for helper_name in KNOWN_AUR_HELPERS {
        for search_directory in &search_directories {
            let candidate_path = search_directory.join(helper_name);
            let Ok(file_metadata) = fs::metadata(&candidate_path) else {
                continue;
            };
            if file_metadata.is_file()
                && (file_metadata.permissions().mode() & EXECUTABLE_BITS_MASK != 0)
            {
                return Some((*helper_name).to_string());
            }
        }
    }

    None
}


pub fn parse_human_users(passwd_content: &str, group_content: &str) -> Vec<DiscoveredUser> {
    let mut supplementary_groups_by_user: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut group_name_by_id: BTreeMap<String, String> = BTreeMap::new();

    for group_line in group_content.lines() {
        let group_fields: Vec<&str> = group_line.split(':').collect();
        if group_fields.len() < 4 {
            continue;
        }
        let group_name = group_fields[0];
        let group_id = group_fields[2];
        group_name_by_id.insert(group_id.to_string(), group_name.to_string());

        for member_name in group_fields[3].split(',') {
            let trimmed_member_name = member_name.trim();
            if !trimmed_member_name.is_empty() {
                supplementary_groups_by_user
                    .entry(trimmed_member_name.to_string())
                    .or_default()
                    .insert(group_name.to_string());
            }
        }
    }

    let mut discovered_users: Vec<DiscoveredUser> = Vec::new();
    for passwd_line in passwd_content.lines() {
        let passwd_fields: Vec<&str> = passwd_line.split(':').collect();
        if passwd_fields.len() < 7 {
            continue;
        }
        let username = passwd_fields[0];
        let Ok(user_id) = passwd_fields[2].parse::<u32>() else {
            continue;
        };
        if user_id < MINIMUM_HUMAN_USER_ID || user_id >= MAXIMUM_HUMAN_USER_ID {
            continue;
        }
        let login_shell = passwd_fields[6];
        if login_shell.ends_with("/nologin") || login_shell.ends_with("/false") {
            continue;
        }

        let primary_group_id = passwd_fields[3];
        let primary_group_name = group_name_by_id.get(primary_group_id);

        let mut user_group_set = supplementary_groups_by_user
            .remove(username)
            .unwrap_or_default();
        if let Some(primary_name) = primary_group_name {
            user_group_set.remove(primary_name);
        }

        let mut sorted_groups: Vec<String> = Vec::new();
        for group_name in user_group_set {
            sorted_groups.push(group_name);
        }

        discovered_users.push(DiscoveredUser {
            name: username.to_string(),
            shell: login_shell.to_string(),
            groups: sorted_groups,
        });
    }

    discovered_users
}


fn probe_human_users() -> Result<Vec<DiscoveredUser>> {
    let passwd_content = fs::read_to_string(PASSWD_FILE_PATH)
        .with_context(|| format!("failed to read {PASSWD_FILE_PATH}"))?;
    let group_content = fs::read_to_string(GROUP_FILE_PATH)
        .with_context(|| format!("failed to read {GROUP_FILE_PATH}"))?;
    Ok(parse_human_users(&passwd_content, &group_content))
}


pub fn parse_enabled_services(systemctl_output: &str) -> (Vec<String>, Vec<String>) {
    let mut enabled_service_set: BTreeSet<String> = BTreeSet::new();
    let mut boot_only_service_set: BTreeSet<String> = BTreeSet::new();

    for output_line in systemctl_output.lines() {
        let mut line_tokens = output_line.split_whitespace();
        let Some(unit_name) = line_tokens.next() else {
            continue;
        };
        if unit_name.contains("@.") {
            continue;
        }
        if DISPLAY_MANAGER_UNITS.contains(&unit_name) {
            boot_only_service_set.insert(unit_name.to_string());
        } else {
            enabled_service_set.insert(unit_name.to_string());
        }
    }

    let mut enabled_services: Vec<String> = Vec::new();
    for unit_name in enabled_service_set {
        enabled_services.push(unit_name);
    }
    let mut boot_only_services: Vec<String> = Vec::new();
    for unit_name in boot_only_service_set {
        boot_only_services.push(unit_name);
    }
    (enabled_services, boot_only_services)
}


fn probe_enabled_services() -> (Vec<String>, Vec<String>) {
    let command_result = Command::new("systemctl")
        .env("LC_ALL", "C")
        .args([
            "list-unit-files",
            "--type=service",
            "--state=enabled",
            "--no-legend",
            "--no-pager",
        ])
        .output();

    let command_output = match command_result {
        Ok(output) => output,
        Err(command_error) => {
            eprintln!("warning: failed to run `systemctl list-unit-files`: {command_error}");
            return (Vec::new(), Vec::new());
        }
    };

    if !command_output.status.success() {
        let stderr_message = String::from_utf8_lossy(&command_output.stderr);
        eprintln!(
            "warning: `systemctl list-unit-files` failed with status {}: {}",
            command_output.status,
            stderr_message.trim()
        );
        return (Vec::new(), Vec::new());
    }

    let stdout_text = String::from_utf8_lossy(&command_output.stdout);
    parse_enabled_services(&stdout_text)
}


fn probe_init_snapshot(init_options: &InitOptions) -> Result<InitSnapshot> {
    let native_query_flag = if init_options.leaf_only {
        "-Qqettn"
    } else {
        "-Qqen"
    };
    let foreign_query_flag = if init_options.leaf_only {
        "-Qqettm"
    } else {
        "-Qqem"
    };

    let native_packages = query_pacman_packages(native_query_flag)?;
    let foreign_packages = query_pacman_packages(foreign_query_flag)?;
    let aur_helper = detect_aur_helper();
    let users = probe_human_users()?;

    let (enabled_services, boot_only_services) = if init_options.with_systemd {
        probe_enabled_services()
    } else {
        (Vec::new(), Vec::new())
    };

    Ok(InitSnapshot {
        native_packages,
        foreign_packages,
        aur_helper,
        users,
        enabled_services,
        boot_only_services,
    })
}


fn lua_string_literal(raw_text: &str) -> String {
    let mut escaped = String::with_capacity(raw_text.len() + 2);
    escaped.push('"');
    for character in raw_text.chars() {
        match character {
            '\\' => escaped.push_str("\\\\"),
            '"' => escaped.push_str("\\\""),
            '\n' => escaped.push_str("\\n"),
            '\r' => escaped.push_str("\\r"),
            '\t' => escaped.push_str("\\t"),
            other => escaped.push(other),
        }
    }
    escaped.push('"');
    escaped
}


pub fn render_packages_lua(init_snapshot: &InitSnapshot) -> String {
    let mut lua_source = String::new();
    let _ = writeln!(lua_source, "return {{");

    let has_foreign_packages = !init_snapshot.foreign_packages.is_empty();
    let has_human_users = !init_snapshot.users.is_empty();

    if has_foreign_packages && has_human_users {
        let aur_helper_name = match init_snapshot.aur_helper.as_deref() {
            Some(detected_helper) => detected_helper,
            None => DEFAULT_AUR_HELPER,
        };
        let _ = writeln!(lua_source, "  backends = {{");
        let _ = writeln!(lua_source, "    aur = {{");
        let _ = writeln!(
            lua_source,
            "      install_cmd = {{ {}, \"-S\", \"--needed\", \"--noconfirm\", \"--\", \"{{pkgs}}\" }},",
            lua_string_literal(aur_helper_name)
        );
        let _ = writeln!(lua_source, "      as_user = true,");
        let _ = writeln!(lua_source, "      uses_pacman_db = true,");
        let _ = writeln!(lua_source, "    }},");
        let _ = writeln!(lua_source, "  }},");
        let _ = writeln!(lua_source);
    }

    let _ = writeln!(lua_source, "  packages = {{");
    let _ = writeln!(lua_source, "    pacman = {{");
    for package_name in &init_snapshot.native_packages {
        let _ = writeln!(lua_source, "      {},", lua_string_literal(package_name));
    }
    let _ = writeln!(lua_source, "    }},");

    if has_foreign_packages {
        if has_human_users {
            let _ = writeln!(lua_source);
            let _ = writeln!(lua_source, "    extra = {{");
            let _ = writeln!(lua_source, "      aur = {{");
            for package_name in &init_snapshot.foreign_packages {
                let _ = writeln!(lua_source, "        {},", lua_string_literal(package_name));
            }
            let _ = writeln!(lua_source, "      }},");
            let _ = writeln!(lua_source, "    }},");
        } else {
            let _ = writeln!(lua_source);
            let _ = writeln!(
                lua_source,
                "    -- Foreign/AUR packages detected, but no human user (UID 1000-65533) was found."
            );
            let _ = writeln!(
                lua_source,
                "    -- An `as_user = true` AUR backend requires at least one user declared in init.lua."
            );
            let _ = writeln!(lua_source, "    -- extra = {{");
            let _ = writeln!(lua_source, "    --   aur = {{");
            for package_name in &init_snapshot.foreign_packages {
                let _ = writeln!(lua_source, "    --     {},", lua_string_literal(package_name));
            }
            let _ = writeln!(lua_source, "    --   }},");
            let _ = writeln!(lua_source, "    -- }},");
        }
    }

    let _ = writeln!(lua_source, "  }},");
    let _ = writeln!(lua_source, "}}");
    lua_source
}


pub fn render_init_lua(init_snapshot: &InitSnapshot) -> String {
    let mut lua_source = String::new();
    let _ = writeln!(lua_source, "local packages = require(\"profiles.packages\")");
    let _ = writeln!(lua_source);
    let _ = writeln!(lua_source, "return archdevel.merge(packages, {{");
    let _ = writeln!(
        lua_source,
        "  -- Start in \"additive\" mode. Override on the CLI with `--mode strict` once ready."
    );
    let _ = writeln!(lua_source, "  mode = \"additive\",");
    let _ = writeln!(lua_source);

    if init_snapshot.users.is_empty() {
        let _ = writeln!(lua_source, "  users = {{}},");
    } else {
        let _ = writeln!(lua_source, "  users = {{");
        for discovered_user in &init_snapshot.users {
            let _ = writeln!(lua_source, "    {{");
            let _ = writeln!(
                lua_source,
                "      name = {},",
                lua_string_literal(&discovered_user.name)
            );
            if discovered_user.groups.is_empty() {
                let _ = writeln!(lua_source, "      groups = {{}},");
            } else {
                let mut formatted_groups: Vec<String> = Vec::new();
                for group_name in &discovered_user.groups {
                    formatted_groups.push(lua_string_literal(group_name));
                }
                let _ = writeln!(
                    lua_source,
                    "      groups = {{ {} }},",
                    formatted_groups.join(", ")
                );
            }
            let _ = writeln!(
                lua_source,
                "      shell = {},",
                lua_string_literal(&discovered_user.shell)
            );
            let _ = writeln!(lua_source, "      create_home = true,");
            let _ = writeln!(lua_source, "      -- files = archdevel.dir_files(\"files/home\", \".\"),");
            let _ = writeln!(lua_source, "    }},");
        }
        let _ = writeln!(lua_source, "  }},");
    }

    let _ = writeln!(lua_source);
    let _ = writeln!(
        lua_source,
        "  -- Add managed /etc files explicitly; init never copies live files automatically."
    );
    let _ = writeln!(lua_source, "  files = {{}},");
    let _ = writeln!(lua_source);

    let _ = writeln!(lua_source, "  systemd = {{");
    if init_snapshot.enabled_services.is_empty() {
        let _ = writeln!(lua_source, "    enable = {{}},");
    } else {
        let _ = writeln!(lua_source, "    enable = {{");
        for unit_name in &init_snapshot.enabled_services {
            let _ = writeln!(lua_source, "      {},", lua_string_literal(unit_name));
        }
        let _ = writeln!(lua_source, "    }},");
    }
    if init_snapshot.boot_only_services.is_empty() {
        let _ = writeln!(lua_source, "    enable_boot_only = {{}},");
    } else {
        let _ = writeln!(lua_source, "    enable_boot_only = {{");
        for unit_name in &init_snapshot.boot_only_services {
            let _ = writeln!(lua_source, "      {},", lua_string_literal(unit_name));
        }
        let _ = writeln!(lua_source, "    }},");
    }
    let _ = writeln!(lua_source, "  }},");
    let _ = writeln!(lua_source);
    let _ = writeln!(lua_source, "  hooks = {{");
    let _ = writeln!(lua_source, "    post_apply = {{}},");
    let _ = writeln!(lua_source, "  }},");
    let _ = writeln!(lua_source, "}})");
    lua_source
}


fn write_config_files(
    output_directory: &Path,
    init_snapshot: &InitSnapshot,
    force: bool,
) -> Result<(PathBuf, PathBuf)> {
    let profiles_directory = output_directory.join(PROFILES_DIRECTORY_NAME);
    let init_file_path = output_directory.join(INIT_FILE_NAME);
    let packages_file_path = profiles_directory.join(PACKAGES_PROFILE_FILE_NAME);

    if !force {
        if init_file_path.exists() {
            bail!(
                "refusing to overwrite existing file {} (re-run with --force)",
                init_file_path.display()
            );
        }
        if packages_file_path.exists() {
            bail!(
                "refusing to overwrite existing file {} (re-run with --force)",
                packages_file_path.display()
            );
        }
    }

    fs::create_dir_all(&profiles_directory).with_context(|| {
        format!(
            "failed to create directory {}",
            profiles_directory.display()
        )
    })?;
    fs::write(&packages_file_path, render_packages_lua(init_snapshot)).with_context(|| {
        format!(
            "failed to write packages profile {}",
            packages_file_path.display()
        )
    })?;
    fs::write(&init_file_path, render_init_lua(init_snapshot))
        .with_context(|| format!("failed to write init config {}", init_file_path.display()))?;

    Ok((init_file_path, packages_file_path))
}


pub fn run_init(init_options: &InitOptions) -> Result<()> {
    let init_file_path = init_options.output_directory.join(INIT_FILE_NAME);
    let packages_file_path = init_options
        .output_directory
        .join(PROFILES_DIRECTORY_NAME)
        .join(PACKAGES_PROFILE_FILE_NAME);

    if !init_options.force {
        if init_file_path.exists() {
            bail!(
                "refusing to overwrite existing file {} (re-run with --force)",
                init_file_path.display()
            );
        }
        if packages_file_path.exists() {
            bail!(
                "refusing to overwrite existing file {} (re-run with --force)",
                packages_file_path.display()
            );
        }
    }

    let init_snapshot = probe_init_snapshot(init_options)?;
    let (written_init_path, written_packages_path) =
        write_config_files(&init_options.output_directory, &init_snapshot, init_options.force)?;

    let total_service_count =
        init_snapshot.enabled_services.len() + init_snapshot.boot_only_services.len();
    println!("archdevel init complete");
    println!("  init file:        {}", written_init_path.display());
    println!("  packages profile: {}", written_packages_path.display());
    println!(
        "  native packages:  {}",
        init_snapshot.native_packages.len()
    );
    println!(
        "  foreign packages: {}",
        init_snapshot.foreign_packages.len()
    );
    println!("  users:            {}", init_snapshot.users.len());
    println!("  systemd units:    {total_service_count}");
    println!();
    println!("Next steps:");
    println!(
        "  archdevel validate {}",
        init_options.output_directory.display()
    );
    println!(
        "  archdevel diff {}",
        init_options.output_directory.display()
    );

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::lua::load_config;
    use crate::diff::{compute_plan, ExistingUser, SystemSnapshot};
    use crate::state::State;


    fn make_temp_directory(test_name: &str) -> PathBuf {
        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-init-test-{test_name}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        temporary_directory
    }


    #[test]
    fn parses_human_users_filtering_system_and_nologin_accounts() {
        let passwd_content = "\
root:x:0:0:root:/root:/bin/bash
daemon:x:2:2:daemon:/:/usr/bin/nologin
alice:x:1000:1000:Alice:/home/alice:/bin/fish
svcuser:x:1001:1001:Service:/var/lib/svc:/usr/bin/nologin
falseuser:x:1002:1002:False:/home/false:/bin/false
bob:x:1003:1003:Bob:/home/bob:/bin/bash
nobody:x:65534:65534:Nobody:/:/usr/bin/nologin
";
        let group_content = "\
root:x:0:
wheel:x:998:alice,bob
video:x:985:alice
alice:x:1000:
bob:x:1003:
";
        let discovered_users = parse_human_users(passwd_content, group_content);
        assert_eq!(
            discovered_users,
            vec![
                DiscoveredUser {
                    name: "alice".to_string(),
                    shell: "/bin/fish".to_string(),
                    groups: vec!["video".to_string(), "wheel".to_string()],
                },
                DiscoveredUser {
                    name: "bob".to_string(),
                    shell: "/bin/bash".to_string(),
                    groups: vec!["wheel".to_string()],
                },
            ]
        );
    }


    #[test]
    fn parses_enabled_services_splitting_display_managers_and_skipping_templates() {
        let systemctl_output = "\
getty@.service                     enabled enabled
greetd.service                     enabled disabled
NetworkManager.service             enabled disabled
sshd.service                       enabled disabled
sddm.service                       enabled disabled
";
        let (enabled_services, boot_only_services) = parse_enabled_services(systemctl_output);
        assert_eq!(
            enabled_services,
            vec!["NetworkManager.service", "sshd.service"]
        );
        assert_eq!(boot_only_services, vec!["greetd.service", "sddm.service"]);
    }


    #[test]
    fn rendered_config_validates_and_produces_empty_diff() {
        let temporary_directory = make_temp_directory("validate-empty-diff");
        let init_snapshot = InitSnapshot {
            native_packages: vec!["base".to_string(), "git".to_string()],
            foreign_packages: vec!["yay-bin".to_string()],
            aur_helper: Some("yay".to_string()),
            users: vec![DiscoveredUser {
                name: "alice".to_string(),
                shell: "/bin/fish".to_string(),
                groups: vec!["wheel".to_string()],
            }],
            enabled_services: vec!["NetworkManager.service".to_string()],
            boot_only_services: vec!["greetd.service".to_string()],
        };

        let (init_file_path, _packages_file_path) =
            write_config_files(&temporary_directory, &init_snapshot, false)
                .expect("write_config_files should succeed");
        let (system_config, _config_directory) =
            load_config(&init_file_path).expect("generated config should load cleanly");

        let mut system_snapshot = SystemSnapshot::default();
        system_snapshot.pacman_installed.insert("base".to_string());
        system_snapshot.pacman_explicit.insert("base".to_string());
        system_snapshot.pacman_installed.insert("git".to_string());
        system_snapshot.pacman_explicit.insert("git".to_string());
        system_snapshot
            .pacman_installed
            .insert("yay-bin".to_string());
        system_snapshot
            .pacman_explicit
            .insert("yay-bin".to_string());
        let mut alice_groups = BTreeSet::new();
        alice_groups.insert("wheel".to_string());
        alice_groups.insert("alice".to_string());
        system_snapshot.users.insert(
            "alice".to_string(),
            ExistingUser {
                home: PathBuf::from("/home/alice"),
                shell: "/bin/fish".to_string(),
                groups: alice_groups,
            },
        );
        system_snapshot
            .system_enabled_units
            .insert("NetworkManager.service".to_string());
        system_snapshot
            .system_enabled_units
            .insert("greetd.service".to_string());

        let diff_plan = compute_plan(&system_config, &State::default(), &system_snapshot);
        assert!(
            diff_plan.is_empty(),
            "expected empty diff plan, got: {diff_plan:?}"
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn comments_out_aur_packages_when_no_human_user_exists() {
        let temporary_directory = make_temp_directory("no-human-user-aur");
        let init_snapshot = InitSnapshot {
            native_packages: vec!["base".to_string()],
            foreign_packages: vec!["aur-tool".to_string()],
            aur_helper: Some("paru".to_string()),
            users: Vec::new(),
            enabled_services: Vec::new(),
            boot_only_services: Vec::new(),
        };

        let (init_file_path, packages_file_path) =
            write_config_files(&temporary_directory, &init_snapshot, false)
                .expect("write_config_files should succeed");
        let packages_source = fs::read_to_string(&packages_file_path).unwrap();
        assert!(packages_source.contains("--     \"aur-tool\""));

        let (system_config, _config_directory) =
            load_config(&init_file_path).expect("generated config without users should validate");
        assert!(system_config.backends.is_empty());
        assert!(system_config.packages.extra.is_empty());

        let _ = fs::remove_dir_all(&temporary_directory);
    }


    #[test]
    fn write_config_files_refuses_overwrite_without_force() {
        let temporary_directory = make_temp_directory("refuse-overwrite");
        let init_snapshot = InitSnapshot {
            native_packages: vec!["base".to_string()],
            ..Default::default()
        };

        write_config_files(&temporary_directory, &init_snapshot, false)
            .expect("initial write should succeed");
        let overwrite_error = write_config_files(&temporary_directory, &init_snapshot, false)
            .expect_err("second write without --force should fail");
        assert!(overwrite_error.to_string().contains("--force"));

        write_config_files(&temporary_directory, &init_snapshot, true)
            .expect("write with --force should succeed");

        let _ = fs::remove_dir_all(&temporary_directory);
    }
}
