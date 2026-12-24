local harness = require("harness")
local users_module = require("archdevel.providers.users")


local test_cases = {
    {
        name = "creates and additively updates users, and adopts matching users into state",
        run = function()
            local users_provider = users_module.users_provider()
            local existing_users = {
                bob = { name = "bob", uid = 1001, gid = 1001, home = "/home/bob", shell = "/bin/bash", groups = { "bob", "wheel" } },
                carol = { name = "carol", uid = 1002, gid = 1002, home = "/home/carol", shell = "/bin/zsh", groups = { "carol", "docker" } },
            }
            local recorded_commands = {}
            local options = {
                user_info_fn = function(username)
                    return existing_users[username]
                end,
                exec_fn = function(argv)
                    table.insert(recorded_commands, argv)
                    return { code = 0, stdout = "", stderr = "" }
                end,
            }
            local config = {
                mode = "strict",
                users = {
                    { name = "alice", create_home = true, shell = "/bin/zsh", groups = { "wheel", "video" } },
                    { name = "bob", create_home = false, shell = "/bin/zsh", groups = { "wheel", "audio" } },
                    { name = "carol", create_home = false, shell = "/bin/zsh", groups = { "docker" } },
                },
            }

            local probed, probe_error = users_provider.probe(config, {}, { options = options })
            harness.assert_equal(probe_error, nil)
            local plan_result, plan_error = users_provider.plan(config, probed, { managed = {} }, { options = options })
            harness.assert_equal(plan_error, nil)
            harness.assert_equal(plan_result.has_changes, true)
            harness.assert_equal(plan_result.state_sync, true)
            harness.assert_equal(#plan_result.items, 2)
            harness.assert_equal(plan_result.items[1].action, "create")
            harness.assert_equal(plan_result.items[1].target, "alice")
            harness.assert_equal(plan_result.items[2].action, "update")
            harness.assert_equal(plan_result.items[2].target, "bob")

            local updated_state, apply_error, apply_meta = users_provider.apply(plan_result, {
                mode = "strict",
                config = config,
                state_slice = { managed = {} },
                options = options,
            })
            harness.assert_equal(apply_error, nil)
            harness.assert_equal(apply_meta.mutated, true)
            harness.assert_deep_equal(recorded_commands[1], {
                "useradd", "-m", "-s", "/bin/zsh", "-G", "wheel,video", "alice",
            })
            harness.assert_deep_equal(recorded_commands[2], {
                "usermod", "-aG", "audio", "-s", "/bin/zsh", "bob",
            })
            harness.assert_deep_equal(updated_state.managed, { "alice", "bob", "carol" })
        end,
    },
    {
        name = "enforces root and SUDO_USER lockout failsafe in both plan and apply",
        run = function()
            local safe_ok, safe_err = users_module.check_removal_safety("root", nil)
            harness.assert_equal(safe_ok, nil)
            harness.assert_true(safe_err:find("root", 1, true) ~= nil, safe_err)

            local sudo_ok, sudo_err = users_module.check_removal_safety("alice", "alice")
            harness.assert_equal(sudo_ok, nil)
            harness.assert_true(sudo_err:find("SUDO_USER", 1, true) ~= nil, sudo_err)

            local other_ok, other_err = users_module.check_removal_safety("bob", "alice")
            harness.assert_equal(other_ok, true)
            harness.assert_equal(other_err, nil)

            local remove_provider = users_module.users_remove_provider()
            local existing_users = {
                root = { name = "root", uid = 0 },
                alice = { name = "alice", uid = 1000 },
                tempuser = { name = "tempuser", uid = 1005 },
            }
            local make_options = function(sudo_user)
                return {
                    user_info_fn = function(username)
                        return existing_users[username]
                    end,
                    env_getter = function(var_name)
                        if var_name == "SUDO_USER" then
                            return sudo_user
                        end
                        return nil
                    end,
                    exec_fn = function()
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                }
            end

            local root_options = make_options("alice")
            local root_config = { mode = "strict", users = {} }
            local root_probed = remove_provider.probe(root_config, { managed = { "root" } }, { options = root_options })
            local root_plan, root_error = remove_provider.plan(root_config, root_probed, { managed = { "root" } }, { options = root_options })
            harness.assert_equal(root_plan, nil)
            harness.assert_true(root_error:find("root", 1, true) ~= nil, root_error)

            local sudo_options = make_options("alice")
            local sudo_probed = remove_provider.probe(root_config, { managed = { "alice" } }, { options = sudo_options })
            local sudo_plan, sudo_error = remove_provider.plan(root_config, sudo_probed, { managed = { "alice" } }, { options = sudo_options })
            harness.assert_equal(sudo_plan, nil)
            harness.assert_true(sudo_error:find("SUDO_USER", 1, true) ~= nil, sudo_error)

            local safe_commands = {}
            local safe_options = {
                user_info_fn = function(username)
                    return existing_users[username]
                end,
                env_getter = function(var_name)
                    if var_name == "SUDO_USER" then
                        return "alice"
                    end
                    return nil
                end,
                exec_fn = function(argv)
                    table.insert(safe_commands, argv)
                    return { code = 0, stdout = "", stderr = "" }
                end,
            }
            local temp_config = { mode = "strict", users = { { name = "alice" } } }
            local temp_probed = remove_provider.probe(temp_config, { managed = { "alice", "tempuser", "goneuser" } }, { options = safe_options })
            local temp_plan, temp_error = remove_provider.plan(temp_config, temp_probed, { managed = { "alice", "tempuser", "goneuser" } }, { options = safe_options })
            harness.assert_equal(temp_error, nil)
            harness.assert_equal(temp_plan.has_changes, true)
            harness.assert_equal(temp_plan.state_sync, true)
            harness.assert_equal(#temp_plan.items, 1)
            harness.assert_equal(temp_plan.items[1].target, "tempuser")

            local after_state, apply_error = remove_provider.apply(temp_plan, {
                mode = "strict",
                config = temp_config,
                state_slice = { managed = { "alice", "tempuser", "goneuser" } },
                options = safe_options,
            })
            harness.assert_equal(apply_error, nil)
            harness.assert_deep_equal(safe_commands, { { "userdel", "tempuser" } })
            harness.assert_deep_equal(after_state.managed, { "alice" })

            local late_apply, late_error = remove_provider.apply(
                { metadata = { remove_users = { "alice" } } },
                { mode = "strict", config = temp_config, state_slice = { managed = { "alice" } }, options = safe_options }
            )
            harness.assert_equal(late_apply, nil)
            harness.assert_true(late_error:find("SUDO_USER", 1, true) ~= nil, late_error)
        end,
    },
}

return function()
    return harness.run_suite("users", test_cases)
end
