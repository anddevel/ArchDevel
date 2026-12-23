use std::path::PathBuf;

use clap::{Parser, Subcommand, ValueEnum};

use crate::config::ReconcileMode;

const DEFAULT_STATE_FILE_PATH: &str = "/var/lib/archdevel/state.json";

#[derive(Debug, Parser)]
#[command(name = "archdevel", version, about = "Declarative Arch Linux / CachyOS configuration engine powered by Lua 5.4")]
pub struct Cli {
    #[command(subcommand)]
    pub command: Command,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
pub enum CliMode {
    Additive,
    Strict,
}

impl From<CliMode> for ReconcileMode {
    fn from(cli_mode: CliMode) -> Self {
        match cli_mode {
            CliMode::Additive => ReconcileMode::Additive,
            CliMode::Strict => ReconcileMode::Strict,
        }
    }
}

#[derive(Debug, clap::Args)]
pub struct CommonArgs {
    /// Path to init.lua or a directory containing init.lua
    pub config: PathBuf,
    /// Override the reconciliation mode declared in Lua
    #[arg(long, value_enum)]
    pub mode: Option<CliMode>,
    /// Path to the archdevel state file
    #[arg(long, default_value = DEFAULT_STATE_FILE_PATH)]
    pub state: PathBuf,
}

#[derive(Debug, Subcommand)]
pub enum Command {
    /// Evaluate and validate the Lua config, printing a summary
    Validate(CommonArgs),
    /// Inspect the live system and state file and print the diff plan
    Diff(CommonArgs),
    /// Compute diff, prompt for confirmation, and apply changes as root
    Apply {
        #[command(flatten)]
        common: CommonArgs,
        /// Skip the top-level apply confirmation prompt
        #[arg(long)]
        skip: bool,
        /// Reinstall pacman packages from /var/cache/pacman/pkg/ without network access
        #[arg(long)]
        offline: bool,
        /// Skip all package upgrades, installs, and removals (apply files, users, and systemd units only)
        #[arg(long)]
        no_packages: bool,
        /// Enable/disable systemd units on disk without starting/stopping them (auto-enabled in chroot)
        #[arg(long)]
        boot_only: bool,
    },
}
