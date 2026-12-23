use std::collections::BTreeSet;
use std::env;
use std::ffi::OsStr;
use std::fmt::Write as _;
use std::io::{self, IsTerminal, Write as _};
use std::path::Path;
use std::process::{Command, Stdio};

use anyhow::{Context, Result};
use similar::{ChangeTag, TextDiff};

use crate::config::ReconcileMode;
use crate::diff::{DiffPlan, FileChangeKind, ServiceScope, UserChangeKind};

const ANSI_RESET: &str = "\x1b[0m";
const ANSI_BOLD: &str = "\x1b[1m";
const ANSI_DIM: &str = "\x1b[2m";
const ANSI_RED: &str = "\x1b[31m";
const ANSI_GREEN: &str = "\x1b[32m";
const ANSI_YELLOW: &str = "\x1b[33m";
const ANSI_CYAN: &str = "\x1b[36m";
const ANSI_BOLD_CYAN: &str = "\x1b[1;36m";
const ANSI_BOLD_YELLOW: &str = "\x1b[1;33m";
const ANSI_BOLD_RED: &str = "\x1b[1;31m";

const ARCHDEVEL_PAGER_ENV: &str = "ARCHDEVEL_PAGER";
const PAGER_ENV: &str = "PAGER";
const LESS_ENV: &str = "LESS";
const NO_COLOR_ENV: &str = "NO_COLOR";
const CLICOLOR_FORCE_ENV: &str = "CLICOLOR_FORCE";

const DEFAULT_PAGER_PROGRAM: &str = "less";
const DEFAULT_PAGER_FLAGS: &[&str] = &["-R", "-F"];
const DEFAULT_LESS_OPTIONS: &str = "FR";
const PASSTHROUGH_PAGER_PROGRAM: &str = "cat";
const DIFF_CONTEXT_LINES: usize = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ColorMode {
    #[default]
    Auto,
    Always,
    Never,
}


fn resolve_color_enabled(
    color_mode: ColorMode,
    stdout_is_terminal: bool,
    no_color_value: Option<&str>,
    clicolor_force_value: Option<&str>,
) -> bool {
    match color_mode {
        ColorMode::Always => true,
        ColorMode::Never => false,
        ColorMode::Auto => {
            if let Some(no_color_text) = no_color_value {
                if !no_color_text.is_empty() {
                    return false;
                }
            }
            if let Some(force_color_text) = clicolor_force_value {
                if !force_color_text.is_empty() && force_color_text != "0" {
                    return true;
                }
            }
            stdout_is_terminal
        }
    }
}


pub fn should_use_color(color_mode: ColorMode, stdout_is_terminal: bool) -> bool {
    let no_color_value = env::var(NO_COLOR_ENV).ok();
    let clicolor_force_value = env::var(CLICOLOR_FORCE_ENV).ok();
    resolve_color_enabled(
        color_mode,
        stdout_is_terminal,
        no_color_value.as_deref(),
        clicolor_force_value.as_deref(),
    )
}


fn style_text(text: &str, ansi_code: &str, use_color: bool) -> String {
    if use_color {
        format!("{ansi_code}{text}{ANSI_RESET}")
    } else {
        text.to_string()
    }
}


