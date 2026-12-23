local config_dir = package.path:match("^([^;]+)/%?%.lua")
local pacman_keep = dofile(config_dir .. "/../../lib/pacman_keep.lua")

local pkgs = pacman_keep()
local has_tree = false
for _, p in ipairs(pkgs) do
  if p == "tree" then
    has_tree = true
    break
  end
end
if not has_tree then
  table.insert(pkgs, "tree")
end

return {
  mode = "additive",
  packages = {
    pacman = pkgs,
  },
}
