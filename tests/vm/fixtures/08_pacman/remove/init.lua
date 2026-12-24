local pacman_keep = dofile(archdevel.config_dir .. "/../../lib/pacman_keep.lua")

return {
    mode = "strict",
    packages = {
        pacman = pacman_keep({ tree = true }),
    },
}