pub fn format_text_diff_colored(old_text: &str, new_text: &str, use_color: bool) -> String {
    let line_diff = TextDiff::from_lines(old_text, new_text);
    let mut rendered_output = String::new();
    for operation_group in line_diff.grouped_ops(DIFF_CONTEXT_LINES) {
        let (Some(first_operation), Some(last_operation)) =
            (operation_group.first(), operation_group.last())
        else {
            continue;
        };

        let old_range_start = first_operation.old_range().start;
        let old_range_end = last_operation.old_range().end;
        let old_line_count = old_range_end - old_range_start;
        let old_display_start = if old_line_count == 0 {
            old_range_start
        } else {
            old_range_start + 1
        };

        let new_range_start = first_operation.new_range().start;
        let new_range_end = last_operation.new_range().end;
        let new_line_count = new_range_end - new_range_start;
        let new_display_start = if new_line_count == 0 {
            new_range_start
        } else {
            new_range_start + 1
        };

        let hunk_header = format!(
            "      @@ -{old_display_start},{old_line_count} +{new_display_start},{new_line_count} @@"
        );
        let _ = writeln!(
            rendered_output,
            "{}",
            style_text(&hunk_header, ANSI_CYAN, use_color)
        );

        for diff_operation in &operation_group {
            for diff_change in line_diff.iter_changes(diff_operation) {
                let (change_sign, line_color) = match diff_change.tag() {
                    ChangeTag::Delete => ("-", ANSI_RED),
                    ChangeTag::Insert => ("+", ANSI_GREEN),
                    ChangeTag::Equal => (" ", ANSI_DIM),
                };
                let formatted_line = format!("      {change_sign}{diff_change}");
                if use_color {
                    let trimmed_line = formatted_line.trim_end_matches('\n');
                    let _ = writeln!(rendered_output, "{line_color}{trimmed_line}{ANSI_RESET}");
                } else {
                    rendered_output.push_str(&formatted_line);
                    if !diff_change.value().ends_with('\n') {
                        rendered_output.push('\n');
                    }
                }
            }
        }
    }
    rendered_output
}


#[allow(dead_code)]
pub fn format_text_diff(old_text: &str, new_text: &str) -> String {
    format_text_diff_colored(old_text, new_text, false)
}


pub fn format_bytes_diff_colored(old_bytes: &[u8], new_bytes: &[u8], use_color: bool) -> String {
    match (std::str::from_utf8(old_bytes), std::str::from_utf8(new_bytes)) {
        (Ok(old_text), Ok(new_text)) => format_text_diff_colored(old_text, new_text, use_color),
        _ => {
            let binary_message = format!(
                "      <binary file differs: {} bytes -> {} bytes>",
                old_bytes.len(),
                new_bytes.len()
            );
            format!("{}\n", style_text(&binary_message, ANSI_YELLOW, use_color))
        }
    }
}


pub fn format_bytes_diff(old_bytes: &[u8], new_bytes: &[u8]) -> String {
    format_bytes_diff_colored(old_bytes, new_bytes, false)
}


