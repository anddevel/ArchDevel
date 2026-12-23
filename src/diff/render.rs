use std::collections::BTreeSet;
use std::fmt::Write as _;

use similar::{ChangeTag, TextDiff};

use crate::diff::{DiffPlan, FileChangeKind, ServiceScope, UserChangeKind};


pub fn format_text_diff(old_text: &str, new_text: &str) -> String {
    let line_diff = TextDiff::from_lines(old_text, new_text);
    let mut rendered_output = String::new();
    for diff_change in line_diff.iter_all_changes() {
        let change_sign = match diff_change.tag() {
            ChangeTag::Delete => "-",
            ChangeTag::Insert => "+",
            ChangeTag::Equal => " ",
        };
        let _ = write!(rendered_output, "      {change_sign}{diff_change}");
        if !diff_change.value().ends_with('\n') {
            rendered_output.push('\n');
        }
    }
    rendered_output
}


pub fn format_bytes_diff(old_bytes: &[u8], new_bytes: &[u8]) -> String {
    match (std::str::from_utf8(old_bytes), std::str::from_utf8(new_bytes)) {
        (Ok(old_text), Ok(new_text)) => format_text_diff(old_text, new_text),
        _ => format!(
            "      <binary file differs: {} bytes -> {} bytes>\n",
            old_bytes.len(),
            new_bytes.len()
        ),
    }
}


