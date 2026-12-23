pub mod pacman;
mod plan;
pub mod probe;
pub mod render;
#[cfg(test)]
mod tests;

pub use pacman::PacmanPackageInfo;
pub use plan::compute_plan;
pub use probe::{lookup_user_home, lookup_user_ids};

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};

use crate::config::{FileSpec, ReconcileMode};

#[derive(Debug, Clone, Default)]
pub struct ExistingUser {
    pub home: PathBuf,
    pub shell: String,
    pub groups: BTreeSet<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbedPath {
    Missing,
    File { bytes: Vec<u8>, mode: u32 },
    Symlink { target: PathBuf },
    Other,
}

#[derive(Debug, Clone, Default)]
pub struct SystemSnapshot {
    pub pacman_local_db: BTreeMap<String, PacmanPackageInfo>,
    pub backend_packages: BTreeMap<String, BTreeSet<String>>,
    pub users: BTreeMap<String, ExistingUser>,
    pub system_enabled_units: BTreeSet<String>,
    pub global_user_enabled_units: BTreeSet<String>,
    pub user_enabled_units: BTreeMap<String, BTreeSet<String>>,
    pub paths: BTreeMap<PathBuf, ProbedPath>,
}

impl SystemSnapshot {
    pub fn path_exists(&self, target_path: &Path) -> bool {
        !matches!(
            self.paths.get(target_path),
            None | Some(ProbedPath::Missing)
        )
    }


    #[cfg(test)]
    pub fn insert_pacman_package(&mut self, package_name: &str, explicit: bool) {
        self.pacman_local_db.insert(
            package_name.to_string(),
            PacmanPackageInfo {
                name: package_name.to_string(),
                explicit,
                ..Default::default()
            },
        );
    }
}


pub fn resolve_user_target(user_home_directory: &Path, relative_or_absolute_path: &str) -> PathBuf {
    let candidate_path = Path::new(relative_or_absolute_path);
    if candidate_path.is_absolute() {
        candidate_path.to_path_buf()
    } else {
        user_home_directory.join(candidate_path)
    }
}


pub fn desired_file_bytes(file_specification: &FileSpec) -> Result<Vec<u8>> {
    if let Some(ref inline_content) = file_specification.content {
        Ok(inline_content.as_bytes().to_vec())
    } else if let Some(ref source_file_path) = file_specification.source {
        fs::read(source_file_path)
            .with_context(|| format!("failed to read source file {}", source_file_path.display()))
    } else {
        bail!("file spec specifies neither `content` nor `source`")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileChangeKind {
    Create,
    Update { old: Vec<u8>, new: Vec<u8> },
    Chmod { old: u32, new: u32 },
    Symlink { old: Option<PathBuf>, new: PathBuf },
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileChange {
    pub path: PathBuf,
    pub owner: Option<String>,
    pub kind: FileChangeKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UserChangeKind {
    Create,
    Update {
        add_groups: Vec<String>,
        shell: Option<String>,
    },
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserChange {
    pub name: String,
    pub kind: UserChangeKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServiceScope {
    System,
    GlobalUser,
    User(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceChange {
    pub unit: String,
    pub scope: ServiceScope,
    pub enable: bool,
    pub now: bool,
}

#[derive(Debug, Clone, Default)]
pub struct DiffPlan {
    pub mode: ReconcileMode,
    pub users: Vec<UserChange>,
    pub pacman_install: Vec<String>,
    pub pacman_remove: Vec<String>,
    pub pacman_mark_explicit: Vec<String>,
    pub pacman_mark_asdeps: Vec<String>,
    pub extra_install: BTreeMap<String, Vec<String>>,
    pub extra_remove: BTreeMap<String, Vec<String>>,
    pub files: Vec<FileChange>,
    pub services: Vec<ServiceChange>,
    pub on_change_hooks: Vec<String>,
    pub post_apply_hooks: Vec<String>,
}

impl DiffPlan {
    pub fn is_empty(&self) -> bool {
        self.users.is_empty()
            && self.pacman_install.is_empty()
            && self.pacman_remove.is_empty()
            && self.pacman_mark_explicit.is_empty()
            && self.pacman_mark_asdeps.is_empty()
            && self
                .extra_install
                .values()
                .all(|package_list| package_list.is_empty())
            && self
                .extra_remove
                .values()
                .all(|package_list| package_list.is_empty())
            && self.files.is_empty()
            && self.services.is_empty()
    }
}