pub fn render_plan_colored(diff_plan: &DiffPlan, use_color: bool) -> String {
    let mut rendered_output = String::new();
    if use_color {
        let mode_color = match diff_plan.mode {
            ReconcileMode::Strict => ANSI_BOLD_YELLOW,
            ReconcileMode::Additive => ANSI_BOLD_CYAN,
        };
        let _ = writeln!(
            rendered_output,
            "{ANSI_BOLD}archdevel diff (mode: {mode_color}{}{ANSI_RESET}{ANSI_BOLD}){ANSI_RESET}",
            diff_plan.mode
        );
    } else {
        let _ = writeln!(rendered_output, "archdevel diff (mode: {})", diff_plan.mode);
    }

    if diff_plan.is_empty() {
        let _ = writeln!(
            rendered_output,
            "{}",
            style_text("  no changes required", ANSI_DIM, use_color)
        );
        return rendered_output;
    }

    if !diff_plan.users.is_empty() {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[users]", ANSI_BOLD_CYAN, use_color)
        );
        for user_change in &diff_plan.users {
            match &user_change.kind {
                UserChangeKind::Create => {
                    let line_text = format!("  + user {}", user_change.name);
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_GREEN, use_color)
                    );
                }
                UserChangeKind::Update { add_groups, shell } => {
                    let line_text = format!(
                        "  ~ user {} (add groups: {:?}, shell: {:?})",
                        user_change.name, add_groups, shell
                    );
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_YELLOW, use_color)
                    );
                }
                UserChangeKind::Remove => {
                    let line_text = format!("  - user {}", user_change.name);
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_RED, use_color)
                    );
                }
            }
        }
    }

    if !diff_plan.pacman_install.is_empty()
        || !diff_plan.pacman_remove.is_empty()
        || !diff_plan.pacman_mark_explicit.is_empty()
        || !diff_plan.pacman_mark_asdeps.is_empty()
    {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[packages:pacman]", ANSI_BOLD_CYAN, use_color)
        );
        for package_name in &diff_plan.pacman_install {
            let line_text = format!("  + {package_name}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_GREEN, use_color)
            );
        }
        for package_name in &diff_plan.pacman_mark_explicit {
            let line_text = format!("  ~ {package_name} (mark explicit)");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_YELLOW, use_color)
            );
        }
        for package_name in &diff_plan.pacman_mark_asdeps {
            let line_text = format!("  ~ {package_name} (mark as dependency)");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_YELLOW, use_color)
            );
        }
        for package_name in &diff_plan.pacman_remove {
            let line_text = format!("  - {package_name}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_RED, use_color)
            );
        }
    }

    let mut backend_names: BTreeSet<&str> = BTreeSet::new();
    for backend_name in diff_plan.extra_install.keys() {
        backend_names.insert(backend_name.as_str());
    }
    for backend_name in diff_plan.extra_remove.keys() {
        backend_names.insert(backend_name.as_str());
    }
    for backend_name in backend_names {
        let install_list = match diff_plan.extra_install.get(backend_name) {
            Some(packages) => packages.as_slice(),
            None => &[],
        };
        let remove_list = match diff_plan.extra_remove.get(backend_name) {
            Some(packages) => packages.as_slice(),
            None => &[],
        };
        if install_list.is_empty() && remove_list.is_empty() {
            continue;
        }
        let header_text = format!("[packages:{backend_name}]");
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text(&header_text, ANSI_BOLD_CYAN, use_color)
        );
        for package_name in install_list {
            let line_text = format!("  + {package_name}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_GREEN, use_color)
            );
        }
        for package_name in remove_list {
            let line_text = format!("  - {package_name}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_RED, use_color)
            );
        }
    }

    if !diff_plan.files.is_empty() {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[files]", ANSI_BOLD_CYAN, use_color)
        );
        for file_change in &diff_plan.files {
            let owner_suffix = match file_change.owner.as_deref() {
                Some(owner_name) => format!(" (owner: {owner_name})"),
                None => String::new(),
            };
            match &file_change.kind {
                FileChangeKind::Create => {
                    let line_text =
                        format!("  + {}{owner_suffix}", file_change.path.display());
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_GREEN, use_color)
                    );
                }
                FileChangeKind::Update { old, new } => {
                    let line_text =
                        format!("  ~ {}{owner_suffix}", file_change.path.display());
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_YELLOW, use_color)
                    );
                    rendered_output.push_str(&format_bytes_diff_colored(old, new, use_color));
                }
                FileChangeKind::Chmod { old, new } => {
                    let line_text = format!(
                        "  ~ {} (mode {:04o} -> {:04o}){owner_suffix}",
                        file_change.path.display(),
                        old,
                        new
                    );
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_YELLOW, use_color)
                    );
                }
                FileChangeKind::Symlink { old, new } => {
                    let line_text = format!(
                        "  ~ {} -> {} (was {:?}){owner_suffix}",
                        file_change.path.display(),
                        new.display(),
                        old
                    );
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_YELLOW, use_color)
                    );
                }
                FileChangeKind::Remove => {
                    let line_text = format!("  - {}", file_change.path.display());
                    let _ = writeln!(
                        rendered_output,
                        "{}",
                        style_text(&line_text, ANSI_RED, use_color)
                    );
                }
            }
        }
    }

    if !diff_plan.services.is_empty() {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[systemd]", ANSI_BOLD_CYAN, use_color)
        );
        for service_change in &diff_plan.services {
            let scope_label = match &service_change.scope {
                ServiceScope::System => "system".to_string(),
                ServiceScope::GlobalUser => "global-user".to_string(),
                ServiceScope::User(username) => format!("user:{username}"),
            };
            let (change_sign, action_label, line_color) = if service_change.enable {
                ("+", "enable", ANSI_GREEN)
            } else {
                ("-", "disable", ANSI_RED)
            };
            let boot_only_suffix =
                if !service_change.now && service_change.scope != ServiceScope::GlobalUser {
                    " (boot only)"
                } else {
                    ""
                };
            let line_text = format!(
                "  {change_sign} [{scope_label}] {action_label} {}{boot_only_suffix}",
                service_change.unit
            );
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, line_color, use_color)
            );
        }
    }

    if !diff_plan.on_change_hooks.is_empty() || !diff_plan.post_apply_hooks.is_empty() {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[hooks]", ANSI_BOLD_CYAN, use_color)
        );
        for hook_command in &diff_plan.on_change_hooks {
            let line_text = format!("  ! (on_change)  {hook_command}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_YELLOW, use_color)
            );
        }
        for hook_command in &diff_plan.post_apply_hooks {
            let line_text = format!("  ! (post_apply) {hook_command}");
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&line_text, ANSI_YELLOW, use_color)
            );
        }
    }

    if diff_plan.partial_upgrade_count > 0 {
        let _ = writeln!(
            rendered_output,
            "\n{}",
            style_text("[warning]", ANSI_BOLD_RED, use_color)
        );
        let warning_lines = [
            format!(
                "  {} installed package(s) are behind the sync database.",
                diff_plan.partial_upgrade_count
            ),
            "  Installing packages without upgrading may perform a PARTIAL UPGRADE.".to_string(),
            "  This is allowed for recovery, but run `pacman -Syu` once recovery is complete."
                .to_string(),
        ];
        for warning_line in warning_lines {
            let _ = writeln!(
                rendered_output,
                "{}",
                style_text(&warning_line, ANSI_YELLOW, use_color)
            );
        }
    }

    rendered_output
}


