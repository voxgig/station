-- station validates station.json with voxgig/struct, which a generated
-- SDK carries as utility.struct.struct; a voxgig/struct checkout stands
-- in here as voxgig.struct, found by STRUCT_HOME or as a sibling.

local function structhome()
  local candidates = { '../../struct', '../struct', '/workspace/struct', '/home/user/struct' }
  local declared = os.getenv('STRUCT_HOME')
  if declared ~= nil and declared ~= '' then
    table.insert(candidates, 1, declared)
  end
  for _, candidate in ipairs(candidates) do
    local marker = io.open(candidate .. '/lua/src/struct.lua', 'r')
    if marker ~= nil then
      marker:close()
      return candidate
    end
  end
  error('station: voxgig/struct not found - set STRUCT_HOME', 0)
end

local STRUCT = structhome() .. '/lua/src/'
package.preload['voxgig.struct.regex'] = function()
  return dofile(STRUCT .. 'regex.lua')
end
package.preload['voxgig.struct'] = function()
  return dofile(STRUCT .. 'struct.lua')
end

return STRUCT
