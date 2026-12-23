mod apply;
mod cli;
mod config;
mod diff;
mod state;

use anyhow::Result;
use clap::Parser;

use crate::cli::{Cli, Command, CommonArgs};
use crate::config::lua::load_config;
use crate::config::SystemConfig;
use crate::diff::render::render_plan;
use crate::diff::{compute_plan, SystemSnapshot};
use crate::state::State;


fn load_config_with_overrides(common_arguments: &CommonArgs) -> Result<SystemConfig> {
    let (mut system_config, _config_directory) = load_config(&common_arguments.config)?;
    if let Some(override_mode) = common_arguments.mode {
        system_config.mode = override_mode.into();
    }
    Ok(system_config)
}


fn load_config_and_state_with_overrides(common_arguments: &CommonArgs) -> Result<(SystemConfig, State)> {
    Ok((load_config_with_overrides(common_arguments)?, State::load(&common_arguments.state)?))
}


fn print_validation_summary(system_config: &SystemConfig) {
    let user_file_count: usize = system_config.users.iter().map(|user| user.files.len()).sum();
    let user_unit_count: usize = system_config
        .users
        .iter()
        .map(|user| user.systemd.enable.len() + user.systemd.enable_boot_only.len() + user.systemd.disable.len() + user.systemd.disable_boot_only.len())
        .sum();
    let extra_package_count: usize = system_config.packages.extra.values().map(Vec::len).sum();
    println!("archdevel config valid");
    println!("  mode:            {}", system_config.mode);
    println!("  users:           {}", system_config.users.len());
    println!("  primary user:    {}", system_config.primary_user().unwrap_or("<none>"));
    println!("  pacman packages: {}", system_config.packages.pacman.len());
    println!("  extra packages:  {extra_package_count}");
    println!("  backends:        {}", system_config.backends.len());
    println!("  global files:    {}", system_config.files.len());
    println!("  user files:      {user_file_count}");
    println!("  system units:    {} enable / {} disable", system_config.systemd.enable.len() + system_config.systemd.enable_boot_only.len(), system_config.systemd.disable.len() + system_config.systemd.disable_boot_only.len());
    println!("  global user:     {} enable / {} disable", system_config.systemd.global_user_enable.len(), system_config.systemd.global_user_disable.len());
    println!("  user units:      {user_unit_count}");
    println!("  post hooks:      {}", system_config.hooks.post_apply.len());
}


fn main() -> Result<()> {
    match Cli::parse().command {
        Command::Validate(common_arguments) => print_validation_summary(&load_config_with_overrides(&common_arguments)?),
        Command::Diff(common_arguments) => {
            let (system_config, persisted_state) = load_config_and_state_with_overrides(&common_arguments)?;
            let system_snapshot = SystemSnapshot::probe(&system_config, &persisted_state)?;
            print!("{}", render_plan(&compute_plan(&system_config, &persisted_state, &system_snapshot)));
        }
        Command::Apply { common: common_arguments, skip, offline, no_packages, boot_only } => {
            let (system_config, persisted_state) = load_config_and_state_with_overrides(&common_arguments)?;
            let apply_options = apply::ApplyOptions { skip_confirm: skip, offline, no_packages, boot_only };
            apply::run_apply(&system_config, &persisted_state, &common_arguments.state, &apply_options)?;
        }
    }
    Ok(())
}