#[allow(dead_code)]
pub fn render_plan(diff_plan: &DiffPlan) -> String {
    render_plan_colored(diff_plan, false)
}


fn is_less_program(program_path: &str) -> bool {
    Path::new(program_path).file_name() == Some(OsStr::new(DEFAULT_PAGER_PROGRAM))
}


pub fn resolve_pager_command(
    archdevel_pager_value: Option<&str>,
    pager_value: Option<&str>,
) -> Option<(String, Vec<String>)> {
    let mut selected_command_text: Option<&str> = None;
    if let Some(candidate_text) = archdevel_pager_value {
        let trimmed_candidate = candidate_text.trim();
        if !trimmed_candidate.is_empty() {
            selected_command_text = Some(trimmed_candidate);
        }
    }
    if selected_command_text.is_none() {
        if let Some(candidate_text) = pager_value {
            let trimmed_candidate = candidate_text.trim();
            if !trimmed_candidate.is_empty() {
                selected_command_text = Some(trimmed_candidate);
            }
        }
    }

    let Some(command_text) = selected_command_text else {
        let default_arguments = vec![
            DEFAULT_PAGER_FLAGS[0].to_string(),
            DEFAULT_PAGER_FLAGS[1].to_string(),
        ];
        return Some((DEFAULT_PAGER_PROGRAM.to_string(), default_arguments));
    };

    if command_text == PASSTHROUGH_PAGER_PROGRAM {
        return None;
    }

    let mut command_tokens = command_text.split_whitespace();
    let pager_program = command_tokens.next()?.to_string();
    let mut pager_arguments: Vec<String> = Vec::new();
    for token in command_tokens {
        pager_arguments.push(token.to_string());
    }

    if is_less_program(&pager_program) {
        let mut has_raw_control_flag = false;
        for argument in &pager_arguments {
            if argument == "-R" || argument == "--RAW-CONTROL-CHARS" {
                has_raw_control_flag = true;
                break;
            }
        }
        if !has_raw_control_flag {
            pager_arguments.insert(0, "-R".to_string());
        }
    }

    Some((pager_program, pager_arguments))
}


