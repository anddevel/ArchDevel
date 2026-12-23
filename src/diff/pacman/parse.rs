use std::collections::BTreeMap;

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
