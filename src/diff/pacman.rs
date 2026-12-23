use std::collections::{BTreeMap, BTreeSet, VecDeque};

use crate::config::{ReconcileMode, SystemConfig};
use crate::diff::{DiffPlan, SystemSnapshot};

const PACMAN_NONE_VALUE: &str = "None";
const EXPLICIT_INSTALL_REASON_PREFIX: &str = "Explicitly installed";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PacmanPackageInfo {
    pub name: String,
    pub explicit: bool,
    pub groups: Vec<String>,
    pub provides: Vec<String>,
    pub depends: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ActiveInfoField {
    None,
    Groups,
    Provides,
    Depends,
}


/// Strip pacman version constraints (`=`, `>=`, `<=`, `>`, `<`) from a package,
/// dependency, or provides token (e.g. `glibc>=2.39` -> `glibc`, `libcurl.so=4-64` -> `libcurl.so`).
pub fn strip_version_constraint(token: &str) -> &str {
    token.split(['=', '<', '>']).next().unwrap_or(token)
}


fn push_space_separated_tokens(target: &mut Vec<String>, raw_value: &str) {
    for token in raw_value.split_whitespace() {
        if !token.is_empty() && token != PACMAN_NONE_VALUE {
            target.push(token.to_string());
        }
    }
}


/// Parse `LC_ALL=C pacman -Qi` or `LC_ALL=C pacman -Si` output into a map keyed by package name.
/// When duplicate package names appear (e.g. across multiple sync repos in `pacman -Si`),
/// the first occurrence wins to match pacman's repository priority order.
pub fn parse_pacman_info(raw_output: &str) -> BTreeMap<String, PacmanPackageInfo> {
    let mut packages = BTreeMap::new();
    let mut current = PacmanPackageInfo::default();
    let mut active_field = ActiveInfoField::None;

    let flush_current =
        |current: &mut PacmanPackageInfo, packages: &mut BTreeMap<String, PacmanPackageInfo>| {
            if !current.name.is_empty() {
                let completed = std::mem::take(current);
                packages.entry(completed.name.clone()).or_insert(completed);
            }
        };

    for line in raw_output.lines() {
        if line.trim().is_empty() {
            flush_current(&mut current, &mut packages);
            active_field = ActiveInfoField::None;
            continue;
        }

        if line.starts_with(' ') || line.starts_with('\t') {
            match active_field {
                ActiveInfoField::Groups => push_space_separated_tokens(&mut current.groups, line),
                ActiveInfoField::Provides => {
                    push_space_separated_tokens(&mut current.provides, line)
                }
                ActiveInfoField::Depends => push_space_separated_tokens(&mut current.depends, line),
                ActiveInfoField::None => {}
            }
            continue;
        }

        let Some((raw_key, raw_value)) = line.split_once(':') else {
            active_field = ActiveInfoField::None;
            continue;
        };

        let key = raw_key.trim();
        let value = raw_value.trim();

        match key {
            "Name" => {
                if !current.name.is_empty() {
                    flush_current(&mut current, &mut packages);
                }
                current.name = value.to_string();
                active_field = ActiveInfoField::None;
            }
            "Groups" => {
                push_space_separated_tokens(&mut current.groups, value);
                active_field = ActiveInfoField::Groups;
            }
            "Provides" => {
                push_space_separated_tokens(&mut current.provides, value);
                active_field = ActiveInfoField::Provides;
            }
            "Depends On" => {
                push_space_separated_tokens(&mut current.depends, value);
                active_field = ActiveInfoField::Depends;
            }
            "Install Reason" => {
                current.explicit = value.starts_with(EXPLICIT_INSTALL_REASON_PREFIX);
                active_field = ActiveInfoField::None;
            }
            _ => {
                active_field = ActiveInfoField::None;
            }
        }
    }

    flush_current(&mut current, &mut packages);
    packages
}

struct PacmanDbIndex<'a> {
    groups: BTreeMap<&'a str, BTreeSet<&'a str>>,
    exact_provides: BTreeMap<&'a str, BTreeSet<&'a str>>,
    base_provides: BTreeMap<&'a str, BTreeSet<&'a str>>,
}