fn write_all_ignoring_broken_pipe(writer: &mut dyn io::Write, content: &[u8]) -> Result<()> {
    match writer.write_all(content) {
        Ok(()) => Ok(()),
        Err(write_error) if write_error.kind() == io::ErrorKind::BrokenPipe => Ok(()),
        Err(write_error) => Err(write_error).context("failed to write diff output"),
    }
}


pub fn display_plan(diff_plan: &DiffPlan, color_mode: ColorMode, enable_pager: bool) -> Result<()> {
    let stdout_is_terminal = io::stdout().is_terminal();
    let use_color = should_use_color(color_mode, stdout_is_terminal);
    let rendered_output = render_plan_colored(diff_plan, use_color);

    if enable_pager && stdout_is_terminal {
        let archdevel_pager_value = env::var(ARCHDEVEL_PAGER_ENV).ok();
        let pager_value = env::var(PAGER_ENV).ok();
        if let Some((pager_program, pager_arguments)) =
            resolve_pager_command(archdevel_pager_value.as_deref(), pager_value.as_deref())
        {
            let mut pager_command = Command::new(&pager_program);
            pager_command.args(&pager_arguments).stdin(Stdio::piped());
            if is_less_program(&pager_program) && env::var_os(LESS_ENV).is_none() {
                pager_command.env(LESS_ENV, DEFAULT_LESS_OPTIONS);
            }
            if let Ok(mut pager_child) = pager_command.spawn() {
                if let Some(mut child_stdin) = pager_child.stdin.take() {
                    let _ = write_all_ignoring_broken_pipe(
                        &mut child_stdin,
                        rendered_output.as_bytes(),
                    );
                }
                let _ = pager_child.wait();
                return Ok(());
            }
        }
    }

    let standard_output = io::stdout();
    let mut standard_output_lock = standard_output.lock();
    write_all_ignoring_broken_pipe(&mut standard_output_lock, rendered_output.as_bytes())?;
    let _ = standard_output_lock.flush();
    Ok(())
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


    #[test]
    fn renders_pacman_install_reason_changes() {
        let diff_plan = DiffPlan {
            mode: crate::config::ReconcileMode::Strict,
            pacman_install: vec!["neovim".to_string()],
            pacman_mark_explicit: vec!["fish".to_string()],
            pacman_mark_asdeps: vec!["curl".to_string()],
            pacman_remove: vec!["htop".to_string()],
            ..Default::default()
        };

        let rendered_output = render_plan(&diff_plan);
        let expected_output = "\
archdevel diff (mode: strict)

[packages:pacman]
  + neovim
  ~ fish (mark explicit)
  ~ curl (mark as dependency)
  - htop
";
        assert_eq!(rendered_output, expected_output);
    }


    #[test]
    fn renders_colored_plan_with_ansi_codes_and_plain_without() {
        let diff_plan = DiffPlan {
            mode: ReconcileMode::Strict,
            pacman_install: vec!["neovim".to_string()],
            pacman_mark_explicit: vec!["fish".to_string()],
            pacman_remove: vec!["htop".to_string()],
            files: vec![FileChange {
                path: PathBuf::from("/etc/demo.conf"),
                owner: None,
                kind: FileChangeKind::Update {
                    old: b"same\nold\n".to_vec(),
                    new: b"same\nnew\n".to_vec(),
                },
            }],
            on_change_hooks: vec!["systemctl daemon-reload".to_string()],
            partial_upgrade_count: 2,
            ..Default::default()
        };

        let plain_output = render_plan(&diff_plan);
        assert!(!plain_output.contains("\x1b["));

        let colored_output = render_plan_colored(&diff_plan, true);
        assert!(colored_output.contains(&format!("{ANSI_BOLD_YELLOW}strict")));
        assert!(colored_output.contains(&format!("{ANSI_BOLD_CYAN}[packages:pacman]{ANSI_RESET}")));
        assert!(colored_output.contains(&format!("{ANSI_GREEN}  + neovim{ANSI_RESET}")));
        assert!(colored_output.contains(&format!(
            "{ANSI_YELLOW}  ~ fish (mark explicit){ANSI_RESET}"
        )));
        assert!(colored_output.contains(&format!("{ANSI_RED}  - htop{ANSI_RESET}")));
        assert!(colored_output.contains(&format!("{ANSI_DIM}       same{ANSI_RESET}")));
        assert!(colored_output.contains(&format!("{ANSI_RED}      -old{ANSI_RESET}")));
        assert!(colored_output.contains(&format!("{ANSI_GREEN}      +new{ANSI_RESET}")));
        assert!(colored_output.contains(&format!("{ANSI_BOLD_RED}[warning]{ANSI_RESET}")));
    }


    #[test]
    fn resolves_pager_command_defaults_and_overrides() {
        assert_eq!(
            resolve_pager_command(None, None),
            Some((
                "less".to_string(),
                vec!["-R".to_string(), "-F".to_string()]
            ))
        );
        assert_eq!(resolve_pager_command(None, Some("cat")), None);
        assert_eq!(resolve_pager_command(Some("cat"), Some("less")), None);
        assert_eq!(
            resolve_pager_command(Some("less -S"), Some("cat")),
            Some((
                "less".to_string(),
                vec!["-R".to_string(), "-S".to_string()]
            ))
        );
        assert_eq!(
            resolve_pager_command(None, Some("/usr/bin/less --RAW-CONTROL-CHARS -F")),
            Some((
                "/usr/bin/less".to_string(),
                vec!["--RAW-CONTROL-CHARS".to_string(), "-F".to_string()]
            ))
        );
        assert_eq!(
            resolve_pager_command(Some("  "), Some("more")),
            Some(("more".to_string(), Vec::new()))
        );
    }


    #[test]
    fn computes_color_mode_decisions() {
        assert!(resolve_color_enabled(ColorMode::Always, false, Some("1"), None));
        assert!(!resolve_color_enabled(ColorMode::Never, true, None, Some("1")));
        assert!(resolve_color_enabled(ColorMode::Auto, true, None, None));
        assert!(!resolve_color_enabled(ColorMode::Auto, false, None, None));
        assert!(!resolve_color_enabled(ColorMode::Auto, true, Some("1"), Some("1")));
        assert!(resolve_color_enabled(ColorMode::Auto, true, Some(""), None));
        assert!(resolve_color_enabled(ColorMode::Auto, false, None, Some("1")));
        assert!(!resolve_color_enabled(ColorMode::Auto, false, None, Some("0")));
    }


    #[test]
    fn formats_text_diff_with_context_hunks_instead_of_entire_file() {
        let mut old_lines: Vec<String> = Vec::new();
        let mut new_lines: Vec<String> = Vec::new();
        for line_number in 1..=25 {
            let original_line = format!("line {line_number}\n");
            old_lines.push(original_line.clone());
            if line_number == 12 || line_number == 13 {
                new_lines.push(format!("line {line_number} updated\n"));
            } else {
                new_lines.push(original_line);
            }
        }
        let old_text = old_lines.concat();
        let new_text = new_lines.concat();

        let rendered_diff = format_text_diff_colored(&old_text, &new_text, false);
        assert!(rendered_diff.contains("      @@ -9,8 +9,8 @@\n"));
        assert!(rendered_diff.contains("       line 9\n"));
        assert!(rendered_diff.contains("       line 10\n"));
        assert!(rendered_diff.contains("       line 11\n"));
        assert!(rendered_diff.contains("      -line 12\n"));
        assert!(rendered_diff.contains("      +line 12 updated\n"));
        assert!(rendered_diff.contains("      -line 13\n"));
        assert!(rendered_diff.contains("      +line 13 updated\n"));
        assert!(rendered_diff.contains("       line 14\n"));
        assert!(rendered_diff.contains("       line 15\n"));
        assert!(rendered_diff.contains("       line 16\n"));
        assert!(!rendered_diff.contains("line 1\n"));
        assert!(!rendered_diff.contains("line 5\n"));
        assert!(!rendered_diff.contains("line 22\n"));
        assert!(!rendered_diff.contains("line 25\n"));
    }
}
