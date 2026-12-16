-- station resolves through the sekreto a generated SDK carries; a
-- voxgig/sekreto checkout stands in here as sekreto, on a voxgig/plugin
-- checkout, found by SEKRETO_HOME and PLUGIN_HOME or as siblings.
-- STATION_SEKRETO=off leaves both off the path, so the station is env-only.

local function home(var, name, marker)
  local candidates = { '../../' .. name, '../' .. name, '/workspace/' .. name, '/home/user/' .. name }
  local declared = os.getenv(var)
  if declared ~= nil and declared ~= '' then
    table.insert(candidates, 1, declared)
  end
  for _, candidate in ipairs(candidates) do
    local found = io.open(candidate .. marker, 'r')
    if found ~= nil then
      found:close()
      return candidate
    end
  end
  error('station: voxgig/' .. name .. ' not found - set ' .. var, 0)
end

if 'off' == os.getenv('STATION_SEKRETO') then
  return nil
end

local SEKRETO = home('SEKRETO_HOME', 'sekreto', '/lua/src/sekreto.lua')
local PLUGIN = home('PLUGIN_HOME', 'plugin', '/lua/src/plugin.lua')
package.path = SEKRETO .. '/lua/src/?.lua;' .. PLUGIN .. '/lua/src/?.lua;' .. package.path

return SEKRETO
