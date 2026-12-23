use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

const TEMP_STATE_EXTENSION_SUFFIX: &str = ".tmp";


fn temp_state_path(state_file_path: &Path) -> PathBuf {
    let mut temp_file_name: OsString = state_file_path.as_os_str().to_os_string();
    temp_file_name.push(TEMP_STATE_EXTENSION_SUFFIX);
    PathBuf::from(temp_file_name)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct State {
    pub managed_users: Vec<String>,
    pub managed_files: Vec<String>,
    pub managed_services: Vec<String>,
    pub managed_packages: BTreeMap<String, Vec<String>>,
}

impl State {
    pub fn load(state_file_path: &Path) -> Result<Self> {
        if !state_file_path.exists() {
            return Ok(Self::default());
        }
        let raw_json_content = fs::read_to_string(state_file_path)
            .with_context(|| format!("failed to read state file {}", state_file_path.display()))?;
        let parsed_state: Self = serde_json::from_str(&raw_json_content).with_context(|| {
            format!("failed to parse state file {}", state_file_path.display())
        })?;
        Ok(parsed_state)
    }


    pub fn save(&self, state_file_path: &Path) -> Result<()> {
        if let Some(parent_directory) = state_file_path.parent() {
            if !parent_directory.as_os_str().is_empty() {
                fs::create_dir_all(parent_directory).with_context(|| {
                    format!("failed to create state dir {}", parent_directory.display())
                })?;
            }
        }
        let serialized_json =
            serde_json::to_string_pretty(self).context("failed to serialize state")?;
        let temporary_state_path = temp_state_path(state_file_path);
        fs::write(&temporary_state_path, serialized_json).with_context(|| {
            format!(
                "failed to write temp state {}",
                temporary_state_path.display()
            )
        })?;
        fs::rename(&temporary_state_path, state_file_path).with_context(|| {
            format!(
                "failed to atomically replace {}",
                state_file_path.display()
            )
        })?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;


    #[test]
    fn load_missing_returns_default() {
        let missing_state_path = std::env::temp_dir()
            .join(format!("archdevel-state-missing-{}.json", std::process::id()));
        let _ = fs::remove_file(&missing_state_path);
        let loaded_state =
            State::load(&missing_state_path).expect("missing state should return default");
        assert!(loaded_state.managed_users.is_empty());
        assert!(loaded_state.managed_files.is_empty());
        assert!(loaded_state.managed_services.is_empty());
        assert!(loaded_state.managed_packages.is_empty());
    }


    #[test]
    fn save_and_load_roundtrip_with_custom_extension() {
        assert_eq!(
            temp_state_path(Path::new("/var/lib/archdevel/state.json")),
            PathBuf::from("/var/lib/archdevel/state.json.tmp")
        );
        assert_eq!(
            temp_state_path(Path::new("/tmp/custom.state")),
            PathBuf::from("/tmp/custom.state.tmp")
        );
        assert_eq!(
            temp_state_path(Path::new("/tmp/statefile")),
            PathBuf::from("/tmp/statefile.tmp")
        );

        let temporary_directory = std::env::temp_dir().join(format!(
            "archdevel-state-roundtrip-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temporary_directory);
        let custom_state_path = temporary_directory.join("custom.state");

        let mut initial_state = State {
            managed_users: vec!["admin".to_string()],
            managed_files: vec!["/etc/pacman.conf".to_string()],
            managed_services: vec!["system:sshd.service".to_string()],
            managed_packages: BTreeMap::new(),
        };
        initial_state
            .managed_packages
            .insert("pacman".to_string(), vec!["git".to_string()]);

        initial_state
            .save(&custom_state_path)
            .expect("state save should succeed");
        assert!(custom_state_path.exists());
        assert!(!temp_state_path(&custom_state_path).exists());

        let reloaded_state =
            State::load(&custom_state_path).expect("state load should succeed");
        assert_eq!(reloaded_state.managed_users, vec!["admin"]);
        assert_eq!(reloaded_state.managed_files, vec!["/etc/pacman.conf"]);
        assert_eq!(
            reloaded_state.managed_services,
            vec!["system:sshd.service"]
        );
        assert_eq!(
            reloaded_state.managed_packages.get("pacman"),
            Some(&vec!["git".to_string()])
        );

        let _ = fs::remove_dir_all(&temporary_directory);
    }
}
