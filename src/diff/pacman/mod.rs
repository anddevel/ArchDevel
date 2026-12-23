mod parse;
mod resolve;
#[cfg(test)]
mod tests;

pub use parse::{parse_pacman_info, strip_version_constraint, PacmanPackageInfo};
pub use resolve::compute_live_required_installed;

use std::collections::{BTreeMap, BTreeSet};

use crate::config::{ReconcileMode, SystemConfig};
use crate::diff::{DiffPlan, SystemSnapshot};
use resolve::{
    compute_required_installed, resolve_declared_entry, seed_declared_concrete,
    snapshot_is_explicit, PacmanDbIndex,
};


pub fn plan_packages(
    system_config: &SystemConfig,
    system_snapshot: &SystemSnapshot,
    diff_plan: &mut DiffPlan,
) {
    let local_db = &system_snapshot.pacman_local_db;
    let local_index = PacmanDbIndex::build(local_db);
    let is_explicit = |name: &str| snapshot_is_explicit(local_db, name);

    // Pass 1: Seed exact concrete installed matches across native pacman and `uses_pacman_db`
    // backends before resolving virtual providers so concrete declarations win over ambiguity.
    let mut declared_concrete = seed_declared_concrete(system_config, local_db);

    // Pass 2: Resolve native pacman entries (concrete names, local groups, and virtual provides).
    let mut seen_pacman_installs: BTreeSet<&str> = BTreeSet::new();
    for entry in &system_config.packages.pacman {
        let satisfied = resolve_declared_entry(
            entry,
            local_db,
            &local_index,
            &mut declared_concrete,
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
                    local_db,
                    &local_index,
                    &mut declared_concrete,
                    is_explicit,
                );
                if !satisfied && seen_installs.insert(entry.as_str()) {
                    packages_to_install.push(entry.clone());
                }
            } else {
                if backend_uses_pacman_db {
                    resolve_declared_entry(
                        entry,
                        local_db,
                        &local_index,
                        &mut declared_concrete,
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

    // Pass 4: Compute full transitive dependency closure of all declared pacman-DB packages.
    let required_installed = compute_required_installed(local_db, &declared_concrete);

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
    let mut pacman_remove_set: BTreeSet<String> = BTreeSet::new();
    for info in local_db.values() {
        if !info.explicit {
            continue;
        }
        let explicit_pkg = info.name.as_str();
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
        for info in local_db.values() {
            if required_installed.contains(&info.name) || all_removed.contains(&info.name) {
                continue;
            }
            let dependency_broken_by_removal = info.depends.iter().any(|dep_raw| {
                let dep_base = strip_version_constraint(dep_raw);
                let mut found_any_satisfier = false;
                let mut any_remaining_satisfier = false;

                if local_db.contains_key(dep_base) {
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
