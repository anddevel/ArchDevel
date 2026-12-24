local diff_text_module = require("archdevel.diff_text")

local SYSCTL_FILE_HEADER = "# Managed by archdevel custom sysctl provider\n"


local function format_sysctl_content(settings_map)
  local setting_keys = {}
  for setting_key, _ in pairs(settings_map or {}) do
    table.insert(setting_keys, setting_key)
  end
  table.sort(setting_keys)

  local output_lines = { SYSCTL_FILE_HEADER }
  for key_index = 1, #setting_keys do
    local setting_key = setting_keys[key_index]
    table.insert(output_lines, setting_key .. " = " .. tostring(settings_map[setting_key]) .. "\n")
  end
  return table.concat(output_lines), setting_keys
end


local function string_arrays_equal(left_array, right_array)
  if type(left_array) ~= "table" or type(right_array) ~= "table" then
    return false
  end
  if #left_array ~= #right_array then
    return false
  end
  for item_index = 1, #left_array do
    if left_array[item_index] ~= right_array[item_index] then
      return false
    end
  end
  return true
end


return {
  mode = "additive",

  files = {
    ["/etc/archdevel-custom-example.conf"] = {
      content = "managed=true\n",
      mode = "0644",
    },
  },

  providers = {
    sysctl = {
      title = "Sysctl Settings",
      state_key = "sysctl",
      requires_root = true,
      after = { "global_files" },
      before = { "hooks" },
      options = {
        path = "/etc/sysctl.d/99-archdevel-example.conf",
        settings = {
          ["net.ipv4.ip_forward"] = "0",
          ["vm.swappiness"] = "10",
        },
        apply_live = true,
      },
      probe = function(_normalized_config, _state_slice, plan_context)
        local target_path = plan_context.options.path
        local file_metadata, stat_error = core.stat(target_path)
        if stat_error ~= nil then
          return nil, "failed to stat '" .. target_path .. "': " .. tostring(stat_error)
        end
        if file_metadata == nil then
          return {
            exists = false,
            current_content = "",
          }
        end
        local current_content, read_error = core.read(target_path)
        if current_content == nil then
          return nil, "failed to read '" .. target_path .. "': " .. tostring(read_error)
        end
        return {
          exists = true,
          current_content = current_content,
        }
      end,
      plan = function(_normalized_config, probed_state, state_slice, plan_context)
        local target_path = plan_context.options.path
        local desired_content, setting_keys = format_sysctl_content(plan_context.options.settings)
        local current_content = probed_state.current_content or ""

        if probed_state.exists and current_content == desired_content then
          local state_matches = state_slice ~= nil
            and state_slice.path == target_path
            and string_arrays_equal(state_slice.keys, setting_keys)
          return {
            items = {},
            has_changes = false,
            state_sync = not state_matches,
            metadata = {
              path = target_path,
              desired_content = desired_content,
              keys = setting_keys,
            },
          }
        end

        local action_name = probed_state.exists and "update" or "create"
        local old_label = probed_state.exists and ("a" .. target_path) or "/dev/null"
        local unified_diff = diff_text_module.unified(current_content, desired_content, {
          old_label = old_label,
          new_label = "b" .. target_path,
        })
        return {
          items = {
            {
              action = action_name,
              target = target_path,
              detail = tostring(#setting_keys) .. " setting(s)",
              diff = unified_diff,
            },
          },
          has_changes = true,
          metadata = {
            path = target_path,
            desired_content = desired_content,
            keys = setting_keys,
          },
        }
      end,
      apply = function(provider_plan, apply_context)
        local plan_metadata = provider_plan.metadata or {}
        local target_path = plan_metadata.path
        local desired_content = plan_metadata.desired_content
        local setting_keys = plan_metadata.keys or {}

        if provider_plan.has_changes then
          local written_ok, write_error = core.write_atomic(target_path, desired_content, { mode = "0644" })
          if not written_ok then
            return nil, "failed to write '" .. target_path .. "': " .. tostring(write_error)
          end
          if apply_context.options.apply_live then
            local reload_result, spawn_error = core.exec({ "sysctl", "--load", target_path }, { capture = true })
            if reload_result == nil then
              return nil, "failed to run sysctl --load: " .. tostring(spawn_error)
            end
            if reload_result.code ~= 0 then
              return nil, "sysctl --load failed with status " .. tostring(reload_result.code)
            end
          end
        end

        return {
          path = target_path,
          keys = setting_keys,
        }, nil, { mutated = provider_plan.has_changes }
      end,
    },
  },
}
