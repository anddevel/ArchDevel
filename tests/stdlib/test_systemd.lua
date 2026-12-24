local harness = require("harness")
local systemd_module = require("archdevel.providers.systemd")


local function fake_live_stat(path)
    if path == "/" or path == "/proc/1/root" then
        return { kind = "dir", dev = 2049, ino = 2 }
    elseif path == "/run/systemd/system" then
        return { kind = "dir", dev = 20, ino = 1 }
    end
    return nil
end


local test_cases = {
    {
        name = "detects --boot-only, Btrfs transaction, chroot, and non-systemd environments",
        run = function()
            local live_env = systemd_module.detect_environment({}, {
                stat_fn = fake_live_stat,
                env_getter = function() return nil end,
            })
            harness.assert_equal(live_env.force_boot_only, false)
            harness.assert_equal(live_env.use_offline_root, false)

            local flag_env = systemd_module.detect_environment({ boot_only = true }, {
                stat_fn = fake_live_stat,
                env_getter = function() return nil end,
            })
            harness.assert_equal(flag_env.force_boot_only, true)
            harness.assert_equal(flag_env.use_offline_root, false)
            harness.assert_equal(flag_env.reason, "--boot-only")

            local btrfs_env = systemd_module.detect_environment({}, {
                stat_fn = fake_live_stat,
                env_getter = function(key)
                    return key == "ARCHDEVEL_IN_BTRFS_TRANSACTION" and "1" or nil
                end,
            })
            harness.assert_equal(btrfs_env.force_boot_only, true)
            harness.assert_equal(btrfs_env.use_offline_root, true)
            harness.assert_equal(btrfs_env.reason, "btrfs-tx")

            local chroot_env = systemd_module.detect_environment({}, {
                stat_fn = function(path)
                    if path == "/" then
                        return { kind = "dir", dev = 2050, ino = 2 }
                    elseif path == "/proc/1/root" then
                        return { kind = "dir", dev = 2049, ino = 2 }
                    elseif path == "/run/systemd/system" then
                        return { kind = "dir" }
                    end
                    return nil
                end,
                env_getter = function() return nil end,
            })
            harness.assert_equal(chroot_env.in_chroot, true)
            harness.assert_equal(chroot_env.use_offline_root, true)

            local nosystemd_env = systemd_module.detect_environment({}, {
                stat_fn = function(path)
                    if path == "/" then
                        return { kind = "dir", dev = 2049, ino = 2 }
                    elseif path == "/proc/1/root" then
                        return nil, "permission denied"
                    end
                    return nil
                end,
                env_getter = function() return nil end,
            })
            harness.assert_equal(nosystemd_env.in_chroot, false)
            harness.assert_equal(nosystemd_env.no_systemd, true)
            harness.assert_equal(nosystemd_env.force_boot_only, true)
        end,
    },
    {
        name = "builds exact systemctl commands for system, global-user, and per-user scopes",
        run = function()
            local live_env = { force_boot_only = false, use_offline_root = false }
            local flag_env = { force_boot_only = true, use_offline_root = false }
            local offline_env = { force_boot_only = true, use_offline_root = true }

            harness.assert_deep_equal(
                systemd_module.build_systemctl_command({ scope = "system", unit = "sshd.service", enable = true, now = true }, live_env),
                { "systemctl", "enable", "--now", "sshd.service" }
            )
            harness.assert_deep_equal(
                systemd_module.build_systemctl_command({ scope = "system", unit = "greetd.service", enable = true, now = false }, live_env),
                { "systemctl", "enable", "greetd.service" }
            )
            harness.assert_deep_equal(
                systemd_module.build_systemctl_command({ scope = "system", unit = "sshd.service", enable = true, now = true }, flag_env),
                { "systemctl", "enable", "sshd.service" }
            )
            harness.assert_deep_equal(
                systemd_module.build_systemctl_command({ scope = "system", unit = "NetworkManager.service", enable = true, now = true }, offline_env),
                { "systemctl", "--root=/", "enable", "NetworkManager.service" }
            )
            harness.assert_deep_equal(
                systemd_module.build_systemctl_command({ scope = "global-user", unit = "pipewire.service", enable = true, now = false }, live_env),
                { "systemctl", "--global", "enable", "pipewire.service" }
            )
            local user_live_argv, user_live_opts = systemd_module.build_systemctl_command(
                { scope = "user", username = "alice", unit = "waybar.service", enable = true, now = true },
                live_env
            )
            harness.assert_deep_equal(user_live_argv, {
                "systemctl", "--machine=alice@.host", "--user", "enable", "--now", "waybar.service",
            })
            harness.assert_equal(user_live_opts, nil)

            local user_offline_argv, user_offline_opts = systemd_module.build_systemctl_command(
                { scope = "user", username = "alice", unit = "waybar.service", enable = false, now = true },
                offline_env
            )
            harness.assert_deep_equal(user_offline_argv, {
                "systemctl", "--user", "--root=/", "disable", "waybar.service",
            })
            harness.assert_deep_equal(user_offline_opts, { as_user = "alice" })
        end,
    },
    {
        name = "handles non-root user probing warning, strict disable, and state adoption",
        run = function()
            local enable_provider = systemd_module.systemd_enable_provider()
            local disable_provider = systemd_module.systemd_disable_provider()
            local executed = {}
            local options = {
                stat_fn = fake_live_stat,
                is_root_fn = function() return false end,
                current_uid_fn = function() return 1000 end,
                env_getter = function() return nil end,
                user_info_fn = function(username)
                    if username == "alice" then
                        return { name = "alice", uid = 1000 }
                    elseif username == "bob" then
                        return { name = "bob", uid = 1001 }
                    end
                    return nil
                end,
                exec_fn = function(argv, exec_opts)
                    table.insert(executed, { argv = argv, as_user = exec_opts and exec_opts.as_user or nil })
                    local unit_name = argv[#argv]
                    if unit_name == "already.service" or unit_name == "dropped.service" or unit_name == "self.service" then
                        return { code = 0, stdout = "enabled\n", stderr = "" }
                    end
                    return { code = 1, stdout = "disabled\n", stderr = "" }
                end,
            }
            local config = {
                mode = "strict",
                systemd = {
                    enable = { "already.service", "new.service" },
                    enable_boot_only = {},
                    disable = {},
                    disable_boot_only = {},
                    global_user_enable = {},
                    global_user_disable = {},
                },
                users = {
                    {
                        name = "alice",
                        systemd = {
                            enable = { "self.service" },
                            enable_boot_only = {},
                            disable = {},
                            disable_boot_only = {},
                        },
                    },
                    {
                        name = "bob",
                        systemd = {
                            enable = { "other.service" },
                            enable_boot_only = {},
                            disable = {},
                            disable_boot_only = {},
                        },
                    },
                },
            }

            local enable_probed = enable_provider.probe(config, { managed = {} }, { flags = { boot_only = true }, options = options })
            local enable_plan, enable_error = enable_provider.plan(config, enable_probed, { managed = {} }, { flags = { boot_only = true }, options = options })
            harness.assert_equal(enable_error, nil)
            harness.assert_equal(enable_plan.has_changes, true)
            harness.assert_equal(enable_plan.state_sync, true)
            harness.assert_equal(#enable_plan.warnings, 2)

            local bob_warning_found = false
            local boot_only_warning_found = false
            for warning_index = 1, #enable_plan.warnings do
                local warning_text = enable_plan.warnings[warning_index]
                if warning_text:find("bob", 1, true) then
                    bob_warning_found = true
                end
                if warning_text:find("boot-only", 1, true) then
                    boot_only_warning_found = true
                end
            end
            harness.assert_equal(bob_warning_found, true)
            harness.assert_equal(boot_only_warning_found, true)

            local disable_probed = disable_provider.probe(
                config,
                { managed = { "system:dropped.service", "system:already.service" } },
                { flags = {}, options = options }
            )
            local disable_plan, disable_error = disable_provider.plan(
                config,
                disable_probed,
                { managed = { "system:dropped.service", "system:already.service" } },
                { flags = {}, options = options }
            )
            harness.assert_equal(disable_error, nil)
            harness.assert_equal(#disable_plan.items, 1)
            harness.assert_equal(disable_plan.items[1].action, "disable")
            harness.assert_equal(disable_plan.items[1].target, "dropped.service")

            executed = {}
            local after_disable, disable_apply_error = disable_provider.apply(disable_plan, {
                mode = "strict",
                config = config,
                flags = {},
                options = options,
                state_slice = { managed = { "system:dropped.service", "system:already.service" } },
            })
            harness.assert_equal(disable_apply_error, nil)
            harness.assert_deep_equal(executed[1].argv, { "systemctl", "disable", "--now", "dropped.service" })
            harness.assert_deep_equal(after_disable.managed, { "system:already.service" })
        end,
    },
    {
        name = "core.exec as_user bypasses runuser when already running as current user",
        run = function()
            local whoami_result = core.exec({ "id", "-un" })
            harness.assert_equal(whoami_result.code, 0)
            local current_username = whoami_result.stdout:gsub("%s+$", "")
            if core.user_info(current_username) == nil then
                return
            end
            local direct_result, direct_error = core.exec(
                { "sh", "-c", "printf ok" },
                { as_user = current_username }
            )
            harness.assert_equal(direct_error, nil)
            harness.assert_equal(direct_result.code, 0)
            harness.assert_equal(direct_result.stdout, "ok")
        end,
    },
    {
        name = "core.stat follow_symlinks resolves directory targets and detect_environment passes true",
        run = function()
            harness.with_temp_dir("systemd-stat-follow", function(temp_dir)
                local target_dir = temp_dir .. "/real_root"
                local symlink_path = temp_dir .. "/root_link"
                assert(core.write_atomic(target_dir .. "/marker", "ok"))
                assert(core.symlink_atomic(target_dir, symlink_path))

                local link_stat = core.stat(symlink_path)
                local link_stat_nofollow = core.stat(symlink_path, false)
                local target_stat = core.stat(target_dir)
                local followed_stat = core.stat(symlink_path, true)

                harness.assert_equal(link_stat.kind, "symlink")
                harness.assert_equal(link_stat_nofollow.kind, "symlink")
                harness.assert_equal(followed_stat.kind, "dir")
                harness.assert_equal(followed_stat.dev, target_stat.dev)
                harness.assert_equal(followed_stat.ino, target_stat.ino)
            end)

            local stat_calls = {}
            systemd_module.detect_environment({}, {
                stat_fn = function(path, follow_symlinks)
                    stat_calls[path] = follow_symlinks
                    return fake_live_stat(path)
                end,
                env_getter = function() return nil end,
            })
            harness.assert_equal(stat_calls["/"], true)
            harness.assert_equal(stat_calls["/proc/1/root"], true)
            harness.assert_equal(stat_calls["/run/systemd/system"], true)
        end,
    },
}

return function()
    return harness.run_suite("systemd", test_cases)
end
