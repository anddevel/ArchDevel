local config_dir = package.path:match("^([^;]+)/%?%.lua")
local pacman_keep = dofile(config_dir .. "/../../lib/pacman_keep.lua")

local exclude = {}
local pipe = io.popen("pacman -Qoq /usr/lib/modules/*/vmlinuz 2>/dev/null")
if pipe then
  for line in pipe:lines() do
    local pkg = line:match("^%s*(.-)%s*$")
    if pkg ~= "" then
      exclude[pkg] = true
    end
  end
  pipe:close()
end

return {
  mode = "strict",
  packages = {
    pacman = pacman_keep(exclude),
  },
}