impl<'a> PacmanDbIndex<'a> {
    fn build(db: &'a BTreeMap<String, PacmanPackageInfo>) -> Self {
        let mut groups: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();
        let mut exact_provides: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();
        let mut base_provides: BTreeMap<&'a str, BTreeSet<&'a str>> = BTreeMap::new();

        for info in db.values() {
            let pkg_name = info.name.as_str();
            for group_name in &info.groups {
                groups
                    .entry(group_name.as_str())
                    .or_default()
                    .insert(pkg_name);
            }
            for provide_token in &info.provides {
                exact_provides
                    .entry(provide_token.as_str())
                    .or_default()
                    .insert(pkg_name);
                let base_name = strip_version_constraint(provide_token);
                base_provides.entry(base_name).or_default().insert(pkg_name);
            }
        }

        Self {
            groups,
            exact_provides,
            base_provides,
        }
    }


    fn providers_for(&self, token: &str) -> Option<&BTreeSet<&'a str>> {
        if token.contains('=') {
            if let Some(exact) = self.exact_provides.get(token) {
                if !exact.is_empty() {
                    return Some(exact);
                }
            }
        }
        let base_name = strip_version_constraint(token);
        self.base_provides.get(base_name)
    }
}


fn pick_provider_for_declared(
    token: &str,
    local_index: &PacmanDbIndex<'_>,
    declared_concrete: &BTreeSet<String>,
    is_explicit: impl Fn(&str) -> bool,
) -> Option<String> {
    let providers = local_index.providers_for(token)?;
    if providers.is_empty() {
        return None;
    }

    // If any installed provider is already declared directly, reuse it without locking extra packages.
    if let Some(existing) = providers
        .iter()
        .find(|&&provider| declared_concrete.contains(provider))
    {
        return Some((*existing).to_string());
    }

    // Otherwise prefer an already-explicit installed provider, breaking ties deterministically.
    if let Some(explicit_provider) = providers.iter().find(|&&provider| is_explicit(provider)) {
        return Some((*explicit_provider).to_string());
    }

    providers.iter().next().map(|&name| name.to_string())
}


fn resolve_declared_entry(
    entry: &str,
    all_local_names: &BTreeSet<&str>,
    local_index: &PacmanDbIndex<'_>,
    sync_index: &PacmanDbIndex<'_>,
    declared_concrete: &mut BTreeSet<String>,
    planned_sync_roots: &mut BTreeSet<String>,
    is_explicit: impl Fn(&str) -> bool,
) -> bool {
    let base_name = strip_version_constraint(entry);
    if all_local_names.contains(base_name) {
        declared_concrete.insert(base_name.to_string());
        return true;
    }

    let in_sync_groups = sync_index.groups.contains_key(base_name);
    let in_local_groups = local_index.groups.contains_key(base_name);
    if in_sync_groups || in_local_groups {
        if let Some(local_members) = local_index.groups.get(base_name) {
            for &member in local_members {
                declared_concrete.insert(member.to_string());
            }
        }
        let mut has_missing_member = false;
        if let Some(sync_members) = sync_index.groups.get(base_name) {
            for &member in sync_members {
                if all_local_names.contains(member) {
                    declared_concrete.insert(member.to_string());
                } else if let Some(provider) =
                    pick_provider_for_declared(member, local_index, declared_concrete, &is_explicit)
                {
                    declared_concrete.insert(provider);
                } else {
                    has_missing_member = true;
                    planned_sync_roots.insert(member.to_string());
                }
            }
        }
        return !has_missing_member;
    }

    if let Some(provider) =
        pick_provider_for_declared(entry, local_index, declared_concrete, &is_explicit)
    {
        declared_concrete.insert(provider);
        return true;
    }

    planned_sync_roots.insert(entry.to_string());
    false
}


