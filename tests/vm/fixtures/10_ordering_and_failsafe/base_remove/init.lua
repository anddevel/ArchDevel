local config_dir = package.path:match("^([^;]+)/%?%.lua")
local pacman_keep = dofile(config_dir .. "/../../lib/pacman_keep.lua")

return {
  mode = "strict",
  packages = {
    pacman = pacman_keep({ base = true }),
  },
}
