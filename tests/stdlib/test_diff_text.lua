local harness = require("harness")
local diff_text = require("archdevel.diff_text")

local test_cases = {
    {
        name = "identical inputs return empty string and binary inputs report binary diff",
        run = function()
            local same_diff, same_error = diff_text.unified("alpha\nbeta\n", "alpha\nbeta\n")
            harness.assert_equal(same_error, nil)
            harness.assert_equal(same_diff, "")

            local binary_diff, binary_error = diff_text.unified(
                "abc\0def",
                "abc\0xyz",
                { old_label = "a/bin", new_label = "b/bin" }
            )
            harness.assert_equal(binary_error, nil)
            harness.assert_equal(binary_diff, "Binary files a/bin and b/bin differ\n")
        end,
    },
    {
        name = "single hunk insert, delete, and replace produce standard unified output",
        run = function()
            local old_text = "line1\nline2\nline3\n"
            local new_text = "line1\nline2-mod\nline3\nline4\n"
            local result, diff_error = diff_text.unified(old_text, new_text, {
                old_label = "a/demo",
                new_label = "b/demo",
                context = 1,
            })
            harness.assert_equal(diff_error, nil)
            harness.assert_equal(
                result,
                "--- a/demo\n"
                    .. "+++ b/demo\n"
                    .. "@@ -1,3 +1,4 @@\n"
                    .. " line1\n"
                    .. "-line2\n"
                    .. "+line2-mod\n"
                    .. " line3\n"
                    .. "+line4\n"
            )
        end,
    },
    {
        name = "separates distant hunks and merges adjacent hunks based on context",
        run = function()
            local old_lines = {}
            local new_lines = {}
            for line_number = 1, 12 do
                local line_text = "line" .. tostring(line_number)
                table.insert(old_lines, line_text)
                if line_number == 2 or line_number == 11 then
                    table.insert(new_lines, line_text .. "!")
                else
                    table.insert(new_lines, line_text)
                end
            end
            local old_text = table.concat(old_lines, "\n") .. "\n"
            local new_text = table.concat(new_lines, "\n") .. "\n"

            local separate_diff = diff_text.unified(old_text, new_text, { context = 1 })
            local _, hunk_count = separate_diff:gsub("@@ ", "")
            harness.assert_equal(hunk_count, 2)

            local merged_diff = diff_text.unified(old_text, new_text, { context = 5 })
            local _, merged_hunk_count = merged_diff:gsub("@@ ", "")
            harness.assert_equal(merged_hunk_count, 1)
        end,
    },
    {
        name = "handles empty to nonempty and nonempty to empty inputs",
        run = function()
            local created_diff = diff_text.unified("", "one\ntwo\n", {
                old_label = "/dev/null",
                new_label = "b/new",
            })
            harness.assert_equal(
                created_diff,
                "--- /dev/null\n+++ b/new\n@@ -0,0 +1,2 @@\n+one\n+two\n"
            )

            local deleted_diff = diff_text.unified("one\n", "", {
                old_label = "a/old",
                new_label = "/dev/null",
            })
            harness.assert_equal(
                deleted_diff,
                "--- a/old\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n"
            )
        end,
    },
    {
        name = "handles missing trailing newlines including newline-only edits",
        run = function()
            local old_missing = diff_text.unified("alpha", "alpha\n", {
                old_label = "a/file",
                new_label = "b/file",
            })
            harness.assert_equal(
                old_missing,
                "--- a/file\n"
                    .. "+++ b/file\n"
                    .. "@@ -1 +1 @@\n"
                    .. "-alpha\n"
                    .. "\\ No newline at end of file\n"
                    .. "+alpha\n"
            )

            local new_missing = diff_text.unified("alpha\nbeta\n", "alpha\nbeta", {
                old_label = "a/file",
                new_label = "b/file",
            })
            harness.assert_equal(
                new_missing,
                "--- a/file\n"
                    .. "+++ b/file\n"
                    .. "@@ -1,2 +1,2 @@\n"
                    .. " alpha\n"
                    .. "-beta\n"
                    .. "+beta\n"
                    .. "\\ No newline at end of file\n"
            )
        end,
    },
    {
        name = "matches external diff -u output when engine is diff",
        run = function()
            local sample_pairs = {
                { old = "a\nb\nc\n", new = "a\nB\nc\nd\n" },
                { old = "same", new = "same\n" },
                { old = "one\ntwo\n", new = "one\ntwo" },
                { old = "", new = "first\nsecond\n" },
            }
            for pair_index = 1, #sample_pairs do
                local sample = sample_pairs[pair_index]
                local lua_result, lua_error = diff_text.unified(sample.old, sample.new, {
                    old_label = "a/sample",
                    new_label = "b/sample",
                    context = 2,
                    engine = "lua",
                })
                local external_result, external_error = diff_text.unified(sample.old, sample.new, {
                    old_label = "a/sample",
                    new_label = "b/sample",
                    context = 2,
                    engine = "diff",
                })
                harness.assert_equal(lua_error, nil)
                harness.assert_equal(external_error, nil)
                harness.assert_equal(lua_result, external_result, "parity mismatch for pair " .. tostring(pair_index))
            end
        end,
    },
}

return function()
    return harness.run_suite("diff_text", test_cases)
end