pub fn render_plan(diff_plan: &DiffPlan) -> String {
    let mut rendered_output = String::new();
    let _ = writeln!(rendered_output, "archdevel diff (mode: {})", diff_plan.mode);

    if diff_plan.is_empty() {
        let _ = writeln!(rendered_output, "  no changes required");
        return rendered_output;
    }

    if !diff_plan.users.is_empty() {
        let _ = writeln!(rendered_output, "\n[users]");
        for user_change in &diff_plan.users {
            match &user_change.kind {
                UserChangeKind::Create => {
                    let _ = writeln!(rendered_output, "  + user {}", user_change.name);
                }
                UserChangeKind::Update { add_groups, shell } => {
                    let _ = writeln!(
                        rendered_output,
                        "  ~ user {} (add groups: {:?}, shell: {:?})",
                        user_change.name, add_groups, shell
                    );
                }
                UserChangeKind::Remove => {
                    let _ = writeln!(rendered_output, "  - user {}", user_change.name);
                }
            }
        }
    }

    if !diff_plan.pacman_install.is_empty() || !diff_plan.pacman_remove.is_empty() {
        let _ = writeln!(rendered_output, "\n[packages:pacman]");
        for package_name in &diff_plan.pacman_install {
            let _ = writeln!(rendered_output, "  + {package_name}");
        }
        for package_name in &diff_plan.pacman_remove {
            let _ = writeln!(rendered_output, "  - {package_name}");
        }
    }

    if !diff_plan.aur_install.is_empty() {
        let _ = writeln!(rendered_output, "\n[packages:aur]");
        for package_name in &diff_plan.aur_install {
            let _ = writeln!(rendered_output, "  + {package_name}");
        }
    }

    let backend_names: BTreeSet<&str> = diff_plan
        .extra_install
        .keys()
        .chain(diff_plan.extra_remove.keys())
        .map(String::as_str)
        .collect();
    for backend_name in backend_names {
        let install_list = diff_plan
            .extra_install
            .get(backend_name)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let remove_list = diff_plan
            .extra_remove
            .get(backend_name)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        if install_list.is_empty() && remove_list.is_empty() {
            continue;
        }
        let _ = writeln!(rendered_output, "\n[packages:{backend_name}]");
        for package_name in install_list {
            let _ = writeln!(rendered_output, "  + {package_name}");
        }
        for package_name in remove_list {
            let _ = writeln!(rendered_output, "  - {package_name}");
        }
    }

    if !diff_plan.files.is_empty() {
        let _ = writeln!(rendered_output, "\n[files]");
        for file_change in &diff_plan.files {
            let owner_suffix = file_change
                .owner
                .as_deref()
                .map(|owner_name| format!(" (owner: {owner_name})"))
                .unwrap_or_default();
            match &file_change.kind {
                FileChangeKind::Create => {
                    let _ = writeln!(
                        rendered_output,
                        "  + {}{owner_suffix}",
                        file_change.path.display()
                    );
                }
                FileChangeKind::Update { old, new } => {
                    let _ = writeln!(
                        rendered_output,
                        "  ~ {}{owner_suffix}",
                        file_change.path.display()
                    );
                    rendered_output.push_str(&format_bytes_diff(old, new));
                }
                FileChangeKind::Chmod { old, new } => {
                    let _ = writeln!(
                        rendered_output,
                        "  ~ {} (mode {:04o} -> {:04o}){owner_suffix}",
                        file_change.path.display(),
                        old,
                        new
                    );
                }
                FileChangeKind::Symlink { old, new } => {
                    let _ = writeln!(
                        rendered_output,
                        "  ~ {} -> {} (was {:?}){owner_suffix}",
                        file_change.path.display(),
                        new.display(),
                        old
                    );
                }
                FileChangeKind::Remove => {
                    let _ = writeln!(rendered_output, "  - {}", file_change.path.display());
                }
            }
        }
    }

    if !diff_plan.services.is_empty() {
        let _ = writeln!(rendered_output, "\n[systemd]");
        for service_change in &diff_plan.services {
            let scope_label = match &service_change.scope {
                ServiceScope::System => "system".to_string(),
                ServiceScope::GlobalUser => "global-user".to_string(),
                ServiceScope::User(username) => format!("user:{username}"),
            };
            let change_sign = if service_change.enable { "+" } else { "-" };
            let action_label = if service_change.enable {
                "enable"
            } else {
                "disable"
            };
            let boot_only_suffix =
                if !service_change.now && service_change.scope != ServiceScope::GlobalUser {
                    " (boot only)"
                } else {
                    ""
                };
            let _ = writeln!(
                rendered_output,
                "  {change_sign} [{scope_label}] {action_label} {}{boot_only_suffix}",
                service_change.unit
            );
        }
    }

    if !diff_plan.on_change_hooks.is_empty() || !diff_plan.post_apply_hooks.is_empty() {
        let _ = writeln!(rendered_output, "\n[hooks]");
        for hook_command in &diff_plan.on_change_hooks {
            let _ = writeln!(rendered_output, "  ! (on_change)  {hook_command}");
        }
        for hook_command in &diff_plan.post_apply_hooks {
            let _ = writeln!(rendered_output, "  ! (post_apply) {hook_command}");
        }
    }

    if diff_plan.partial_upgrade_count > 0 {
        let _ = writeln!(
            rendered_output,
            "\n[warning]\n  {} installed package(s) are behind the sync database.\n  Installing packages without upgrading may perform a PARTIAL UPGRADE.\n  This is allowed for recovery, but run `pacman -Syu` once recovery is complete.",
            diff_plan.partial_upgrade_count
        );
    }

    rendered_output
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;
    use crate::diff::FileChange;


    #[test]
    fn renders_multiple_backends_without_mixing_headers() {
        let mut diff_plan = DiffPlan::default();
        diff_plan
            .extra_install
            .insert("backend_a".to_string(), vec!["pkg-a1".to_string()]);
        diff_plan
            .extra_install
            .insert("backend_b".to_string(), vec!["pkg-b1".to_string()]);
        diff_plan
            .extra_remove
            .insert("backend_a".to_string(), vec!["pkg-a-old".to_string()]);
        diff_plan
            .extra_remove
            .insert("backend_c".to_string(), vec!["pkg-c-old".to_string()]);

        let rendered_output = render_plan(&diff_plan);
        let expected_output = "\
archdevel diff (mode: additive)

[packages:backend_a]
  + pkg-a1
  - pkg-a-old

[packages:backend_b]
  + pkg-b1

[packages:backend_c]
  - pkg-c-old
";
        assert_eq!(rendered_output, expected_output);
    }


    #[test]
    fn renders_chmod_file_change() {
        let diff_plan = DiffPlan {
            files: vec![FileChange {
                path: PathBuf::from("/etc/sudoers.d/10-wheel"),
                owner: None,
                kind: FileChangeKind::Chmod {
                    old: 0o644,
                    new: 0o440,
                },
            }],
            ..Default::default()
        };

        let rendered_output = render_plan(&diff_plan);
        assert!(rendered_output.contains("  ~ /etc/sudoers.d/10-wheel (mode 0644 -> 0440)\n"));
    }


    #[test]
    fn renders_binary_diff_and_hooks_and_partial_upgrade_warning() {
        let diff_plan = DiffPlan {
            pacman_install: vec!["tree".to_string()],
            files: vec![FileChange {
                path: PathBuf::from("/etc/blob.bin"),
                owner: None,
                kind: FileChangeKind::Update {
                    old: vec![0x00, 0xff],
                    new: vec![0x00, 0xfe, 0x80],
                },
            }],
            on_change_hooks: vec!["systemctl daemon-reload".to_string()],
            post_apply_hooks: vec!["chmod 0750 /etc/sudoers.d".to_string()],
            partial_upgrade_count: 5,
            ..Default::default()
        };

        let rendered_output = render_plan(&diff_plan);
        assert!(rendered_output.contains("<binary file differs: 2 bytes -> 3 bytes>"));
        assert!(rendered_output.contains("[hooks]"));
        assert!(rendered_output.contains("! (on_change)  systemctl daemon-reload"));
        assert!(rendered_output.contains("! (post_apply) chmod 0750 /etc/sudoers.d"));
        assert!(rendered_output.contains("PARTIAL UPGRADE"));
        assert!(rendered_output.contains("5 installed package(s)"));
    }
}
