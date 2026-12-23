use std::collections::BTreeSet;
use std::fmt::Write as _;

use similar::{ChangeTag, TextDiff};

use crate::diff::{DiffPlan, FileChangeKind, ServiceScope, UserChangeKind};

const DIFF_CONTEXT_LINES: usize = 3;


pub fn format_text_diff(old_text: &str, new_text: &str) -> String {
    let line_diff = TextDiff::from_lines(old_text, new_text);
    let mut rendered_output = String::new();
    for operation_group in line_diff.grouped_ops(DIFF_CONTEXT_LINES) {
        let (Some(first_op), Some(last_op)) = (operation_group.first(), operation_group.last())
        else {
            continue;
        };
        let old_start = first_op.old_range().start;
        let old_count = last_op.old_range().end - old_start;
        let old_display = if old_count == 0 { old_start } else { old_start + 1 };
        let new_start = first_op.new_range().start;
        let new_count = last_op.new_range().end - new_start;
        let new_display = if new_count == 0 { new_start } else { new_start + 1 };
        let _ = writeln!(rendered_output, "      @@ -{old_display},{old_count} +{new_display},{new_count} @@");
        for diff_operation in &operation_group {
            for diff_change in line_diff.iter_changes(diff_operation) {
                let change_sign = match diff_change.tag() {
                    ChangeTag::Delete => '-',
                    ChangeTag::Insert => '+',
                    ChangeTag::Equal => ' ',
                };
                let _ = write!(rendered_output, "      {change_sign}{diff_change}");
                if !diff_change.value().ends_with('\n') {
                    rendered_output.push('\n');
                }
            }
        }
    }
    rendered_output
}


pub fn format_bytes_diff(old_bytes: &[u8], new_bytes: &[u8]) -> String {
    match (std::str::from_utf8(old_bytes), std::str::from_utf8(new_bytes)) {
        (Ok(old_text), Ok(new_text)) => format_text_diff(old_text, new_text),
        _ => format!("      <binary file differs: {} bytes -> {} bytes>\n", old_bytes.len(), new_bytes.len()),
    }
}


