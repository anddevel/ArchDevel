local harness = require("harness")
local serialize_module = require("archdevel.serialize")

local test_cases = {
    {
        name = "to_ini handles empty table and sorted sections with arrays",
        run = function()
            harness.assert_equal(serialize_module.to_ini({}), "")
            local rendered = serialize_module.to_ini({
                top = "hello",
                main = {
                    enabled = true,
                    count = 2,
                    tag = { "alpha", "beta" },
                    nested = { key = "value" },
                },
            })
            local expected = "top = hello\n"
                .. "\n"
                .. "[main]\n"
                .. "count = 2\n"
                .. "enabled = true\n"
                .. "tag = alpha\n"
                .. "tag = beta\n"
                .. "\n"
                .. "[main.nested]\n"
                .. "key = value\n"
            harness.assert_equal(rendered, expected)
        end,
    },
    {
        name = "to_ini rejects invalid root, names, newlines, and non-finite numbers",
        run = function()
            harness.assert_error_contains(function()
                serialize_module.to_ini("bad")
            end, "expects a table")
            harness.assert_error_contains(function()
                serialize_module.to_ini({ "a" })
            end, "expects a table")
            harness.assert_error_contains(function()
                serialize_module.to_ini({ ["bad=key"] = "v" })
            end, "forbidden characters")
            harness.assert_error_contains(function()
                serialize_module.to_ini({ key = "line1\nline2" })
            end, "newline characters")
            harness.assert_error_contains(function()
                serialize_module.to_ini({ key = math.huge })
            end, "finite number")
        end,
    },
    {
        name = "to_toml handles empty table, escaping, inline values, sections, and array of tables",
        run = function()
            harness.assert_equal(serialize_module.to_toml({}), "")
            local rendered = serialize_module.to_toml({
                title = "hello \"world\"\n",
                ["dotted.key"] = 42,
                flags = { "a", "b" },
                terminal = {
                    command = "sway",
                    user = "greeter",
                },
                rule = {
                    { name = "one", active = true },
                    { name = "two", active = false },
                },
            })
            local expected = "\"dotted.key\" = 42\n"
                .. "flags = [\"a\", \"b\"]\n"
                .. "title = \"hello \\\"world\\\"\\n\"\n"
                .. "\n"
                .. "[terminal]\n"
                .. "command = \"sway\"\n"
                .. "user = \"greeter\"\n"
                .. "\n"
                .. "[[rule]]\n"
                .. "active = true\n"
                .. "name = \"one\"\n"
                .. "\n"
                .. "[[rule]]\n"
                .. "active = false\n"
                .. "name = \"two\"\n"
            harness.assert_equal(rendered, expected)
        end,
    },
    {
        name = "to_toml rejects invalid root and non-finite numbers",
        run = function()
            harness.assert_error_contains(function()
                serialize_module.to_toml(123)
            end, "expects a table")
            harness.assert_error_contains(function()
                serialize_module.to_toml({ value = 0 / 0 })
            end, "finite number")
            harness.assert_error_contains(function()
                serialize_module.to_toml({ value = -math.huge })
            end, "finite number")
        end,
    },
    {
        name = "to_json supports compact and pretty output and rejects unserializable values",
        run = function()
            local compact = serialize_module.to_json({ key = "value" })
            harness.assert_equal(compact, '{"key":"value"}')
            local pretty = serialize_module.to_json({ key = "value" }, true)
            harness.assert_true(pretty:find("\n", 1, true) ~= nil)
            harness.assert_deep_equal(core.from_json(pretty), { key = "value" })
            harness.assert_error_contains(function()
                serialize_module.to_json({ bad = function() end })
            end, "to_json failed")
        end,
    },
}

return function()
    return harness.run_suite("serialize", test_cases)
end
