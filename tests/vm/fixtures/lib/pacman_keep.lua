-- Returns a list of currently explicitly-installed pacman packages,
-- optionally excluding package names listed as keys in `exclude`.
-- Safe to call on non-Arch hosts or when pacman is absent (returns {}).
return function(exclude_map)
    local excluded_packages = exclude_map or {}
    local installed_packages = {}
    local exec_result = core.exec({ "pacman", "-Qqe" }, { capture = true })
    if exec_result == nil or exec_result.code ~= 0 then
        return installed_packages
    end
    for output_line in string.gmatch((exec_result.stdout or "") .. "\n", "(.-)\n") do
        local package_name = string.match(output_line, "^%s*(.-)%s*$")
        if package_name ~= nil and package_name ~= "" and not excluded_packages[package_name] then
            table.insert(installed_packages, package_name)
        end
    end
    return installed_packages
end
