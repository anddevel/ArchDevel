local harness = require("harness")
local merge_module = require("archdevel.merge")

local test_cases = {
    {
        name = "deep clones inputs without mutating originals",
        run = function()
            local base_config = {
                packages = { pacman = { "base" } },
                files = { ["/etc/a"] = { content = "a" } },
            }
            local merged_config = merge_module.merge(base_config, {
                packages = { pacman = { "git" } },
            })
            merged_config.packages.pacman[1] = "modified"
            merged_config.files["/etc/a"].content = "changed"
            harness.assert_equal(base_config.packages.pacman[1], "base")
            harness.assert_equal(base_config.files["/etc/a"].content, "a")
        end,
    },
    {
        name = "callable module syntax matches merge.merge",
        run = function()
            local merged_config = merge_module({ mode = "additive" }, { mode = "strict" })
            harness.assert_equal(merged_config.mode, "strict")
        end,
    },
    {
        name = "deduplicates string arrays preserving order",
        run = function()
            local merged_config = merge_module.merge(
                { packages = { pacman = { "vim", "git", "ripgrep" } } },
                { packages = { pacman = { "git", "fd", "vim", "jq" } } }
            )
            harness.assert_deep_equal(
                merged_config.packages.pacman,
                { "vim", "git", "ripgrep", "fd", "jq" }
            )
        end,
    },
    {
        name = "concatenates non-string arrays",
        run = function()
            local merged_config = merge_module.merge(
                { items = { { id = 1 }, { id = 2 } } },
                { items = { { id = 3 } } }
            )
            harness.assert_deep_equal(merged_config.items, { { id = 1 }, { id = 2 }, { id = 3 } })
        end,
    },
    {
        name = "replaces command argv arrays instead of concatenating",
        run = function()
            local merged_config = merge_module.merge(
                {
                    files = {
                        ["/etc/sudoers.d/10-wheel"] = {
                            content = "a",
                            validate_cmd = { "visudo", "-cf", "{path}" },
                            on_change = { "echo first" },
                        },
                    },
                    backends = {
                        flatpak = {
                            list_cmd = { "flatpak", "list" },
                            install_cmd = { "flatpak", "install", "{pkg}" },
                            remove_cmd = { "flatpak", "remove", "{pkg}" },
                        },
                    },
                },
                {
                    files = {
                        ["/etc/sudoers.d/10-wheel"] = {
                            validate_cmd = { "true" },
                            on_change = { "echo second" },
                        },
                    },
                    backends = {
                        flatpak = {
                            list_cmd = { "flatpak", "list", "--app" },
                            install_cmd = { "flatpak", "install", "-y", "{pkg}" },
                            remove_cmd = { "flatpak", "uninstall", "-y", "{pkg}" },
                        },
                    },
                }
            )
            harness.assert_deep_equal(merged_config.files["/etc/sudoers.d/10-wheel"].validate_cmd, { "true" })
            harness.assert_deep_equal(
                merged_config.files["/etc/sudoers.d/10-wheel"].on_change,
                { "echo first", "echo second" }
            )
            harness.assert_deep_equal(merged_config.backends.flatpak.list_cmd, { "flatpak", "list", "--app" })
            harness.assert_deep_equal(merged_config.backends.flatpak.install_cmd, { "flatpak", "install", "-y", "{pkg}" })
            harness.assert_deep_equal(merged_config.backends.flatpak.remove_cmd, { "flatpak", "uninstall", "-y", "{pkg}" })
        end,
    },
    {
        name = "clears conflicting backend command template or Lua callback counterpart on merge",
        run = function()
            local custom_install = function()
                return true
            end
            local merged_to_lua = merge_module.merge(
                {
                    backends = {
                        aur = {
                            list_cmd = { "paru", "-Qqm" },
                            install_cmd = { "paru", "-S", "{pkg}" },
                            remove_cmd = { "paru", "-Rns", "{pkg}" },
                        },
                    },
                },
                {
                    backends = {
                        aur = {
                            install = custom_install,
                        },
                    },
                }
            )
            harness.assert_equal(merged_to_lua.backends.aur.install_cmd, nil)
            harness.assert_equal(merged_to_lua.backends.aur.install, custom_install)
            harness.assert_deep_equal(merged_to_lua.backends.aur.list_cmd, { "paru", "-Qqm" })

            local merged_to_cmd = merge_module.merge(
                merged_to_lua,
                {
                    backends = {
                        aur = {
                            install_cmd = { "yay", "-S", "{pkg}" },
                        },
                    },
                }
            )
            harness.assert_equal(merged_to_cmd.backends.aur.install, nil)
            harness.assert_deep_equal(merged_to_cmd.backends.aur.install_cmd, { "yay", "-S", "{pkg}" })
        end,
    },
    {
        name = "merges users by name preserving order and retaining malformed entries",
        run = function()
            local merged_config = merge_module.merge(
                {
                    users = {
                        {
                            name = "alice",
                            groups = { "wheel" },
                            files = { [".bashrc"] = { content = "old", mode = "0644" } },
                        },
                        { name = "bob", groups = { "video" } },
                        { groups = { "broken" } },
                    },
                },
                {
                    users = {
                        {
                            name = "alice",
                            groups = { "wheel", "audio" },
                            shell = "/bin/fish",
                            files = { [".bashrc"] = { source = "files/bashrc" } },
                        },
                        { name = "carol", groups = { "docker" } },
                    },
                }
            )
            harness.assert_equal(#merged_config.users, 4)
            harness.assert_equal(merged_config.users[1].name, "alice")
            harness.assert_deep_equal(merged_config.users[1].groups, { "wheel", "audio" })
            harness.assert_equal(merged_config.users[1].shell, "/bin/fish")
            harness.assert_equal(merged_config.users[1].files[".bashrc"].content, nil)
            harness.assert_equal(merged_config.users[1].files[".bashrc"].source, "files/bashrc")
            harness.assert_equal(merged_config.users[1].files[".bashrc"].mode, "0644")
            harness.assert_equal(merged_config.users[2].name, "bob")
            harness.assert_equal(merged_config.users[3].name, nil)
            harness.assert_equal(merged_config.users[4].name, "carol")
        end,
    },
    {
        name = "clears mutually exclusive source content symlink on file override",
        run = function()
            local merged_config = merge_module.merge(
                { files = { ["/etc/test"] = { source = "a.txt", mode = "0640" } } },
                { files = { ["/etc/test"] = { content = "inline" } } },
                { files = { ["/etc/test"] = { symlink = "/etc/other" } } }
            )
            local entry = merged_config.files["/etc/test"]
            harness.assert_equal(entry.source, nil)
            harness.assert_equal(entry.content, nil)
            harness.assert_equal(entry.symlink, "/etc/other")
            harness.assert_equal(entry.mode, "0640")
        end,
    },
    {
        name = "rejects non-table and explicit nil arguments",
        run = function()
            harness.assert_error_contains(function()
                merge_module.merge({}, "nope")
            end, "expects table arguments")
            harness.assert_error_contains(function()
                merge_module.merge({}, nil, {})
            end, "expects table arguments, got nil")
        end,
    },
}

return function()
    return harness.run_suite("merge", test_cases)
end
