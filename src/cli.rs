use std::path::PathBuf;

use clap::{Parser, Subcommand, ValueEnum};

use crate::config::ReconcileMode;
use crate::diff::render::ColorMode;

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

#[derive(Debug, Clone, Copy, ValueEnum)]
pub enum CliColorMode {
    Auto,
    Always,
    Never,
}

impl From<CliColorMode> for ColorMode {
    fn from(cli_color_mode: CliColorMode) -> Self {
        match cli_color_mode {
            CliColorMode::Auto => ColorMode::Auto,
            CliColorMode::Always => ColorMode::Always,
            CliColorMode::Never => ColorMode::Never,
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
    /// Generate a starter Lua configuration directory from the live system
    Init {
        /// Destination directory for the generated init.lua and profiles/
        output: PathBuf,

        /// Only include top-level explicit packages not required by another package (-Qqett) instead of all explicit packages (-Qqe)
        #[arg(long)]
        leaf_only: bool,

        /// Populate systemd.enable / enable_boot_only from currently enabled services
        #[arg(long)]
        with_systemd: bool,

        /// Overwrite existing init.lua or profiles/packages.lua in the output directory
        #[arg(long)]
        force: bool,
    },

    /// Evaluate and validate the Lua config, printing a summary
    Validate(CommonArgs),

    /// Inspect the live system and state file and print the diff plan
    Diff {
        #[command(flatten)]
        common: CommonArgs,

        /// Disable paging diff output through a pager (such as `less`)
        #[arg(long)]
        no_pager: bool,

        /// Control ANSI color highlighting in diff output
        #[arg(long, value_enum, default_value_t = CliColorMode::Auto)]
        color: CliColorMode,
    },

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

        /// Enable/disable systemd units on disk without starting/stopping them (auto-enabled in chroot)
        #[arg(long)]
        boot_only: bool,

        /// Opt-in: snapshot root (Btrfs) and apply inside the snapshot via systemd-nspawn
        #[arg(long)]
        btrfs_transactional: bool,

        /// Directory where transactional Btrfs snapshots are created
        #[arg(long, default_value = DEFAULT_BTRFS_SNAPSHOT_DIRECTORY)]
        btrfs_snapshot_dir: PathBuf,

        /// With --btrfs-transactional, keep the new snapshot without switching default subvolume
        #[arg(long)]
        btrfs_no_switch: bool,

        /// Disable paging diff output through a pager (such as `less`)
        #[arg(long)]
        no_pager: bool,

        /// Control ANSI color highlighting in diff output
        #[arg(long, value_enum, default_value_t = CliColorMode::Auto)]
        color: CliColorMode,
    },
}