/// Compute the full set of installed concrete packages required (directly or transitively)
/// by `declared_concrete` and `planned_sync_roots`.
pub fn compute_required_installed(
    system_snapshot: &SystemSnapshot,
    declared_concrete: &BTreeSet<String>,
    planned_sync_roots: &BTreeSet<String>,
) -> BTreeSet<String> {
    let all_local_names = collect_all_local_names(system_snapshot);
    let local_index = PacmanDbIndex::build(&system_snapshot.pacman_local_db);
    let sync_index = PacmanDbIndex::build(&system_snapshot.pacman_sync_db);
    let is_explicit = |name: &str| snapshot_is_explicit(system_snapshot, name);

    let mut required_installed: BTreeSet<String> = declared_concrete.clone();
    let mut queue_local: VecDeque<String> = declared_concrete.iter().cloned().collect();
    let mut queue_sync: VecDeque<String> = VecDeque::new();
    let mut visited_sync: BTreeSet<String> = BTreeSet::new();
    let mut deferred_ambiguous_deps: Vec<String> = Vec::new();

    for root in planned_sync_roots {
        let base_name = strip_version_constraint(root);
        if system_snapshot.pacman_sync_db.contains_key(base_name) {
            queue_sync.push_back(base_name.to_string());
        } else if let Some(group_members) = sync_index.groups.get(base_name) {
            for &member in group_members {
                queue_sync.push_back(member.to_string());
            }
        } else if let Some(sync_providers) = sync_index.providers_for(root) {
            if let Some(&first_provider) = sync_providers.iter().next() {
                queue_sync.push_back(first_provider.to_string());
            }
        }
    }

    loop {
        while let Some(local_pkg) = queue_local.pop_front() {
            let Some(info) = system_snapshot.pacman_local_db.get(&local_pkg) else {
                continue;
            };
            for dep_raw in &info.depends {
                let dep_base = strip_version_constraint(dep_raw);
                if all_local_names.contains(dep_base) {
                    if required_installed.insert(dep_base.to_string()) {
                        queue_local.push_back(dep_base.to_string());
                    }
                    continue;
                }
                if let Some(providers) = local_index.providers_for(dep_raw) {
                    if providers.iter().any(|&p| required_installed.contains(p)) {
                        continue;
                    }
                    if providers.len() == 1 {
                        let only_provider = *providers.iter().next().unwrap();
                        if required_installed.insert(only_provider.to_string()) {
                            queue_local.push_back(only_provider.to_string());
                        }
                    } else if providers.len() > 1 {
                        deferred_ambiguous_deps.push(dep_raw.clone());
                    }
                }
            }
        }

        while let Some(sync_pkg) = queue_sync.pop_front() {
            if !visited_sync.insert(sync_pkg.clone()) {
                continue;
            }
            let Some(info) = system_snapshot.pacman_sync_db.get(&sync_pkg) else {
                continue;
            };
            for dep_raw in &info.depends {
                let dep_base = strip_version_constraint(dep_raw);
                if all_local_names.contains(dep_base) {
                    if required_installed.insert(dep_base.to_string()) {
                        queue_local.push_back(dep_base.to_string());
                    }
                    continue;
                }
                if let Some(local_providers) = local_index.providers_for(dep_raw) {
                    if local_providers
                        .iter()
                        .any(|&p| required_installed.contains(p))
                    {
                        continue;
                    }
                    if local_providers.len() == 1 {
                        let only_provider = *local_providers.iter().next().unwrap();
                        if required_installed.insert(only_provider.to_string()) {
                            queue_local.push_back(only_provider.to_string());
                        }
                        continue;
                    } else if local_providers.len() > 1 {
                        deferred_ambiguous_deps.push(dep_raw.clone());
                        continue;
                    }
                }

                // Not installed locally: follow transitively in the sync DB so already-installed
                // indirect dependencies of newly installed packages are protected too.
                if system_snapshot.pacman_sync_db.contains_key(dep_base) {
                    if !visited_sync.contains(dep_base) {
                        queue_sync.push_back(dep_base.to_string());
                    }
                } else if let Some(sync_providers) = sync_index.providers_for(dep_raw) {
                    if let Some(&first_provider) = sync_providers.iter().next() {
                        if !visited_sync.contains(first_provider) {
                            queue_sync.push_back(first_provider.to_string());
                        }
                    }
                }
            }
        }

        if !queue_local.is_empty() || !queue_sync.is_empty() {
            continue;
        }

        // Resolve one remaining ambiguous virtual dependency (if any are still unsatisfied).
        let mut chosen_provider: Option<String> = None;
        let mut remaining_deferred = Vec::new();
        for dep_raw in deferred_ambiguous_deps.drain(..) {
            let Some(providers) = local_index.providers_for(&dep_raw) else {
                continue;
            };
            if providers.iter().any(|&p| required_installed.contains(p)) {
                continue;
            }
            if chosen_provider.is_none() {
                // Prefer an existing --asdeps provider over an explicit undeclared package so
                // unwanted explicit alternatives can still be removed cleanly.
                let picked = providers
                    .iter()
                    .find(|&&p| !is_explicit(p))
                    .or_else(|| providers.iter().next())
                    .copied();
                if let Some(p) = picked {
                    chosen_provider = Some(p.to_string());
                    continue;
                }
            }
            remaining_deferred.push(dep_raw);
        }
        deferred_ambiguous_deps = remaining_deferred;

        if let Some(provider) = chosen_provider {
            if required_installed.insert(provider.clone()) {
                queue_local.push_back(provider);
            }
        } else {
            break;
        }
    }

    required_installed
}


