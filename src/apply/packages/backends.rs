use std::process::Command;

use anyhow::{bail, Context, Result};

use crate::apply::privilege::run_as_user_status;
use crate::config::{BackendSpec, SystemConfig};

const SINGLE_PACKAGE_PLACEHOLDER: &str = "{pkg}";
const BATCH_PACKAGES_PLACEHOLDER: &str = "{pkgs}";


pub(super) fn expand_backend_commands(
    command_template: &[String],
    package_names: &[String],
) -> Vec<Vec<String>> {
    if package_names.is_empty() {
        return Vec::new();
    }

    let uses_batch_placeholder = command_template
        .iter()
        .any(|argument_part| argument_part == BATCH_PACKAGES_PLACEHOLDER);
    if uses_batch_placeholder {
        let mut expanded_command = Vec::new();
        for argument_part in command_template {
            if argument_part == BATCH_PACKAGES_PLACEHOLDER {
                expanded_command.extend(package_names.iter().cloned());
            } else {
                expanded_command.push(argument_part.clone());
            }
        }
        return vec![expanded_command];
    }

    let mut expanded_commands = Vec::new();
    for package_name in package_names {
        let rendered_command: Vec<String> = command_template
            .iter()
            .map(|argument_part| argument_part.replace(SINGLE_PACKAGE_PLACEHOLDER, package_name))
            .collect();
        expanded_commands.push(rendered_command);
    }
    expanded_commands
}


pub(super) fn run_backend_packages(
    system_config: &SystemConfig,
    backend_specification: &BackendSpec,
    command_template: &[String],
    package_names: &[String],
) -> Result<()> {
    let expanded_commands = expand_backend_commands(command_template, package_names);
    for rendered_command in expanded_commands {
        let program_name = rendered_command
            .first()
            .context("backend command template is empty")?;
        let program_arguments = &rendered_command[1..];

        if backend_specification.as_user {
            let target_username = system_config
                .primary_user()
                .context("backend sets as_user = true but no user is declared")?;
            run_as_user_status(target_username, program_name, program_arguments)?;
        } else {
            let exit_status = Command::new(program_name)
                .args(program_arguments)
                .status()
                .with_context(|| format!("failed to run backend command `{program_name}`"))?;
            if !exit_status.success() {
                bail!("backend command `{program_name}` failed with status {exit_status}");
            }
        }
    }
    Ok(())
}
