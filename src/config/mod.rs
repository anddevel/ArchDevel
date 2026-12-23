pub mod lua;
pub mod serialize;

use std::collections::BTreeMap;
use std::fmt;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ReconcileMode {
    #[default]
    Additive,
    Strict,
}

impl fmt::Display for ReconcileMode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ReconcileMode::Additive => formatter.write_str("additive"),
            ReconcileMode::Strict => formatter.write_str("strict"),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SystemConfig {
    pub mode: ReconcileMode,
    pub users: Vec<UserSpec>,
    pub packages: PackageSpec,
    pub backends: BTreeMap<String, BackendSpec>,
    pub files: BTreeMap<String, FileSpec>,
    pub systemd: SystemdSpec,
    pub hooks: HooksSpec,
}

impl SystemConfig {
    /// The first declared user is used for privilege-dropped backend commands (as_user = true).
    pub fn primary_user(&self) -> Option<&str> {
        self.users
            .first()
            .map(|first_user| first_user.name.as_str())
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct UserSpec {
    pub name: String,
    pub groups: Vec<String>,
    pub shell: Option<String>,
    pub create_home: bool,
    pub files: BTreeMap<String, FileSpec>,
    pub systemd: SystemdSpec,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct PackageSpec {
    pub pacman: Vec<String>,
    pub extra: BTreeMap<String, Vec<String>>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct BackendSpec {
    pub list_cmd: Vec<String>,
    pub install_cmd: Vec<String>,
    pub remove_cmd: Vec<String>,
    pub as_user: bool,
    pub uses_pacman_db: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FileSpec {
    pub source: Option<PathBuf>,
    pub content: Option<String>,
    pub symlink: Option<PathBuf>,
    pub mode: Option<String>,
    pub validate_cmd: Vec<String>,
    pub on_change: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SystemdSpec {
    pub enable: Vec<String>,
    pub enable_boot_only: Vec<String>,
    pub disable: Vec<String>,
    pub disable_boot_only: Vec<String>,
    pub global_user_enable: Vec<String>,
    pub global_user_disable: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct HooksSpec {
    pub post_apply: Vec<String>,
}