fn collect_all_local_names(system_snapshot: &SystemSnapshot) -> BTreeSet<&str> {
    let mut names = BTreeSet::new();
    for name in system_snapshot.pacman_local_db.keys() {
        names.insert(name.as_str());
    }
    for name in &system_snapshot.pacman_installed {
        names.insert(name.as_str());
    }
    for name in &system_snapshot.pacman_explicit {
        names.insert(name.as_str());
    }
    names
}


fn snapshot_is_explicit(system_snapshot: &SystemSnapshot, package_name: &str) -> bool {
    system_snapshot.pacman_explicit.contains(package_name)
        || system_snapshot
            .pacman_local_db
            .get(package_name)
            .is_some_and(|info| info.explicit)
}


/// Compute the full set of installed packages required by the declared config using only a
/// freshly probed local DB (used as a post-install safeguard before strict-mode removals).
pub fn compute_live_required_installed(
    system_config: &SystemConfig,
    local_db: &BTreeMap<String, PacmanPackageInfo>,
) -> BTreeSet<String> {
    let mut snapshot = SystemSnapshot {
        pacman_local_db: local_db.clone(),
        ..Default::default()
    };
    for info in local_db.values() {
        snapshot.pacman_installed.insert(info.name.clone());
        if info.explicit {
            snapshot.pacman_explicit.insert(info.name.clone());
        }
    }

    let all_local_names = collect_all_local_names(&snapshot);
    let local_index = PacmanDbIndex::build(&snapshot.pacman_local_db);
    let empty_sync = BTreeMap::new();
    let sync_index = PacmanDbIndex::build(&empty_sync);
    let is_explicit = |name: &str| snapshot_is_explicit(&snapshot, name);

    let mut declared_concrete = BTreeSet::new();
    let mut planned_sync_roots = BTreeSet::new();

    for entry in &system_config.packages.pacman {
        let base_name = strip_version_constraint(entry);
        if all_local_names.contains(base_name) {
            declared_concrete.insert(base_name.to_string());
        }
    }
    for (backend_name, desired_package_list) in &system_config.packages.extra {
        if system_config
            .backends
            .get(backend_name)
            .is_some_and(|backend| backend.uses_pacman_db)
        {
            for entry in desired_package_list {
                let base_name = strip_version_constraint(entry);
                if all_local_names.contains(base_name) {
                    declared_concrete.insert(base_name.to_string());
                }
            }
        }
    }

    for entry in &system_config.packages.pacman {
        resolve_declared_entry(
            entry,
            &all_local_names,
            &local_index,
            &sync_index,
            &mut declared_concrete,
            &mut planned_sync_roots,
            is_explicit,
        );
    }
    for (backend_name, desired_package_list) in &system_config.packages.extra {
        if system_config
            .backends
            .get(backend_name)
            .is_some_and(|backend| backend.uses_pacman_db)
        {
            for entry in desired_package_list {
                resolve_declared_entry(
                    entry,
                    &all_local_names,
                    &local_index,
                    &sync_index,
                    &mut declared_concrete,
                    &mut planned_sync_roots,
                    is_explicit,
                );
            }
        }
    }

    compute_required_installed(&snapshot, &declared_concrete, &planned_sync_roots)
}


