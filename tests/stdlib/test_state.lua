local harness = require("harness")
local state_module = require("archdevel.state")

local test_cases = {
    {
        name = "load returns empty v2 state when file is missing",
        run = function()
            harness.with_temp_dir("state-missing", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local loaded_state, load_error = state_module.load(state_path)
                harness.assert_equal(load_error, nil)
                harness.assert_deep_equal(loaded_state, { version = 2, providers = {} })
                harness.assert_equal(state_module.lock_path(state_path), state_path .. ".lock")
            end)
        end,
    },
    {
        name = "save and load roundtrip atomically with provider slices",
        run = function()
            harness.with_temp_dir("state-roundtrip", function(temp_dir)
                local state_path = temp_dir .. "/nested/state.json"
                local state_table = state_module.empty()
                state_module.set_provider(state_table, "files", {
                    managed = { "/etc/motd" },
                })

                local saved_ok, save_error = state_module.save(state_path, state_table)
                harness.assert_equal(save_error, nil)
                harness.assert_equal(saved_ok, true)

                local reloaded_state, reload_error = state_module.load(state_path)
                harness.assert_equal(reload_error, nil)
                harness.assert_deep_equal(reloaded_state, {
                    version = 2,
                    providers = {
                        files = {
                            managed = { "/etc/motd" },
                        },
                    },
                })
            end)
        end,
    },
    {
        name = "load rejects legacy v1 state and unsupported versions and corrupt JSON",
        run = function()
            harness.with_temp_dir("state-reject", function(temp_dir)
                local legacy_path = temp_dir .. "/legacy.json"
                assert(core.write_atomic(
                    legacy_path,
                    '{"managed_users":["alice"],"managed_files":[],"managed_services":[],"managed_packages":{}}'
                ))
                local legacy_state, legacy_error = state_module.load(legacy_path)
                harness.assert_equal(legacy_state, nil)
                harness.assert_true(legacy_error:find("legacy v1", 1, true) ~= nil, legacy_error)

                local future_path = temp_dir .. "/future.json"
                assert(core.write_atomic(future_path, '{"version":99,"providers":{}}'))
                local future_state, future_error = state_module.load(future_path)
                harness.assert_equal(future_state, nil)
                harness.assert_true(future_error:find("unsupported state schema version 99", 1, true) ~= nil, future_error)

                local bad_json_path = temp_dir .. "/bad.json"
                assert(core.write_atomic(bad_json_path, "{not valid json"))
                local bad_state, bad_error = state_module.load(bad_json_path)
                harness.assert_equal(bad_state, nil)
                harness.assert_true(bad_error:find("failed to parse state file", 1, true) ~= nil, bad_error)
            end)
        end,
    },
    {
        name = "get_provider and set_provider deep-copy slices for isolation",
        run = function()
            local state_table = state_module.empty()
            local initial_slice = { items = { "alpha" } }
            state_module.set_provider(state_table, "demo", initial_slice)
            initial_slice.items[1] = "mutated-source"

            local read_slice = state_module.get_provider(state_table, "demo")
            harness.assert_deep_equal(read_slice, { items = { "alpha" } })
            read_slice.items[1] = "mutated-copy"

            local reread_slice = state_module.get_provider(state_table, "demo")
            harness.assert_deep_equal(reread_slice, { items = { "alpha" } })
            harness.assert_deep_equal(state_module.get_provider(state_table, "missing"), {})

            state_module.set_provider(state_table, "demo", nil)
            harness.assert_deep_equal(state_module.get_provider(state_table, "demo"), {})
        end,
    },
    {
        name = "with_lock uses adjacent lockfile, rejects contention, and cleans up on error",
        run = function()
            harness.with_temp_dir("state-lock", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local expected_lock_path = state_path .. ".lock"
                local inner_result = nil
                local inner_error = nil

                local lock_return = state_module.with_lock(state_path, function()
                    local lock_stat = core.stat(expected_lock_path)
                    harness.assert_true(lock_stat ~= nil, "expected lockfile to exist during callback")
                    inner_result, inner_error = state_module.with_lock(state_path, function()
                        return "unreachable"
                    end)
                    return "ok"
                end)

                harness.assert_equal(lock_return, "ok")
                harness.assert_equal(inner_result, nil)
                harness.assert_true(inner_error:find("lock already held", 1, true) ~= nil, inner_error)
                harness.assert_equal(core.stat(expected_lock_path), nil)

                harness.assert_error_contains(function()
                    state_module.with_lock(state_path, function()
                        error("intentional lock failure")
                    end)
                end, "intentional lock failure")
                harness.assert_equal(core.stat(expected_lock_path), nil)
            end)
        end,
    },
}

return function()
    return harness.run_suite("state", test_cases)
end
