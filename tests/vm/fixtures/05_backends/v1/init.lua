local LUA_BACKEND_DATABASE = "/var/tmp/adtest-lua.db"

local function read_lua_backend_packages()
    local existing_content = core.read(LUA_BACKEND_DATABASE)
    if existing_content == nil then
        return {}
    end
    local package_list = {}
    for line_text in string.gmatch(existing_content .. "\n", "(.-)\n") do
        local package_name = string.match(line_text, "^%s*(.-)%s*$")
        if package_name ~= nil and package_name ~= "" then
            table.insert(package_list, package_name)
        end
    end
    return package_list
end

local function write_lua_backend_packages(package_list)
    local payload_text = (#package_list > 0) and (table.concat(package_list, "\n") .. "\n") or ""
    assert(core.write_atomic(LUA_BACKEND_DATABASE, payload_text))
end

return {
    mode = "additive",
    users = {
        {
            name = "adtest1",
            groups = { "wheel" },
            shell = "/bin/bash",
            create_home = true,
        },
    },
    backends = {
        mockroot = {
            list_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "list" },
            install_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "install", "{pkg}" },
            remove_cmd = { "/usr/local/bin/adtest-mock-pkg", "/var/tmp/adtest-root.db", "remove", "{pkg}" },
            as_user = false,
        },
        mockuser = {
            list_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "list" },
            install_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "install", "{pkg}" },
            remove_cmd = { "/usr/local/bin/adtest-mock-user-pkg", "remove", "{pkg}" },
            as_user = true,
        },
        mocklua = {
            list = function()
                return read_lua_backend_packages()
            end,
            install = function(package_names, context)
                local current_set = {}
                local ordered_packages = read_lua_backend_packages()
                for index = 1, #ordered_packages do
                    current_set[ordered_packages[index]] = true
                end
                for index = 1, #package_names do
                    local package_name = package_names[index]
                    if not current_set[package_name] then
                        current_set[package_name] = true
                        table.insert(ordered_packages, package_name)
                    end
                end
                if context.flags.offline then
                    assert(core.write_atomic("/var/tmp/adtest-lua-offline.marker", "offline=true\n"))
                end
                write_lua_backend_packages(ordered_packages)
                return true
            end,
            remove = function(package_names)
                local drop_set = {}
                for index = 1, #package_names do
                    drop_set[package_names[index]] = true
                end
                local kept_packages = {}
                local current_packages = read_lua_backend_packages()
                for index = 1, #current_packages do
                    local package_name = current_packages[index]
                    if not drop_set[package_name] then
                        table.insert(kept_packages, package_name)
                    end
                end
                write_lua_backend_packages(kept_packages)
                return true
            end,
            as_user = false,
        },
    },
    packages = {
        extra = {
            mockroot = { "alpha", "beta" },
            mockuser = { "u-one" },
            mocklua = { "lua-one", "lua-two" },
        },
    },
}
