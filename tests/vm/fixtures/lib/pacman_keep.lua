-- Returns a list of currently explicitly-installed pacman packages,
-- optionally excluding package names listed as keys in `exclude`.
-- Safe to call on non-Arch hosts or when pacman is absent (returns {}).
return function(exclude)
  exclude = exclude or {}
  local pkgs = {}
  local pipe = io.popen("pacman -Qqe 2>/dev/null")
  if not pipe then
    return pkgs
  end
  for line in pipe:lines() do
    local pkg = line:match("^%s*(.-)%s*$")
    if pkg ~= "" and not exclude[pkg] then
      table.insert(pkgs, pkg)
    end
  end
  pipe:close()
  return pkgs
end
