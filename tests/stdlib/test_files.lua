local harness = require("harness")
local files_module = require("archdevel.providers.files")
local state_module = require("archdevel.state")


local function make_apply_context(config_table, state_slice, command_flags, options_table)
    local saved_slices = {}
    return {
        mode = config_table.mode or "additive",
        config = config_table,
        state_slice = state_slice or {},
        flags = command_flags or {},
        options = options_table or {},
        save_state = function(updated_slice)
            table.insert(saved_slices, updated_slice)
            return true, nil
        end,
        saved_slices = saved_slices,
    }
end


local test_cases = {
    {
        name = "rust primitives expose dev/ino and atomic backup_path respects validate_cmd",
        run = function()
            harness.with_temp_dir("files-rust-prim", function(temp_dir)
                local target_path = temp_dir .. "/config.txt"
                local backup_path = target_path .. ".bak"
                assert(core.write_atomic(target_path, "original\n", { mode = "0640" }))

                local file_stat = core.stat(target_path)
                harness.assert_equal(type(file_stat.dev), "number")
                harness.assert_equal(type(file_stat.ino), "number")

                local bad_ok, bad_err = core.write_atomic(target_path, "broken\n", {
                    backup_path = backup_path,
                    validate_cmd = { "sh", "-c", "exit 5" },
                })
                harness.assert_equal(bad_ok, nil)
                harness.assert_true(bad_err ~= nil)
                harness.assert_equal(core.read(target_path), "original\n")
                harness.assert_equal(core.stat(backup_path), nil)

                local good_ok, good_err = core.write_atomic(target_path, "new\n", {
                    backup_path = backup_path,
                    validate_cmd = { "test", "-f", "{path}" },
                })
                harness.assert_equal(good_ok, true, good_err)
                harness.assert_equal(core.read(target_path), "new\n")
                harness.assert_equal(core.read(backup_path), "original\n")

                local link_path = temp_dir .. "/active.link"
                local link_backup = link_path .. ".bak"
                assert(core.write_atomic(link_path, "was-file\n"))
                assert(core.symlink_atomic(target_path, link_path, { backup_path = link_backup }))
                harness.assert_equal(core.stat(link_path).kind, "symlink")
                harness.assert_equal(core.stat(link_path).target, target_path)
                harness.assert_equal(core.read(link_backup), "was-file\n")
            end)
        end,
    },
    {
        name = "handles binary-safe diff, UTF-8 JSON safety, mode drift, symlinks, and directory refusal",
        run = function()
            harness.with_temp_dir("files-binary", function(temp_dir)
                local binary_path = temp_dir .. "/blob.bin"
                local binary_old = string.char(0, 1, 2, 255)
                local binary_new = string.char(0, 1, 3, 255)
                assert(core.write_atomic(binary_path, binary_old, { mode = "0600" }))

                local mode_path = temp_dir .. "/mode.txt"
                assert(core.write_atomic(mode_path, "same\n", { mode = "0644" }))

                local link_path = temp_dir .. "/my.link"
                assert(core.symlink_atomic("/old/target", link_path))

                local global_provider = files_module.global_files_provider()
                local config = {
                    mode = "additive",
                    files = {
                        [binary_path] = { content = binary_new, mode = "0600", on_change = { "echo bin" } },
                        [mode_path] = { content = "same\n", mode = "0600" },
                        [link_path] = { symlink = "/new/target" },
                    },
                }

                local plan_result, plan_error = global_provider.plan(config, {}, { managed = {} }, { options = {} })
                harness.assert_equal(plan_error, nil)
                harness.assert_equal(plan_result.has_changes, true)
                harness.assert_deep_equal(plan_result.hooks, { "echo bin" })

                local encoded_json, json_error = core.to_json(plan_result, true)
                harness.assert_equal(json_error, nil)
                harness.assert_true(encoded_json:find("Binary files", 1, true) ~= nil, encoded_json)
                harness.assert_true(encoded_json:find("0644 -> 0600", 1, true) ~= nil, encoded_json)

                local dir_path = temp_dir .. "/a-dir"
                assert(core.write_atomic(dir_path .. "/keep", "x"))
                local bad_plan, bad_error = global_provider.plan(
                    { mode = "additive", files = { [dir_path] = { content = "nope" } } },
                    {},
                    { managed = {} },
                    { options = {} }
                )
                harness.assert_equal(bad_plan, nil)
                harness.assert_true(bad_error:find("is a directory", 1, true) ~= nil, bad_error)
            end)
        end,
    },
    {
        name = "prompts only for unmanaged conflicts, supports o/b/s/d/EOF, auto-backups on --skip, and runs on_change selectively",
        run = function()
            harness.with_temp_dir("files-conflicts", function(temp_dir)
                local managed_path = temp_dir .. "/managed.conf"
                local unmanaged_backup = temp_dir .. "/backup.conf"
                local unmanaged_skip = temp_dir .. "/skip.conf"
                assert(core.write_atomic(managed_path, "old-managed\n"))
                assert(core.write_atomic(unmanaged_backup, "old-backup\n"))
                assert(core.write_atomic(unmanaged_skip, "old-skip\n"))

                local prompt_paths = {}
                local ran_hooks = {}
                local global_provider = files_module.global_files_provider()
                local config = {
                    mode = "additive",
                    files = {
                        [managed_path] = { content = "new-managed\n", on_change = { "hook-managed" } },
                        [unmanaged_backup] = { content = "new-backup\n", on_change = { "hook-backup" } },
                        [unmanaged_skip] = { content = "new-skip\n", on_change = { "hook-skip" } },
                    },
                }

                local apply_context = make_apply_context(config, { managed = { managed_path } }, {}, {
                    exec_fn = function(argv)
                        table.insert(ran_hooks, argv[3])
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                    writer = function() end,
                    conflict_resolver = function(conflict_entry)
                        table.insert(prompt_paths, conflict_entry.path)
                        if conflict_entry.path == unmanaged_backup then
                            return "backup"
                        end
                        return "skip"
                    end,
                })

                local updated_state, apply_error, apply_meta = global_provider.apply({}, apply_context)
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(apply_meta.mutated, true)
                harness.assert_deep_equal(prompt_paths, { unmanaged_backup, unmanaged_skip })
                harness.assert_equal(core.read(managed_path), "new-managed\n")
                harness.assert_equal(core.read(unmanaged_backup), "new-backup\n")
                harness.assert_equal(core.read(unmanaged_backup .. ".bak"), "old-backup\n")
                harness.assert_equal(core.read(unmanaged_skip), "old-skip\n")
                harness.assert_deep_equal(updated_state.managed, { unmanaged_backup, managed_path })
                harness.assert_deep_equal(ran_hooks, { "hook-backup", "hook-managed" })

                local answers = { "invalid", "d", "o" }
                local answer_index = 0
                local prompted_output = {}
                local chosen, prompt_error = files_module.default_conflict_resolver(
                    { path = "/etc/test", diff_text = "-old\n+new\n" },
                    {
                        flags = {},
                        writer = function(text)
                            table.insert(prompted_output, text)
                        end,
                        reader = function()
                            answer_index = answer_index + 1
                            return answers[answer_index]
                        end,
                    }
                )
                harness.assert_equal(prompt_error, nil)
                harness.assert_equal(chosen, "overwrite")
                harness.assert_true(table.concat(prompted_output):find("please enter o, b, s, or d", 1, true) ~= nil)

                local eof_chosen, eof_error = files_module.default_conflict_resolver(
                    { path = "/etc/eof", diff_text = "" },
                    { flags = {}, writer = function() end, reader = function() return nil end }
                )
                harness.assert_equal(eof_chosen, nil)
                harness.assert_true(eof_error:find("unexpected EOF", 1, true) ~= nil, eof_error)

                local skip_chosen, skip_error = files_module.default_conflict_resolver(
                    { path = "/etc/skip", diff_text = "" },
                    { flags = { skip = true } }
                )
                harness.assert_equal(skip_error, nil)
                harness.assert_equal(skip_chosen, "backup")
            end)
        end,
    },
    {
        name = "resolves per-user dotfiles, adopts matching files, and removes dropped managed files in strict mode",
        run = function()
            harness.with_temp_dir("files-user-strict", function(temp_dir)
                local alice_home = temp_dir .. "/home/alice"
                local dotfile_path = alice_home .. "/.config/app/conf"
                local dropped_path = temp_dir .. "/dropped.conf"
                local missing_managed = temp_dir .. "/already-gone.conf"
                assert(core.write_atomic(dropped_path, "bye\n"))

                local write_calls = {}
                local user_files_provider = files_module.user_files_provider()
                local config = {
                    mode = "strict",
                    users = {
                        {
                            name = "alice",
                            files = {
                                [".config/app/conf"] = { content = "hello=alice\n", mode = "0600" },
                            },
                        },
                    },
                    files = {},
                }
                local fake_user_info = function(username)
                    if username == "alice" then
                        return { name = "alice", home = alice_home, uid = 1000, gid = 1000 }
                    end
                    return nil
                end

                local user_plan, user_plan_error = user_files_provider.plan(config, {}, { managed = {} }, {
                    options = { user_info_fn = fake_user_info },
                })
                harness.assert_equal(user_plan_error, nil)
                harness.assert_equal(user_plan.has_changes, true)
                harness.assert_equal(user_plan.items[1].target, dotfile_path)

                local user_state, user_apply_error = user_files_provider.apply(
                    user_plan,
                    make_apply_context(config, { managed = { dropped_path, missing_managed } }, {}, {
                        user_info_fn = fake_user_info,
                        write_atomic_fn = function(path, bytes, write_options)
                            table.insert(write_calls, { path = path, bytes = bytes, owner = write_options.owner, mode = write_options.mode })
                            return core.write_atomic(path, bytes, { mode = write_options.mode })
                        end,
                    })
                )
                harness.assert_equal(user_apply_error, nil)
                harness.assert_equal(#write_calls, 1)
                harness.assert_equal(write_calls[1].owner, "alice")
                harness.assert_equal(write_calls[1].mode, "0600")
                harness.assert_equal(core.read(dotfile_path), "hello=alice\n")

                local remove_provider = files_module.files_remove_provider()
                local remove_plan, remove_plan_error = remove_provider.plan(config, {}, user_state, {
                    options = { user_info_fn = fake_user_info },
                })
                harness.assert_equal(remove_plan_error, nil)
                harness.assert_equal(remove_plan.has_changes, true)
                harness.assert_equal(remove_plan.state_sync, true)
                harness.assert_equal(#remove_plan.items, 1)
                harness.assert_equal(remove_plan.items[1].target, dropped_path)

                local final_state, remove_apply_error = remove_provider.apply(
                    remove_plan,
                    make_apply_context(config, user_state, {}, { user_info_fn = fake_user_info })
                )
                harness.assert_equal(remove_apply_error, nil)
                harness.assert_equal(core.stat(dropped_path), nil)
                harness.assert_deep_equal(final_state.managed, { dotfile_path })

                local state_table = state_module.empty()
                state_module.set_provider(state_table, "files", { managed = {} })
                local adopt_plan = user_files_provider.plan(config, {}, { managed = {} }, {
                    options = { user_info_fn = fake_user_info },
                })
                harness.assert_equal(adopt_plan.has_changes, false)
                harness.assert_equal(adopt_plan.state_sync, true)
            end)
        end,
    },
}

return function()
    return harness.run_suite("files", test_cases)
end
