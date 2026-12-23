use std::collections::{BTreeMap, BTreeSet, VecDeque};

use crate::config::SystemConfig;
use crate::diff::pacman::parse::{strip_version_constraint, PacmanPackageInfo};

pub(super) struct PacmanDbIndex<'a> {
    pub(super) groups: BTreeMap<&'a str, BTreeSet<&'a str>>,
    exact_provides: BTreeMap<&'a str, BTreeSet<&'a str>>,
    base_provides: BTreeMap<&'a str, BTreeSet<&'a str>>,
}

impl<'a> PacmanDbIndex<'a> {
    pub(super) fn build(database: &'a BTreeMap<String, PacmanPackageInfo>) -> Self {
        let mut groups: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();
        let mut exact_provides: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();
        let mut base_provides: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();
        for package_info in database.values() {
            let package_name = package_info.name.as_str();
            for group_name in &package_info.groups {
                groups.entry(group_name.as_str()).or_default().insert(package_name);
            }
            for provide_token in &package_info.provides {
                exact_provides.entry(provide_token.as_str()).or_default().insert(package_name);
                base_provides.entry(strip_version_constraint(provide_token)).or_default().insert(package_name);
            }
        }
        Self { groups, exact_provides, base_provides }
    }


    pub(super) fn providers_for(&self, token: &str) -> Option<&BTreeSet<&'a str>> {
        if token.contains('=') {
            if let Some(exact_matches) = self.exact_provides.get(token) {
                if !exact_matches.is_empty() {
                    return Some(exact_matches);
                }
            }
        }
        self.base_provides.get(strip_version_constraint(token))
    }
}


fn pick_provider_for_declared(
    token: &str,
    local_index: &PacmanDbIndex<'_>,
    declared_concrete: &BTreeSet<String>,
    is_explicit: impl Fn(&str) -> bool,
) -> Option<String> {
    let providers = local_index.providers_for(token)?;
    providers
        .iter()
        .find(|&&provider| declared_concrete.contains(provider))
        .or_else(|| providers.iter().find(|&&provider| is_explicit(provider)))
        .or_else(|| providers.iter().next())
        .map(|&name| name.to_string())
}


pub(super) fn seed_declared_concrete(
    system_config: &SystemConfig,
    local_database: &BTreeMap<String, PacmanPackageInfo>,
) -> BTreeSet<String> {
    let mut declared_concrete = BTreeSet::new();
    let mut add_if_local = |entry: &str| {
        let base_name = strip_version_constraint(entry);
        if local_database.contains_key(base_name) {
            declared_concrete.insert(base_name.to_string());
        }
    };
    for entry in &system_config.packages.pacman {
        add_if_local(entry);
    }
    for (backend_name, package_list) in &system_config.packages.extra {
        if system_config.backends.get(backend_name).is_some_and(|backend| backend.uses_pacman_db) {
            for entry in package_list {
                add_if_local(entry);
            }
        }
    }
    declared_concrete
}


pub(super) fn resolve_declared_entry(
    entry: &str,
    local_database: &BTreeMap<String, PacmanPackageInfo>,
    local_index: &PacmanDbIndex<'_>,
    declared_concrete: &mut BTreeSet<String>,
    is_explicit: impl Fn(&str) -> bool,
) -> bool {
    let base_name = strip_version_constraint(entry);
    if local_database.contains_key(base_name) {
        declared_concrete.insert(base_name.to_string());
        return true;
    }
    if let Some(local_members) = local_index.groups.get(base_name) {
        declared_concrete.extend(local_members.iter().map(|&member| member.to_string()));
        return true;
    }
    if let Some(provider_name) = pick_provider_for_declared(entry, local_index, declared_concrete, &is_explicit) {
        declared_concrete.insert(provider_name);
        return true;
    }
    false
}


/// Compute installed concrete packages required (directly or transitively) by `declared_concrete`
/// using only the local pacman DB (`pacman -Qi`).
pub fn compute_required_installed(
    local_database: &BTreeMap<String, PacmanPackageInfo>,
    declared_concrete: &BTreeSet<String>,
) -> BTreeSet<String> {
    let local_index = PacmanDbIndex::build(local_database);
    let mut required_installed = declared_concrete.clone();
    let mut pending_queue: VecDeque<String> = declared_concrete.iter().cloned().collect();

    while let Some(local_package_name) = pending_queue.pop_front() {
        let Some(package_info) = local_database.get(&local_package_name) else {
            continue;
        };
        for raw_dependency in &package_info.depends {
            let dependency_base = strip_version_constraint(raw_dependency);
            if local_database.contains_key(dependency_base) {
                if required_installed.insert(dependency_base.to_string()) {
                    pending_queue.push_back(dependency_base.to_string());
                }
                continue;
            }
            let Some(providers) = local_index.providers_for(raw_dependency) else {
                continue;
            };
            if providers.iter().any(|&provider| required_installed.contains(provider)) {
                continue;
            }
            // Prefer an existing --asdeps provider so unwanted explicit alternatives can still be removed.
            if let Some(&picked_provider) = providers
                .iter()
                .find(|&&provider| !snapshot_is_explicit(local_database, provider))
                .or_else(|| providers.iter().next())
            {
                if required_installed.insert(picked_provider.to_string()) {
                    pending_queue.push_back(picked_provider.to_string());
                }
            }
        }
    }
    required_installed
}


pub(super) fn snapshot_is_explicit(
    local_database: &BTreeMap<String, PacmanPackageInfo>,
    package_name: &str,
) -> bool {
    local_database.get(package_name).is_some_and(|info| info.explicit)
}


/// Compute installed packages required by the declared config from a freshly probed local DB.
pub fn compute_live_required_installed(
    system_config: &SystemConfig,
    local_database: &BTreeMap<String, PacmanPackageInfo>,
) -> BTreeSet<String> {
    let local_index = PacmanDbIndex::build(local_database);
    let is_explicit = |name: &str| snapshot_is_explicit(local_database, name);
    let mut declared_concrete = seed_declared_concrete(system_config, local_database);
    for entry in &system_config.packages.pacman {
        resolve_declared_entry(entry, local_database, &local_index, &mut declared_concrete, is_explicit);
    }
    for (backend_name, package_list) in &system_config.packages.extra {
        if system_config.backends.get(backend_name).is_some_and(|backend| backend.uses_pacman_db) {
            for entry in package_list {
                resolve_declared_entry(entry, local_database, &local_index, &mut declared_concrete, is_explicit);
            }
        }
    }
    compute_required_installed(local_database, &declared_concrete)
}