pub fn plan_packages(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    let all_local_names = collect_all_local_names(system_snapshot);
    let local_index = PacmanDbIndex::build(&system_snapshot.pacman_local_db);
    let sync_index = PacmanDbIndex::build(&system_snapshot.pacman_sync_db);
    let is_explicit = |name: &str| snapshot_is_explicit(system_snapshot, name);

    // Pass 1: Seed exact concrete installed matches across native pacman and `uses_pacman_db`
    // backends before resolving virtual providers so concrete declarations win over ambiguity.
    let mut declared_concrete: BTreeSet<String> = BTreeSet::new();
    for entry in &system_config.packages.pacman {
        let base_name = strip_version_constraint(entry);
        if all_local_names.contains(base_name) {
            declared_concrete.insert(base_name.to_string());
        }
    }
    for (backend_name, desired_package_list) in &system_config.packages.extra {
        if system_config
            .backends
            .get(backend_name)
            .is_some_and(|backend| backend.uses_pacman_db)
        {
            for entry in desired_package_list {
                let base_name = strip_version_constraint(entry);
                if all_local_names.contains(base_name) {
                    declared_concrete.insert(base_name.to_string());
                }
            }
        }
    }

    // Pass 2: Resolve native pacman entries (concrete names, groups, and virtual provides).
    let mut planned_sync_roots: BTreeSet<String> = BTreeSet::new();
    let mut seen_pacman_installs: BTreeSet<&str> = BTreeSet::new();
    for entry in &system_config.packages.pacman {
        let satisfied = resolve_declared_entry(
            entry,
            &all_local_names,
            &local_index,
            &sync_index,
            &mut declared_concrete,
            &mut planned_sync_roots,
            is_explicit,
        );
        if !satisfied && seen_pacman_installs.insert(entry.as_str()) {
            diff_plan.pacman_install.push(entry.clone());
        }
    }

    // Pass 3: Resolve extra backend installs (and collect declared pacman-DB targets from
    // `uses_pacman_db` backends before computing the dependency closure).
    let mut desired_by_backend: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
    for (backend_name, desired_package_list) in &system_config.packages.extra {
        let backend_specification = system_config.backends.get(backend_name);
        let backend_uses_pacman_db =
            backend_specification.is_some_and(|backend| backend.uses_pacman_db);
        let uses_pacman_db_directly = backend_specification
            .is_some_and(|backend| backend.uses_pacman_db && backend.list_cmd.is_empty());
        let installed_package_set = system_snapshot.backend_packages.get(backend_name);

        let mut desired_package_set = BTreeSet::new();
        let mut packages_to_install = Vec::new();
        let mut seen_installs = BTreeSet::new();

        for entry in desired_package_list {
            desired_package_set.insert(entry.as_str());
            if uses_pacman_db_directly {
                let satisfied = resolve_declared_entry(
                    entry,
                    &all_local_names,
                    &local_index,
                    &sync_index,
                    &mut declared_concrete,
                    &mut planned_sync_roots,
                    is_explicit,
                );
                if !satisfied && seen_installs.insert(entry.as_str()) {
                    packages_to_install.push(entry.clone());
                }
            } else {
                if backend_uses_pacman_db {
                    resolve_declared_entry(
                        entry,
                        &all_local_names,
                        &local_index,
                        &sync_index,
                        &mut declared_concrete,
                        &mut planned_sync_roots,
                        is_explicit,
                    );
                }
                let already_installed = installed_package_set
                    .is_some_and(|package_set| package_set.contains(entry));
                if !already_installed && seen_installs.insert(entry.as_str()) {
                    packages_to_install.push(entry.clone());
                }
            }
        }

        if !packages_to_install.is_empty() {
            diff_plan
                .extra_install
                .insert(backend_name.clone(), packages_to_install);
        }
        desired_by_backend.insert(backend_name.as_str(), desired_package_set);
    }

    if system_config.mode != ReconcileMode::Strict {
        return;
    }

    // Pass 4: Compute full transitive dependency closure of all declared/planned pacman-DB packages.
    let required_installed =
        compute_required_installed(system_snapshot, &declared_concrete, &planned_sync_roots);

    // Pass 5: Strict removals for custom backends (skipping packages required by declared pacman
    // packages when the backend shares the pacman DB).
    let mut extra_removed_pacman_db_packages: BTreeSet<String> = BTreeSet::new();
    for (backend_name, desired_package_set) in &desired_by_backend {
        let Some(backend_specification) = system_config.backends.get(*backend_name) else {
            continue;
        };
        if backend_specification.remove_cmd.is_empty() {
            continue;
        }
        let Some(installed_set) = system_snapshot.backend_packages.get(*backend_name) else {
            continue;
        };

        let mut packages_to_remove = Vec::new();
        for installed_package_name in installed_set {
            if desired_package_set.contains(installed_package_name.as_str()) {
                continue;
            }
            if backend_specification.uses_pacman_db
                && required_installed.contains(installed_package_name)
            {
                continue;
            }
            if backend_specification.uses_pacman_db {
                extra_removed_pacman_db_packages.insert(installed_package_name.clone());
            }
            packages_to_remove.push(installed_package_name.clone());
        }
        if !packages_to_remove.is_empty() {
            diff_plan
                .extra_remove
                .insert((*backend_name).to_string(), packages_to_remove);
        }
    }

    // Pass 6: Strict-mode install-reason reconciliation and package removal.
    // 6a. Promote declared packages that are currently installed only as `--asdeps` so
    //     `pacman -Rns` on other packages cannot cascade-remove them.
    for declared_pkg in &declared_concrete {
        if !is_explicit(declared_pkg) {
            diff_plan.pacman_mark_explicit.push(declared_pkg.clone());
        }
    }

    // 6b. Classify every explicitly installed package:
    //     - declared directly (or matched group/provider) -> keep explicit
    //     - required transitively by declared packages    -> mark `--asdeps` (do NOT remove!)
    //     - neither declared nor required                 -> remove (unless handled by extra_remove)
    let mut all_explicit: BTreeSet<&str> = BTreeSet::new();
    for pkg in &system_snapshot.pacman_explicit {
        all_explicit.insert(pkg.as_str());
    }
    for info in system_snapshot.pacman_local_db.values() {
        if info.explicit {
            all_explicit.insert(info.name.as_str());
        }
    }

    let mut pacman_remove_set: BTreeSet<String> = BTreeSet::new();
    for explicit_pkg in all_explicit {
        if declared_concrete.contains(explicit_pkg) {
            continue;
        }
        if required_installed.contains(explicit_pkg) {
            diff_plan.pacman_mark_asdeps.push(explicit_pkg.to_string());
        } else if !extra_removed_pacman_db_packages.contains(explicit_pkg) {
            pacman_remove_set.insert(explicit_pkg.to_string());
        }
    }

    // 6c. Include any unreachable `--asdeps` packages (e.g. pre-existing orphans) that depend on
    //     packages being removed, so `pacman -Rns` never fails with a broken-dependency error.
    let mut all_removed: BTreeSet<String> = pacman_remove_set
        .union(&extra_removed_pacman_db_packages)
        .cloned()
        .collect();

    loop {
        let mut newly_added = Vec::new();
        for info in system_snapshot.pacman_local_db.values() {
            if required_installed.contains(&info.name) || all_removed.contains(&info.name) {
                continue;
            }
            let dependency_broken_by_removal = info.depends.iter().any(|dep_raw| {
                let dep_base = strip_version_constraint(dep_raw);
                let mut found_any_satisfier = false;
                let mut any_remaining_satisfier = false;

                if all_local_names.contains(dep_base) {
                    found_any_satisfier = true;
                    if !all_removed.contains(dep_base) {
                        any_remaining_satisfier = true;
                    }
                }
                if let Some(providers) = local_index.providers_for(dep_raw) {
                    for &provider in providers {
                        found_any_satisfier = true;
                        if !all_removed.contains(provider) {
                            any_remaining_satisfier = true;
                        }
                    }
                }

                found_any_satisfier && !any_remaining_satisfier
            });

            if dependency_broken_by_removal {
                newly_added.push(info.name.clone());
            }
        }

        if newly_added.is_empty() {
            break;
        }
        for pkg in newly_added {
            pacman_remove_set.insert(pkg.clone());
            all_removed.insert(pkg);
        }
    }

    diff_plan.pacman_remove = pacman_remove_set.into_iter().collect();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{BackendSpec, PackageSpec};
    use crate::diff::compute_plan;
    use crate::state::State;


    fn pkg(
        name: &str,
        explicit: bool,
        groups: &[&str],
        provides: &[&str],
        depends: &[&str],
    ) -> PacmanPackageInfo {
        PacmanPackageInfo {
            name: name.to_string(),
            explicit,
            groups: groups.iter().map(|s| s.to_string()).collect(),
            provides: provides.iter().map(|s| s.to_string()).collect(),
            depends: depends.iter().map(|s| s.to_string()).collect(),
        }
    }


    fn snapshot_from_local(local_pkgs: Vec<PacmanPackageInfo>) -> SystemSnapshot {
        let mut snapshot = SystemSnapshot::default();
        for info in local_pkgs {
            snapshot.pacman_installed.insert(info.name.clone());
            if info.explicit {
                snapshot.pacman_explicit.insert(info.name.clone());
            }
            snapshot.pacman_local_db.insert(info.name.clone(), info);
        }
        snapshot
    }


    #[test]
    fn parses_pacman_qi_and_si_with_wrapped_lines_and_repo_priority() {
        let raw = "\
Installed From  : extra
Name            : rust
Version         : 1:1.100.1-1
Description     : Systems programming language
                  wrapped description line
Groups          : None
Provides        : cargo  rustfmt
Depends On      : bash  curl
                  libcurl.so=4-64  glibc>=2.39
Optional Deps   : gdb: rust-gdb script [installed]
                  lldb: rust-lldb script
Install Reason  : Installed as a dependency for another package

Repository      : cachyos-v3
Name            : foo
Groups          : mygrp  othergrp
Provides        : virtual-foo=1.0-1
Depends On      : bar

Repository      : extra
Name            : foo
Groups          : ignored-lower-priority
Provides        : ignored
Depends On      : baz
";
        let parsed = parse_pacman_info(raw);
        assert_eq!(parsed.len(), 2);

        let rust = &parsed["rust"];
        assert!(!rust.explicit);
        assert!(rust.groups.is_empty());
        assert_eq!(rust.provides, vec!["cargo", "rustfmt"]);
        assert_eq!(
            rust.depends,
            vec!["bash", "curl", "libcurl.so=4-64", "glibc>=2.39"]
        );

        let foo = &parsed["foo"];
        assert_eq!(foo.groups, vec!["mygrp", "othergrp"]);
        assert_eq!(foo.provides, vec!["virtual-foo=1.0-1"]);
        assert_eq!(foo.depends, vec!["bar"]);
    }


    #[test]
    fn strict_mode_demotes_explicit_dependencies_instead_of_removing_them() {
        let snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &["glibc", "pacman"]),
            pkg("glibc", false, &[], &[], &[]),
            pkg("pacman", false, &[], &[], &["curl"]),
            pkg("git", true, &[], &[], &["curl", "libcurl.so=4-64"]),
            // Explicitly installed, not declared, but transitively required by git and pacman:
            pkg("curl", true, &[], &["libcurl.so=4-64"], &["openssl"]),
            pkg("openssl", true, &[], &[], &["glibc"]),
            // Explicitly installed and NOT required by anything declared:
            pkg("htop", true, &[], &[], &["libnl"]),
            pkg("libnl", true, &[], &[], &["glibc"]),
        ]);

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec!["base".to_string(), "git".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert!(plan.pacman_install.is_empty());
        assert!(plan.pacman_mark_explicit.is_empty());
        assert_eq!(plan.pacman_mark_asdeps, vec!["curl", "openssl"]);
        assert_eq!(plan.pacman_remove, vec!["htop", "libnl"]);
    }


    #[test]
    fn strict_mode_promotes_declared_asdeps_packages_to_explicit() {
        // `fish` is currently installed only as a dependency of `cachyos-fish-config`.
        // Dropping `cachyos-fish-config` while declaring `fish` must mark `fish` explicit
        // so `pacman -Rns cachyos-fish-config` does not cascade-remove `fish`.
        let snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &[]),
            pkg("cachyos-fish-config", true, &[], &[], &["fish"]),
            pkg("fish", false, &[], &[], &[]),
        ]);

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec!["base".to_string(), "fish".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert!(plan.pacman_install.is_empty());
        assert_eq!(plan.pacman_mark_explicit, vec!["fish"]);
        assert!(plan.pacman_mark_asdeps.is_empty());
        assert_eq!(plan.pacman_remove, vec!["cachyos-fish-config"]);
    }


    #[test]
    fn resolves_virtual_provides_and_groups_without_remove_and_readd() {
        let mut snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &[]),
            pkg("rust", false, &[], &["cargo", "rustfmt"], &["curl"]),
            pkg("curl", true, &[], &[], &[]),
            pkg("iptables-nft", true, &[], &["iptables"], &[]),
            pkg("xorg-server", true, &["xorg"], &[], &[]),
            pkg("xorg-xinit", true, &["xorg"], &[], &[]),
        ]);
        snapshot.pacman_sync_db.insert(
            "xorg-server".to_string(),
            pkg("xorg-server", false, &["xorg"], &[], &[]),
        );
        snapshot.pacman_sync_db.insert(
            "xorg-xinit".to_string(),
            pkg("xorg-xinit", false, &["xorg"], &[], &[]),
        );

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec![
                    "base".to_string(),
                    "rust".to_string(),
                    "cargo".to_string(),
                    "iptables".to_string(),
                    "xorg".to_string(),
                ],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert!(plan.pacman_install.is_empty());
        assert_eq!(plan.pacman_mark_explicit, vec!["rust"]);
        assert_eq!(plan.pacman_mark_asdeps, vec!["curl"]);
        assert!(plan.pacman_remove.is_empty());
    }


    #[test]
    fn protects_installed_dependencies_of_newly_planned_sync_installs() {
        // `new-app` is not yet installed; in sync DB it depends on `mid-lib` (uninstalled)
        // which depends on `already-explicit-lib` (already installed explicitly).
        let mut snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &[]),
            pkg("already-explicit-lib", true, &[], &[], &[]),
            pkg("unrelated-pkg", true, &[], &[], &[]),
        ]);
        snapshot.pacman_sync_db.insert(
            "new-app".to_string(),
            pkg("new-app", false, &[], &[], &["mid-lib"]),
        );
        snapshot.pacman_sync_db.insert(
            "mid-lib".to_string(),
            pkg("mid-lib", false, &[], &[], &["already-explicit-lib"]),
        );

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec!["base".to_string(), "new-app".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert_eq!(plan.pacman_install, vec!["new-app"]);
        assert_eq!(plan.pacman_mark_asdeps, vec!["already-explicit-lib"]);
        assert_eq!(plan.pacman_remove, vec!["unrelated-pkg"]);
    }


    #[test]
    fn ambiguous_virtual_dependency_allows_removing_unused_alternative_provider() {
        // `firefox` depends on `ttf-font`. Both `ttf-dejavu` (declared) and `noto-fonts`
        // (explicit, undeclared) provide `ttf-font`. Because `ttf-dejavu` satisfies `ttf-font`,
        // `noto-fonts` should still be cleanly removed in strict mode.
        let snapshot = snapshot_from_local(vec![
            pkg("firefox", true, &[], &[], &["ttf-font"]),
            pkg("ttf-dejavu", true, &[], &["ttf-font"], &[]),
            pkg("noto-fonts", true, &[], &["ttf-font"], &[]),
        ]);

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec!["firefox".to_string(), "ttf-dejavu".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert!(plan.pacman_install.is_empty());
        assert!(plan.pacman_mark_asdeps.is_empty());
        assert_eq!(plan.pacman_remove, vec!["noto-fonts"]);
    }


    #[test]
    fn includes_unreachable_orphan_blocking_removal_of_explicit_package() {
        // `orphan-app` is installed as `--asdeps` (left behind earlier) and depends on
        // `explicit-lib` (explicit, undeclared). Neither is needed by `base`.
        // Removing `explicit-lib` alone would fail pacman dependency checks unless `orphan-app`
        // is also removed.
        let snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &[]),
            pkg("orphan-app", false, &[], &[], &["explicit-lib"]),
            pkg("explicit-lib", true, &[], &[], &[]),
            pkg("unrelated-optdep", false, &[], &[], &[]),
        ]);

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            packages: PackageSpec {
                pacman: vec!["base".to_string()],
                ..Default::default()
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert_eq!(plan.pacman_remove, vec!["explicit-lib", "orphan-app"]);
    }


    #[test]
    fn protects_pacman_dependencies_of_uses_pacman_db_backends() {
        let snapshot = snapshot_from_local(vec![
            pkg("base", true, &[], &[], &[]),
            pkg("aur-app", true, &[], &[], &["gtk3"]),
            pkg("gtk3", true, &[], &[], &[]),
        ]);

        let mut backends = BTreeMap::new();
        backends.insert(
            "aur".to_string(),
            BackendSpec {
                install_cmd: vec!["paru".to_string(), "-S".to_string(), "{pkgs}".to_string()],
                as_user: true,
                uses_pacman_db: true,
                ..Default::default()
            },
        );
        let mut extra = BTreeMap::new();
        extra.insert("aur".to_string(), vec!["aur-app".to_string()]);

        let config = SystemConfig {
            mode: ReconcileMode::Strict,
            backends,
            packages: PackageSpec {
                pacman: vec!["base".to_string()],
                extra,
            },
            ..Default::default()
        };

        let plan = compute_plan(&config, &State::default(), &snapshot);
        assert!(plan.pacman_install.is_empty());
        assert!(plan.extra_install.is_empty());
        assert_eq!(plan.pacman_mark_asdeps, vec!["gtk3"]);
        assert!(plan.pacman_remove.is_empty());
    }
}
