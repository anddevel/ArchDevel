local pacman_keep = dofile(archdevel.config_dir .. "/../../lib/pacman_keep.lua")

local declared_packages = pacman_keep()
local has_tree = false
for index = 1, #declared_packages do
    if declared_packages[index] == "tree" then
        has_tree = true
        break
    end
end
if not has_tree then
    table.insert(declared_packages, "tree")
end

return {
    mode = "additive",
    packages = {
        pacman = declared_packages,
    },
}
