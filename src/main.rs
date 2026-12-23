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


fn load_config_and_state_with_overrides(
    common_arguments: &CommonArgs,
) -> Result<(SystemConfig, State)> {
    let system_config = load_config_with_overrides(common_arguments)?;
    let persisted_state = State::load(&common_arguments.state)?;
    Ok((system_config, persisted_state))
}


fn print_validation_summary(system_config: &SystemConfig) {
    let mut user_file_count: usize = 0;
    let mut user_unit_count: usize = 0;
    for user_specification in &system_config.users {
        user_file_count += user_specification.files.len();
        user_unit_count += user_specification.systemd.enable.len()
            + user_specification.systemd.enable_boot_only.len()
            + user_specification.systemd.disable.len()
            + user_specification.systemd.disable_boot_only.len();
    }

    let system_enable_count =
        system_config.systemd.enable.len() + system_config.systemd.enable_boot_only.len();
    let system_disable_count =
        system_config.systemd.disable.len() + system_config.systemd.disable_boot_only.len();

    let mut extra_package_count: usize = 0;
    for package_list in system_config.packages.extra.values() {
        extra_package_count += package_list.len();
    }

    println!("archdevel config valid");
    println!("  mode:            {}", system_config.mode);
    println!("  users:           {}", system_config.users.len());
    println!(
        "  aur build user:  {}",
        system_config.aur_user().unwrap_or("<none>")
    );
    println!(
        "  pacman packages: {}",
        system_config.packages.pacman.len()
    );
    println!("  aur packages:    {}", system_config.packages.aur.len());
    println!("  extra packages:  {extra_package_count}");
    println!("  backends:        {}", system_config.backends.len());
    println!("  global files:    {}", system_config.files.len());
    println!("  user files:      {user_file_count}");
    println!("  system units:    {system_enable_count} enable / {system_disable_count} disable");
    println!(
        "  global user:     {} enable / {} disable",
        system_config.systemd.global_user_enable.len(),
        system_config.systemd.global_user_disable.len()
    );
    println!("  user units:      {user_unit_count}");
    println!("  post hooks:      {}", system_config.hooks.post_apply.len());
}


fn main() -> Result<()> {
    let parsed_cli = Cli::parse();

    match parsed_cli.command {
        Command::Validate(common_arguments) => {
            let system_config = load_config_with_overrides(&common_arguments)?;
            print_validation_summary(&system_config);
        }
        Command::Diff(common_arguments) => {
            let (system_config, persisted_state) =
                load_config_and_state_with_overrides(&common_arguments)?;
            let system_snapshot = SystemSnapshot::probe(&system_config, &persisted_state)?;
            let diff_plan = compute_plan(&system_config, &persisted_state, &system_snapshot);
            print!("{}", render_plan(&diff_plan));
        }
        Command::Apply {
            common: common_arguments,
            skip,
            offline,
            btrfs_transactional,
            btrfs_snapshot_dir,
            btrfs_no_switch,
        } => {
            let (system_config, persisted_state) =
                load_config_and_state_with_overrides(&common_arguments)?;
            let apply_options = apply::ApplyOptions {
                skip_confirm: skip,
                offline,
                btrfs_transactional,
                btrfs_snapshot_dir,
                btrfs_no_switch,
            };
            apply::run_apply(
                &system_config,
                &persisted_state,
                &common_arguments.config,
                &common_arguments.state,
                &apply_options,
            )?;
        }
    }

    Ok(())
}
