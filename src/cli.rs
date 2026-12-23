use std::path::PathBuf;

use clap::{Parser, Subcommand, ValueEnum};

use crate::config::ReconcileMode;

const DEFAULT_STATE_FILE_PATH: &str = "/var/lib/archdevel/state.json";
const DEFAULT_BTRFS_SNAPSHOT_DIRECTORY: &str = "/.snapshots/archdevel";

#[derive(Debug, Parser)]
#[command(
    name = "archdevel",
    version,
    about = "Declarative Arch Linux / CachyOS configuration engine powered by Lua 5.4"
)]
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

        /// Opt-in: snapshot root (Btrfs) and apply inside the snapshot via systemd-nspawn
        #[arg(long)]
        btrfs_transactional: bool,

        /// Directory where transactional Btrfs snapshots are created
        #[arg(long, default_value = DEFAULT_BTRFS_SNAPSHOT_DIRECTORY)]
        btrfs_snapshot_dir: PathBuf,

        /// With --btrfs-transactional, keep the new snapshot without switching default subvolume
        #[arg(long)]
        btrfs_no_switch: bool,
    },
}