pub fn render_plan(diff_plan: &DiffPlan) -> String {
    let mut rendered_output = format!("archdevel diff (mode: {})\n", diff_plan.mode);
    if diff_plan.is_empty() {
        rendered_output.push_str("  no changes required\n");
        return rendered_output;
    }

    if !diff_plan.users.is_empty() {
        rendered_output.push_str("\n[users]\n");
        for user_change in &diff_plan.users {
            match &user_change.kind {
                UserChangeKind::Create => { let _ = writeln!(rendered_output, "  + user {}", user_change.name); }
                UserChangeKind::Update { add_groups, shell } => {
                    let _ = writeln!(rendered_output, "  ~ user {} (add groups: {add_groups:?}, shell: {shell:?})", user_change.name);
                }
                UserChangeKind::Remove => { let _ = writeln!(rendered_output, "  - user {}", user_change.name); }
            }
        }
    }

    if !diff_plan.pacman_install.is_empty()
        || !diff_plan.pacman_remove.is_empty()
        || !diff_plan.pacman_mark_explicit.is_empty()
        || !diff_plan.pacman_mark_asdeps.is_empty()
    {
        rendered_output.push_str("\n[packages:pacman]\n");
        for package_name in &diff_plan.pacman_install { let _ = writeln!(rendered_output, "  + {package_name}"); }
        for package_name in &diff_plan.pacman_mark_explicit { let _ = writeln!(rendered_output, "  ~ {package_name} (mark explicit)"); }
        for package_name in &diff_plan.pacman_mark_asdeps { let _ = writeln!(rendered_output, "  ~ {package_name} (mark as dependency)"); }
        for package_name in &diff_plan.pacman_remove { let _ = writeln!(rendered_output, "  - {package_name}"); }
    }

    let mut backend_names: BTreeSet<&str> = BTreeSet::new();
    backend_names.extend(diff_plan.extra_install.keys().map(String::as_str));
    backend_names.extend(diff_plan.extra_remove.keys().map(String::as_str));
    for backend_name in backend_names {
        let installs = diff_plan.extra_install.get(backend_name).map_or(&[][..], Vec::as_slice);
        let removals = diff_plan.extra_remove.get(backend_name).map_or(&[][..], Vec::as_slice);
        if installs.is_empty() && removals.is_empty() {
            continue;
        }
        let _ = writeln!(rendered_output, "\n[packages:{backend_name}]");
        for package_name in installs { let _ = writeln!(rendered_output, "  + {package_name}"); }
        for package_name in removals { let _ = writeln!(rendered_output, "  - {package_name}"); }
    }

    if !diff_plan.files.is_empty() {
        rendered_output.push_str("\n[files]\n");
        for file_change in &diff_plan.files {
            let owner_suffix = file_change.owner.as_deref().map_or(String::new(), |owner| format!(" (owner: {owner})"));
            let display_path = file_change.path.display();
            match &file_change.kind {
                FileChangeKind::Create => { let _ = writeln!(rendered_output, "  + {display_path}{owner_suffix}"); }
                FileChangeKind::Update { old, new } => {
                    let _ = writeln!(rendered_output, "  ~ {display_path}{owner_suffix}");
                    rendered_output.push_str(&format_bytes_diff(old, new));
                }
                FileChangeKind::Chmod { old, new } => { let _ = writeln!(rendered_output, "  ~ {display_path} (mode {old:04o} -> {new:04o}){owner_suffix}"); }
                FileChangeKind::Symlink { old, new } => { let _ = writeln!(rendered_output, "  ~ {display_path} -> {} (was {old:?}){owner_suffix}", new.display()); }
                FileChangeKind::Remove => { let _ = writeln!(rendered_output, "  - {display_path}"); }
            }
        }
    }

    if !diff_plan.services.is_empty() {
        rendered_output.push_str("\n[systemd]\n");
        for service_change in &diff_plan.services {
            let scope_label = match &service_change.scope {
                ServiceScope::System => "system".to_string(),
                ServiceScope::GlobalUser => "global-user".to_string(),
                ServiceScope::User(username) => format!("user:{username}"),
            };
            let (change_sign, action_label) = if service_change.enable { ('+', "enable") } else { ('-', "disable") };
            let boot_only = if !service_change.now && service_change.scope != ServiceScope::GlobalUser { " (boot only)" } else { "" };
            let _ = writeln!(rendered_output, "  {change_sign} [{scope_label}] {action_label} {}{boot_only}", service_change.unit);
        }
    }

    if !diff_plan.on_change_hooks.is_empty() || !diff_plan.post_apply_hooks.is_empty() {
        rendered_output.push_str("\n[hooks]\n");
        for hook_command in &diff_plan.on_change_hooks { let _ = writeln!(rendered_output, "  ! (on_change)  {hook_command}"); }
        for hook_command in &diff_plan.post_apply_hooks { let _ = writeln!(rendered_output, "  ! (post_apply) {hook_command}"); }
    }

    rendered_output
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;
    use super::*;
    use crate::config::ReconcileMode;
    use crate::diff::FileChange;


    #[test]
    fn renders_hunks_backends_modes_binary_and_hooks() {
        let old_text = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n";
        let new_text = "a\nb\nc\nd\nE\nf\ng\nh\ni\nj\n";
        let hunk = format_text_diff(old_text, new_text);
        assert!(hunk.contains("@@ -2,7 +2,7 @@") && hunk.contains("-e\n") && hunk.contains("+E\n") && !hunk.contains(" a\n"));

        let mut diff_plan = DiffPlan {
            mode: ReconcileMode::Strict,
            pacman_install: vec!["neovim".to_string()],
            pacman_mark_explicit: vec!["fish".to_string()],
            pacman_mark_asdeps: vec!["curl".to_string()],
            pacman_remove: vec!["htop".to_string()],
            files: vec![
                FileChange { path: PathBuf::from("/etc/sudoers.d/10-wheel"), owner: None, kind: FileChangeKind::Chmod { old: 0o644, new: 0o440 } },
                FileChange { path: PathBuf::from("/etc/blob.bin"), owner: None, kind: FileChangeKind::Update { old: vec![0, 255], new: vec![0, 254, 128] } },
            ],
            on_change_hooks: vec!["systemctl daemon-reload".to_string()],
            post_apply_hooks: vec!["true".to_string()],
            ..Default::default()
        };
        diff_plan.extra_install.insert("aur".to_string(), vec!["paru-bin".to_string()]);
        diff_plan.extra_remove.insert("flatpak".to_string(), vec!["org.old.App".to_string()]);
        let rendered = render_plan(&diff_plan);
        for expected in ["[packages:pacman]", "~ fish (mark explicit)", "~ curl (mark as dependency)", "[packages:aur]", "[packages:flatpak]", "mode 0644 -> 0440", "<binary file differs: 2 bytes -> 3 bytes>", "! (on_change)  systemctl daemon-reload", "! (post_apply) true"] {
            assert!(rendered.contains(expected), "missing `{expected}` in:\n{rendered}");
        }
    }
}
