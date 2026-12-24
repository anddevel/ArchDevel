local test_modules = {
    "test_merge",
    "test_serialize",
    "test_config",
    "test_validate_cli",
    "test_state",
    "test_diff_text",
    "test_pipeline",
    "test_render",
    "test_hooks",
    "test_files",
    "test_pacman",
    "test_backends",
    "test_users",
    "test_systemd",
    "test_diff_apply_cli",
    "test_starter",
    "test_btrfs_apply",
    "test_examples",
}

local total_passed = 0
local total_failed = 0

for module_index = 1, #test_modules do
    local module_name = test_modules[module_index]
    local run_suite = require(module_name)
    local suite_passed, suite_failed = run_suite()
    total_passed = total_passed + suite_passed
    total_failed = total_failed + suite_failed
end

io.write("total: " .. tostring(total_passed) .. " passed, " .. tostring(total_failed) .. " failed\n")
if total_failed > 0 then
    return 1
end
return 0
