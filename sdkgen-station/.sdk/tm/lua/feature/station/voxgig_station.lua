-- voxgig/station - one control surface for outbound integrations (Lua port).
--
-- The station library core, solo mode (design D1): fully functional
-- in-process with no other component running. The proxy (D2) is a
-- deferred amplifier - `require` therefore fails on the operation path
-- (design station.md 2.1/14), and `auto` degrades to solo with one
-- warning event.
--
-- A port of typescript/src/*.ts, which is canonical, in one module -
-- idiomatic for a single-file Lua rock and for vendoring. SDK-facing
-- seams follow the generated Lua SDKs' conventions: the transport is a
-- function returning a (response, err) MULTI-RETURN pair - errors are
-- values, never raised, and this middleware propagates both slots;
-- client mode is client.mode; per-op state rides the
-- 'station$' slot on the SDK's own ctx table; hooks are dispatched by
-- literal method-name lookup, so the adapter is just a table carrying
-- those method names.
--
-- Secrets resolve through sekreto where one is loaded: a generated SDK
-- carries sekreto's lua port as feature.secrets.sekreto for its own
-- `secrets` feature. Without it the broker reads the chain's env stores
-- alone, under envkey(name), and says so (design station.md 2.2).
--
-- Canonical serialization does not - cannot - rely on pairs() order
-- (design station.md 4 calls Lua out by name): keys are collected and
-- sorted by `bytes_less`, as Lua's own `<` follows the process's locale.
-- Lua tables also cannot hold nil and cannot tell an empty list from an
-- empty map, so the module carries the standard sentinels: M.NULL for a
-- present JSON null, and M.map{}/M.list{} taggers using the dkjson
-- __jsontype metatable convention so tagged values interoperate with
-- the SDKs' own dkjson-decoded config.
--
-- NOTE ON COPIES: the canonical source of this library lives in the
-- voxgig/station repo at lua/src/voxgig_station.lua. The sdkgen-station
-- package carries a VENDORED copy under
-- .sdk/tm/lua/feature/station/voxgig_station.lua (LuaRocks has no
-- voxgig-station rock yet, and a rockspec dependency on a nonexistent
-- package would break every consumer install). Edit HERE first, then
-- refresh the vendored copy - the two must stay byte-identical.

local M = {}

M.VERSION = '0.6.0'


-- ---------------------------------------------------------------------
-- Value model: NULL sentinel + map/list tagging
-- ---------------------------------------------------------------------

-- A present JSON null (Lua tables cannot hold nil).
M.NULL = setmetatable({}, { __tostring = function() return 'null' end })

local MAP_MT = { __jsontype = 'object' }
local LIST_MT = { __jsontype = 'array' }

-- Tag a table as a JSON object (survives emptiness).
function M.map(t)
  return setmetatable(t or {}, MAP_MT)
end

-- Tag a table as a JSON array (survives emptiness).
function M.list(t)
  return setmetatable(t or {}, LIST_MT)
end

local function jsontype(t)
  local mt = getmetatable(t)
  return type(mt) == 'table' and mt.__jsontype or nil
end

-- Is this table a list? Tag wins; untagged non-empty tables count as a
-- list when their keys are exactly 1..n.
function M.islist(t)
  if type(t) ~= 'table' or t == M.NULL then
    return false
  end
  local tag = jsontype(t)
  if tag ~= nil then
    return 'array' == tag
  end
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n > 0 and n == #t
end

function M.ismap(t)
  return type(t) == 'table' and t ~= M.NULL and not M.islist(t)
end

-- nil and NULL both read as "no value" on config surfaces.
local function isnil(v)
  return v == nil or v == M.NULL
end

-- Read a map entry, treating NULL as absent.
local function getk(t, k)
  if type(t) ~= 'table' or t == M.NULL then
    return nil
  end
  local v = t[k]
  if v == M.NULL then
    return nil
  end
  return v
end

-- An application may set a locale, and string.upper, string.lower, `<` on
-- strings and the classes %a, %w and %s follow it: in Turkish the capital
-- of `i` is not `I`. These do as the C locale does.
local UPPER, LOWER = {}, {}
for b = string.byte('A'), string.byte('Z') do
  local capital, small = string.char(b), string.char(b + 32)
  UPPER[small], LOWER[capital] = capital, small
end

local function upper(s)
  return (string.gsub(s, '[a-z]', UPPER))
end

local function lower(s)
  return (string.gsub(s, '[A-Z]', LOWER))
end

local function trim(s)
  return (string.match(s, '^[ \t-\r]*(.-)[ \t-\r]*$'))
end

local function bytes_less(a, b)
  for i = 1, math.min(#a, #b) do
    local x, y = string.byte(a, i), string.byte(b, i)
    if x ~= y then
      return x < y
    end
  end
  return #a < #b
end

-- Sorted string keys of a map (byte order - never pairs() order).
local function sortedkeys(t)
  local keys = {}
  if type(t) == 'table' then
    for k in pairs(t) do
      if type(k) == 'string' then
        keys[#keys + 1] = k
      end
    end
  end
  table.sort(keys, bytes_less)
  return keys
end

local function shallowcopy(t)
  local out = {}
  if type(t) == 'table' then
    for k, v in pairs(t) do
      out[k] = v
    end
  end
  return out
end

-- Literal (non-pattern) replace-all.
local function replaceall(s, find, rep)
  if find == '' then
    return s
  end
  local out, i = {}, 1
  while true do
    local a, b = string.find(s, find, i, true)
    if a == nil then
      break
    end
    out[#out + 1] = string.sub(s, i, a - 1)
    out[#out + 1] = rep
    i = b + 1
  end
  out[#out + 1] = string.sub(s, i)
  return table.concat(out)
end

-- Wall-clock milliseconds: luasocket's gettime when present (the SDKs
-- already optionally depend on it), else whole-second os.time - event
-- timestamps stay truthful either way, durations just get coarse.
local socket_ok, socket = pcall(require, 'socket')
local function now_ms()
  if socket_ok and type(socket) == 'table' and type(socket.gettime) == 'function' then
    return math.floor(socket.gettime() * 1000)
  end
  return os.time() * 1000
end


-- ---------------------------------------------------------------------
-- Errors (design station.md 14): <subject>_<condition>, absence as
-- no_<thing>, gates as _allow. The `errors` corpus section pins the
-- exact strings.
-- ---------------------------------------------------------------------

local CODES = {
  'station_no_proxy',
  'station_secret_no_value',
  'station_secret_error',
  'station_secret_name',
  'station_host_allow',
  'station_blocked',
  'station_grant_expired',
  'station_wrap_order',
  'station_protocol',
  'station_no_plugin',
  'station_no_entity',
  'station_no_op',
  'station_agent_allow',
  'station_body_limit',
  'station_replay_lossy',
  'station_open_conflict',
  'station_bound_twice',

  -- Declarative config (design 6.4). Only the reference ports raise
  -- the config-validation codes so far (Stage 1); the catalog is
  -- repo-wide, so every port knows them.
  'station_config_invalid',
  'station_config_secret',
  'station_secret_collision',
  'station_feature_reserved',

  -- Instances (design 6.4). `as` is a tag, not a free name.
  'station_instance_api',

  -- The declarative front door (design 6.4). Availability errors are
  -- fatal at first use, not at open().
  'station_no_instance',
  'station_instance_inactive',
  'station_sdk_load',
  'station_no_factory',
  'station_factory_conflict',

  -- Features (design 8.4, 8.5).
  'station_feature_unknown',
  'station_feature_option',
  'station_feature_order',

  -- The allowlist, station's own (design 16).
  'station_op_allow',
  'station_method_allow',
}

local CODESET = {}
for _, code in ipairs(CODES) do
  CODESET[code] = true
end

function M.known_code(code)
  return CODESET[code] == true
end

local ERROR_MT = {
  __tostring = function(err)
    return err.message
  end,
}

-- A station error VALUE: a table, so a raised one stays distinguishable
-- from plain-string errors, with .code and .message like the ts
-- StationError (message carries the code prefix).
function M.make_error(code, msg)
  return setmetatable({
    is_station_error = true,
    name = 'StationError',
    code = code,
    message = code .. ': ' .. msg,
    msg = code .. ': ' .. msg,
  }, ERROR_MT)
end

function M.is_station_error(err)
  return type(err) == 'table' and err.is_station_error == true
end

-- Raise a station error (construction-path failures raise; the
-- transport path returns (nil, err) instead - the SDKs' convention).
local function fail(code, msg)
  error(M.make_error(code, msg), 0)
end

M.fail = fail


-- ---------------------------------------------------------------------
-- Identity: envtoken / secret names (design station.md 5.1)
-- ---------------------------------------------------------------------

-- The ONLY way to build an env-var token in station, mirroring sdkgen's
-- packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
-- `secretname` corpus section pins the round-trip against sekreto's
-- envkey() and sdkgen's envName() - the one place three grammars meet.
function M.envtoken(name)
  local s = upper(tostring(name == nil and '' or name))
  s = string.gsub(s, '[^A-Z0-9]+', '_')
  s = string.gsub(s, '^_+', '')
  s = string.gsub(s, '_+$', '')
  return s
end

-- The default sekreto name for a plugin (design station.md 5.1):
-- envtoken(slug) lowercased, plus '.apikey'. envkey() then yields
-- exactly the env var the SDK's README documents:
-- gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential, Basic's
-- password, takes '.secret'.
function M.secretname_default(slug, index)
  return lower(M.envtoken(slug)) .. (index == 1 and '.secret' or '.apikey')
end

-- Best-effort slug from a camel name, for SDKs whose embedded config
-- predates main.slug (design station.md 4 legacy sentinels). The hyphen
-- caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
-- 'voxgig-solardemo' - callers surface a warning event when this path
-- is taken.
local function legacy_slug(name)
  return lower(tostring(name == nil and '' or name))
end

-- Is this a well-formed secret name? sekreto's grammar, restated for a
-- station with no sekreto loaded: dot-separated segments of [a-z0-9_]+.
function M.validname(name)
  if type(name) ~= 'string' or #name == 0 then
    return false
  end
  for part in string.gmatch(name .. '.', '(.-)%.') do
    if not string.match(part, '^[a-z0-9_]+$') then
      return false
    end
  end
  return true
end

-- The environment-variable key for a name: api.token -> API_TOKEN
-- (sekreto's envkey mapping - the one store mapping an env-only library
-- legitimately carries, because it is the mapping it reads by).
function M.envkey(name)
  if not M.validname(name) then
    fail('station_secret_error', 'invalid secret name: ' .. tostring(name))
  end
  return upper((string.gsub(name, '%.', '_')))
end


-- ---------------------------------------------------------------------
-- JSON: canonical serializer + a small strict parser
-- ---------------------------------------------------------------------

local JSON_ESCAPE = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

-- Bytes read as UTF-8, each malformed byte replaced, as a reader would.
local function as_text(s)
  if utf8.len(s) ~= nil then
    return s
  end
  local out, i = {}, 1
  while i <= #s do
    local _, bad = utf8.len(s, i)
    if bad == nil then
      out[#out + 1] = string.sub(s, i)
      break
    end
    out[#out + 1] = string.sub(s, i, bad - 1)
    out[#out + 1] = '\239\191\189'
    i = bad + 1
  end
  return table.concat(out)
end

local function escape_string(s)
  return (string.gsub(as_text(s), '[%z\1-\31"\\]', function(c)
    return JSON_ESCAPE[c] or string.format('\\u%04x', string.byte(c))
  end))
end

local function digits_up(digits)
  local head, nines = string.match(digits, '^(%d-)(9*)$')
  local last = string.sub(head, -1)
  local raised = last == '' and '1' or string.sub(head, 1, -2) .. (tonumber(last) + 1)
  return raised .. string.rep('0', #nines)
end

-- The fewest digits that read back as the number, and where the point
-- falls among them: number = 0.digits x 10^point.
local function shortest_digits(num)
  for places = 0, 16 do
    local mantissa, exp = string.match(string.format('%.' .. places .. 'e', num), '^(.-)e(.+)$')
    local digits = string.gsub(mantissa, '%D', '')
    local scale = tonumber(exp) - places
    local read = tonumber(digits .. 'e' .. scale)
    -- A power of two has a narrower gap below it than above, so its
    -- shortest digits can lie above it while the nearest lie below.
    if read < num then
      local up = digits_up(digits)
      if tonumber(up .. 'e' .. scale) == num then
        digits, read = up, num
      end
    end
    if read == num then
      return digits, #digits + scale
    end
  end
end

-- Number::toString's text of the double nearest the number, which
-- JSON.stringify writes for a finite one. Lua's own text keeps 14 digits,
-- which can name another number.
local function number_text(v)
  if math.type(v) == 'integer' and -2 ^ 53 <= v and v <= 2 ^ 53 then
    return string.format('%d', v)
  end
  local num = v + 0.0
  if num ~= num then
    return 'NaN'
  elseif num == math.huge or num == -math.huge then
    return num < 0 and '-Infinity' or 'Infinity'
  end

  local sign = num < 0 and '-' or ''
  local digits, point = shortest_digits(math.abs(num))
  local k = #digits
  if k <= point and point <= 21 then
    return sign .. digits .. string.rep('0', point - k)
  elseif 0 < point and point <= 21 then
    return sign .. string.sub(digits, 1, point) .. '.' .. string.sub(digits, point + 1)
  elseif -6 < point and point <= 0 then
    return sign .. '0.' .. string.rep('0', -point) .. digits
  end
  local exp = point - 1
  return sign .. string.sub(digits, 1, 1) .. (1 < k and '.' .. string.sub(digits, 2) or '')
    .. (0 <= exp and 'e+' or 'e-') .. math.abs(exp)
end

-- What String(value) gives in JavaScript, for a value JSON can hold.
local function value_text(v)
  if v == nil or v == M.NULL then
    return 'null'
  end
  if type(v) == 'number' then
    return number_text(v)
  end
  if M.islist(v) then
    local texts = {}
    for i, one in ipairs(v) do
      texts[i] = one == M.NULL and '' or value_text(one)
    end
    return table.concat(texts, ',')
  end
  return type(v) == 'table' and '[object Object]' or tostring(v)
end

-- The text of a field for which 0 and false are none.
local function text_or_none(v)
  if v == nil or v == M.NULL or v == false or v == 0 then
    return ''
  end
  return value_text(v)
end

-- Past any double.
local EXPONENT_MAX = 1000000000

-- The number a whole part, a fraction and an exponent make. tonumber wants
-- the locale's own point in a text of more than 200 characters, so it is
-- given none.
local function decimal(whole, part, exp)
  local shift = '' == exp and 0 or tonumber(exp)
  shift = math.max(-EXPONENT_MAX, math.min(EXPONENT_MAX, shift))
  return tonumber(whole .. part .. 'e' .. string.format('%.0f', shift - #part))
end

local function serialize_number(v)
  if v ~= v or v == math.huge or v == -math.huge then
    return 'null'
  end
  return number_text(v)
end

-- Canonical serialization (design station.md 4): UTF-8, object keys
-- sorted bytewise, no insignificant whitespace, minimal JSON escaping.
-- The proxy dedupes registrations by a hash of this, so every language
-- must produce identical bytes - the `canonical` corpus section carries
-- the adversarial cases. nil never occurs inside a Lua table (absent is
-- absent by construction); a present null is the M.NULL sentinel.
function M.canonical_serialize(value)
  if value == nil or value == M.NULL then
    return 'null'
  end
  local t = type(value)
  if t == 'boolean' then
    return value and 'true' or 'false'
  end
  if t == 'number' then
    return serialize_number(value)
  end
  if t == 'string' then
    return '"' .. escape_string(value) .. '"'
  end
  if t == 'table' then
    if M.islist(value) then
      local parts = {}
      for i = 1, #value do
        parts[i] = M.canonical_serialize(value[i])
      end
      return '[' .. table.concat(parts, ',') .. ']'
    end
    local keys = {}
    for k in pairs(value) do
      keys[#keys + 1] = tostring(k)
    end
    table.sort(keys, bytes_less)
    local parts = {}
    for _, k in ipairs(keys) do
      local v = value[k]
      if v == nil then
        v = value[tonumber(k)]
      end
      parts[#parts + 1] = '"' .. escape_string(k) .. '":' .. M.canonical_serialize(v)
    end
    return '{' .. table.concat(parts, ',') .. '}'
  end
  error('station: cannot serialize a ' .. t, 0)
end

-- JSON.stringify's rendering, as the canonical's message has it.
local function stringify(v)
  if type(v) == 'function' then
    return 'undefined'
  end
  local ok, text = pcall(M.canonical_serialize, v)
  return ok and text or tostring(v)
end

-- A small strict JSON parser (station.json profiles; the library must
-- not depend on dkjson being installed - inside a generated SDK it is,
-- standalone it may not be). Objects come back tagged M.map, arrays
-- M.list, null as M.NULL.
local function json_parse(text)
  local pos = 1
  local n = #text

  local function err_at(msg)
    error('station: invalid JSON at ' .. pos .. ': ' .. msg, 0)
  end

  local function skip_ws()
    while pos <= n do
      local c = string.byte(text, pos)
      if c == 32 or c == 9 or c == 10 or c == 13 then
        pos = pos + 1
      else
        break
      end
    end
  end

  -- A surrogate with no partner has no UTF-8 form and reads as U+FFFD.
  local function utf8_encode(cp)
    if cp >= 0xD800 and cp <= 0xDFFF then
      cp = 0xFFFD
    end
    if cp < 0x80 then
      return string.char(cp)
    elseif cp < 0x800 then
      return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F))
    elseif cp < 0x10000 then
      return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
    end
    return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
      0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
  end

  local parse_value

  local function parse_string()
    pos = pos + 1
    local out = {}
    while true do
      if pos > n then
        err_at('unterminated string')
      end
      local c = string.sub(text, pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == '\\' then
        local e = string.sub(text, pos + 1, pos + 1)
        pos = pos + 2
        if e == 'u' then
          local hex = string.sub(text, pos, pos + 3)
          if not string.match(hex, '^%x%x%x%x$') then
            err_at('bad \\u escape')
          end
          local cp = tonumber(hex, 16)
          pos = pos + 4
          if cp >= 0xD800 and cp <= 0xDBFF and string.sub(text, pos, pos + 1) == '\\u' then
            local hex2 = string.sub(text, pos + 2, pos + 5)
            if string.match(hex2, '^%x%x%x%x$') then
              local lo = tonumber(hex2, 16)
              if lo >= 0xDC00 and lo <= 0xDFFF then
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                pos = pos + 6
              end
            end
          end
          out[#out + 1] = utf8_encode(cp)
        elseif e == '"' or e == '\\' or e == '/' then
          out[#out + 1] = e
        elseif e == 'b' then
          out[#out + 1] = '\b'
        elseif e == 'f' then
          out[#out + 1] = '\f'
        elseif e == 'n' then
          out[#out + 1] = '\n'
        elseif e == 'r' then
          out[#out + 1] = '\r'
        elseif e == 't' then
          out[#out + 1] = '\t'
        else
          err_at('bad escape')
        end
      elseif string.byte(c) < 32 then
        err_at('control character in string')
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
  end

  -- What this leaves of `01` or `1.` cannot follow a value.
  local function parse_number()
    local whole = string.match(text, '^-?[1-9]%d*', pos) or string.match(text, '^-?0', pos)
    if whole == nil then
      err_at('bad number')
    end
    pos = pos + #whole
    local part = string.match(text, '^%.(%d+)', pos)
    pos = pos + (part and 1 + #part or 0)
    local exp = string.match(text, '^[eE]([+-]?%d+)', pos)
    pos = pos + (exp and 1 + #exp or 0)
    if part == nil and exp == nil then
      local i = math.tointeger(tonumber(whole))
      if i ~= nil then
        return i
      end
    end
    return decimal(whole, part or '', exp or '')
  end

  parse_value = function()
    skip_ws()
    if pos > n then
      err_at('unexpected end')
    end
    local c = string.sub(text, pos, pos)
    if c == '{' then
      pos = pos + 1
      local out = M.map({})
      skip_ws()
      if string.sub(text, pos, pos) == '}' then
        pos = pos + 1
        return out
      end
      while true do
        skip_ws()
        if string.sub(text, pos, pos) ~= '"' then
          err_at('expected key')
        end
        local key = parse_string()
        skip_ws()
        if string.sub(text, pos, pos) ~= ':' then
          err_at('expected :')
        end
        pos = pos + 1
        out[key] = parse_value()
        skip_ws()
        local d = string.sub(text, pos, pos)
        if d == ',' then
          pos = pos + 1
        elseif d == '}' then
          pos = pos + 1
          return out
        else
          err_at('expected , or }')
        end
      end
    elseif c == '[' then
      pos = pos + 1
      local out = M.list({})
      skip_ws()
      if string.sub(text, pos, pos) == ']' then
        pos = pos + 1
        return out
      end
      while true do
        out[#out + 1] = parse_value()
        skip_ws()
        local d = string.sub(text, pos, pos)
        if d == ',' then
          pos = pos + 1
        elseif d == ']' then
          pos = pos + 1
          return out
        else
          err_at('expected , or ]')
        end
      end
    elseif c == '"' then
      return parse_string()
    elseif string.sub(text, pos, pos + 3) == 'true' then
      pos = pos + 4
      return true
    elseif string.sub(text, pos, pos + 4) == 'false' then
      pos = pos + 5
      return false
    elseif string.sub(text, pos, pos + 3) == 'null' then
      pos = pos + 4
      return M.NULL
    else
      return parse_number()
    end
  end

  local out = parse_value()
  skip_ws()
  if pos <= n then
    err_at('trailing content')
  end
  return out
end

M.parse_json = json_parse


-- ---------------------------------------------------------------------
-- Descriptor (design station.md 4): a view over the SDK's embedded
-- config, normalized - never a second model.
-- ---------------------------------------------------------------------

-- Normalize a generated SDK's embedded config into descriptor v1. The
-- config is the one every SDK carries (config.main / .feature /
-- .options / .entity - dkjson-decoded above the size threshold, a plain
-- table literal below it; both shapes land here). Returns the
-- descriptor plus a list of legacy warnings (multi-return, the Lua
-- idiom).
local function nonempty(v)
  return type(v) == 'string' and v ~= ''
end

-- A path parameter is written `:name`, or `{name}` as sdkgen writes it.
local function param_of(part)
  if type(part) ~= 'string' then
    return nil
  end
  if string.sub(part, 1, 1) == ':' then
    return string.sub(part, 2)
  end
  if #part >= 2 and string.sub(part, 1, 1) == '{' and string.sub(part, -1) == '}' then
    return string.sub(part, 2, -2)
  end
  return nil
end

-- A type is a backticked struct sentinel, or a `$ONE` list of them.
local function kind_of(t)
  if type(t) == 'string' then
    if #t >= 3 and string.sub(t, 1, 2) == '`$' and string.sub(t, -1) == '`' then
      return string.sub(t, 3, -2)
    end
    return t
  end
  if M.islist(t) and #t == 2 and t[1] == '`$ONE`' and M.islist(t[2]) then
    local kinds = {}
    for i, member in ipairs(t[2]) do
      kinds[i] = kind_of(member)
    end
    return table.concat(kinds, '|')
  end
  return ''
end

local CREDENTIAL_KINDS = { apikey = true, bearer = true, basic = true, hmac = true }

-- The scheme whose `needs` are the config's, else the first.
local function primary_scheme(config)
  local schemes = {}
  local declared = getk(config, 'schemes')
  if M.islist(declared) then
    for _, scheme in ipairs(declared) do
      if M.ismap(scheme) then
        schemes[#schemes + 1] = scheme
      end
    end
  end
  local needs = getk(config, 'needs')
  for _, scheme in ipairs(schemes) do
    local own = getk(scheme, 'needs')
    if M.islist(own) and needs ~= nil and M.canonical_serialize(own) == M.canonical_serialize(needs) then
      return scheme
    end
  end
  return schemes[1]
end

local function credential_kind(declared, opts, where)
  if CREDENTIAL_KINDS[declared] then
    return declared
  end
  if getk(opts, 'basic') == true then
    return 'basic'
  end
  local prefix = getk(opts, 'prefix')
  if lower(value_text(prefix or '')) == 'bearer' and (where == nil or where == 'header') then
    return 'bearer'
  end
  return 'apikey'
end

-- sdkgen writes `auth.name` and `auth.in` only where they differ from a
-- header named Authorization, and its newer configs `in` on the scheme
-- alone.
local function auth_of(config, slug)
  local opts = getk(getk(config, 'options') or {}, 'auth')
  local active = not isnil(opts) and getk(opts, 'active') ~= false
  local auth = M.map({
    active = active,
    prefix = text_or_none(getk(opts, 'prefix')),
    secretname = M.secretname_default(slug),
    credential = M.list({}),
  })
  if not active then
    return auth
  end

  local primary = primary_scheme(config) or {}
  if nonempty(getk(opts, 'name')) then
    auth.name = getk(opts, 'name')
  end
  local where = getk(opts, 'in')
  if not nonempty(where) then
    where = getk(getk(primary, 'auth') or {}, 'in')
  end
  if nonempty(where) then
    auth['in'] = where
  end

  auth.kind = credential_kind(getk(primary, 'kind'), opts, where)

  local names = {}
  local needs = getk(config, 'needs')
  if M.islist(needs) and #needs > 0 then
    for i = 1, math.min(2, #needs) do
      names[i] = value_text(needs[i])
    end
  else
    names = auth.kind == 'basic' and { 'apikey', 'secret' } or { 'apikey' }
  end
  for i, option in ipairs(names) do
    auth.credential[i] = M.map({ option = option, secretname = M.secretname_default(slug, i - 1) })
  end
  return auth
end

function M.normalize_descriptor(config, active_features)
  local warnings = {}
  local main = getk(config, 'main') or {}
  local options = getk(config, 'options') or {}

  local name = text_or_none(getk(main, 'name'))
  local slug = getk(main, 'slug')
  slug = isnil(slug) and '' or value_text(slug)
  if slug == '' then
    slug = legacy_slug(name)
    warnings[#warnings + 1] = 'descriptor: legacy config has no main.slug; derived "' ..
      slug .. '" from the camel name - hyphens in the original name are lost'
  end

  local version = getk(main, 'version')
  version = isnil(version) and '0.0.0' or value_text(version)
  local target = getk(main, 'target')
  target = isnil(target) and 'unknown' or value_text(target)

  local server = M.list({})
  local svr = getk(options, 'server') or {}
  if M.ismap(getk(svr, 'variable')) then
    svr = getk(svr, 'variable')
  end
  for _, k in ipairs(sortedkeys(svr)) do
    server[#server + 1] = M.map({ name = k, value = value_text(svr[k]) })
  end

  local auth = auth_of(config, slug)

  local entities = M.map({})
  local entdefs = getk(config, 'entity') or {}
  for _, ename in ipairs(sortedkeys(entdefs)) do
    local e = getk(entdefs, ename) or {}

    local fields = M.map({})
    local fdefs = getk(e, 'fields')
    if type(fdefs) == 'table' then
      for _, f in ipairs(fdefs) do
        local fname = getk(f, 'name')
        if not isnil(fname) then
          local kind = getk(f, 'kind')
          local field = M.map({
            kind = nonempty(kind) and kind or kind_of(getk(f, 'type')),
          })
          if getk(f, 'req') == true then
            field.req = true
          end
          fields[value_text(fname)] = field
        end
      end
    end

    local ops = M.map({})
    local opdefs = getk(e, 'op') or {}
    for _, opname in ipairs(sortedkeys(opdefs)) do
      local op = getk(opdefs, opname) or {}
      local points = M.list({})
      local pdefs = getk(op, 'points')
      if type(pdefs) == 'table' then
        for _, p in ipairs(pdefs) do
          if type(p) == 'table' and p ~= M.NULL then
            local params = M.list({})
            local parts = getk(p, 'parts')
            if type(parts) == 'table' then
              for _, part in ipairs(parts) do
                local param = param_of(part)
                if param ~= nil then
                  params[#params + 1] = param
                end
              end
            end
            local orig = text_or_none(getk(p, 'orig'))
            local point = M.map({
              method = text_or_none(getk(p, 'method')),
              path = orig == '' and text_or_none(getk(p, 'path')) or orig,
              params = params,
            })
            local sel = getk(p, 'select')
            if sel ~= nil then
              point.select = sel
            end
            points[#points + 1] = point
          end
        end
      end
      ops[opname] = M.map({ points = points })
    end

    entities[ename] = M.map({ fields = fields, ops = ops })
  end

  local features = M.list({})
  local fdefs = getk(config, 'feature') or {}
  local factive = type(active_features) == 'table' and active_features or {}
  -- design 7.4: each row carries the feature's declared schema and its
  -- transport role.
  for _, fname in ipairs(sortedkeys(fdefs)) do
    local fopts = getk(factive, fname)
    local fdef = getk(fdefs, fname)
    local row = M.map({
      name = fname,
      active = type(fopts) == 'table' and getk(fopts, 'active') == true,
    })
    for _, key in ipairs({ 'options', 'optspec' }) do
      if M.ismap(getk(fdef, key)) then
        row[key] = getk(fdef, key)
      end
    end
    if type(getk(fdef, 'strict')) == 'boolean' then
      row.strict = getk(fdef, 'strict')
    end
    local transport = getk(fdef, 'transport')
    if transport ~= nil and value_text(transport) ~= '' then
      row.transport = value_text(transport)
    end
    features[#features + 1] = row
  end

  local descriptor = M.map({
    station = 1,
    name = name,
    slug = slug,
    envtoken = M.envtoken(slug),
    version = version,
    target = target,
    base = text_or_none(getk(options, 'base')),
    server = server,
    auth = auth,
    entities = entities,
    features = features,
  })

  return descriptor, warnings
end


-- ---------------------------------------------------------------------
-- Profiles (design station.md 3.5): station.json lookup + resolution
-- ---------------------------------------------------------------------

local function file_exists(path)
  local handle = io.open(path, 'r')
  if handle ~= nil then
    handle:close()
    return true
  end
  return false
end

-- A directory (or file) exists when the no-op rename succeeds - Lua's
-- stdlib has no stat, and io.open refuses directories on POSIX.
local function path_exists(path)
  if file_exists(path) then
    return true
  end
  local ok = os.rename(path, path)
  return ok == true
end

-- station.json lookup: cwd upward to the repo root, then
-- ~/.voxgig/station.json (design station.md 3.5). A repo root is where
-- .git lives; the stdlib has no cwd, so the walk is relative
-- ('.', '..', '../..', ...) and bounded.
function M.find_config_file(from)
  local dir = from == nil and '.' or from
  for _ = 1, 16 do
    local candidate = dir .. '/station.json'
    if file_exists(candidate) then
      return candidate
    end
    if path_exists(dir .. '/.git') then
      break
    end
    dir = dir .. '/..'
  end
  local home = os.getenv('HOME')
  if home ~= nil and home ~= '' then
    local candidate = home .. '/.voxgig/station.json'
    if file_exists(candidate) then
      return candidate
    end
  end
  return nil
end

function M.load_config(from)
  local file = M.find_config_file(from)
  if file == nil then
    return nil
  end
  local handle = io.open(file, 'r')
  if handle == nil then
    return nil
  end
  local text = handle:read('a')
  handle:close()
  return M.parse_config(text, file)
end

-- Which side of the repo's review boundary station.json came from (6.3):
-- 'user' for ~/.voxgig/station.json, else 'repo', or 'none'.
function M.config_scope(from)
  local file = M.find_config_file(from)
  if file == nil then
    return 'none'
  end
  local home = os.getenv('HOME')
  if home ~= nil and home ~= '' and file == home .. '/.voxgig/station.json' then
    return 'user'
  end
  return 'repo'
end

local function escaped_unit(text, at)
  if string.sub(text, at, at + 1) ~= '\\u' then
    return -1
  end
  local hex = string.sub(text, at + 2, at + 5)
  if not string.match(hex, '^%x%x%x%x$') then
    return -1
  end
  return tonumber(hex, 16)
end

local function high_surrogate(unit)
  return unit >= 0xD800 and unit <= 0xDBFF
end

local function low_surrogate(unit)
  return unit >= 0xDC00 and unit <= 0xDFFF
end

-- The first closed string literal, quotes included, holding a \u escape
-- for a surrogate that is not half of an escaped pair. Read by byte: no
-- byte of a multibyte character is a quote or a backslash.
local function unpaired_surrogate(text)
  local start = nil
  local unpaired = false
  local i = 1
  while i <= #text do
    local c = string.sub(text, i, i)
    if start == nil then
      if c == '"' then
        start = i
        unpaired = false
      end
    elseif c == '"' then
      if unpaired then
        return string.sub(text, start, i)
      end
      start = nil
    elseif c == '\\' then
      local unit = escaped_unit(text, i)
      if high_surrogate(unit) and low_surrogate(escaped_unit(text, i + 6)) then
        i = i + 11
      elseif high_surrogate(unit) or low_surrogate(unit) then
        unpaired = true
        i = i + 5
      else
        i = i + 1
      end
    end
    i = i + 1
  end
  return nil
end

-- A file that is not JSON is a config error, not a raw parser error
-- escaping open(). Decoders disagree about an unpaired surrogate escape,
-- which I-JSON forbids, so the text is scanned before it is decoded.
function M.parse_config(text, file)
  local where = 'station.json' .. (file == nil and '' or ' at ' .. file)
  -- Not every Lua's utf8.len refuses an encoded surrogate.
  if utf8.len(text) == nil or string.find(text, '\xED[\xA0-\xBF]') then
    fail('station_config_invalid', where .. ' is not UTF-8')
  end
  local literal = unpaired_surrogate(text)
  if literal ~= nil then
    fail('station_config_invalid',
      where .. ' has an unpaired surrogate escape in ' .. literal)
  end
  local ok, parsed = pcall(json_parse, text)
  if not ok then
    fail('station_config_invalid', where .. ' is not valid JSON: ' .. tostring(parsed))
  end
  return parsed
end

-- Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
-- else 'default' (design station.md 3.5 - open() opts outrank env vars).
function M.select_profile(opt_profile)
  if type(opt_profile) == 'string' and opt_profile ~= '' then
    return opt_profile
  end
  local env = os.getenv('VOXGIG_STATION_PROFILE')
  if env ~= nil and env ~= '' then
    return env
  end
  return 'default'
end

-- Block-level defaults, applied ONCE to the fully merged instance,
-- never to a block before the merge (design 3.3, 4.2). Factories, so
-- every application gets a FRESH feature map - and `active` is a real
-- JSON boolean true, which the canonical serializer keeps as `true`.
local BLOCK_DEFAULTS = {
  active = function()
    return true
  end,
  feature = function()
    return M.map({})
  end,
}

-- The one block key carrying the timing rule: applied AFTER the merge,
-- never before (design 3.3, 4.2). Named rather than inferred, so a
-- reader does not have to work out which of the two it is.
M.MERGE_SENSITIVE = { 'active' }

-- The api half of a ref is the substring before the first `$`, and an
-- untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
-- point: under the old free-form identity which api an instance used
-- was itself a merged value, so a port that got the phasing wrong
-- silently picked another api's defaults.
function M.refapi(ref)
  local s = tostring(ref == nil and '' or ref)
  local at = string.find(s, '$', 1, true)
  if at == nil then
    return s
  end
  return string.sub(s, 1, at - 1)
end

-- The block that governs an instance: its own, else its api's.
function M.block_of(profile, ref)
  local own = getk(getk(profile, 'sdk'), ref)
  if own ~= nil then
    return own
  end
  return getk(getk(profile, 'api'), M.refapi(ref))
end

-- design 3.5 for a named instance: the block's `options`, then its
-- `base` (steps 3-6), under the caller's options (step 9), per top-level
-- key.
function M.instance_options(block, opts)
  local out = M.map(shallowcopy(getk(block, 'options')))
  if getk(block, 'base') ~= nil then
    out.base = getk(block, 'base')
  end
  if type(opts) == 'table' then
    for k, v in pairs(opts) do
      out[k] = v
    end
  end
  return out
end

-- Sorted distinct string keys across several maps (byte order,
-- non-maps skipped). The single-map sortedkeys above predates this
-- union form, so the union helper is named distinctly.
local function mergedkeys(...)
  local seen = {}
  local keys = {}
  for i = 1, select('#', ...) do
    local m = select(i, ...)
    if M.ismap(m) then
      for k in pairs(m) do
        if type(k) == 'string' and not seen[k] then
          seen[k] = true
          keys[#keys + 1] = k
        end
      end
    end
  end
  table.sort(keys, bytes_less)
  return keys
end

-- The providers list of one profile, or nil - only an actual list
-- counts (wholesale replacement, never a positional merge).
local function providers_of(profile)
  local secrets = getk(profile, 'secrets')
  if not M.ismap(secrets) then
    return nil
  end
  local p = getk(secrets, 'providers')
  if type(p) == 'table' and M.islist(p) then
    return p
  end
  return nil
end

-- A block's `secret` names credentials by position; a string is a list of one.
function M.written_secret(secret, index)
  local name
  if M.islist(secret) then
    name = secret[index + 1]
  elseif index == 0 then
    name = secret
  end
  if type(name) == 'string' and name ~= '' then
    return name
  end
  return nil
end

local SECRET_ORDINALS = { 'first', 'second' }

-- A profile's `secret` and the station feature's option are checked alike:
-- one name, or a list of at most two, each a name sekreto accepts.
function M.check_secret(secret, where)
  if not M.islist(secret) then
    if not M.validname(secret) then
      fail('station_secret_name',
        where .. 'secret name rejected by sekreto: ' .. stringify(secret))
    end
    return
  end
  if #SECRET_ORDINALS < #secret then
    fail('station_config_invalid',
      where .. 'secret lists ' .. #secret .. ' secret names, but an ' ..
      'instance has at most two credentials (§5.1)')
  end
  for i = 1, #secret do
    if not M.validname(secret[i]) then
      fail('station_secret_name',
        where .. SECRET_ORDINALS[i] .. ' secret name rejected by sekreto: ' ..
        stringify(secret[i]))
    end
  end
end

-- The station feature's own `secret` option: unset when nil or '', its
-- default, and otherwise checked, since the SDK passes any value through.
function M.secret_option(ref, option)
  if isnil(option) or option == '' then
    return nil
  end
  M.check_secret(option, 'instance "' .. ref .. '" feature "station" option "secret": ')
  return option
end

-- The option replaces the block's whole wherever it is set.
function M.secretname_of(ref, index, secret, option)
  local governing = M.secret_option(ref, option)
  if governing == nil then
    governing = secret
  end
  return M.written_secret(governing, index) or M.secretname_default(ref, index)
end

local function credential_at(at)
  return '"' .. at.ref .. '"' .. (at.index == 0 and '' or ' (second credential)')
end

-- sekreto's memory store takes text. A NULL is no value, and stays one.
local function text_values(provider)
  local held = getk(provider, 'values')
  if not M.ismap(held) then
    return provider
  end
  local out = M.map({})
  for k, v in pairs(provider) do
    out[k] = v
  end
  out.values = M.map({})
  for k, v in pairs(held) do
    out.values[k] = v == M.NULL and v or value_text(v)
  end
  return out
end

-- A configured secret name sekreto would reject is caught at profile
-- load, not first request (design station.md 14 station_secret_name) -
-- and then the RESOLVED names are checked for uniqueness, because
-- envtoken is LOSSY: it collapses any run of non-alphanumerics to `_`,
-- so `stripe$test` and an untagged instance of a `stripe-test` api both
-- derive `stripe_test.apikey` and would silently share one credential.
--
-- Two instances that EXPLICITLY name one secret are not a collision -
-- that is the shared-key case the api-level `secret` exists for. Both
-- positions count, the second derived as `.secret` (5.1).
local function checksecrets(sdk, profile_name)
  local refs = sortedkeys(sdk)

  for _, ref in ipairs(refs) do
    local secret = getk(sdk[ref], 'secret')
    if secret ~= nil then
      M.check_secret(secret, 'profile "' .. profile_name .. '" sdk "' .. ref .. '": ')
    end
  end

  -- Every first name before any second, so a collision of first names
  -- reads the same whatever the second names hold.
  local seen = {}
  for index = 0, #SECRET_ORDINALS - 1 do
    for _, ref in ipairs(refs) do
      local written = M.written_secret(getk(sdk[ref], 'secret'), index)
      local derived = written == nil
      local name = written or M.secretname_default(ref, index)

      local prior = seen[name]
      if prior ~= nil and (derived or prior.derived) then
        if prior.ref == ref then
          fail('station_secret_collision',
            'profile "' .. profile_name .. '": instance "' .. ref .. '" resolves ' ..
            'both its credentials to secret name "' .. name .. '", so they ' ..
            'would be one value; name the second explicitly too, as a list (§5.1)')
        end
        fail('station_secret_collision',
          'profile "' .. profile_name .. '": instances ' .. credential_at(prior) ..
          ' and ' .. credential_at({ ref = ref, index = index }) ..
          ' both resolve to secret name "' .. name .. '", so they would share ' ..
          'one credential; name it explicitly on each, or at the api level ' ..
          'to share it deliberately (§5.1)')
      end
      if prior == nil then
        seen[name] = { ref = ref, index = index, derived = derived }
      end
    end
  end
end

-- ---------------------------------------------------------------------
-- voxgig/plugin's ref grammar, feature order and option ladder: four
-- modules of its lua port, which `make vendor-refresh` writes here, as
-- this module travels alone into a generated SDK.
-- ---------------------------------------------------------------------

-- BEGIN voxgig/plugin
-- VENDORED: voxgig/plugin (lua/src/plugin/{types,ref,order,config}.lua)
-- Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
-- License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
local plugin = {}

-- lua/src/plugin/types.lua
plugin.types = (function()
-- Shared types and the value helpers every module reads data through.
--
-- Deliberately small: the design's section 19 budget says the library owns
-- naming, configuration, lifecycle, ordering, binding and teardown, and
-- nothing else.
--
-- LUA HAS ONE COMPOSITE TYPE AND NO NULL, and both are corpus-visible:
--
--   * A TABLE IS BOTH A MAP AND A LIST. `{}` is neither and both, so the
--     parser TAGS every table it builds with a metatable and this file
--     builds every table through `map()` or `list()`. An untagged table
--     would read as whichever the first test happened to ask about.
--
--   * `t[k] = nil` DELETES the key, so a JSON `null` cannot be stored as
--     one. `NULL` is a unique sentinel: `t[k] == nil` is ABSENT and
--     `t[k] == NULL` is a present null, which is exactly the distinction
--     `__UNDEF__` and `__NULL__` assert.

local M = {}

-- Section 5.1's seven statuses, and no more. A port that adds an eighth is
-- diverging. `loading` and `closing` are observable only from inside a
-- callback or from another thread.
M.STATUSES = { 'declared', 'loaded', 'pending', 'live', 'failed',
               'loading', 'closing' }

-- Section 12's detail fields, IN THIS FIXED ORDER.
--
-- The order is part of the contract, not a formatting preference. An
-- earlier draft named six fields while other sections promised diagnostics
-- that had nowhere to go, which would have left each port inventing its
-- own order and breaking message parity.
M.DETAIL_ORDER = {
  'host', 'ref', 'name', 'tag', 'point', 'key', 'capability',
  'range', 'version', 'match', 'candidates', 'cycle', 'holders',
  'refs', 'path', 'cause',
}

-- The present-null sentinel. A table rather than a string, so nothing a
-- document could contain can be mistaken for it.
M.NULL = setmetatable({}, { __tostring = function() return 'null' end })

M.MAP_MT = { __jsontype = 'map' }
M.LIST_MT = { __jsontype = 'list' }

function M.map(t)
  return setmetatable(t or {}, M.MAP_MT)
end

function M.list(t)
  return setmetatable(t or {}, M.LIST_MT)
end

function M.ismap(v)
  return 'table' == type(v) and getmetatable(v) == M.MAP_MT
end

function M.islist(v)
  return 'table' == type(v) and getmetatable(v) == M.LIST_MT
end

function M.isnull(v)
  return v == M.NULL
end

-- Ruby's truthiness, which is not lua's: `nil` and `false` are false here
-- too, but a PRESENT NULL must also be false, and `0` and `''` must be
-- true (lua already agrees about those two).
function M.truthy(v)
  return nil ~= v and false ~= v and M.NULL ~= v
end

-- The value at a key: nil when absent, NULL when present-and-null.
function M.get(t, k)
  if not M.ismap(t) then return nil end
  return t[k]
end

-- PRESENCE, which is what distinguishes an authored null from absence.
function M.has(t, k)
  if not M.ismap(t) then return false end
  return nil ~= t[k]
end

-- The value at a key with NULL flattened to nil, for the callers that
-- genuinely do not care which they got.
function M.getv(t, k)
  local v = M.get(t, k)
  if M.NULL == v then return nil end
  return v
end

function M.at(l, i)
  if not M.islist(l) then return nil end
  return l[i]
end

function M.len(l)
  if not M.islist(l) then return 0 end
  return #l
end

-- The keys of a map, SORTED. `pairs` has no defined order in lua, so every
-- walk of a map in this port goes through here.
function M.keys(t)
  local out = {}
  if not M.ismap(t) then return out end
  for k in pairs(t) do out[#out + 1] = k end
  table.sort(out)
  return out
end

function M.sortstrings(l)
  local out = {}
  for i = 1, #l do out[i] = l[i] end
  table.sort(out)
  return out
end

-- STABLE sort by a comparator. `table.sort` is NOT stable and the
-- canonical's comparators fall through to a `pos` or ref tie-break, so
-- every sort in this port decorates with the original index and uses it as
-- the last tier.
function M.stable_sort(l, less)
  local decorated = {}
  for i = 1, #l do decorated[i] = { item = l[i], at = i } end
  table.sort(decorated, function(a, b)
    if less(a.item, b.item) then return true end
    if less(b.item, a.item) then return false end
    return a.at < b.at
  end)
  local out = {}
  for i = 1, #decorated do out[i] = decorated[i].item end
  return out
end

function M.copy(v)
  if M.islist(v) then
    local out = {}
    for i = 1, #v do out[i] = M.copy(v[i]) end
    return M.list(out)
  end
  if M.ismap(v) then
    local out = {}
    for k, x in pairs(v) do out[k] = M.copy(x) end
    return M.map(out)
  end
  return v
end

-- JSON equality: same type, then same value.
--
-- `true == 1` and `1 == '1'` are BOTH FALSE in lua, which is what
-- `capability/match` needs and what php, perl and lua were each expected
-- to get wrong. Lua gets it right for the same reason ruby does: no
-- coercion across types in `==`.
function M.same(a, b)
  if M.ismap(a) or M.ismap(b) then
    if not (M.ismap(a) and M.ismap(b)) then return false end
    local ka, kb = M.keys(a), M.keys(b)
    if #ka ~= #kb then return false end
    for i = 1, #ka do
      if ka[i] ~= kb[i] then return false end
      if not M.same(a[ka[i]], b[ka[i]]) then return false end
    end
    return true
  end
  if M.islist(a) or M.islist(b) then
    if not (M.islist(a) and M.islist(b)) then return false end
    if #a ~= #b then return false end
    for i = 1, #a do
      if not M.same(a[i], b[i]) then return false end
    end
    return true
  end
  return a == b
end

-- The error type. Every error carries a section 12 code; ports compare by
-- CODE and never by message, because wording is a port's own business and
-- pinning the words would make every translation a corpus change.
local Error = {}
Error.__index = Error
Error.__tostring = function(e) return e.message end
M.Error = Error

-- `plugin/<code>: <text> [<key>=<value> ...]`
--
-- Values render as COMPACT JSON, so a value containing a space or a
-- bracket cannot break the parse, and a list renders as a JSON array. The
-- bracket is absent entirely when no field applies.
function M.formaterror(code, text, details)
  local parts = {}
  for _, k in ipairs(M.DETAIL_ORDER) do
    if M.has(details, k) then
      parts[#parts + 1] = k .. '=' .. M.encode(details[k])
    end
  end
  local tail = 0 == #parts and '' or (' [' .. table.concat(parts, ' ') .. ']')
  return 'plugin/' .. code .. ': ' .. text .. tail
end

function M.fail(code, text, details)
  error(setmetatable({
    code = code,
    text = text,
    details = details,
    message = M.formaterror(code, text, details),
  }, Error), 0)
end

-- The section 12 code of an error, or '' for one this library did not
-- raise. The corpus compares by code, so the driver needs one place that
-- knows how to read it.
function M.codeof(err)
  if 'table' == type(err) and getmetatable(err) == Error then
    return err.code
  end
  return ''
end

function M.message(err)
  if 'table' == type(err) and getmetatable(err) == Error then
    return err.message
  end
  return tostring(err)
end

-- A detail map, spelled once rather than at forty call sites.
function M.details(pairs_)
  return M.map(pairs_)
end

-- The digits times ten to the scale, as tonumber reads it. The text has no
-- decimal point, so the locale has no say in it.
local function numread(mant, scale)
  return tonumber(mant .. 'e' .. scale)
end

-- A number as JSON.stringify writes it: the fewest digits that read back,
-- plain from 1e-6 up to 1e21 and with an exponent outside that. NaN and
-- the infinities are null, and a whole number is the double nearest it.
local function number(v)
  local val = v + 0.0
  if val ~= val or math.huge == val or -math.huge == val then return 'null' end
  if 0 == val then return '0' end

  local mag = math.abs(val)
  local mant, scale
  for prec = 0, 16 do
    local head, exp = string.format('%.' .. prec .. 'e', mag):match('^(.-)e([-+]%d+)$')
    mant = math.tointeger(tonumber((head:gsub('[^0-9]', ''))))
    scale = math.tointeger(tonumber(exp)) - prec

    local read = numread(mant, scale)
    if read == mag then break end
    -- The doubles below a power of two lie closer than those above it, so
    -- the text one step the other way may read back where the nearest
    -- does not.
    local near = read < mag and mant + 1 or mant - 1
    if numread(near, scale) == mag then
      mant = near
      break
    end
  end

  local digits = string.format('%d', mant)
  local point = scale + #digits
  digits = digits:gsub('0+$', '')

  local out
  if #digits <= point and 21 >= point then
    out = digits .. string.rep('0', point - #digits)
  elseif 0 < point and 21 >= point then
    out = digits:sub(1, point) .. '.' .. digits:sub(point + 1)
  elseif -6 < point and 0 >= point then
    out = '0.' .. string.rep('0', -point) .. digits
  else
    out = digits:sub(1, 1) .. (1 < #digits and '.' .. digits:sub(2) or '')
        .. (1 > point and 'e-' or 'e+') .. math.abs(point - 1)
  end
  return (0 > val and '-' or '') .. out
end

-- Compact JSON. Set here rather than in json.lua so that `formaterror` -
-- which every module reaches - does not pull the parser in behind it.
function M.encode(v)
  if nil == v or M.NULL == v then return 'null' end
  local t = type(v)
  if 'boolean' == t then return v and 'true' or 'false' end
  if 'number' == t then return number(v) end
  if 'string' == t then
    local out = v:gsub('[\\"]', '\\%0'):gsub('\n', '\\n'):gsub('\r', '\\r')
        :gsub('\t', '\\t')
    return '"' .. out .. '"'
  end
  if M.islist(v) then
    local parts = {}
    for i = 1, #v do parts[i] = M.encode(v[i]) end
    return '[' .. table.concat(parts, ',') .. ']'
  end
  if M.ismap(v) then
    local parts = {}
    for _, k in ipairs(M.keys(v)) do
      parts[#parts + 1] = M.encode(k) .. ':' .. M.encode(v[k])
    end
    return '{' .. table.concat(parts, ',') .. '}'
  end
  -- A host object published through `exports` (section 11) - the library
  -- never inspects one and nothing in the corpus compares one.
  return '"(opaque)"'
end

return M
end)()

-- lua/src/plugin/ref.lua
plugin.ref = (function()
-- Identity: name+tag, written `name$tag` (section 4).
--
-- The four pure functions, and the whole of what `ref` pins. They are the
-- first thing a new port implements and the first corpus section it
-- passes.
--
-- LUA'S `$` IS A TRUE END ANCHOR. A lua pattern has no multiline mode and
-- `$` matches only at the end of the subject, so `^...$` here cannot admit
-- the trailing newline that ruby, python, perl and php each had to write
-- `\A`/`\z` (or a character walk) to exclude. The four
-- `#trailing-newline` entries pass this port without it having to know
-- they exist.

local T = plugin.types

local M = {}

-- Section 4: `^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$`, max 1024.
M.NAME_PAT = '^[a-zA-Z@][a-zA-Z0-9.~_/%-]*$'

-- Section 4: `^[a-zA-Z0-9.~_-]+$`, max 1024, or empty.
--
-- The asymmetry with a name is deliberate: a tag MAY start with a digit
-- because auto-tagging assigns integer tags (`stripe$1`), and a tag admits
-- neither `@` nor `/` because a name is a package specifier and a tag is
-- not.
M.TAG_PAT = '^[a-zA-Z0-9.~_%-]+$'

M.REF_MAX = 1024

function M.check_name(name)
  if 'string' ~= type(name) then return false end
  if '' == name or M.REF_MAX < #name then return false end
  return nil ~= name:match(M.NAME_PAT)
end

function M.check_tag(tag)
  if 'string' ~= type(tag) then return false end
  -- The empty tag is an ordinary tag (section 4 rule 2). The
  -- single-instance case writes no tag and never learns tags exist.
  if '' == tag then return true end
  if M.REF_MAX < #tag then return false end
  return nil ~= tag:match(M.TAG_PAT)
end

-- `name$tag` -> the pair. Canonicalizing: `stripe$` and `stripe` both give
-- tag ''.
function M.parse_ref(str)
  if 'string' ~= type(str) then
    T.fail('plugin_bad_name', 'ref must be a string', nil)
  end

  -- Split on the FIRST `$`. Nothing in the grammar decides this - `$` is
  -- in neither character class - so the corpus is the arbiter (section 4
  -- rule 5), and it picks the split that blames the part actually at
  -- fault: `a$b$c` is a good name with a bad tag, not the reverse.
  local cut = str:find('$', 1, true)
  local name = nil == cut and str or str:sub(1, cut - 1)
  local tag = nil == cut and '' or str:sub(cut + 1)

  if not M.check_name(name) then
    T.fail('plugin_bad_name', 'invalid plugin name: ' .. name,
           T.map { name = name })
  end
  if not M.check_tag(tag) then
    T.fail('plugin_bad_tag', 'invalid plugin tag: ' .. tag,
           T.map { name = name, tag = tag })
  end

  return T.map { name = name, tag = tag }
end

-- The pair -> `name$tag`. An empty tag NEVER writes the separator, which
-- is the half of canonicalization format_ref owns: parse tolerates
-- `stripe$`, format never produces it, so a round trip is idempotent.
function M.format_ref(name, tag)
  if nil == tag or T.NULL == tag then tag = '' end
  if not M.check_name(name) then
    T.fail('plugin_bad_name', 'invalid plugin name: ' .. T.encode(name),
           T.map { name = name })
  end
  if not M.check_tag(tag) then
    T.fail('plugin_bad_tag', 'invalid plugin tag: ' .. T.encode(tag),
           T.map { name = name, tag = tag })
  end
  if '' == tag then return name end
  return name .. '$' .. tag
end

-- The canonical spelling of a ref. Section 4 rule 5: ports must
-- canonicalize before comparison.
function M.canon_ref(str)
  local parsed = M.parse_ref(str)
  return M.format_ref(parsed.name, parsed.tag)
end

-- canon_ref for the internal callers that want the input back unchanged
-- when it is not well formed. NEVER use it where a bad ref must be
-- reported - the corpus pins plugin_bad_name at every public entry.
function M.canon(str)
  local ok, out = pcall(M.canon_ref, str)
  if ok then return out end
  return str
end

function M.refname(str)
  local ok, out = pcall(function() return M.parse_ref(str).name end)
  if ok then return out end
  return str
end

return M
end)()

-- lua/src/plugin/order.lua
plugin.order = (function()
-- Ordering (section 7) - one rule, one place.
--
-- sdkgen grew two special cases in `makeOptions` (`test`, then `station`)
-- and the third was not far off. This sort is the whole replacement, and
-- the tiers are in this order for a reason:
--
--   1 constraints   before/after edges, by ref or by name
--   2 bands         a number, lower first, default 0
--   3 declaration   ties break by `pos`
--
-- CONSTRAINTS BEAT BANDS precisely so the correct tool wins when both are
-- present. A band expresses a genuine cross-cutting layer; a constraint
-- expresses a relationship between two specific things; and a band chosen
-- by trial and error to fix an ordering bug is a bug wearing a number.

local T = plugin.types
local R = plugin.ref

local M = {}

function M.order_band(binding)
  local block = binding.order
  if not T.ismap(block) then return 0 end
  return M.band_of(T.getv(block, 'band'))
end

-- Any number, as the canonical takes it: `true` and `'2'` are not bands,
-- and lua would coerce the string in a comparison. NaN is no band: it has
-- no place in a sort.
function M.band_of(value)
  local kind = math.type(value)
  if not kind or value ~= value then return 0 end
  -- A whole number past 2^53 is the double nearest it, as in the canonical.
  if 'integer' == kind and (value > 2 ^ 53 or value < -(2 ^ 53)) then
    return value + 0.0
  end
  return value
end

-- Was a constraint stated? An absent value and an EMPTY LIST are both
-- no-constraint - and an empty list is TRUTHY in lua as in ruby, which is
-- exactly how this class of bug survives a reading.
function M.order_declared(spec)
  if nil == spec or T.NULL == spec then return false end
  if T.islist(spec) then
    for i = 1, #spec do
      if '' ~= spec[i] then return true end
    end
    return false
  end
  return '' ~= spec
end

-- One spelling or a LIST of them. A list fans out to the UNION of what
-- each names, so after: ['a','b'] means after BOTH, and the same instance
-- named twice - once by name, once by ref - is one edge.
function M.order_targets(spec, nodes)
  local specs = T.islist(spec) and spec or { spec }
  local hit = {}
  local seen = {}
  for i = 1, #specs do
    local one = specs[i]
    for _, b in ipairs(nodes) do
      if not seen[b.ref] and (b.ref == one or R.refname(b.ref) == one) then
        seen[b.ref] = true
        hit[#hit + 1] = b.ref
      end
    end
  end
  return hit
end

-- A PIN IS NOT A CONSTRAINT (section 7).
--
-- Constraints and bands are negotiable by definition - they are what
-- plugins and documents say they want, and the sort's job is to satisfy
-- them all. A pin is the host stating a structural invariant of its own
-- architecture, which is a different kind of claim and must not lose a tie
-- to a document.
--
-- So a pin PLACES the binding at the named end, and an ordering that would
-- move it away is `plugin_order_pinned` - rejected, not honoured into a
-- broken wrap.
local function applypin(order, edges, edgekeys, pin)
  if nil == pin or T.NULL == pin then return order end

  local out = {}
  for i = 1, #order do out[i] = order[i] end

  -- SORTED, not insertion order. A pin map is data - it can arrive from a
  -- host's own construction options in any order, and two names pinned to
  -- the same end are order-sensitive. A lua table has no order at all,
  -- which makes leaving it unstated worse here than anywhere else.
  for _, name in ipairs(T.keys(pin)) do
    local want = pin[name]
    local idx
    for i = 1, #out do
      if R.refname(out[i]) == name then idx = i break end
    end
    if nil ~= idx then
      -- `first`/`outermost` is index 1; `last`/`innermost` is the end.
      -- Section 6.2 makes the first chain binding outermost, which is why
      -- the vocabulary is positional and why the two spellings pair this
      -- way.
      local wantfirst = 'first' == want or 'outermost' == want
      local ref = table.remove(out, idx)
      if wantfirst then
        table.insert(out, 1, ref)
      else
        out[#out + 1] = ref
      end
    end
  end

  -- Now check that the placement did not break a constraint. This is the
  -- half that makes a pin a rejection rather than an override: the host
  -- wins on position, but it does not get to silently discard a
  -- relationship a plugin declared.
  local at = {}
  for i = 1, #out do at[out[i]] = i end
  for _, from in ipairs(edgekeys) do
    for _, to in ipairs(edges[from]) do
      if at[from] > at[to] then
        T.fail('plugin_order_pinned',
               'a pin would move a binding an ordering constrains: '
               .. from .. ' must precede ' .. to,
               T.map { before = from, after = to })
      end
    end
  end

  return out
end

-- `bindings` is a plain lua array of {ref=, pos=, order=} records: an
-- internal shape, never a corpus value, so it is not tagged.
function M.resolve_order(bindings, pin)
  local byref = {}
  local edges = {}
  local edgekeys = {}
  local indeg = {}
  for _, b in ipairs(bindings) do
    byref[b.ref] = b
    edges[b.ref] = {}
    edgekeys[#edgekeys + 1] = b.ref
    indeg[b.ref] = 0
  end
  table.sort(edgekeys)

  -- Constraints are edges. A constraint naming an ABSENT binding is
  -- satisfied VACUOUSLY (section 7) - a plugin ordered `after: 'test'`
  -- must load in a host with no test plugin. That is sdkgen's __after__
  -- behaviour, kept.
  for _, b in ipairs(bindings) do
    local block = T.ismap(b.order) and b.order or T.map {}
    -- An ABSENT constraint and an EMPTY LIST are both "no constraint".
    if M.order_declared(T.getv(block, 'after')) then
      for _, t in ipairs(M.order_targets(T.getv(block, 'after'), bindings)) do
        table.insert(edges[t], b.ref)
      end
    end
    if M.order_declared(T.getv(block, 'before')) then
      for _, t in ipairs(M.order_targets(T.getv(block, 'before'), bindings)) do
        table.insert(edges[b.ref], t)
      end
    end
  end

  for _, from in ipairs(edgekeys) do
    for _, to in ipairs(edges[from]) do
      indeg[to] = indeg[to] + 1
    end
  end

  -- Stable topological sort. Among ready nodes, band first (lower runs
  -- first), then `pos` - the position the DOCUMENT visibly states, not the
  -- order instances happened to load and not the incarnation `seq`.
  local out = {}
  local ready = {}
  for _, b in ipairs(bindings) do
    if 0 == indeg[b.ref] then ready[#ready + 1] = b end
  end

  while 0 < #ready do
    ready = T.stable_sort(ready, function(a, b)
      local ba, bb = M.order_band(a), M.order_band(b)
      if ba ~= bb then return ba < bb end
      return (a.pos or 0) < (b.pos or 0)
    end)
    local nxt = table.remove(ready, 1)
    out[#out + 1] = nxt.ref
    for _, to in ipairs(edges[nxt.ref]) do
      indeg[to] = indeg[to] - 1
      if 0 == indeg[to] then ready[#ready + 1] = byref[to] end
    end
  end

  if #out ~= #bindings then
    local placed = {}
    for _, r in ipairs(out) do placed[r] = true end
    local stuck = {}
    for _, b in ipairs(bindings) do
      if not placed[b.ref] then stuck[#stuck + 1] = b.ref end
    end
    T.fail('plugin_order_cycle',
           'before/after constraints cycle: ' .. table.concat(stuck, ' -> '),
           T.map { cycle = T.list(stuck) })
  end

  return applypin(out, edges, edgekeys, pin)
end

return M
end)()

-- lua/src/plugin/config.lua
plugin.config = (function()
-- The declarative document (section 9): normalization, and the ten-level
-- precedence ladder.
--
-- TWO FUNCTIONS, AND THE SPLIT BETWEEN THEM IS FORCED.
--
-- `normalize_config` normalizes STRUCTURE and ENTRY KEYS. It does not
-- merge options, and cannot: section 9.4 makes merge behaviour a property
-- of the definition's option SHAPE, which normalization has never seen. A
-- normalizer that flattened the option layers would make `$MERGE: append`
-- unimplementable at load time, because the layers it must concatenate
-- would already be collapsed.
--
-- `resolve_options` applies the ladder, and it is the only place that
-- knows the shape.

local T = plugin.types
local R = plugin.ref

local M = {}

M.MERGE_WORDS = { replace = true, append = true }

local function checkreserved(ref, reserved)
  if not T.islist(reserved) or 0 == #reserved then return end
  local name = R.refname(ref)
  for i = 1, #reserved do
    if reserved[i] == name then
      T.fail('plugin_ref_reserved', 'ref is reserved by the host: ' .. ref,
             T.map { ref = ref })
    end
  end
end

-- PRESENCE decides, not truthiness and not nil. A JSON `null` is a present
-- value in JavaScript (`undefined !== null`), so it must be one here - and
-- `T.has` is the only test that can tell them apart, because a lua table
-- cannot store a nil.
local function pick(src, key, dflt)
  if T.has(src, key) then return src[key] end
  return dflt
end

-- Both document forms reduce to {ref -> entry} plus the order the form
-- implies: array POSITION for the array form, sorted refs for the map
-- form.
local function entries(src)
  local map = {}
  local order = {}
  if nil == src or T.NULL == src then
    return map, order
  end

  if T.islist(src) then
    for i = 1, #src do
      local item = src[i]
      local ref = R.canon_ref(T.getv(item, 'ref'))
      map[ref] = item
      order[#order + 1] = ref
    end
    return map, order
  end

  -- Map-form refs arrive as KEYS, through a different path than an array
  -- element's `ref` field - and must canonicalize the same way.
  for _, key in ipairs(T.keys(src)) do
    map[R.canon_ref(key)] = src[key]
  end
  -- Byte-wise, NOT locale-aware and NOT case-folded. All-lowercase refs
  -- sort identically under all three, so only mixed input discriminates:
  -- '@' is 0x40, uppercase 0x41-0x5A, lowercase 0x61-0x7A. Lua's `<` on
  -- strings is byte-wise (it uses strcoll only under a non-C locale, which
  -- this port never sets).
  for k in pairs(map) do order[#order + 1] = k end
  table.sort(order)
  return map, order
end

function M.normalize_config(input)
  input = input or T.map {}
  local doc = T.getv(input, 'doc') or T.map {}
  local keys = T.getv(input, 'keys') or T.map {}
  local ikey = T.getv(keys, 'instance') or 'instance'
  local dkey = T.getv(keys, 'default') or 'default'
  local reserved = T.getv(input, 'reserved') or T.list {}
  local profile = T.getv(input, 'profile')

  -- The rename is applied at TWO PLACES AND NO OTHERS: the document root,
  -- and every profile.<name> overlay root (section 9.1). A rename applied
  -- only at the root would leave `profile.prod.sdk` untranslated and
  -- silently drop every environment override the host depends on.
  -- Recursing further would be worse: option data is the definition's.
  local baseinst = T.getv(doc, ikey)
  local basedef = T.getv(doc, dkey) or T.map {}

  local overlay
  if nil ~= profile then
    overlay = T.getv(T.getv(doc, 'profile') or T.map {}, profile)
  end
  if not T.ismap(overlay) then overlay = T.map {} end
  local overinst = T.getv(overlay, ikey)
  local overdef = T.getv(overlay, dkey) or T.map {}

  local basemap, baseorder = entries(baseinst)
  local overmap, overorder = entries(overinst)

  for _, group in ipairs { basemap, overmap, basedef, overdef } do
    local names = {}
    for k in pairs(group) do names[#names + 1] = k end
    table.sort(names)
    for _, r in ipairs(names) do checkreserved(r, reserved) end
  end

  -- A PARTIAL ARRAY IS NOT A FILTER (section 9.1). sdkgen learned this the
  -- hard way: deriving order from a partial array silently dropped
  -- config-activated features. Refs in the base but absent from the
  -- overlay still load, in sorted position AFTER the listed ones. A
  -- profile may also INTRODUCE a ref the base never declared.
  local order = {}
  local seen = {}
  for _, group in ipairs { overorder, baseorder } do
    for _, r in ipairs(group) do
      if not seen[r] then
        seen[r] = true
        order[#order + 1] = r
      end
    end
  end

  local instance = T.map {}
  for i, ref in ipairs(order) do
    local b = basemap[ref]
    local o = overmap[ref]

    -- MERGE THE ENTRIES AS AUTHORED, THEN APPLY DEFAULTS TO THE RESULT
    -- (section 9.3). A safety rule, not a tidiness one: if the overlay had
    -- its defaults filled in before merging it would carry a synthesized
    -- active:true and overwrite a base's false - silently re-enabling a
    -- deliberately disabled integration in production.
    local active = pick(o, 'active', pick(b, 'active', true))
    local start = pick(o, 'start', pick(b, 'start', 'eager'))
    local block = pick(o, 'order', pick(b, 'order', nil))

    -- Option layers, levels 3-6, IN LADDER ORDER. Never merged here.
    local nm = R.refname(ref)
    local layers = {}
    for _, src in ipairs { { s = basedef[nm] }, { s = b },
                           { s = overdef[nm] }, { s = o } } do
      if T.has(src.s, 'options') then
        layers[#layers + 1] = src.s.options
      end
    end

    local ent = T.map {
      pos = i - 1,
      active = active,
      start = start,
      optionlayers = T.list(layers),
    }
    if nil ~= block then ent.order = block end
    instance[ref] = ent
  end

  -- `default` DECLARES NOTHING (section 9.3). It is a base for every
  -- instance of that definition; it does not create one, and an entry for
  -- a name with no instances is inert rather than an error - which is what
  -- makes a shared library of defaults shippable.
  local defout = T.map {}
  for _, n in ipairs(T.keys(basedef)) do defout[n] = basedef[n] end
  for _, n in ipairs(T.keys(overdef)) do defout[n] = overdef[n] end

  return T.map {
    instance = instance,
    order = T.list(order),
    default = defout,
  }
end

-- -------------------------------------------------------------------
-- resolve_options - section 9.3's ten levels, and 9.4's directives
-- -------------------------------------------------------------------

local function defaultsof(shape)
  local out = T.map {}
  for _, k in ipairs(T.keys(shape)) do
    local v = shape[k]
    if not T.has(v, '$MERGE') then
      out[k] = v
    end
  end
  return out
end

local function optsof(src, key)
  if nil == src or T.NULL == src then return nil end

  -- The array form is equivalent to the map form (section 9.1).
  if T.islist(src) then
    for i = 1, #src do
      if R.canon_ref(T.getv(src[i], 'ref')) == key then
        return T.getv(src[i], 'options')
      end
    end
    return nil
  end

  for _, k in ipairs(T.keys(src)) do
    if R.canon_ref(k) == key then
      local entry = src[k]
      if T.ismap(entry) then return T.getv(entry, 'options') end
      return nil
    end
  end
  return nil
end

local mergeone, deepto

-- Merge ONE layer onto the accumulator, honouring the shape's directives.
-- The directive holds at EVERY precedence level, not only between document
-- levels - section 9.4 makes it a property of the shape, which does not
-- know which layer a value arrived from.
mergeone = function(base, over, shape)
  if nil == over then return base end
  if not T.ismap(base) or not T.ismap(over) then return T.copy(over) end

  local out = T.map {}
  for k, v in pairs(base) do out[k] = v end

  for _, k in ipairs(T.keys(over)) do
    local o = over[k]
    local directive = T.getv(T.getv(shape, k) or T.map {}, '$MERGE')
    local b = out[k]

    if 'replace' == directive then
      out[k] = T.copy(o)
    elseif 'append' == directive then
      local merged = {}
      if T.islist(b) then
        for i = 1, #b do merged[#merged + 1] = b[i] end
      end
      if T.islist(o) then
        for i = 1, #o do merged[#merged + 1] = o[i] end
      else
        merged[#merged + 1] = o
      end
      out[k] = T.list(merged)
    elseif T.has(directive, 'deep') then
      out[k] = deepto(b, o, directive.deep)
    else
      -- Library default: deep for maps, REPLACE for lists. struct.merge is
      -- element-wise by index, which for option maps is nearly always
      -- wrong - ["a"] over ["x","y","z"] yielding ["a","y","z"] is the
      -- defect station hit on secrets.providers.
      if T.ismap(b) and T.ismap(o) then
        out[k] = mergeone(b, o, nil)
      else
        out[k] = T.copy(o)
      end
    end
  end
  return out
end

-- Merge N levels below this key, replace below that.
deepto = function(base, over, n)
  if n <= 0 then return T.copy(over) end
  if not T.ismap(base) or not T.ismap(over) then return T.copy(over) end
  local out = T.map {}
  for k, v in pairs(base) do out[k] = v end
  for _, k in ipairs(T.keys(over)) do
    out[k] = deepto(out[k], over[k], n - 1)
  end
  return out
end

function M.resolve_options(input)
  local shape = T.getv(input, 'shape') or T.map {}
  M.check_shape(shape)

  local ref = R.canon_ref(T.getv(input, 'ref'))
  local name = R.refname(ref)
  local doc = T.getv(input, 'doc') or T.map {}
  local profile = T.getv(input, 'profile')

  local overlay
  if nil ~= profile then
    overlay = T.getv(T.getv(doc, 'profile') or T.map {}, profile)
  end
  if not T.ismap(overlay) then overlay = T.map {} end

  -- ONE ordered merge, lowest to highest. Levels 3-6 are not two
  -- namespaces collapsed separately and composed afterwards: that inverts
  -- the rule that PROFILE SPECIFICITY OUTRANKS DEFINITION SPECIFICITY, so
  -- a prod per-definition default would lose to a base instance value.
  local layers = {
    defaultsof(shape),                                 -- 1
    T.getv(input, 'hostdefaults'),                     -- 2
    optsof(T.getv(doc, 'default'), name),              -- 3
    optsof(T.getv(doc, 'instance'), ref),              -- 4
    optsof(T.getv(overlay, 'default'), name),          -- 5
    optsof(T.getv(overlay, 'instance'), ref),          -- 6
    T.getv(input, 'env'),                              -- 7
    T.getv(input, 'hostoptions'),                      -- 8
    T.getv(input, 'loadoptions'),                      -- 9
    T.getv(input, 'patch'),                            -- 10
  }

  local out = T.map {}
  -- `ipairs` stops at the first nil, and a missing layer is normal - so
  -- this walks the fixed ten by index.
  for i = 1, 10 do
    if nil ~= layers[i] then
      out = mergeone(out, layers[i], shape)
    end
  end
  return out
end

-- Section 9.4: N is an integer of at least 1, and everything else is an
-- error.
--
-- `{"deep": 0}` is rejected DESPITE having an obvious reading, because
-- "replace at this key" already has a spelling and two spellings for one
-- behaviour is the defect class this repo exists to avoid.
function M.check_shape(shape)
  if not T.ismap(shape) then return end

  for _, k in ipairs(T.keys(shape)) do
    local v = shape[k]
    if T.has(v, '$MERGE') then
      local directive = v['$MERGE']

      if 'string' == type(directive) then
        if not M.MERGE_WORDS[directive] then
          T.fail('plugin_shape_invalid',
                 'invalid $MERGE directive at ' .. k .. ': ' .. directive,
                 T.map { key = k })
        end
      elseif T.has(directive, 'deep') then
        local n = directive.deep
        -- A JSON NUMBER, and an integer of at least 1. `math.type` is the
        -- test: `true` is a boolean and `'2'` a string, and lua would
        -- coerce the string in a comparison.
        if 'integer' ~= math.type(n) or n < 1 then
          T.fail('plugin_shape_invalid',
                 'invalid $MERGE deep at ' .. k .. ': ' .. T.encode(n),
                 T.map { key = k })
        end
      else
        T.fail('plugin_shape_invalid',
               'invalid $MERGE directive at ' .. k .. ': ' .. T.encode(directive),
               T.map { key = k })
      end
    end
  end
end

return M
end)()
-- END voxgig/plugin


-- ---------------------------------------------------------------------
-- The joint ref grammar (design station-declarative-config.md 6.1) is
-- plugin's check_name and check_tag.
-- ---------------------------------------------------------------------

local NAME_RULE = 'a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024'
local TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'

function M.check_name(name)
  return plugin.ref.check_name(name)
end

function M.check_tag(tag)
  return plugin.ref.check_tag(tag)
end

local function textual(v)
  if type(v) == 'string' and v ~= '' then
    return v
  end
  return nil
end

-- The empty tag is never kept, so `stripe$` and `stripe` are one key.
local function checkref(ref)
  local at = string.find(ref, '$', 1, true)
  local name = at and string.sub(ref, 1, at - 1) or ref
  local tag = at and string.sub(ref, at + 1) or ''
  if not M.check_name(name) then
    fail('station_instance_api', 'invalid instance name "' .. name .. '" in ref "' ..
      ref .. '": ' .. NAME_RULE .. ' (§6.1)')
  end
  if not M.check_tag(tag) then
    fail('station_instance_api', 'invalid instance tag "' .. tag .. '" in ref "' ..
      ref .. '": ' .. TAG_RULE .. ' (§6.1)')
  end
  return tag == '' and name or ref
end

local function checkapi(api, ref)
  local named = M.refapi(ref)
  if named ~= api then
    fail('station_instance_api', 'instance "' .. ref .. '" names api "' .. named ..
      '", but the SDK passed is api "' .. tostring(api) ..
      '"; `as` is a tag, not a free name (§6.1)')
  end
  return ref
end

-- The registry key of the instance an SDK of `api` binds as: an explicit
-- `instance`, else the api with `as` as its tag, else the api itself.
function M.instance_ref(api, fopts)
  local explicit = textual(getk(fopts, 'instance'))
  if explicit ~= nil then
    return checkref(checkapi(api, explicit))
  end
  local as = textual(getk(fopts, 'as'))
  if as == nil then
    -- The bare fallback is a name: a `$` in it is invalid, never a tag.
    if not M.check_name(api) then
      fail('station_instance_api', 'invalid instance name "' .. tostring(api) .. '": ' ..
        NAME_RULE .. ' (§6.1)')
    end
    return api
  end
  if string.find(as, '$', 1, true) then
    return checkref(checkapi(api, as))
  end
  return checkref(api .. '$' .. as)
end

-- The ref nameable before construction; a bare `as` tag needs the api.
function M.named_ref(fopts)
  local explicit = textual(getk(fopts, 'instance'))
  if explicit ~= nil then
    return checkref(explicit)
  end
  local as = textual(getk(fopts, 'as'))
  if as ~= nil and string.find(as, '$', 1, true) then
    return checkref(as)
  end
  return nil
end


-- ---------------------------------------------------------------------
-- station.json's shape (design station-declarative-config.md 4.3), from
-- typescript/src/shape.ts: defaults applied by normalize_config, then
-- validate_config at open(), which reports every fault in the file at
-- once. struct's validate checks the shape; the scan here checks what a
-- shape cannot say, credential values above all (5.2).
-- ---------------------------------------------------------------------

-- `make sync-shape` writes spec/config-shape.json here, as this module
-- travels alone into a generated SDK.
-- BEGIN config-shape.json
local CONFIG_SHAPE_TEXT = [==[
{
  "station": [
    "`$EXACT`",
    1
  ],
  "profiles": {
    "`$CHILD`": {
      "secrets": {
        "providers": "`$LIST`"
      },
      "api": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "sdk": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "feature": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "order": {
            "before": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "after": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "band": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$INTEGER`"
            ]
          },
          "`$OPEN`": true
        }
      }
    }
  }
}
]==]
-- END config-shape.json

function M.config_shape_text()
  return CONFIG_SHAPE_TEXT
end

function M.config_shape()
  return json_parse(CONFIG_SHAPE_TEXT)
end

local function emptymap()
  return M.map({})
end

local PROFILE_DEFAULTS = {
  { 'secrets', function()
    return M.map({ providers = M.list({ M.map({ kind = 'env' }) }) })
  end },
  { 'api', emptymap },
  { 'sdk', emptymap },
  { 'feature', emptymap },
}

local function normfeatures(f)
  if not M.ismap(f) then
    return f
  end
  local out = M.map({})
  for name, entry in pairs(f) do
    if M.ismap(entry) and rawget(entry, 'active') == nil then
      entry = M.map(shallowcopy(entry))
      entry.active = true
    end
    out[name] = entry
  end
  return out
end

local function normblock(block)
  if not M.ismap(block) then
    return block
  end
  local out = M.map(shallowcopy(block))
  if out.active == nil then
    out.active = true
  end
  if out.feature == nil then
    out.feature = M.map({})
  end
  out.feature = normfeatures(out.feature)
  return out
end

local function normprofile(prof)
  if not M.ismap(prof) then
    return prof
  end
  local out = M.map(shallowcopy(prof))
  for _, default in ipairs(PROFILE_DEFAULTS) do
    if out[default[1]] == nil then
      out[default[1]] = default[2]()
    end
  end
  if M.ismap(out.secrets) and out.secrets.providers == nil then
    local secrets = M.map(shallowcopy(out.secrets))
    secrets.providers = M.list({ M.map({ kind = 'env' }) })
    out.secrets = secrets
  end
  out.feature = normfeatures(out.feature)
  for _, bkey in ipairs({ 'api', 'sdk' }) do
    if M.ismap(out[bkey]) then
      local blocks = M.map({})
      for ref, block in pairs(out[bkey]) do
        blocks[ref] = normblock(block)
      end
      out[bkey] = blocks
    end
  end
  return out
end

function M.normalize_config(raw)
  if not M.ismap(raw) then
    return raw
  end
  local out = M.map(shallowcopy(raw))
  if out.station == nil then
    out.station = 1
  end
  if out.profiles == nil then
    out.profiles = M.map({})
  end
  if M.ismap(out.profiles) then
    local profiles = M.map({})
    for name, prof in pairs(out.profiles) do
      profiles[name] = normprofile(prof)
    end
    out.profiles = profiles
  end
  return out
end

local function require_if_present(name)
  local ok, mod = pcall(require, name)
  if ok then
    return mod
  end
  if string.find(tostring(mod), "module '" .. name .. "' not found", 1, true) then
    return nil
  end
  error(mod, 0)
end

-- A generated SDK carries struct as utility.struct.struct; a rock
-- installs it as voxgig.struct.
local function load_struct()
  for _, name in ipairs({ 'utility.struct.struct', 'voxgig.struct' }) do
    local mod = require_if_present(name)
    if type(mod) == 'table' and type(mod.validate) == 'function' then
      return mod
    end
  end
  return nil
end

-- struct reads a JSON null as its own mark.
local function forstruct(v)
  if v == M.NULL then
    return '__NULL__'
  end
  if type(v) ~= 'table' then
    return v
  end
  if M.islist(v) then
    local out = M.list({})
    for i, x in ipairs(v) do
      out[i] = forstruct(x)
    end
    return out
  end
  local out = M.map({})
  for k, x in pairs(v) do
    out[k] = forstruct(x)
  end
  return out
end

-- struct finds a type by its marker in lower case, which string.lower gives
-- by the locale: in Turkish `$LIST` finds none. os.setlocale would change
-- the whole process, so there struct is lent these for the call instead.
local function with_c_case(call, ...)
  local lib_lower, lib_upper = string.lower, string.upper
  if 'i' == lib_lower('I') and 'I' == lib_upper('i') then
    call(...)
    return
  end
  string.lower, string.upper = lower, upper
  local ok, err = pcall(call, ...)
  string.lower, string.upper = lib_lower, lib_upper
  if not ok then
    error(err, 0)
  end
end

local function struct_faults(normalized)
  local S = load_struct()
  if S == nil then
    error('station: voxgig/struct is not loaded, so station.json cannot be validated; ' ..
      'a generated SDK carries it as utility.struct.struct, so open() with a config ' ..
      'needs that SDK on package.path, or voxgig.struct', 0)
  end
  local errs = M.list({})
  with_c_case(S.validate, forstruct(normalized), M.config_shape(), { errs = errs })
  local out = {}
  for i, e in ipairs(errs) do
    out[i] = tostring(e)
  end
  return out
end

local function profiles_of(cfg)
  local profiles = getk(cfg, 'profiles')
  return M.ismap(profiles) and profiles or {}
end

local function sdkkey_faults(where, key, out)
  local at = string.find(key, '$', 1, true)
  local name = at and string.sub(key, 1, at - 1) or key
  local tag = at and string.sub(key, at + 1) or ''
  if not M.check_name(name) then
    out[#out + 1] = where .. 'sdk "' .. key .. '": invalid instance name "' .. name ..
      '": ' .. NAME_RULE .. ' (§6.1)'
  elseif at ~= nil and tag == '' then
    out[#out + 1] = where .. 'sdk "' .. key .. '": an empty tag is written without its ' ..
      '`$`, so the key is "' .. name .. '" (§6.1)'
  elseif not M.check_tag(tag) then
    out[#out + 1] = where .. 'sdk "' .. key .. '": invalid instance tag "' .. tag ..
      '": ' .. TAG_RULE .. ' (§6.1)'
  end
end

-- An `sdk` key is a canonical ref and an `api` key a name (3.1); any
-- other key could never be reached by the ref an SDK binds under.
function M.checkkeys(cfg)
  local out = {}
  local profiles = profiles_of(cfg)
  for _, pname in ipairs(sortedkeys(profiles)) do
    local prof = profiles[pname]
    if M.ismap(prof) then
      local where = 'profile "' .. pname .. '" '
      local api = getk(prof, 'api')
      if M.ismap(api) then
        for _, key in ipairs(sortedkeys(api)) do
          if not M.check_name(key) then
            out[#out + 1] = where .. 'api "' .. key .. '": an api block is keyed by a ' ..
              'name, and ' .. NAME_RULE .. ' (§3.1)'
          end
        end
      end
      local sdk = getk(prof, 'sdk')
      if M.ismap(sdk) then
        for _, key in ipairs(sortedkeys(sdk)) do
          sdkkey_faults(where, key, out)
        end
      end
    end
  end
  return out
end

local function renamehint(cfg)
  local hit = {}
  local profiles = profiles_of(cfg)
  for _, pname in ipairs(sortedkeys(profiles)) do
    local prof = profiles[pname]
    if M.ismap(prof) and rawget(prof, 'plugin') ~= nil then
      hit[#hit + 1] = 'profiles.' .. pname
    end
  end
  if #hit == 0 then
    return ''
  end
  return '; rename `plugin` to `sdk` in ' .. table.concat(hit, ', ') ..
    ' - the keys are unchanged, an untagged ref IS an api slug (§3.4)'
end

local CREDENTIAL_KEYS = {
  apikey = true, auth = true, authorization = true, token = true,
  secret = true, password = true, credential = true, bearer = true,
}
local CREDENTIAL_SUFFIX = { '_KEY', '_TOKEN', '_SECRET', '_PASSWORD' }
local RUN_BOUND = 24
local BUDGET_KEYS = { concurrency = true, rps = true }

local function credentialkey(key)
  local low = string.gsub(lower(key), '[^a-z0-9]+', '')
  if CREDENTIAL_KEYS[low] then
    return true
  end
  local tok = M.envtoken(key)
  for _, suffix in ipairs(CREDENTIAL_SUFFIX) do
    if #tok >= #suffix and string.sub(tok, -#suffix) == suffix then
      return true
    end
  end
  return false
end

local function shapekind(v)
  if v == nil or v == M.NULL then
    return 'null'
  end
  local t = type(v)
  if t == 'table' then
    return M.islist(v) and 'list' or 'object'
  end
  if t == 'number' then
    return (math.type(v) == 'integer' or v == math.floor(v)) and 'integer' or 'decimal'
  end
  if t == 'boolean' or t == 'function' then
    return t
  end
  return 'string'
end

local function secretvalue(val, path, found)
  if type(val) ~= 'string' then
    found.secrets[#found.secrets + 1] = path ..
      ' must be a secret name (a string), but found ' .. shapekind(val)
  elseif not M.validname(val) then
    found.secrets[#found.secrets + 1] = path .. ' is not a valid sekreto name, so it ' ..
      'cannot be a name and must not be a value: ' .. M.canonical_serialize(val)
  elseif string.find(val, string.rep('[A-Za-z0-9]', RUN_BOUND)) then
    found.secrets[#found.secrets + 1] = path .. ' contains an unbroken alphanumeric run ' ..
      'of ' .. RUN_BOUND .. ' or more characters, which is not a name anybody writes'
  end
end

-- The `proxy` feature makes this concrete: `http://user:pass@proxy:8080`.
-- The userinfo is what precedes the authority's last `@`.
local function userinfo(val, path, found)
  local authority = string.match(val, '^[a-zA-Z][a-zA-Z0-9+.%-]*://([^/?#]*)')
  if authority == nil then
    return
  end
  local at, from = nil, 1
  while true do
    local i = string.find(authority, '@', from, true)
    if i == nil then
      break
    end
    at, from = i, i + 1
  end
  if at ~= nil and at > 1 and string.sub(authority, 1, at - 1) ~= ':' then
    found.secrets[#found.secrets + 1] = path .. ' is a URL carrying userinfo, which ' ..
      'puts a credential in the config file; use the proxy feature\'s `fromEnv` ' ..
      'option instead (§8.6)'
  end
end

-- Every nested map and list: a credential one level down is the case a
-- top-level scan misses.
local function scan(node, path, found)
  if type(node) == 'string' then
    userinfo(node, path, found)
  elseif type(node) == 'table' and M.islist(node) then
    for i, v in ipairs(node) do
      scan(v, path .. '.' .. (i - 1), found)
    end
  elseif M.ismap(node) then
    for _, key in ipairs(sortedkeys(node)) do
      local kpath = path .. '.' .. key
      if 'feature' == key then
        found.reserved[#found.reserved + 1] = kpath .. ' is reserved: configure ' ..
          'features under the block\'s own `feature` key, not through `options`'
      elseif 'secret' == lower(key) then
        secretvalue(node[key], kpath, found)
      elseif credentialkey(key) then
        found.secrets[#found.secrets + 1] = kpath .. ' is a credential-shaped key: ' ..
          'station.json holds secret NAMES, never values (§5.2)'
      else
        scan(node[key], kpath, found)
      end
    end
  end
end

-- `station` is reserved: station composes its own wrap, and a config
-- that reconfigures it asks for a state the ordering rules cannot express.
local function checkfeatures(f, path, found)
  if not M.ismap(f) then
    return
  end
  for _, name in ipairs(sortedkeys(f)) do
    if 'station' == name then
      found.reserved[#found.reserved + 1] = path .. '.station is reserved: station ' ..
        'composes its own wrap and it cannot be configured from station.json'
    end
    scan(f[name], path .. '.' .. name, found)
  end
end

local function checkpolicy(policy, path, found)
  local budget = getk(policy, 'budget')
  if not M.ismap(budget) then
    return
  end
  local unknown = {}
  for _, key in ipairs(sortedkeys(budget)) do
    if not BUDGET_KEYS[key] then
      unknown[#unknown + 1] = key
    end
  end
  if #unknown > 0 then
    found.invalid[#found.invalid + 1] = 'Unexpected keys at field ' .. path ..
      '.budget: ' .. table.concat(unknown, ', ')
  end
end

-- One name, or one per credential position.
local function secretnames(val, path, found)
  if not M.islist(val) then
    secretvalue(val, path, found)
    return
  end
  if 2 < #val then
    found.invalid[#found.invalid + 1] = path .. ' lists ' .. #val .. ' secret names, ' ..
      'but an instance has at most two credentials (§5.1)'
  end
  for i = 1, #val do
    secretvalue(val[i], path .. '.' .. (i - 1), found)
  end
end

-- The block's own `secret` holds NAMES, checked here for the whole
-- file at once.
local function scan_block(bpath, block, found)
  if rawget(block, 'secret') ~= nil then
    secretnames(block.secret, bpath .. '.secret', found)
  end
  if type(block.base) == 'string' then
    userinfo(block.base, bpath .. '.base', found)
  end
  scan(getk(block, 'options'), bpath .. '.options', found)
  checkfeatures(getk(block, 'feature'), bpath .. '.feature', found)
  checkpolicy(getk(block, 'policy'), bpath .. '.policy', found)
end

local function scan_config(cfg)
  local found = { secrets = {}, reserved = {}, invalid = {} }
  local profiles = profiles_of(cfg)
  for _, pname in ipairs(sortedkeys(profiles)) do
    local prof = profiles[pname]
    if M.ismap(prof) then
      local ppath = 'profiles.' .. pname
      checkfeatures(getk(prof, 'feature'), ppath .. '.feature', found)
      for _, bkey in ipairs({ 'api', 'sdk' }) do
        local blocks = getk(prof, bkey)
        if M.ismap(blocks) then
          for _, ref in ipairs(sortedkeys(blocks)) do
            if M.ismap(blocks[ref]) then
              scan_block(ppath .. '.' .. bkey .. '.' .. ref, blocks[ref], found)
            end
          end
        end
      end
    end
  end
  return found
end

function M.validate_config(normalized)
  local errs = struct_faults(normalized)

  -- The budget check's faults join struct's in the same raise.
  local found = scan_config(normalized)
  if #errs > 0 or #found.invalid > 0 then
    for _, e in ipairs(found.invalid) do
      errs[#errs + 1] = e
    end
    fail('station_config_invalid', table.concat(errs, '; ') .. renamehint(normalized))
  end

  local keys = M.checkkeys(normalized)
  if #keys > 0 then
    fail('station_instance_api', table.concat(keys, '; '))
  end
  if #found.reserved > 0 then
    fail('station_feature_reserved', table.concat(found.reserved, '; '))
  end
  if #found.secrets > 0 then
    fail('station_config_secret', table.concat(found.secrets, '; '))
  end
  return normalized
end


-- ---------------------------------------------------------------------
-- SDK features in station.json (design station-declarative-config.md 8):
-- the merge across the config's levels (8.3), activation and order
-- (8.4), and the checker derived from the SDK's own declaration (8.5).
-- From typescript/src/feature.ts; the order is plugin's resolveorder.
-- ---------------------------------------------------------------------

local FEATURE_RESERVED = { active = true, order = true }

function M.feature_merge(sources)
  local out = M.map({})
  for _, src in ipairs(sources) do
    if M.ismap(src) then
      for name, entry in pairs(src) do
        if M.ismap(entry) then
          local merged = M.map(shallowcopy(M.ismap(out[name]) and out[name] or nil))
          for k, v in pairs(entry) do
            merged[k] = v
          end
          entry = merged
        end
        out[name] = entry
      end
    end
  end
  return out
end

-- Lowest first; an absent level is `false`, as a list holds no nil.
function M.feature_sources(base, overlay, api, ref)
  local function at(level, bkey, key)
    return getk(getk(getk(level, bkey), key), 'feature') or false
  end
  return {
    getk(base, 'feature') or false,
    at(base, 'api', api),
    at(base, 'sdk', ref),
    getk(overlay, 'feature') or false,
    at(overlay, 'api', api),
    at(overlay, 'sdk', ref),
  }
end

function M.defaultband(name)
  if 'test' == name then
    return 200
  end
  if 'station' == name then
    return 100
  end
  return 0
end

local function feature_active(entry)
  if M.ismap(entry) then
    return getk(entry, 'active') ~= false
  end
  return entry ~= false
end

local function featuretext(v)
  if type(v) == 'string' then
    return v
  end
  local ok, text = pcall(M.canonical_serialize, v)
  return ok and text or tostring(v)
end

-- Each band's rank: how many distinct values lie below it, by `==`. A
-- rank is whole and small whatever the band.
local function ranks(bands)
  local distinct = {}
  for _, b in ipairs(bands) do
    local seen = false
    for _, v in ipairs(distinct) do
      if v == b then
        seen = true
        break
      end
    end
    if not seen then
      distinct[#distinct + 1] = b
    end
  end
  local out = {}
  for i, b in ipairs(bands) do
    local below = 0
    for _, v in ipairs(distinct) do
      if v < b then
        below = below + 1
      end
    end
    out[i] = below
  end
  return out
end

-- Outermost first, by plugin's resolve_order. Each feature goes as its
-- position, so a name outside the ref grammar orders like any other, and
-- each band as its rank. Constraints are edges between present features
-- (one naming an absent feature holds vacuously); among the ready, the
-- lower band goes first, then the name, as a table keeps no declared
-- order.
function M.resolve_order(merged)
  local names = {}
  for _, name in ipairs(sortedkeys(merged)) do
    if feature_active(merged[name]) then
      names[#names + 1] = name
    end
  end
  local refof, at = {}, {}
  for i, name in ipairs(names) do
    refof[name] = 'f' .. (i - 1)
    at[refof[name]] = i
  end

  local function orderof(i)
    local order = getk(merged[names[i]], 'order')
    return M.ismap(order) and order or {}
  end
  local bands = {}
  for i, name in ipairs(names) do
    local band = getk(orderof(i), 'band')
    bands[i] = type(band) == 'number' and band or M.defaultband(name)
  end
  local function places(v)
    local out = plugin.types.list()
    if v == nil then
      return out
    end
    for _, x in ipairs((type(v) == 'table' and M.islist(v)) and v or { v }) do
      local ref = refof[featuretext(x)]
      if ref ~= nil then
        out[#out + 1] = ref
      end
    end
    return out
  end

  local rank = ranks(bands)
  local nodes = {}
  for i = 1, #names do
    local order = orderof(i)
    nodes[i] = {
      ref = 'f' .. (i - 1),
      pos = i - 1,
      order = plugin.types.map({
        band = rank[i],
        after = places(getk(order, 'after')),
        before = places(getk(order, 'before')),
      }),
    }
  end

  local ok, placed = pcall(plugin.order.resolve_order, nodes)
  if not ok then
    if 'plugin_order_cycle' ~= plugin.types.codeof(placed) then
      error(placed, 0)
    end
    local stuck = {}
    for _, ref in ipairs(placed.details.cycle) do
      stuck[#stuck + 1] = names[at[ref]]
    end
    table.sort(stuck, bytes_less)
    fail('station_feature_order', 'feature ordering constraints form a cycle among [' ..
      table.concat(stuck, ', ') .. ']')
  end

  local ordered = M.list({})
  for _, ref in ipairs(placed) do
    local i = at[ref]
    ordered[#ordered + 1] = { name = names[i], band = bands[i], entry = merged[names[i]] }
  end
  return ordered
end

-- station is the innermost wrapper: last, or immediately outside the
-- base-transport feature when one is active.
function M.check_pin(ordered)
  local at, base
  for i, o in ipairs(ordered) do
    if 'station' == o.name then
      at = i
    elseif 'test' == o.name then
      base = i
    end
  end
  local want = base == nil and #ordered or base - 1
  if at ~= nil and at ~= want then
    fail('station_feature_order', 'an ordering would move `station` away from ' ..
      'immediately outside the base transport; its position is pinned innermost ' ..
      'and is not orderable (§8.4)')
  end
end

function M.fault_messages(faults)
  local out = {}
  for i, f in ipairs(faults) do
    out[i] = f.message
  end
  return table.concat(out, '; ')
end

local function featurekind(v)
  if v == nil or v == M.NULL then
    return 'null'
  end
  local t = type(v)
  if t == 'table' then
    return M.islist(v) and 'list' or 'map'
  end
  if t == 'number' or t == 'string' or t == 'boolean' or t == 'function' then
    return t
  end
  return 'object'
end

local TOKEN_KIND = {
  MAP = 'map', LIST = 'list', ARRAY = 'list', STRING = 'string', NUMBER = 'number',
  INTEGER = 'number', DECIMAL = 'number', BOOLEAN = 'boolean', FUNCTION = 'function',
  NULL = 'null', NIL = 'null',
}

local function addkind(kinds, kind)
  for _, k in ipairs(kinds) do
    if k == kind then
      return
    end
  end
  kinds[#kinds + 1] = kind
end

-- The fewest alternatives a `$NOF` count requires to admit a value.
local function leastof(count)
  if type(count) == 'number' then
    return count
  end
  local min = getk(count, 'min')
  return type(min) == 'number' and min or 0
end

-- The kinds an `optspec` type admits, or nil when it admits any.
local function speckinds(spec)
  if type(spec) == 'string' then
    local token = string.match(spec, '^`%$([A-Z]+)`$')
    if token == nil then
      return { featurekind(spec) }
    end
    local kind = TOKEN_KIND[token]
    return kind and { kind } or nil
  end
  if type(spec) == 'table' and M.islist(spec) then
    -- A value has one kind, so the alternatives bound it only when at
    -- least one of them has to admit it.
    if '`$NOF`' == spec[1] then
      if leastof(spec[2]) < 1 then
        return nil
      end
      local kinds = {}
      for i = 3, #spec do
        local some = speckinds(spec[i])
        if some == nil then
          return nil
        end
        for _, k in ipairs(some) do
          addkind(kinds, k)
        end
      end
      return kinds
    end
    if '`$EXACT`' == spec[1] then
      local kinds = {}
      for i = 2, #spec do
        addkind(kinds, featurekind(spec[i]))
      end
      return kinds
    end
  end
  return { featurekind(spec) }
end

local function option_faults(name, entry, spec, faults)
  local defaults = getk(spec, 'options')
  defaults = M.ismap(defaults) and defaults or {}
  local typed = getk(spec, 'optspec')
  typed = M.ismap(typed) and typed or {}

  for _, key in ipairs(sortedkeys(entry)) do
    local val = entry[key]
    if FEATURE_RESERVED[key] then
      -- Station's own keys, never the SDK's options.
    elseif rawget(defaults, key) == nil and rawget(typed, key) == nil then
      -- A feature the SDK does not close is $OPEN in its own option
      -- spec, so refusing the key would be stricter than the SDK.
      if true == getk(spec, 'strict') then
        faults[#faults + 1] = {
          code = 'station_feature_option', feature = name, key = key,
          message = 'feature "' .. name .. '" declares no option "' .. key ..
            '"; it declares [' .. table.concat(mergedkeys(defaults, typed), ', ') .. ']',
        }
      end
    elseif val ~= M.NULL then
      -- sdkgen widens every declared option to admit null, and a null
      -- default constrains nothing. The type outranks the default.
      local want
      if rawget(typed, key) ~= nil then
        want = speckinds(typed[key])
      elseif defaults[key] ~= M.NULL then
        want = { featurekind(defaults[key]) }
      end
      local got = featurekind(val)
      local admitted = want == nil
      for _, k in ipairs(want or {}) do
        admitted = admitted or k == got
      end
      if not admitted then
        faults[#faults + 1] = {
          code = 'station_feature_option', feature = name, key = key,
          message = 'feature "' .. name .. '" option "' .. key .. '" expects ' ..
            table.concat(want, ' or ') .. ', but found ' .. got .. ': ' .. stringify(val),
        }
      end
    end
  end
end

function M.feature_check(merged, descriptor)
  local declared = getk(descriptor, 'features')
  local byname = {}
  if type(declared) == 'table' and M.islist(declared) then
    for _, f in ipairs(declared) do
      byname[featuretext(getk(f, 'name'))] = f
    end
  end

  local faults = {}
  for _, name in ipairs(sortedkeys(merged)) do
    local spec = byname[name]
    if spec == nil then
      faults[#faults + 1] = {
        code = 'station_feature_unknown', feature = name,
        message = 'the SDK has no feature "' .. name .. '"; it declares [' ..
          table.concat(sortedkeys(byname), ', ') .. ']',
      }
    elseif M.ismap(merged[name]) then
      option_faults(name, merged[name], spec, faults)
    end
  end
  return faults
end

-- The resolver runs outermost first; the list form is init order,
-- innermost first, as each wrapper wraps what the earlier ones left.
function M.feature_compose(ordered)
  local out = M.list({})
  for i = #ordered, 1, -1 do
    local o = ordered[i]
    local f = M.map({ name = o.name, active = true })
    if M.ismap(o.entry) then
      for k, v in pairs(o.entry) do
        if not FEATURE_RESERVED[k] then
          f[k] = v
        end
      end
    end
    out[#out + 1] = f
  end
  return out
end

-- sdkgen's ordered list form of `options.feature`, or a map, as a map.
function M.featuremap(feature)
  if type(feature) == 'table' and M.islist(feature) then
    local out = M.map({})
    for _, f in ipairs(feature) do
      if M.ismap(f) and type(f.name) == 'string' then
        local entry = M.map(shallowcopy(f))
        entry.name = nil
        out[f.name] = entry
      end
    end
    return out
  end
  return M.ismap(feature) and feature or M.map({})
end


-- §3.3: a block merges shallow, one key at a time, and plugin merges a
-- map deeply unless the shape says otherwise. So every map-valued block
-- key replaces: an overlay's `policy` takes the base's place rather than
-- widening its `hosts`. The suite holds this list to the grammar.
local BLOCK_REPLACES = { 'agent', 'feature', 'options', 'policy' }

function M.block_shape()
  local out = M.map({})
  for _, key in ipairs(BLOCK_REPLACES) do
    out[key] = M.map({ ['$MERGE'] = 'replace' })
  end
  return out
end

-- plugin knows a map by its own tag, so a map goes to it as plugin's and
-- comes back as station's, with its string keys. Anything else goes as
-- itself, and plugin replaces what it cannot merge: a list, a function or
-- an object reaches the SDK as the config held it.
local function jsonmap(v)
  return M.ismap(v) and (getmetatable(v) == nil or 'object' == jsontype(v))
end

local function sent(v)
  if not jsonmap(v) then
    return v
  end
  local out = plugin.types.map()
  for k, x in pairs(v) do
    if type(k) == 'string' then
      out[k] = sent(x)
    end
  end
  return out
end

local function taken(v)
  if not plugin.types.ismap(v) then
    return v
  end
  local out = M.map({})
  for k, x in pairs(v) do
    out[k] = taken(x)
  end
  return out
end

local function ladder_blocks(src)
  local out = plugin.types.map()
  for _, key in ipairs(sortedkeys(src)) do
    if jsonmap(src[key]) then
      out[key] = plugin.types.map({ options = sent(src[key]) })
    end
  end
  return out
end

-- plugin's document: the base profile's blocks, and the selected
-- profile's as its overlay, `pname` ('' for the default profile).
function M.ladder_doc(pname, base_api, base_sdk, over_api, over_sdk)
  return plugin.types.map({
    default = ladder_blocks(base_api),
    instance = ladder_blocks(base_sdk),
    profile = plugin.types.map({
      [pname] = plugin.types.map({
        default = ladder_blocks(over_api),
        instance = ladder_blocks(over_sdk),
      }),
    }),
  })
end

function M.ladder(ref, pname, doc)
  local ok, out = pcall(plugin.config.resolve_options, plugin.types.map({
    ref = ref,
    shape = sent(M.block_shape()),
    profile = pname,
    doc = doc,
  }))
  if not ok then
    if '' == plugin.types.codeof(out) then
      error(out, 0)
    end
    fail('station_instance_api', plugin.types.message(out))
  end
  return taken(out)
end


-- Merge the base profile ('default') with the selected overlay, on
-- plugin's option ladder: each `api` block is a definition default and
-- each `sdk` block an instance, in the base and then in the overlay.
--
-- Design 3.3's total order for the two block levels, lowest first:
--
--   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
--
-- PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
-- LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
-- namespace, then put instance over api" - that lets every instance
-- value beat every api value, so a production `api.stripe.policy` would
-- fail to override a default profile's `sdk.stripe$test.policy`,
-- silently keeping the wider allowlist in production.
--
-- `secrets.providers` replaces wholesale, never merges (design
-- station.md 3.5, 5.2 - chain order decides which store wins, so a
-- positional merge would be actively dangerous). The `instance` corpus
-- section pins all of this.
function M.resolve_profile(config, profile_name)
  local profiles = getk(config, 'profiles')
  if not M.ismap(profiles) then
    profiles = {}
  end
  local base = getk(profiles, 'default')
  if not M.ismap(base) then
    base = {}
  end
  local overlay = {}
  if 'default' ~= profile_name then
    overlay = getk(profiles, profile_name)
    if not M.ismap(overlay) then
      overlay = {}
    end
  end

  local providers = providers_of(overlay)
  if providers == nil then
    providers = providers_of(base)
  end
  if providers == nil then
    providers = M.list({ M.map({ kind = 'env' }) })
  end
  local chain = M.list({})
  for i, provider in ipairs(providers) do
    chain[i] = text_values(provider)
  end

  local base_api = getk(base, 'api')
  if not M.ismap(base_api) then
    base_api = {}
  end
  local over_api = getk(overlay, 'api')
  if not M.ismap(over_api) then
    over_api = {}
  end
  local base_sdk = getk(base, 'sdk')
  if not M.ismap(base_sdk) then
    base_sdk = {}
  end
  local over_sdk = getk(overlay, 'sdk')
  if not M.ismap(over_sdk) then
    over_sdk = {}
  end

  -- plugin raises its own error on a key outside the ref grammar, and a
  -- profile resolved without validation must still refuse it as station.
  local faults = M.checkkeys(config)
  if #faults > 0 then
    fail('station_instance_api', table.concat(faults, '; '))
  end

  local pname = ('default' == profile_name or nil == profile_name) and '' or profile_name

  -- The api-level defaults in effect for this profile. A REPORT, not an
  -- input to the instance merge below, and never defaulted.
  local api_doc = M.ladder_doc(pname, base_api, nil, over_api, nil)
  local api = M.map({})
  for _, slug in ipairs(mergedkeys(base_api, over_api)) do
    api[slug] = M.ladder(slug, pname, api_doc)
  end

  -- An api block declares no instance of its own (design 3.1), so the
  -- ref set comes from the two `sdk` maps alone.
  local sdk_doc = M.ladder_doc(pname, base_api, base_sdk, over_api, over_sdk)
  local sdk = M.map({})
  for _, ref in ipairs(mergedkeys(base_sdk, over_sdk)) do
    local merged = M.ladder(ref, pname, sdk_doc)

    -- Defaults are applied ONCE, to the fully merged instance, and only
    -- where the key is ABSENT (an explicit false or {} survives). Had
    -- the overlay block carried a synthesized `active` into the merge,
    -- a one-key environment override would silently re-enable an
    -- integration the base declared inactive.
    for k, default in pairs(BLOCK_DEFAULTS) do
      if merged[k] == nil then
        merged[k] = default()
      end
    end

    sdk[ref] = merged
  end

  checksecrets(sdk, profile_name)

  return M.map({ name = profile_name, providers = chain, api = api, sdk = sdk })
end


-- ---------------------------------------------------------------------
-- Events (design station.md 6): a bounded ring buffer plus a live tap
-- with serialized callbacks. Events never fail an operation; overflow
-- drops oldest and the drop count is visible in status().
-- ---------------------------------------------------------------------

local EventBuffer = {}
EventBuffer.__index = EventBuffer

function EventBuffer.new(max)
  local self = setmetatable({}, EventBuffer)
  self.ring = {}
  self.max = max == nil and 1000 or max
  self.drops = 0
  self.taps = {}
  return self
end

function EventBuffer:emit(ev)
  self.ring[#self.ring + 1] = ev
  if #self.ring > self.max then
    table.remove(self.ring, 1)
    self.drops = self.drops + 1
  end
  -- Serialized, and a throwing tap must not fail the operation that
  -- emitted the event.
  for _, fn in ipairs(self.taps) do
    pcall(fn, ev)
  end
end

function EventBuffer:events()
  local out = {}
  for i, ev in ipairs(self.ring) do
    out[i] = ev
  end
  return out
end

function EventBuffer:tap(fn)
  local taps = self.taps
  taps[#taps + 1] = fn
  return function()
    for i, f in ipairs(taps) do
      if f == fn then
        table.remove(taps, i)
        return
      end
    end
  end
end

function EventBuffer:status()
  return { buffered = #self.ring, dropped = self.drops }
end

M.EventBuffer = EventBuffer


-- ---------------------------------------------------------------------
-- Secrets (design station.md 5): sekreto resolves, station places. The
-- broker holds resolved values privately - they never enter options,
-- events, or captures; the SDK sees only the placeholder.
-- ---------------------------------------------------------------------

function M.placeholder_for(slug)
  return '[station:' .. tostring(slug == nil and '' or slug) .. ']'
end

-- Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
function M.encode_query_value(value)
  return (string.gsub(value, '[^A-Za-z0-9%-%._~]', function(c)
    return string.format('%%%02X', string.byte(c))
  end))
end

-- The placeholder's length at byte `at` of the query, each of its bytes
-- literal or as %XX in either hex case; nil when it is not there.
local function match_at(query, at, placeholder)
  local i = at
  for k = 1, #placeholder do
    local ch = string.byte(placeholder, k)
    if string.byte(query, i) == ch then
      i = i + 1
    else
      local hex = string.match(query, '^%%(%x%x)', i)
      if hex == nil or tonumber(hex, 16) ~= ch then
        return nil
      end
      i = i + 3
    end
  end
  return i - at
end

-- The placeholder becomes the value in header values and in the URL query,
-- where an SDK percent-encodes it (any hex case) and the value is encoded in
-- turn. The path and fragment are never touched. Returns url, headers (a
-- copy).
function M.substitute(url, headers, placeholder, value)
  local out = shallowcopy(headers)
  if placeholder == '' then
    return url, out
  end
  for h, v in pairs(out) do
    if type(v) == 'string' then
      out[h] = replaceall(v, placeholder, value)
    end
  end

  local q = type(url) == 'string' and string.find(url, '?', 1, true) or nil
  local hash = type(url) == 'string' and string.find(url, '#', 1, true) or nil
  if q == nil or (hash ~= nil and hash < q) then
    return url, out
  end
  local stop = hash or #url + 1
  local query = string.sub(url, q + 1, stop - 1)
  local encoded = M.encode_query_value(value)
  local parts, i = {}, 1
  while i <= #query do
    local n = match_at(query, i, placeholder)
    if n ~= nil then
      parts[#parts + 1] = encoded
      i = i + n
    else
      parts[#parts + 1] = string.sub(query, i, i)
      i = i + 1
    end
  end
  return string.sub(url, 1, q) .. table.concat(parts) .. string.sub(url, stop), out
end

-- Whether the placeholder is where `substitute` would find it.
function M.holds(url, headers, placeholder)
  if placeholder == '' then
    return false
  end
  if type(headers) == 'table' then
    for _, v in pairs(headers) do
      if type(v) == 'string' and string.find(v, placeholder, 1, true) then
        return true
      end
    end
  end
  local q = string.find(url, '?', 1, true)
  local hash = string.find(url, '#', 1, true)
  if q == nil or (hash ~= nil and hash < q) then
    return false
  end
  local query = string.sub(url, q + 1, (hash or #url + 1) - 1)
  for i = 1, #query do
    if match_at(query, i, placeholder) ~= nil then
      return true
    end
  end
  return false
end

-- A key with a malformed escape names no parameter, as Go's ParseQuery skips it.
local function form_decode(text)
  if string.find(text, '%%') and string.find((string.gsub(text, '%%%x%x', '')), '%%') then
    return nil
  end
  local out = string.gsub(string.gsub(text, '%+', ' '), '%%(%x%x)', function(h)
    return string.char(tonumber(h, 16))
  end)
  return utf8.len(out) ~= nil and out or nil
end

-- A URL holding a parameter of that name, as a form decoder reads it, keeps it.
local function fill_query(url, name, placeholder)
  local hash = string.find(url, '#', 1, true)
  local stop = hash or #url + 1
  local head = string.sub(url, 1, stop - 1)
  local q = string.find(head, '?', 1, true)
  if q ~= nil then
    for pair in string.gmatch(string.sub(head, q + 1) .. '&', '([^&]*)&') do
      local cut = string.find(pair, '=', 1, true)
      if form_decode(cut == nil and pair or string.sub(pair, 1, cut - 1)) == name then
        return url
      end
    end
  end
  local sep = q == nil and '?' or (q == #head and '' or '&')
  return head .. sep .. M.encode_query_value(name) .. '=' .. M.encode_query_value(placeholder) ..
    string.sub(url, stop)
end

-- The placeholder where the SDK placed no credential, by the proxy's rules
-- (`fillCredential`): a request that holds one keeps what it holds. Returns
-- { url, headers, defurl? }, the headers a copy.
function M.fill(place, placeholder, url, defurl, headers)
  local out = shallowcopy(headers)
  local filled = { url = url, headers = out, defurl = defurl }
  if type(place) ~= 'table' or M.holds(url, out, placeholder) or
      (type(defurl) == 'string' and M.holds(defurl, nil, placeholder)) then
    return filled
  end

  if place['in'] == 'query' then
    filled.url = fill_query(url, place.name, placeholder)
    if type(defurl) == 'string' then
      filled.defurl = fill_query(defurl, place.name, placeholder)
    end
    return filled
  end

  if place['in'] == 'cookie' then
    local pair = place.name .. '=' .. placeholder
    local at = nil
    for _, h in ipairs(sortedkeys(out)) do
      if at == nil and lower(h) == 'cookie' then
        at = h
      end
    end
    if at == nil then
      out.cookie = pair
      return filled
    end
    local jar = type(out[at]) == 'string' and out[at] or ''
    for cookie in string.gmatch(jar .. ';', '([^;]*);') do
      local trimmed = string.match(cookie, '^%s*(.-)%s*$')
      if (string.match(trimmed, '^([^=]*)')) == place.name then
        return filled
      end
    end
    out[at] = jar == '' and pair or jar .. '; ' .. pair
    return filled
  end

  local name = lower(place.name)
  local same = {}
  for _, h in ipairs(sortedkeys(out)) do
    if lower(h) == name then
      if type(out[h]) == 'string' and out[h] ~= '' then
        return filled
      end
      same[#same + 1] = h
    end
  end
  for _, h in ipairs(same) do
    out[h] = nil
  end
  out[name] = place.prefix == '' and placeholder or place.prefix .. ' ' .. placeholder
  return filled
end


-- ---------------------------------------------------------------------
-- Construction (design station.md 3.6, the `construct` corpus section):
-- what station hands an SDK's constructor. Nothing is written into an
-- SDK's options after this.
-- ---------------------------------------------------------------------

-- The names any sdkgen SDK has used for a credential option.
M.CREDENTIAL_OPTIONS = { 'apikey', 'token', 'username', 'password', 'secret' }

local function contains(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end

-- A copy keeps a map's JSON tag, and no other metatable.
local function copymap(t)
  local out = shallowcopy(t)
  if jsontype(t) ~= nil then
    setmetatable(out, getmetatable(t))
  end
  return out
end

local function splitdots(id)
  local keys = {}
  for key in string.gmatch(id .. '.', '(.-)%.') do
    keys[#keys + 1] = key
  end
  return keys
end

-- The map without the path, as a copy: map, had, value.
local function take_out(map, keys, i)
  i = i or 1
  local key = keys[i]
  if not M.ismap(map) or map[key] == nil then
    return map, false, nil
  end
  local out = copymap(map)
  if i == #keys then
    local value = out[key]
    out[key] = nil
    return out, true, value
  end
  local inner, had, value = take_out(map[key], keys, i + 1)
  if not had then
    return map, false, nil
  end
  if M.ismap(inner) and next(inner) == nil then
    out[key] = nil
  else
    out[key] = inner
  end
  return out, true, value
end

local function put_in(map, keys, value, i)
  i = i or 1
  local out = M.ismap(map) and copymap(map) or {}
  local key = keys[i]
  out[key] = i == #keys and value or put_in(out[key], keys, value, i + 1)
  return out
end

function M.option_value(options, id)
  local at = options
  for _, key in ipairs(splitdots(id)) do
    if not M.ismap(at) or at[key] == nil then
      return nil
    end
    at = at[key]
  end
  return at
end

function M.credential_options(auth)
  local out = {}
  if type(auth) ~= 'table' or not auth.active then
    return out
  end
  for _, c in ipairs(getk(auth, 'credential') or {}) do
    out[#out + 1] = getk(c, 'option')
  end
  return out
end

-- Auth is switched off where the options' `auth` is null or not active.
function M.switched_off(opts)
  if not M.ismap(opts) then
    return false
  end
  local auth = opts.auth
  return auth == M.NULL or (M.ismap(auth) and auth.active == false)
end

-- The credential options taken out of `opts`, the options without them,
-- and, for a known API key or bearer token, the placeholder at each.
-- `taken` holds every credential option taken out, whatever its value.
function M.strip(auth, known, opts, placeholder)
  local ids = M.credential_options(auth)
  local signs = type(auth) == 'table' and auth.kind == 'hmac'
  local names = M.CREDENTIAL_OPTIONS
  if known then
    local set = {}
    for _, name in ipairs(M.CREDENTIAL_OPTIONS) do
      set[name] = true
    end
    for _, id in ipairs(ids) do
      set[id] = true
    end
    names = {}
    for _, name in ipairs(sortedkeys(set)) do
      if not (signs and contains(ids, name)) then
        names[#names + 1] = name
      end
    end
  end

  local options = M.ismap(opts) and opts or {}
  local taken = {}
  for _, name in ipairs(names) do
    local out, had, value = take_out(options, splitdots(name))
    if had then
      options = out
      taken[name] = value
    end
  end

  local calleropts = options
  local dropped = { 'key' }
  for _, name in ipairs(M.CREDENTIAL_OPTIONS) do
    dropped[#dropped + 1] = name
  end
  if known then
    for _, id in ipairs(ids) do
      dropped[#dropped + 1] = id
    end
  end
  for _, name in ipairs(dropped) do
    calleropts = (take_out(calleropts, splitdots(name)))
  end

  if known and type(auth) == 'table' and auth.active and not M.switched_off(opts) and
      (auth.kind == 'apikey' or auth.kind == 'bearer') then
    for _, id in ipairs(ids) do
      options = put_in(options, splitdots(id), placeholder)
    end
  end

  return { options = options, calleropts = calleropts, taken = taken }
end

function M.rung_of(auth, switched, resolve)
  if type(auth) ~= 'table' or not auth.active or auth.kind == 'hmac' or switched then
    return 'none'
  end
  return resolve == 'proxy' and 'R2' or 'R1'
end

-- What became of the values construction took out, once the instance's
-- auth is known, and which credential options the SDK still holds.
function M.classify(auth, taken, options, placeholder, rung)
  local ids = M.credential_options(auth)
  local hoisted, dropped, kept = M.map({}), M.list({}), M.list({})
  for _, name in ipairs(sortedkeys(taken)) do
    local value = taken[name]
    if type(value) == 'string' and value ~= '' and value ~= placeholder then
      if rung ~= 'none' and contains(ids, name) then
        hoisted[name] = value
      else
        dropped[#dropped + 1] = name
      end
    end
  end
  for _, id in ipairs(ids) do
    local value = M.option_value(options, id)
    if type(value) == 'string' and value ~= '' and value ~= placeholder then
      kept[#kept + 1] = id
    end
  end
  table.sort(kept)
  return { hoisted = hoisted, dropped = dropped, kept = kept }
end

-- Where the transport wrap puts the placeholder the SDK did not.
function M.place_of(auth, opts, rung)
  if rung == 'none' or type(auth) ~= 'table' then
    return false
  end
  local own = M.ismap(getk(opts, 'auth')) and getk(opts, 'auth') or {}
  local where = lower(value_text(getk(auth, 'in') or 'header'))
  local at = (where == 'query' or where == 'cookie') and where or 'header'
  local name = nonempty(own.name) and own.name or (nonempty(auth.name) and auth.name or 'Authorization')
  return M.map({
    ['in'] = at,
    name = at == 'header' and lower(name) or name,
    prefix = type(own.prefix) == 'string' and own.prefix or value_text(getk(auth, 'prefix') or ''),
  })
end

-- The whole construction step, as the corpus states it.
function M.construct(spec, placeholder)
  local stripped = M.strip(spec.auth, spec.known, spec.opts, placeholder)
  local rung = M.rung_of(spec.auth, M.switched_off(spec.opts), spec.resolve)
  local found = M.classify(spec.auth, stripped.taken, stripped.options, placeholder, rung)
  return M.map({
    calleropts = stripped.calleropts,
    dropped = found.dropped,
    hoisted = found.hoisted,
    kept = found.kept,
    options = stripped.options,
    place = M.place_of(spec.auth, stripped.options, rung),
    rung = rung,
  })
end


-- ---------------------------------------------------------------------
-- The allowlist, as station enforces it (design station.md 16, the
-- `allow` corpus section): the keys a generated SDK checks against its
-- own `allow.op`.
-- ---------------------------------------------------------------------

local RAW_OPS = { direct = true, graphql = true }

local function allow_entries(list)
  local out = {}
  for _, e in ipairs(list) do
    if type(e) == 'string' then
      local trimmed = upper(trim(e))
      if trimmed ~= '' then
        out[trimmed] = true
      end
    end
  end
  return out
end

-- The keys an operation is admitted by, most specific first. Raw access
-- is admitted by its own name alone.
function M.op_keys(op)
  local entity, name = getk(op, 'entity'), getk(op, 'name')
  if entity == nil and RAW_OPS[name] then
    return { name }
  end
  local keys = {}
  if entity ~= nil then
    local base = entity .. '.' .. name
    if getk(op, 'action') ~= nil then
      keys[#keys + 1] = base .. ':' .. getk(op, 'action')
    end
    keys[#keys + 1] = base
  end
  keys[#keys + 1] = name
  keys[#keys + 1] = '*'
  return keys
end

function M.allow_check(policy, op, method)
  if not M.ismap(policy) then
    return 'ok'
  end
  if op ~= nil and M.islist(getk(policy, 'op')) then
    local admitted = allow_entries(getk(policy, 'op'))
    local found = false
    for _, key in ipairs(M.op_keys(op)) do
      if admitted[upper(key)] then
        found = true
      end
    end
    if not found then
      return 'station_op_allow'
    end
  end
  if method ~= nil and M.islist(getk(policy, 'method')) and
      not allow_entries(getk(policy, 'method'))[upper(method)] then
    return 'station_method_allow'
  end
  return 'ok'
end

local function op_named(v)
  return type(v) == 'string' and v ~= '' and v ~= '_'
end

-- The operation a context names, if it names one. The generated Lua SDKs
-- name their absent entity '_'.
function M.op_of(ctx)
  local op = type(ctx) == 'table' and ctx.op or nil
  if type(op) ~= 'table' or not op_named(op.name) then
    return nil
  end
  local req = op.input == 'data' and ctx.reqdata or ctx.reqmatch
  local action = type(req) == 'table' and req['$action'] or nil
  local out = { name = op.name }
  if op_named(op.entity) then
    out.entity = op.entity
  end
  if type(action) == 'string' and action ~= '' then
    out.action = action
  end
  return out
end

function M.allow_refusal(code, plugin, op, method)
  if code == 'station_op_allow' then
    return M.make_error(code, 'operation "' .. M.op_keys(op)[1] ..
      '" denied by the allow.op policy of plugin "' .. plugin .. '"')
  end
  return M.make_error(code, 'method "' .. upper(tostring(method)) ..
    '" denied by the allow.method policy of plugin "' .. plugin .. '"')
end


-- A generated SDK carries sekreto as feature.secrets.sekreto; a checkout
-- on package.path offers it as sekreto.
local function load_sekreto()
  for _, name in ipairs({ 'feature.secrets.sekreto', 'sekreto' }) do
    local mod = require_if_present(name)
    if type(mod) == 'table' and type(mod.sekreto) == 'function' then
      return mod
    end
  end
  return nil
end

-- sekreto's plugin host adopts a spec as an instance's options, so the
-- JSON null mark and the map/list tags stay behind.
local function plainspec(value)
  if type(value) ~= 'table' then
    return value
  end
  local out = {}
  for k, v in pairs(value) do
    if v ~= M.NULL then
      out[k] = plainspec(v)
    end
  end
  return out
end

local function sekretospec(sk, provider)
  local spec = plainspec(provider)
  if type(spec) ~= 'table' then
    return spec
  end
  if type(spec.auth) == 'table' then
    spec.auth = sk.authspec(spec.auth)
  end
  return sk.spec(spec)
end

local function raised_message(raised)
  if type(raised) == 'table' and raised.message ~= nil then
    return tostring(raised.message)
  end
  return tostring(raised)
end

local SecretBroker = {}
SecretBroker.__index = SecretBroker

-- `plugins` are the sekreto plugin definitions a chain may name beyond
-- the four built-in kinds. A chain sekreto cannot build fails here.
function SecretBroker.new(providers, plugins)
  local self = setmetatable({}, SecretBroker)
  self.providers = type(providers) == 'table' and providers or {}
  -- Resident credentials construction took out, by instance and position
  -- (design station.md 3.6); resolved values by secret name (5.3).
  self.overrides = {}
  self.cache = {}
  -- Every value this broker ever held, for the exact-value scrub.
  self.held = {}

  local sk = load_sekreto()
  if sk ~= nil then
    local specs = {}
    for i, provider in ipairs(self.providers) do
      specs[i] = sekretospec(sk, provider)
    end
    local ok, built = pcall(sk.sekreto, {
      plugins = type(plugins) == 'table' and plugins or {}, providers = specs,
    })
    if not ok then
      fail('station_secret_error', raised_message(built))
    end
    self.sekreto = built
  end
  return self
end

function SecretBroker:env_only()
  return self.sekreto == nil
end

-- The provider kinds an env-only broker cannot serve, for the warning at
-- open (design station.md 2.2); none when sekreto resolves.
function SecretBroker:unsupported_kinds()
  local out = {}
  if self.sekreto ~= nil then
    return out
  end
  local seen = {}
  for _, p in ipairs(self.providers) do
    local kind = type(p) == 'table' and getk(p, 'kind') or nil
    kind = type(kind) == 'string' and kind or '?'
    if kind ~= 'env' and not seen[kind] then
      seen[kind] = true
      out[#out + 1] = kind
    end
  end
  table.sort(out, bytes_less)
  return out
end

function SecretBroker:hoist(instance, value, index)
  local held = self.overrides[instance] or {}
  held[(index or 0) + 1] = value
  self.overrides[instance] = held
  self:hold(value)
end

function SecretBroker:hoisted(instance, index)
  return (self.overrides[instance] or {})[(index or 0) + 1] ~= nil
end

-- A value the scrub keeps out of events and errors, never placed.
function SecretBroker:hold(value)
  if type(value) ~= 'string' or value == '' then
    return
  end
  for _, held in ipairs(self.held) do
    if held == value then
      return
    end
  end
  self.held[#self.held + 1] = value
end

-- Without sekreto: the chain's env stores, in order. A store of another
-- kind ends the walk as an error, so no weaker store answers in its place.
function SecretBroker:fromenv(name)
  for _, p in ipairs(self.providers) do
    local kind = type(p) == 'table' and getk(p, 'kind') or nil
    if kind ~= 'env' then
      fail('station_secret_error', 'provider kind ' ..
        (type(kind) == 'string' and ('"' .. kind .. '"') or '?') ..
        ' is unavailable: sekreto is not loaded, so solo mode is env-only (§2.2); ' ..
        'the chain stops here rather than falling through to a weaker store (§5.2)')
    end
    local prefix = getk(p, 'prefix')
    local value = os.getenv((type(prefix) == 'string' and prefix or '') .. M.envkey(name))
    if value ~= nil then
      return value
    end
  end
  return nil
end

-- Resolve the value for an instance's secret name. A miss and a store
-- that could not answer keep sekreto's distinction (design station.md
-- 5.2): station_secret_no_value, and station_secret_error with no retry
-- against a weaker store. An empty value is a hit.
--
-- A hoisted credential belongs to its one instance, a resolved value to
-- the name it was resolved for: instances sharing a secret read it once.
function SecretBroker:value(instance, name, index)
  local override = (self.overrides[instance] or {})[(index or 0) + 1]
  if override ~= nil then
    return override
  end

  local cached = self.cache[name]
  if cached ~= nil then
    return cached
  end

  if not M.validname(name) then
    fail('station_secret_error', 'invalid secret name: ' .. tostring(name))
  end

  local value
  if self.sekreto ~= nil then
    local ok, found = pcall(self.sekreto.tryget, self.sekreto, name)
    if not ok then
      fail('station_secret_error', raised_message(found))
    end
    value = found
  else
    value = self:fromenv(name)
  end
  if value == nil then
    fail('station_secret_no_value',
      'no store had "' .. name .. '" for plugin "' .. instance .. '"')
  end

  self.cache[name] = value
  self:hold(value)
  return value
end

-- Exact-value scrub, deliberately WITHOUT sekreto's four-character
-- readability floor (design station.md 7 as revised): on boundaries
-- where the promise is absolute, every held value is scrubbed whatever
-- its length. Every form is matched against the original text and the
-- union of the matches redacted, so no replacement can hide another form.
function SecretBroker:scrub(text)
  local s = tostring(text == nil and '' or text)
  local forms = {}
  for _, held in ipairs(self.held) do
    local value = tostring(held)
    if value ~= '' then
      forms[#forms + 1] = value
      forms[#forms + 1] = M.encode_query_value(value)
    end
  end
  local function reach(at)
    local stop = at
    for _, form in ipairs(forms) do
      if at + #form > stop and string.sub(s, at, at + #form - 1) == form then
        stop = at + #form
      end
    end
    return stop
  end

  local parts, i = {}, 1
  while i <= #s do
    local stop = reach(i)
    if stop == i then
      parts[#parts + 1] = string.sub(s, i, i)
      i = i + 1
    else
      local j = i + 1
      while j < stop do
        stop = math.max(stop, reach(j))
        j = j + 1
      end
      parts[#parts + 1] = '[redacted]'
      i = stop
    end
  end
  return table.concat(parts)
end

-- Drop caches so the next resolve asks the stores again (rotation
-- support, design station.md 5.3). Hoisted overrides survive.
function SecretBroker:refresh()
  self.cache = {}
  if self.sekreto ~= nil then
    self.sekreto:refresh()
  end
end

M.SecretBroker = SecretBroker


-- ---------------------------------------------------------------------
-- The library's half of the wire (station-attach.md), a port of
-- typescript/src/attach.ts, which is canonical. The decisions are pure,
-- so the corpus's `degrade`, `envelope` and `redact` sections run them as
-- they are; ProxyLink below holds the link itself, on luasocket.
-- ---------------------------------------------------------------------

local A = {}
M.attach = A

A.PROTOCOL = '1'
A.DEFAULT_URL = 'http://127.0.0.1:8299'

-- Milliseconds, as the canonical's are.
A.PROBE_TIMEOUT = 1000
A.ATTACH_WAIT = 3000
A.CALL_TIMEOUT = 5000
-- The proxy's own upstream timeout is 30s.
A.FORWARD_TIMEOUT = 35000
A.FLUSH_DELAY = 250
A.QUEUE_MAX = 1000
A.CLOSE_WAIT = 1000
A.BACKOFF_MIN = 1000
A.BACKOFF_MAX = 30000
-- The proxy holds a long-poll for 25s by default.
A.POLL_TIMEOUT = 35000

local EMPTY_STATUS = { [204] = true, [205] = true, [304] = true }
local RENEWS = { station_no_session = true, station_grant_expired = true }
local OURS_REFUSED = { station_forward_invalid = true, station_register_invalid = true }

local SHA256_K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function rrot(x, n)
  return ((x >> n) | (x << (32 - n))) & 0xffffffff
end

-- FIPS 180-4, on Lua 5.4's 64-bit integers.
local function sha256(msg)
  local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
  local padded = msg .. '\128' .. string.rep('\0', (55 - #msg) % 64) .. string.pack('>I8', #msg * 8)
  local w = {}
  for at = 1, #padded, 64 do
    for i = 0, 15 do
      w[i] = string.unpack('>I4', padded, at + i * 4)
    end
    for i = 16, 63 do
      local x, y = w[i - 15], w[i - 2]
      local s0 = rrot(x, 7) ~ rrot(x, 18) ~ (x >> 3)
      local s1 = rrot(y, 17) ~ rrot(y, 19) ~ (y >> 10)
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff
    end
    local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
    for i = 0, 63 do
      local s1 = rrot(e, 6) ~ rrot(e, 11) ~ rrot(e, 25)
      local ch = (e & f) ~ (~e & g)
      local t1 = (hh + s1 + ch + SHA256_K[i + 1] + w[i]) & 0xffffffff
      local s0 = rrot(a, 2) ~ rrot(a, 13) ~ rrot(a, 22)
      local maj = (a & b) ~ (a & c) ~ (b & c)
      hh, g, f, e, d, c, b, a = g, f, e, (d + t1) & 0xffffffff, c, b, a, (t1 + s0 + maj) & 0xffffffff
    end
    h[1], h[2], h[3], h[4] = (h[1] + a) & 0xffffffff, (h[2] + b) & 0xffffffff,
      (h[3] + c) & 0xffffffff, (h[4] + d) & 0xffffffff
    h[5], h[6], h[7], h[8] = (h[5] + e) & 0xffffffff, (h[6] + f) & 0xffffffff,
      (h[7] + g) & 0xffffffff, (h[8] + hh) & 0xffffffff
  end
  return string.pack('>I4I4I4I4I4I4I4I4', table.unpack(h))
end

local function tohex(bytes)
  return (string.gsub(bytes, '.', function(c)
    return string.format('%02x', string.byte(c))
  end))
end

local function hmac_sha256(key, msg)
  if #key > 64 then
    key = sha256(key)
  end
  key = key .. string.rep('\0', 64 - #key)
  local inner = string.gsub(key, '.', function(c) return string.char(string.byte(c) ~ 0x36) end)
  local outer = string.gsub(key, '.', function(c) return string.char(string.byte(c) ~ 0x5c) end)
  return sha256(outer .. sha256(inner .. msg))
end

local BASE64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function base64(bytes)
  local out = {}
  for i = 1, #bytes, 3 do
    local a, b, c = string.byte(bytes, i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    local quad = {}
    for k = 1, 4 do
      local at = ((n >> (6 * (4 - k))) & 63) + 1
      quad[k] = string.sub(BASE64, at, at)
    end
    if b == nil then
      quad[3], quad[4] = '=', '='
    elseif c == nil then
      quad[4] = '='
    end
    out[#out + 1] = table.concat(quad)
  end
  return table.concat(out)
end

-- A Basic credential's one value: the Base64 of the first, a colon and the second.
local function basic_composite(first, second)
  return base64(first .. ':' .. second)
end

-- Well-formed UTF-8 as text, else nil: Lua 5.4's strict decoder refuses
-- surrogates and code points past U+10FFFF, and takes noncharacters.
function A.text_of(bytes)
  if type(bytes) ~= 'string' or utf8.len(bytes) == nil then
    return nil
  end
  return bytes
end

-- What goes on the wire as JSON, as JSON.stringify writes it: a function
-- is left out of an object and is null in a list, a number that is not
-- finite is null, and a string is the UTF-8 it holds.
local function wire_json(v)
  local t = type(v)
  if v == nil or v == M.NULL then
    return 'null'
  elseif t == 'boolean' then
    return v and 'true' or 'false'
  elseif t == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then
      return 'null'
    end
    return serialize_number(v)
  elseif t == 'string' then
    return '"' .. escape_string(v) .. '"'
  elseif t ~= 'table' then
    return 'null'
  end
  local parts = {}
  if M.islist(v) then
    for i = 1, #v do
      parts[i] = type(v[i]) == 'function' and 'null' or wire_json(v[i])
    end
    return '[' .. table.concat(parts, ',') .. ']'
  end
  for _, k in ipairs(sortedkeys(v)) do
    local item = v[k]
    if type(item) ~= 'function' then
      parts[#parts + 1] = '"' .. escape_string(k) .. '":' .. wire_json(item)
    end
  end
  return '{' .. table.concat(parts, ',') .. '}'
end
A.wire_json = wire_json

local function digits(v)
  if math.type(v) == 'integer' then
    return v >= 0
  end
  return type(v) == 'string' and string.match(v, '^[0-9]+$') ~= nil
end

-- Compares every byte, so the time taken says nothing of where two differ.
local function same(a, b)
  if #a ~= #b then
    return false
  end
  local diff = 0
  for i = 1, #a do
    diff = diff | (string.byte(a, i) ~ string.byte(b, i))
  end
  return 0 == diff
end

function A.proof(token, nonce)
  return tohex(hmac_sha256(tostring(token), tostring(nonce)))
end

function A.token_path()
  return (os.getenv('HOME') or '') .. '/.voxgig/station/token'
end

function A.read_token()
  local file = io.open(A.token_path(), 'rb')
  if file == nil then
    return nil
  end
  local bytes = file:read('a')
  file:close()
  if A.text_of(bytes) == nil then
    return nil
  end
  bytes = string.gsub(string.gsub(bytes, '^[ \t-\r%z]+', ''), '[ \t-\r%z]+$', '')
  return '' ~= bytes and bytes or nil
end

-- Lua reads no folder and a rockspec is named by its version, so the
-- application is named by its main script's file name.
function A.app_name(main)
  if main == nil then
    main = type(arg) == 'table' and arg[0] or ''
  end
  local base = string.gsub(tostring(main), '/+$', '')
  return (string.match(base, '([^/]*)$'))
end

-- Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
function A.discover(proxy, env)
  if 'auto' ~= proxy and 'require' ~= proxy then
    return proxy
  end
  return (type(env) == 'string' and '' ~= env) and env or A.DEFAULT_URL
end

-- The parts of an http(s) URL a connection needs, or nil.
function A.http_base(url)
  if type(url) ~= 'string' or string.find(url, '[ \t-\r]') then
    return nil
  end
  local scheme, rest = string.match(url, '^([A-Za-z][A-Za-z0-9+.-]*)://(.*)$')
  scheme = scheme and lower(scheme)
  if 'http' ~= scheme and 'https' ~= scheme then
    return nil
  end
  local stop = string.find(rest, '[/?#]') or #rest + 1
  local authority, tail = string.sub(rest, 1, stop - 1), string.sub(rest, stop)
  local userinfo, hostport = string.match(authority, '^([^@]*)@(.*)$')
  if userinfo ~= nil and string.find(hostport, '@', 1, true) then
    return nil
  end
  hostport = hostport or authority
  local host, portpart = string.match(hostport, '^(%[[%x:.]+%])(.*)$')
  if host == nil then
    host, portpart = string.match(hostport, '^([^:%[%]@]+)(.*)$')
  end
  if host == nil then
    return nil
  end
  local port = nil
  if '' ~= portpart then
    port = string.match(portpart, '^:([0-9]*)$')
    if port == nil then
      return nil
    end
  end
  local default = 'https' == scheme and 443 or 80
  local number = (port == nil or '' == port) and default or tonumber(port)
  if number > 65535 then
    return nil
  end
  local path = string.gsub(string.match(tail, '^[^?#]*'), '/+$', '')
  return {
    scheme = scheme,
    hostname = (string.gsub(host, '^%[(.*)%]$', '%1')),
    port = math.tointeger(number),
    default = number == default,
    path = path,
  }
end

-- station-attach.md 1: where the link starts, before any probe answers.
function A.opening(proxy, env, token)
  if 'off' == proxy then
    return M.map({ link = 'off' })
  end
  local url = A.discover(proxy, env)
  if A.http_base(url) == nil then
    return M.map({
      link = 'solo',
      url = url,
      cause = 'not found: "' .. (url == nil and '' or tostring(url)) .. '" is not an http(s) URL',
    })
  end
  if token then
    return M.map({ link = 'probing', url = url })
  end
  return M.map({ link = 'solo', url = url, cause = 'not found' })
end

-- Design 8.1: every call names the protocol, and all but the probe carry the token.
function A.wire_headers(token, path, headers)
  local out = M.map(shallowcopy(headers))
  out['station-protocol'] = A.PROTOCOL
  if 1 ~= string.find(path, '/v1/health', 1, true) then
    out.authorization = 'Bearer ' .. (token == nil and '' or tostring(token))
  end
  return out
end

-- station-attach.md 1: the probe carries a nonce for the proof, and no token.
function A.probe_request(token, nonce)
  local path = '/v1/health?nonce=' .. tostring(nonce)
  return M.map({ method = 'GET', path = path, headers = A.wire_headers(token, path, {}) })
end

-- station-attach.md 2: the long-poll on an instance's policy, from the
-- version its binding was made at.
function A.policy_path(instance, version)
  return '/v1/policy/' .. M.encode_query_value(tostring(instance)) .. '?version=' .. tostring(version)
end

function A.wire_error(body)
  if type(body) ~= 'string' then
    return nil
  end
  local ok, parsed = pcall(json_parse, as_text(body))
  local failure = ok and M.ismap(parsed) and parsed.error or nil
  if not M.ismap(failure) or type(failure.code) ~= 'string' then
    return nil
  end
  local message = failure.message
  return { code = failure.code, message = type(message) == 'string' and message or '' }
end

-- station-attach.md 1: the link after the probe's answer, or after none.
function A.verdict(token, nonce, health)
  if type(health) ~= 'table' then
    return M.map({ link = 'solo', cause = 'not found' })
  end
  local status = health.status
  if digits(status) and (401 == tonumber(status) or 403 == tonumber(status)) then
    return M.map({ link = 'solo', cause = 'auth failed' })
  end
  local failure = A.wire_error(health.body)
  if failure ~= nil and 'station_protocol' == failure.code then
    return M.map({ link = 'solo', cause = 'protocol ' .. A.PROTOCOL .. ' not accepted' })
  end
  local got = type(health.proof) == 'string' and health.proof or ''
  if string.match(got, '^[0-9a-f]+$') == nil or 64 ~= #got
      or not same(got, A.proof(token, nonce)) then
    return M.map({ link = 'solo', cause = 'proof-of-token failed' })
  end
  return M.map({ link = 'attached' })
end

-- R2 and `require` never send around the proxy.
function A.strict(proxy, rung)
  return 'require' == proxy or 'R2' == rung
end

-- station-attach.md 1 and 4: how one operation goes, by the link's state.
function A.route(proxy, link, rung, live)
  if 'attached' == link then
    return M.map({ ['then'] = live and 'forward' or 'direct' })
  end
  if 'require' ~= proxy and not (live and 'R2' == rung) then
    return M.map({ ['then'] = 'direct' })
  end
  if 'probing' == link then
    return M.map({ ['then'] = 'wait' })
  end
  return M.map({ raise = 'station_no_proxy' })
end

-- station-attach.md 7: an operation the envelope cannot carry.
function A.aside(proxy, rung)
  if A.strict(proxy, rung) then
    return M.map({ raise = 'station_no_proxy' })
  end
  return M.map({ ['then'] = 'direct', warn = true })
end

-- station-attach.md 5 and 6: what is left to do after a forward that did
-- not answer. The outcome is {refused = code} or {lost = {delivered = bool}}.
function A.after(proxy, rung, attempt, outcome)
  local strictly = A.strict(proxy, rung)
  local lost = outcome.lost
  if lost ~= nil then
    if strictly then
      return M.map({ detach = true, raise = 'station_no_proxy' })
    end
    local delivered = type(lost) == 'table' and true == lost.delivered
    return M.map({ detach = true, ['then'] = delivered and 'transport' or 'direct' })
  end

  local code = type(outcome.refused) == 'string' and outcome.refused or ''
  if 0 == attempt and RENEWS[code] then
    return M.map({ ['then'] = 'renew' })
  end
  if 'station_upstream' == code then
    return M.map({ ['then'] = 'transport' })
  end
  if M.known_code(code) then
    return M.map({ raise = code })
  end
  if OURS_REFUSED[code] then
    return M.map({ raise = 'station_protocol' })
  end
  if strictly then
    return M.map({ detach = true, raise = 'station_no_proxy' })
  end
  return M.map({ detach = true, ['then'] = 'direct' })
end

-- station-attach.md 6: under auto, a link that never attached is not probed again.
function A.reprobes(proxy, ever)
  return true == ever or 'require' == proxy
end

function A.next_backoff(wait)
  return math.min(wait * 2, A.BACKOFF_MAX)
end

-- station-attach.md 2: does the binding say the proxy carries this?
function A.carried(carries, what)
  if type(carries) ~= 'table' then
    return false
  end
  for _, c in ipairs(carries) do
    if c == what then
      return true
    end
  end
  return false
end

-- The proxy reads the names case-insensitively; one spelling and order
-- keeps ports alike.
function A.redact_names(names)
  local seen, out = {}, M.list({})
  for _, n in ipairs(type(names) == 'table' and names or {}) do
    local name = lower(tostring(n))
    if not seen[name] then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  table.sort(out, bytes_less)
  return out
end

-- station-attach.md 4 and 7: an attached operation's headers, and what
-- Station-Redact and Station-Credential carry.
function A.placed(rung, url, headers, placeholder, value, carries)
  headers = type(headers) == 'table' and headers or {}
  local urls = A.carried(carries, 'url')

  if 'R1' == rung then
    local sent, out = M.substitute(url, headers, placeholder, value)
    local query = sent ~= url
    if query and not urls then
      return M.map({ gap = 'url' })
    end
    local changed = {}
    for _, name in ipairs(sortedkeys(out)) do
      if out[name] ~= headers[name] then
        changed[#changed + 1] = name
      end
    end
    local placed = M.map({ headers = M.map(out), redact = A.redact_names(changed) })
    if query then
      placed.credential = value
    end
    return placed
  end
  if 'R2' == rung and not urls and (M.substitute(url, nil, placeholder, '\0')) ~= url then
    return M.map({ gap = 'url' })
  end
  return M.map({ headers = M.map(shallowcopy(headers)), redact = M.list({}) })
end

-- The bytes the SDK's transport sends: a JSON string when they are UTF-8,
-- a byte order mark kept, else only base64.
function A.envelope_body(body, bytes_carried)
  if body == nil or body == M.NULL then
    return ''
  end
  local t = type(body)
  if 'table' == t or 'function' == t or 'userdata' == t or 'thread' == t then
    return nil
  end
  local bytes = value_text(body)
  if A.text_of(bytes) ~= nil then
    return bytes
  end
  return bytes_carried and M.map({ base64 = base64(bytes) }) or nil
end

A.header_text = value_text

-- The proxy's client negotiates compression itself and hands back plain bytes.
function A.envelope_headers(headers)
  local out = M.map({})
  for _, name in ipairs(sortedkeys(headers)) do
    local value = headers[name]
    if value ~= nil and value ~= M.NULL and 'accept-encoding' ~= lower(name) then
      -- An empty table without a tag is an empty list here.
      if M.islist(value) or type(value) == 'table' and next(value) == nil and not jsontype(value) then
        local list = M.list({})
        for i, v in ipairs(value) do
          list[i] = A.header_text(v)
        end
        out[name] = list
      else
        out[name] = A.header_text(value)
      end
    end
  end
  return out
end

-- station-attach.md 4: protocol 1's envelope, or nil for a body it cannot carry.
function A.envelope_of(url, method, headers, body, carries)
  local sent = A.envelope_body(body, A.carried(carries, 'body'))
  if sent == nil then
    return nil
  end
  return M.map({
    url = url,
    method = upper((method == nil or '' == method or method == M.NULL) and 'GET'
      or tostring(method)),
    headers = A.envelope_headers(type(headers) == 'table' and headers or {}),
    body = sent,
  })
end

-- station-attach.md 4: the headers one POST /v1/forward adds.
function A.forward_headers(session, instance, corr, grant, redact, credential)
  local headers = M.map({
    ['station-session'] = session,
    ['station-plugin'] = instance,
    ['content-type'] = 'application/json',
  })
  if type(corr) == 'string' and '' ~= corr then
    headers['station-corr'] = corr
  end
  if grant ~= nil and grant ~= M.NULL then
    headers['station-grant'] = grant
  end
  local names = A.redact_names(redact)
  if #names > 0 then
    headers['station-redact'] = table.concat(names, ', ')
  end
  if credential ~= nil and credential ~= M.NULL then
    headers['station-credential'] = M.encode_query_value(tostring(credential))
  end
  return headers
end

-- The first value under a name, read case-insensitively from flattened pairs.
function A.header(raw, name)
  for i = 1, #raw - 1, 2 do
    if lower(raw[i]) == name then
      return raw[i + 1]
    end
  end
  return nil
end

-- station-attach.md 4 and 5: a forward's answer, from its flattened header pairs.
function A.answer_of(raw, body)
  local status_text = A.header(raw, 'station-status')
  if status_text == nil then
    local failure = A.wire_error(body)
    if failure == nil then
      return M.map({ lost = M.map({ delivered = true }) })
    end
    return M.map({ refused = failure.code, message = failure.message })
  end

  local status = digits(status_text) and tonumber(status_text) or 0
  if status < 200 or status > 599 then
    return M.map({
      refused = 'station_upstream',
      message = 'upstream status ' .. tostring(status_text) .. ' cannot be carried',
    })
  end

  local headers = M.list({})
  for i = 1, #raw - 1, 2 do
    local name = lower(raw[i])
    if 1 == string.find(name, 'station-up-', 1, true) then
      headers[#headers + 1] = M.list({ string.sub(name, 12), raw[i + 1] })
    end
  end
  return M.map({
    response = M.map({
      status = math.tointeger(status),
      headers = headers,
      empty = EMPTY_STATUS[status] == true,
    }),
  })
end


-- ---------------------------------------------------------------------
-- The link to the local proxy, a port of ProxyLink in
-- typescript/src/attach.ts. Lua runs one thread, so every exchange is a
-- non-blocking luasocket connection moved on by the calls into this
-- link: a probe, a registration or a batch of events advances whenever
-- the application next reaches it, and a wait pumps until its answer or
-- its bound. luasocket is the one dependency attaching takes (design
-- station.md 2.2, tier B), and the lua SDK's own fetcher already takes it.
-- ---------------------------------------------------------------------

local function wire_socket()
  if socket_ok and type(socket) == 'table' and type(socket.tcp) == 'function'
      and type(socket.select) == 'function' and type(socket.gettime) == 'function' then
    return socket
  end
  return nil
end

-- Without luasocket nothing is ever in flight, so a coarse clock serves.
local function mono()
  local sock = wire_socket()
  if sock == nil then
    return os.time() * 1000
  end
  return sock.gettime() * 1000
end

-- Refused before a byte left the process, so a direct send cannot repeat it.
local UNDELIVERED = {
  ECONNREFUSED = true, EHOSTUNREACH = true, ENETUNREACH = true, EADDRNOTAVAIL = true,
}

-- luasocket's words for the errors Node names by code.
local SOCKET_ERRORS = {
  ['connection refused'] = 'ECONNREFUSED',
  ['Network is unreachable'] = 'ENETUNREACH',
  ['No route to host'] = 'EHOSTUNREACH',
  ['Cannot assign requested address'] = 'EADDRNOTAVAIL',
  ['Address family not supported by protocol'] = 'EAFNOSUPPORT',
  ['closed'] = 'ECONNRESET',
  ['Broken pipe'] = 'EPIPE',
}

local function socket_error(message)
  if 'timeout' == message then
    return { kind = 'timeout' }
  end
  return { kind = 'errno', name = SOCKET_ERRORS[message] or '', message = tostring(message) }
end

local function undelivered(err)
  return 'dns' == err.kind or ('errno' == err.kind and UNDELIVERED[err.name] == true)
end

-- Node's code for a socket error where there is one, as the canonical gives.
local function describe(err)
  local kind = err.kind
  if 'timeout' == kind then
    return 'timed out'
  elseif 'cut' == kind then
    return 'answer cut short'
  elseif 'dns' == kind then
    return 'ENOTFOUND'
  elseif 'errno' == kind and '' ~= err.name then
    return err.name
  end
  return tostring(err.message)
end

local function header_field(text)
  local out = text == nil and '' or tostring(text)
  if string.find(out, '[\r\n%z]') then
    error('a header holds a line break', 0)
  end
  return out
end

local function http_request(base, method, path, headers, body)
  local host = base.hostname
  if string.find(host, ':', 1, true) then
    host = '[' .. host .. ']'
  end
  if not base.default then
    host = host .. ':' .. base.port
  end
  local lines = { method .. ' ' .. base.path .. path .. ' HTTP/1.1', 'host: ' .. host }
  for _, name in ipairs(sortedkeys(headers)) do
    lines[#lines + 1] = header_field(name) .. ': ' .. header_field(headers[name])
  end
  if body ~= nil then
    lines[#lines + 1] = 'content-length: ' .. #body
  end
  lines[#lines + 1] = 'connection: close'
  return table.concat(lines, '\r\n') .. '\r\n\r\n' .. (body or '')
end

-- One HTTP/1.1 call to the proxy, on a connection of its own, read whole.
-- The proxy is reached directly, whatever the environment's proxy
-- settings, and its redirects are its answers.
local Exchange = {}
Exchange.__index = Exchange

local HEAD_MAX = 65536
local READ_MAX = 65536

function Exchange.new(a)
  local self = setmetatable({
    method = a.method,
    relay = a.relay,
    idle = a.timeout,
    deadline = a.now + a.timeout,
    seen = a.now,
    state = 'connect',
    buf = '',
    parts = {},
    status = 0,
    pairs = {},
    headed = false,
    framing = 'close',
    phase = 'size',
    left = 0,
    eof = false,
    done = false,
  }, Exchange)

  local ok, out = pcall(http_request, a.base, a.method, a.path, a.headers, a.body)
  if not ok then
    return self:_fail({ kind = 'broken', message = 'a header holds a line break' })
  end
  self.out = out

  -- A name is looked up once, before the connection, with no bound:
  -- luasocket's lookup blocks, and Lua has no thread to move it to.
  local found, lookup = wire_socket().dns.getaddrinfo(a.base.hostname)
  if type(found) ~= 'table' or found[1] == nil then
    return self:_fail({ kind = 'dns', message = tostring(lookup) })
  end
  self.found = found
  self.tried = 0
  self.port = a.base.port
  self.sent = 0
  return self:_next()
end

-- The name's next address, once the last could not be reached.
function Exchange:_next(err)
  while self.tried < #self.found do
    self.tried = self.tried + 1
    local one = self.found[self.tried]
    local sock = wire_socket()
    local made, failed
    if 'inet6' == one.family then
      made, failed = sock.tcp6()
    else
      made, failed = sock.tcp()
    end
    if made ~= nil then
      made:settimeout(0)
      self.sock = made
      self.addr = one.addr
      return self
    end
    err = socket_error(failed)
  end
  return self:_fail(err)
end

function Exchange:want()
  if self.done then
    return nil
  end
  return 'read' == self.state and 'r' or 'w'
end

-- A relayed body outlives the deadline, so each read has a bound instead.
function Exchange:due()
  return self.deadline or (self.seen + self.idle)
end

function Exchange:step(now)
  if self.done then
    return
  end

  if 'connect' == self.state then
    local ok, err = self.sock:connect(self.addr, self.port)
    if ok ~= nil or 'already connected' == err then
      self.state = 'write'
    elseif 'timeout' == err or 'Operation already in progress' == err then
      return self:_expire(now)
    else
      self.sock:close()
      self.sock = nil
      self:_next(socket_error(err))
      if self.done then
        return
      end
      return self:step(now)
    end
  end

  if 'write' == self.state then
    while self.sent < #self.out do
      local last, err, partial = self.sock:send(self.out, self.sent + 1)
      if last ~= nil then
        self.sent = last
      elseif 'timeout' == err then
        self.sent = partial or self.sent
        return self:_expire(now)
      else
        return self:_fail(socket_error(err))
      end
    end
    self.state = 'read'
    self.seen = now
  end

  while true do
    local chunk, err, partial = self.sock:receive(READ_MAX)
    local got = chunk or partial
    if got ~= nil and '' ~= got then
      self.buf = self.buf .. got
      self.seen = now
    end
    if chunk == nil then
      if 'closed' == err then
        self.eof = true
      elseif 'timeout' ~= err then
        return self:_fail(socket_error(err))
      end
      break
    end
  end

  if not self.headed then
    if not self:_head() then
      return self:_expire(now)
    end
    self:_frame()
  end
  if not self.done then
    self:_body()
  end
  if not self.done then
    return self:_expire(now)
  end
end

function Exchange:abandon()
  if not self.done then
    self:_fail({ kind = 'cut' })
  end
end

function Exchange:body()
  return table.concat(self.parts)
end

function Exchange:_expire(now)
  if not self.done and now >= self:due() then
    return self:_fail({ kind = 'timeout' })
  end
end

function Exchange:_fail(err)
  self.error = err
  return self:_finish()
end

function Exchange:_finish()
  self.done = true
  local sock = self.sock
  self.sock = nil
  if sock ~= nil then
    sock:close()
  end
  return self
end

-- 1xx answers are passed over; a head that never ends is cut short.
function Exchange:_head()
  while true do
    local at = string.find(self.buf, '\r\n\r\n', 1, true)
    if at == nil then
      if #self.buf > HEAD_MAX then
        self:_fail({ kind = 'broken', message = 'answer head too long' })
      elseif self.eof then
        self:_fail({ kind = 'cut' })
      end
      return false
    end
    local head = string.sub(self.buf, 1, at - 1)
    self.buf = string.sub(self.buf, at + 4)
    local first, rest = string.match(head, '^([^\r]*)(.*)$')
    local status = string.match(first, '^HTTP/[0-9]%.[0-9] ([0-9][0-9][0-9])')
    if status == nil then
      self:_fail({ kind = 'broken', message = 'not an HTTP answer' })
      return false
    end
    local pairs_ = {}
    for line in string.gmatch(rest, '\r\n([^\r]*)') do
      local name, value = string.match(line, '^([^:]*):(.*)$')
      name = name and trim(name)
      if name == nil or '' == name then
        self:_fail({ kind = 'broken', message = 'a malformed header' })
        return false
      end
      pairs_[#pairs_ + 1] = name
      pairs_[#pairs_ + 1] = trim(value)
    end
    self.status = tonumber(status)
    self.pairs = pairs_
    if self.status < 100 or self.status > 199 then
      self.headed = true
      return true
    end
  end
end

-- Refused as Node's parser refuses them: the canonical reads no other framing.
function Exchange:_frame()
  local raw = self.pairs
  local coding = A.header(raw, 'transfer-encoding')
  local lengths = {}
  for i = 1, #raw - 1, 2 do
    if 'content-length' == lower(raw[i]) then
      lengths[#lengths + 1] = raw[i + 1]
    end
  end
  local length = lengths[1]
  if #lengths > 1 then
    return self:_fail({ kind = 'broken', message = 'a repeated content-length' })
  end
  if coding ~= nil and length ~= nil then
    return self:_fail({ kind = 'broken', message = 'a content-length beside a transfer-encoding' })
  end
  if self.relay and A.header(raw, 'station-status') ~= nil then
    self.deadline = nil
  end

  if 'HEAD' == self.method or 204 == self.status or 304 == self.status then
    return self:_finish()
  end
  if coding ~= nil then
    local last = string.match(lower(coding), '([^,]*)$')
    if 'chunked' == trim(last) then
      self.framing = 'chunked'
      return
    end
  end
  if length ~= nil then
    if string.match(length, '^[0-9]+$') == nil then
      return self:_fail({ kind = 'broken', message = 'a malformed content-length' })
    end
    self.framing = 'length'
    self.left = tonumber(length)
    if 0 == self.left then
      return self:_finish()
    end
  end
end

function Exchange:_body()
  if 'chunked' == self.framing then
    return self:_chunks()
  end
  if 'length' == self.framing then
    self:_take()
    if self.left <= 0 then
      return self:_finish()
    end
    if self.eof then
      return self:_fail({ kind = 'cut' })
    end
    return
  end
  self.parts[#self.parts + 1] = self.buf
  self.buf = ''
  if self.eof then
    return self:_finish()
  end
end

function Exchange:_chunks()
  while true do
    if 'data' == self.phase then
      if '' == self.buf then
        if self.eof then
          return self:_fail({ kind = 'cut' })
        end
        return
      end
      self:_take()
      if self.left <= 0 then
        self.phase = 'crlf'
      end
    else
      local line = self:_line()
      if line == nil then
        return
      end
      if 'crlf' == self.phase then
        self.phase = 'size'
      elseif 'trailer' == self.phase then
        if '' == line then
          return self:_finish()
        end
      else
        local size = trim(string.match(line, '^([^;]*)'))
        local digits_ = string.gsub(size, '^0+', '')
        if string.match(size, '^%x+$') == nil or #digits_ > 15 then
          return self:_fail({ kind = 'broken', message = 'a malformed chunk size' })
        end
        self.left = tonumber('' == digits_ and '0' or digits_, 16)
        self.phase = self.left > 0 and 'data' or 'trailer'
      end
    end
  end
end

function Exchange:_take()
  local n = math.min(#self.buf, self.left)
  self.parts[#self.parts + 1] = string.sub(self.buf, 1, n)
  self.buf = string.sub(self.buf, n + 1)
  self.left = self.left - n
end

function Exchange:_line()
  local at = string.find(self.buf, '\r\n', 1, true)
  if at ~= nil then
    local line = string.sub(self.buf, 1, at - 1)
    self.buf = string.sub(self.buf, at + 2)
    return line
  end
  if #self.buf > HEAD_MAX then
    self:_fail({ kind = 'broken', message = 'answer line too long' })
  elseif self.eof then
    self:_fail({ kind = 'cut' })
  end
  return nil
end


-- Linux names the reading process /proc/self; elsewhere the pid is unknown.
local function process_id()
  local file = io.open('/proc/self/stat', 'r')
  if file == nil then
    return 0
  end
  local line = file:read('l')
  file:close()
  return math.tointeger(tonumber(string.match(line or '', '^(%d+)')) or 0)
end

local function absent(require_proxy, cause)
  if not require_proxy then
    return 'proxy absent (' .. cause .. '); running solo'
  end
  return 'proxy not attached (' .. cause .. '); every operation fails station_no_proxy until it is'
end

local ProxyLink = {}
ProxyLink.__index = ProxyLink
M.ProxyLink = ProxyLink
ProxyLink.Exchange = Exchange

local function nonce()
  local file = io.open('/dev/urandom', 'rb')
  if file == nil then
    return nil
  end
  local bytes = file:read(32)
  file:close()
  if bytes == nil or 32 ~= #bytes then
    return nil
  end
  return tohex(bytes)
end

-- dkjson, which the SDK's own fetcher decodes with, else station's parser.
local function parse_json(text)
  local has, dkjson = pcall(require, 'dkjson')
  if has and type(dkjson) == 'table' and type(dkjson.decode) == 'function' then
    local value, at, err = dkjson.decode(text)
    if err ~= nil or (at ~= nil and string.find(text, '[^ \t-\r]', at)) then
      error(tostring(err or 'trailing text'), 0)
    end
    return value
  end
  return json_parse(text)
end

local function textual_field(v)
  return type(v) == 'string'
end

local function binding_of(raw)
  local fields = M.ismap(raw) and raw or {}
  local number = function(v)
    return type(v) == 'number' and v or nil
  end
  return {
    state = textual_field(fields.state) and fields.state or '',
    resolve = textual_field(fields.resolve) and fields.resolve or 'library',
    ttlSeconds = number(fields.ttlSeconds),
    grantTtlSeconds = number(fields.grantTtlSeconds),
    grant = textual_field(fields.grant) and fields.grant or nil,
    carries = fields.carries,
    version = number(fields.version),
  }
end

local function header_map(pairs_)
  local out = {}
  for _, pair in ipairs(pairs_) do
    local name, value = pair[1], pair[2]
    out[name] = out[name] ~= nil and (out[name] .. ', ' .. value) or value
  end
  return out
end

-- RFC 1951 constants: the base and extra bits of each length and distance code.
local LEN_BASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
  35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEN_EXTRA = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
  3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DIST_BASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
  257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DIST_EXTRA = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
  7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }
local LENGTH_ORDER = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

-- Code lengths, indexed from 0, to the counts per length and the symbols in code order.
local function canonical(lengths, n)
  local count, next_at, symbol = {}, {}, {}
  for len = 0, 15 do
    count[len] = 0
  end
  for s = 0, n - 1 do
    count[lengths[s]] = count[lengths[s]] + 1
  end
  next_at[1] = 0
  for len = 1, 14 do
    next_at[len + 1] = next_at[len] + count[len]
  end
  for s = 0, n - 1 do
    local len = lengths[s]
    if len > 0 then
      symbol[next_at[len]] = s
      next_at[len] = next_at[len] + 1
    end
  end
  return { count = count, symbol = symbol }
end

local FIXED_LITERALS, FIXED_DISTANCES
do
  local lengths = {}
  for s = 0, 287 do
    lengths[s] = (s < 144 or s >= 280) and 8 or (s < 256 and 9 or 7)
  end
  FIXED_LITERALS = canonical(lengths, 288)
  local distances = {}
  for s = 0, 29 do
    distances[s] = 5
  end
  FIXED_DISTANCES = canonical(distances, 30)
end

-- Raw deflate data from `pos`, as the SDK's fetcher inflates a body: the
-- same errors, read a bit at a time.
local function inflate(data, pos)
  local size = #data
  local held, nheld = 0, 0
  local out, n = {}, 0

  local function take(k)
    while nheld < k do
      if pos > size then
        error('inflate: the data ends early', 0)
      end
      held = held | (string.byte(data, pos) << nheld)
      pos = pos + 1
      nheld = nheld + 8
    end
    local v = held & ((1 << k) - 1)
    held = held >> k
    nheld = nheld - k
    return v
  end

  local function decode(code)
    local bits, first, index = 0, 0, 0
    for len = 1, 15 do
      bits = bits | take(1)
      local count = code.count[len]
      if bits - first < count then
        return code.symbol[index + bits - first]
      end
      index = index + count
      first = (first + count) << 1
      bits = bits << 1
    end
    error('inflate: an invalid code', 0)
  end

  local function block(literals, distances)
    while true do
      local s = decode(literals)
      if s < 256 then
        n = n + 1
        out[n] = s
      elseif s == 256 then
        return
      else
        s = s - 256
        if s > 29 then
          error('inflate: an invalid length', 0)
        end
        local len = LEN_BASE[s] + take(LEN_EXTRA[s])
        local d = decode(distances) + 1
        if d > 30 then
          error('inflate: an invalid distance', 0)
        end
        local back = DIST_BASE[d] + take(DIST_EXTRA[d])
        if back > n then
          error('inflate: a distance too far back', 0)
        end
        for _ = 1, len do
          n = n + 1
          out[n] = out[n - back]
        end
      end
    end
  end

  local function stored()
    held, nheld = 0, 0
    if pos + 3 > size then
      error('inflate: the data ends early', 0)
    end
    local a, b, c, d = string.byte(data, pos, pos + 3)
    local len = a | (b << 8)
    if len ~= (~(c | (d << 8)) & 0xffff) then
      error('inflate: a stored block length is corrupt', 0)
    end
    pos = pos + 4
    if pos + len - 1 > size then
      error('inflate: the data ends early', 0)
    end
    for i = pos, pos + len - 1 do
      n = n + 1
      out[n] = string.byte(data, i)
    end
    pos = pos + len
  end

  local function dynamic()
    local nlit = take(5) + 257
    local ndist = take(5) + 1
    local ncode = take(4) + 4
    if nlit > 286 or ndist > 30 then
      error('inflate: too many codes', 0)
    end
    local lengths = {}
    for i = 0, 18 do
      lengths[i] = 0
    end
    for i = 1, ncode do
      lengths[LENGTH_ORDER[i]] = take(3)
    end
    local lencode = canonical(lengths, 19)
    local all, at = {}, 0
    while at < nlit + ndist do
      local s = decode(lencode)
      if s < 16 then
        all[at] = s
        at = at + 1
      else
        local len, times = 0, 0
        if s == 16 then
          if at == 0 then
            error('inflate: a repeat with nothing before it', 0)
          end
          len = all[at - 1]
          times = 3 + take(2)
        elseif s == 17 then
          times = 3 + take(3)
        else
          times = 11 + take(7)
        end
        if at + times > nlit + ndist then
          error('inflate: too many lengths', 0)
        end
        for _ = 1, times do
          all[at] = len
          at = at + 1
        end
      end
    end
    if all[256] == 0 then
      error('inflate: no end-of-block code', 0)
    end
    local literals, distances = {}, {}
    for i = 0, nlit - 1 do
      literals[i] = all[i]
    end
    for i = 0, ndist - 1 do
      distances[i] = all[nlit + i]
    end
    block(canonical(literals, nlit), canonical(distances, ndist))
  end

  repeat
    local last = take(1)
    local kind = take(2)
    if kind == 0 then
      stored()
    elseif kind == 1 then
      block(FIXED_LITERALS, FIXED_DISTANCES)
    elseif kind == 2 then
      dynamic()
    else
      error('inflate: an invalid block type', 0)
    end
  until last == 1

  local parts = {}
  for i = 1, n, 4096 do
    parts[#parts + 1] = string.char(table.unpack(out, i, math.min(i + 4095, n)))
  end
  return table.concat(parts)
end

-- gzip's header skipped, or deflate in zlib's wrapper or none, as the SDK's
-- fetcher reads each.
local function decoded(body, encoding)
  if encoding == 'gzip' or encoding == 'x-gzip' then
    local id1, id2, method, flags = string.byte(body, 1, 4)
    if id1 ~= 0x1f or id2 ~= 0x8b or method ~= 8 or flags == nil then
      error('not gzip data', 0)
    end
    local at = 11
    if flags & 4 ~= 0 then
      local lo, hi = string.byte(body, at, at + 1)
      at = at + 2 + (lo | ((hi or 0) << 8))
    end
    for _, flag in ipairs({ 8, 16 }) do
      if flags & flag ~= 0 then
        at = (string.find(body, '\0', at, true) or #body) + 1
      end
    end
    if flags & 2 ~= 0 then
      at = at + 2
    end
    return inflate(body, at)
  end
  local cmf, flg = string.byte(body, 1, 2)
  if cmf ~= nil and flg ~= nil and cmf & 0x0f == 8 and ((cmf << 8) | flg) % 31 == 0 then
    return inflate(body, 3)
  end
  return inflate(body, 1)
end

-- The answer as the SDK's own fetcher shapes one: read whole and decoded
-- by its Content-Encoding, or, for a call that reads a stream, as an ltn12
-- source over what was read. A body that does not decode is the error that
-- fetcher gives.
local function fetched(status, headers, raw, stream)
  local text = status >= 400 and 'Error' or 'OK'
  if stream then
    local pending = raw
    return {
      status = status,
      statusText = text,
      headers = headers,
      stream = function()
        local chunk = pending
        pending = nil
        if chunk == '' then
          return nil
        end
        return chunk
      end,
      cancel = function()
        pending = nil
      end,
      json = function() return nil end,
    }
  end
  local body = raw
  local encoding = trim(lower(tostring(headers['content-encoding'] or '')))
  if body ~= '' and (encoding == 'gzip' or encoding == 'x-gzip' or encoding == 'deflate') then
    local ok, plain = pcall(decoded, body, encoding)
    if not ok then
      return nil, 'response body is not valid ' .. encoding .. ' data: ' .. tostring(plain)
    end
    body = plain
  end
  local parsed, unreadable = nil, false
  if string.find(body, '[^ \t-\r]') then
    local ok, value = pcall(parse_json, body)
    if ok then
      parsed = value
    else
      unreadable = true
    end
  end
  return {
    status = status,
    statusText = text,
    headers = headers,
    json = function() return parsed end,
    body = body,
    unreadable = unreadable,
  }
end

local function unanswered(err)
  return { lost = { delivered = not undelivered(err) }, message = describe(err) }
end

function ProxyLink.new(proxy, warn, app)
  local self = setmetatable({
    warn = warn,
    warns = {},
    app = app == nil and '' or tostring(app),
    mode = 'require' == proxy and 'require' or 'auto',
    state = 'probing',
    cause = '',
    ever = false,
    next_probe = 0,
    backoff = A.BACKOFF_MIN,
    known = {},
    sessions = {},
    registering = {},
    queue = {},
    drops = 0,
    posting = 0,
    flush_at = nil,
    beat_at = nil,
    beat_every = 0,
    exchanges = {},
    epoch = 0,
    depth = 0,
    closing = false,
  }, ProxyLink)

  self.token = A.read_token()
  local start = A.opening(proxy, os.getenv('VOXGIG_STATION_URL'), self.token ~= nil)
  self.url = 'off' == start.link and '' or start.url
  self.base = A.http_base(self.url)
  if 'off' == start.link then
    self.state = 'closed'
  elseif 'solo' == start.link then
    self:_solo(start.cause)
  elseif wire_socket() == nil then
    self:_solo('not found: lua attaches with luasocket, which is not installed')
  else
    self:_probe()
  end
  self:_deliver()
  return self
end

-- The state route() reads; a probe that outlived its wait counts as
-- failed once settled.
function ProxyLink:link_state(settled)
  if 'closed' == self.state or (settled and 'probing' == self.state) then
    return 'solo'
  end
  return self.state
end

function ProxyLink:attached_now()
  return 'attached' == self.state
end

function ProxyLink:current_cause()
  return self.cause
end

function ProxyLink:attached(wait)
  self:_maybe_reprobe()
  self:_until(mono() + wait, function() return 'probing' ~= self.state end)
  self:_deliver()
  return self:attached_now()
end

function ProxyLink:bind(ref, descriptor, instance)
  self.known[ref] = { descriptor = descriptor, instance = instance or ref }
  self:_session_start(ref)
  self:_deliver()
end

-- A lost proxy is probed again, with backoff, and whatever is in flight moves on.
function ProxyLink:poke()
  self:_maybe_reprobe()
  self:_pump(0)
  self:_deliver()
end

function ProxyLink:session(ref, wait)
  wait = wait or A.ATTACH_WAIT
  if self.sessions[ref] == nil then
    self:_session_start(ref)
  end
  self:_until(mono() + wait, function()
    return self.sessions[ref] ~= nil
      or (self.registering[ref] == nil and 'probing' ~= self.state)
  end)
  self:_deliver()
  return self.sessions[ref]
end

-- A fresh session and grant: a grant renews only by re-registering.
function ProxyLink:renew(ref)
  self:_retire(ref)
  return self:session(ref)
end

function ProxyLink:ageing(sess)
  local ttl = sess.binding.grantTtlSeconds
  return ttl ~= nil and ttl > 0 and mono() - sess.at > ttl * 1000 * 2 / 3
end

-- Lost after attaching (station.md 14): solo now, and probe again with backoff.
function ProxyLink:lose(cause)
  self:_lose(cause)
  self:_deliver()
end

function ProxyLink:queue_event(event, ref)
  if 'closed' == self.state then
    return
  end
  if 'solo' == self.state and not A.reprobes(self.mode, self.ever) then
    return
  end
  local ok, line = pcall(wire_json, event)
  if not ok then
    return
  end
  self.queue[#self.queue + 1] = { line, ref }
  while #self.queue > A.QUEUE_MAX do
    table.remove(self.queue, 1)
    self.drops = self.drops + 1
  end
  self:_schedule_flush()
end

function ProxyLink:status()
  local out = { url = self.url, state = self.state }
  if '' ~= self.cause then
    out.cause = self.cause
  end
  local sessions = M.list({})
  for _, sess in ipairs(self:_ordered()) do
    sessions[#sessions + 1] = {
      instance = sess.ref, state = sess.binding.state, resolve = sess.binding.resolve,
    }
  end
  out.sessions = sessions
  out.events = { queued = #self.queue, dropped = self.drops }
  return out
end

-- The queue flushed and every session ended, within CLOSE_WAIT.
function ProxyLink:close()
  if 'closed' == self.state then
    return
  end
  self:_stop_timers()
  self.closing = true
  if 'attached' == self.state then
    local deadline = mono() + A.CLOSE_WAIT
    self:_until(deadline, function() return 0 == self.posting end)
    self:_flush()

    -- A registration still in flight settles first, so its session is ended too.
    self:_until(deadline, function()
      return 0 == self.posting and next(self.registering) == nil
    end)
    local ending = {}
    for _, sess in ipairs(self:_ordered()) do
      ending[#ending + 1] = self:_end_session(sess.id)
    end
    self:_until(deadline, function()
      for _, ex in ipairs(ending) do
        if not ex.done then
          return false
        end
      end
      return true
    end)
  end
  self.state = 'closed'
  self.sessions = {}
  self:_drop_all()
  self:_deliver()
end

-- One operation through POST /v1/forward. The outcome is one of
-- {response, status}, {refused, message}, {lost, message}, {failed}
-- reading a relayed body, or {cancelled} by the caller's signal.
function ProxyLink:forward(sess, corr, env, opt)
  local ok, body = pcall(wire_json, env)
  if not ok then
    return { failed = 'the envelope is not JSON' }
  end
  local headers = A.forward_headers(sess.id, sess.instance, corr, opt.grant, opt.redact,
    opt.credential)
  local ex = self:_start('POST', '/v1/forward', headers, body, A.FORWARD_TIMEOUT, nil, true)
  local signal = opt.stream and type(opt.signal) == 'function' and opt.signal or nil
  local cancelled = false
  self:_until(nil, function()
    if not ex.done and signal ~= nil then
      local ok, set = pcall(signal)
      cancelled = ok and set == true
    end
    return ex.done or cancelled
  end)
  if cancelled then
    ex:abandon()
    self:_deliver()
    return { cancelled = true }
  end
  self:_deliver()

  local raw = ex.pairs
  if A.header(raw, 'station-status') == nil then
    if ex.error ~= nil then
      return unanswered(ex.error)
    end
    local answer = A.answer_of(raw, ex:body())
    if answer.lost == nil then
      return answer
    end
    return {
      lost = { delivered = true },
      message = 'proxy answered ' .. ex.status .. ' without an upstream status',
    }
  end

  local answer = A.answer_of(raw, nil)
  if answer.refused ~= nil then
    return answer
  end
  local status = answer.response.status
  local up = header_map(answer.response.headers)
  local raw_body = ''
  if not answer.response.empty then
    if ex.error ~= nil then
      return { failed = describe(ex.error) }
    end
    raw_body = ex:body()
  end
  local res, failure = fetched(status, up, raw_body, opt.stream)
  if res == nil then
    return { failed = failure }
  end
  return { response = res, status = status }
end

function ProxyLink:_lose(cause)
  if 'attached' ~= self.state then
    return
  end
  for _, sess in pairs(self.sessions) do
    self:_unfollow(sess)
  end
  self.sessions = {}
  self.registering = {}
  self:_solo(cause)
end

function ProxyLink:_solo(cause)
  self.state = 'solo'
  self.cause = cause
  self:_stop_timers()
  if A.reprobes(self.mode, self.ever) then
    self.next_probe = mono() + self.backoff
    self.backoff = A.next_backoff(self.backoff)
  end
  self.warns[#self.warns + 1] = cause
end

function ProxyLink:_failed(cause)
  if 'closed' ~= self.state then
    self:_solo(cause)
  end
end

function ProxyLink:_maybe_reprobe()
  if 'solo' ~= self.state or self.base == nil or wire_socket() == nil then
    return
  end
  if not A.reprobes(self.mode, self.ever) or mono() < self.next_probe then
    return
  end

  -- A proxy started since the last probe may have written the token, or a new one.
  self.token = A.read_token()
  if self.token == nil then
    return self:_failed('not found')
  end
  self.state = 'probing'
  self:_probe()
end

function ProxyLink:_probe()
  if 'https' == self.base.scheme then
    return self:_failed('not found: lua attaches over http only')
  end
  local said = nonce()
  if said == nil then
    return self:_failed('not found: /dev/urandom cannot be read')
  end
  local token = self.token
  local probe = A.probe_request(token, said)
  self:_start(probe.method, probe.path, probe.headers, nil, A.PROBE_TIMEOUT, function(ex)
    self:_probed(ex, token, said)
  end)
end

-- Nothing the far end sends may break the probe: nobody waits on it under auto.
function ProxyLink:_probed(ex, token, said)
  if 'probing' ~= self.state then
    return
  end
  if ex.error ~= nil then
    local cause = A.verdict(token, said, nil).cause
    if not undelivered(ex.error) then
      cause = cause .. ': ' .. describe(ex.error)
    end
    return self:_failed(cause)
  end

  local answer = A.verdict(token, said, {
    status = ex.status,
    body = ex:body(),
    proof = A.header(ex.pairs, 'station-proof'),
  })
  if 'solo' == answer.link then
    return self:_failed(answer.cause)
  end

  self.state = 'attached'
  self.cause = ''
  self.ever = true
  self.backoff = A.BACKOFF_MIN
  self.epoch = self.epoch + 1
  for _, ref in ipairs(sortedkeys(self.known)) do
    self:_session_start(ref)
  end
  self:_start_beat()
  self:_schedule_flush()
end

function ProxyLink:_session_start(ref)
  if self.registering[ref] ~= nil or 'attached' ~= self.state or self.closing then
    return
  end
  local known = self.known[ref]
  if known == nil then
    return
  end

  local ok, body = pcall(wire_json, {
    descriptor = known.descriptor,
    process = { pid = process_id(), lang = 'lua', app = self.app },
    instance = known.instance,
  })
  if not ok then
    return
  end
  local epoch, instance = self.epoch, known.instance
  local ex
  ex = self:_start('POST', '/v1/register', { ['content-type'] = 'application/json' }, body,
    A.CALL_TIMEOUT, function(done)
      self:_registered(done, ref, epoch, instance)
    end)
  self.registering[ref] = ex
end

function ProxyLink:_registered(ex, ref, epoch, instance)
  if self.registering[ref] == ex then
    self.registering[ref] = nil
  end
  if epoch ~= self.epoch or 'attached' ~= self.state then
    return
  end

  if ex.error ~= nil then
    return self:_lose('lost: ' .. describe(ex.error))
  end
  local body = ex:body()
  local ok, parsed = pcall(json_parse, as_text(body))
  local sid = ok and M.ismap(parsed) and parsed.session or nil
  if 200 ~= ex.status or type(sid) ~= 'string' then
    local failure = A.wire_error(body)
    return self:_lose('register refused: ' ..
      (failure ~= nil and failure.code or ('status ' .. ex.status)))
  end

  self.sessions[ref] = {
    id = sid,
    ref = ref,
    instance = instance,
    binding = binding_of(parsed.binding),
    at = mono(),
  }
  if self.closing then
    return self:_post_own(ref, sid)
  end
  self:_start_beat()
  self:_schedule_flush()
  self:_follow(self.sessions[ref])
end

-- The close ends this session next, so what waited for it goes now.
function ProxyLink:_post_own(ref, sid)
  local own, keep = {}, {}
  for _, item in ipairs(self.queue) do
    if item[2] == ref then
      own[#own + 1] = item[1]
    else
      keep[#keep + 1] = item
    end
  end
  self.queue = keep
  if #own > 0 then
    self:_post(sid, own)
  end
end

function ProxyLink:_end_session(sid)
  return self:_start('DELETE', '/v1/session', { ['station-session'] = sid }, nil, A.CLOSE_WAIT)
end

function ProxyLink:_retire(ref)
  local old = self.sessions[ref]
  if old == nil then
    return
  end
  self.sessions[ref] = nil
  self:_unfollow(old)
  self:_end_session(old.id)
end

-- Held open while the session lives: a version that moves registers the
-- instance again, and a poll that fails waits for the next heartbeat.
function ProxyLink:_follow(sess)
  local version = sess.binding.version
  if self.closing or 'attached' ~= self.state or sess.poll ~= nil or version == nil
      or self.sessions[sess.ref] ~= sess then
    return
  end
  local poll
  poll = self:_start('GET', A.policy_path(sess.instance, version), {}, nil, A.POLL_TIMEOUT,
    function(done)
      self:_polled(done, sess)
    end)
  poll.held = true
  sess.poll = poll
end

function ProxyLink:_polled(ex, sess)
  if sess.poll == ex then
    sess.poll = nil
  end
  if ex.error ~= nil or 200 ~= ex.status then
    return
  end
  local ok, parsed = pcall(json_parse, as_text(ex:body()))
  local answered = ok and M.ismap(parsed) and parsed.version or nil
  if type(answered) ~= 'number' or self.closing or 'attached' ~= self.state
      or self.sessions[sess.ref] ~= sess then
    return
  end
  if answered == sess.binding.version then
    return self:_follow(sess)
  end
  self:_retire(sess.ref)
  self:_session_start(sess.ref)
end

function ProxyLink:_unfollow(sess)
  local poll = sess.poll
  if poll == nil then
    return
  end
  sess.poll = nil
  poll:abandon()
end

function ProxyLink:_schedule_flush()
  if self.flush_at ~= nil or 'attached' ~= self.state or #self.queue == 0 then
    return
  end
  self.flush_at = mono() + A.FLUSH_DELAY
end

-- One flush at a time. An event goes under its instance's session, a
-- station-wide one under the first; an instance still registering keeps its own.
function ProxyLink:_flush()
  if self.posting > 0 or 'attached' ~= self.state then
    return
  end
  local first = self:_ordered()[1]
  if first == nil then
    return
  end

  local lines, order, keep = {}, {}, {}
  for _, item in ipairs(self.queue) do
    local line, ref = item[1], item[2]
    local sess = first
    if ref ~= nil then
      sess = self.sessions[ref]
      if sess == nil and self.known[ref] == nil then
        sess = first
      end
    end
    if sess == nil then
      keep[#keep + 1] = item
    else
      if lines[sess.id] == nil then
        lines[sess.id] = {}
        order[#order + 1] = sess.id
      end
      local batch = lines[sess.id]
      batch[#batch + 1] = line
    end
  end
  self.queue = keep
  for _, sid in ipairs(order) do
    self:_post(sid, lines[sid])
  end
end

function ProxyLink:_post(sid, lines)
  local body = #lines > 0 and (table.concat(lines, '\n') .. '\n') or ''
  local count = #lines
  self.posting = self.posting + 1
  self:_start('POST', '/v1/events',
    { ['station-session'] = sid, ['content-type'] = 'application/x-ndjson' },
    body, A.CALL_TIMEOUT, function(ex)
      self:_posted(ex, sid, count)
    end)
end

function ProxyLink:_posted(ex, sid, count)
  if self.posting > 0 then
    self.posting = self.posting - 1
  end
  if ex.error ~= nil then
    self.drops = self.drops + count
  else
    if 404 == ex.status then
      for _, ref in ipairs(sortedkeys(self.sessions)) do
        if self.sessions[ref].id == sid then
          self:_unfollow(self.sessions[ref])
          self.sessions[ref] = nil
          self:_session_start(ref)
        end
      end
    end
    if 200 ~= ex.status then
      self.drops = self.drops + count
    end
  end
  if 0 == self.posting then
    self:_schedule_flush()
  end
end

-- Every third of the shortest session TTL, at the next call that reaches
-- the link: an idle process lets its sessions lapse, and a lapsed one
-- re-registers.
function ProxyLink:_start_beat()
  if self.closing or 'attached' ~= self.state then
    return
  end
  local every = 60000
  for _, sess in pairs(self.sessions) do
    local ttl = sess.binding.ttlSeconds
    if ttl ~= nil and ttl > 0 and ttl * 1000 / 3 < every then
      every = ttl * 1000 / 3
    end
  end
  every = math.max(every, 1)
  if self.beat_at ~= nil and every >= self.beat_every then
    return
  end
  self.beat_every = every
  self.beat_at = mono() + every
end

function ProxyLink:_stop_timers()
  self.flush_at = nil
  self.beat_at = nil
  self.beat_every = 0
end

function ProxyLink:_timers(now)
  if 'attached' ~= self.state then
    return
  end
  if self.flush_at ~= nil and now >= self.flush_at then
    self.flush_at = nil
    self:_flush()
  end
  if self.beat_at ~= nil and now >= self.beat_at then
    self.beat_at = now + self.beat_every
    for _, sess in ipairs(self:_ordered()) do
      self:_follow(sess)
    end
    self:_flush()
    for _, sess in ipairs(self:_ordered()) do
      self:_post(sess.id, {})
    end
  end
end

function ProxyLink:_ordered()
  local out = {}
  for _, ref in ipairs(sortedkeys(self.sessions)) do
    out[#out + 1] = self.sessions[ref]
  end
  return out
end

function ProxyLink:_start(method, path, headers, body, timeout, after, relay)
  local ex = Exchange.new({
    base = self.base,
    method = method,
    path = path,
    headers = A.wire_headers(self.token or '', path, headers),
    body = body,
    timeout = timeout,
    relay = relay,
    now = mono(),
  })
  self.exchanges[#self.exchanges + 1] = { ex, after }
  ex:step(mono())
  return ex
end

-- Every exchange moves on once, waiting at most `wait` for one to be ready.
function ProxyLink:_pump(wait)
  if self.depth > 0 then
    return
  end
  self.depth = 1
  local ok, err = pcall(self._pump_once, self, wait)
  self.depth = 0
  if not ok then
    error(err, 0)
  end
end

function ProxyLink:_pump_once(wait)
  local sock = wire_socket()
  local now = mono()
  local due = now + math.max(wait, 0)
  local reads, writes = {}, {}
  for _, item in ipairs(self.exchanges) do
    local ex = item[1]
    local want = ex:want()
    if want == nil then
      due = now
    else
      local list = 'w' == want and writes or reads
      list[#list + 1] = ex.sock
      due = math.min(due, ex:due())
    end
  end
  for _, at in ipairs({ self.flush_at or math.huge, self.beat_at or math.huge }) do
    due = math.min(due, at)
  end
  local left = due > now and (due - now) / 1000 or 0
  if #reads > 0 or #writes > 0 then
    sock.select(reads, writes, left)
  elseif left > 0 then
    sock.sleep(left)
  end

  now = mono()
  local done, live = {}, {}
  for _, item in ipairs(self.exchanges) do
    item[1]:step(now)
    if item[1].done then
      done[#done + 1] = item
    else
      live[#live + 1] = item
    end
  end
  self.exchanges = live
  for _, item in ipairs(done) do
    if item[2] ~= nil then
      item[2](item[1])
    end
  end
  self:_timers(now)
end

-- Pumps until `done` holds, the bound passes, or nothing but a poll is
-- left in flight.
function ProxyLink:_until(deadline, done)
  if self.depth > 0 then
    return
  end
  while not done() do
    local now = mono()
    if deadline ~= nil and now >= deadline then
      break
    end
    local waiting = false
    for _, item in ipairs(self.exchanges) do
      waiting = waiting or not item[1].held
    end
    if not waiting then
      break
    end
    self:_pump(deadline ~= nil and deadline - now or 1000)
  end
end

function ProxyLink:_drop_all()
  for _, item in ipairs(self.exchanges) do
    item[1]:abandon()
  end
  self.exchanges = {}
  self.registering = {}
  self.posting = 0
end

-- A warning goes out once the link's own state is settled, as the event
-- it emits comes back through the buffer's tap.
function ProxyLink:_deliver()
  if self.depth > 0 or self.delivering then
    return
  end
  self.delivering = true
  while #self.warns > 0 do
    local cause = table.remove(self.warns, 1)
    if type(self.warn) == 'function' then
      self.warn(cause)
    end
  end
  self.delivering = false
end

-- ---------------------------------------------------------------------
-- The factory table (design station.md 6.2): an api's constructor PLUS
-- the SDK's static config, whose descriptor is normalized at provide
-- time, so check() reads an api's feature schema with nothing built.
-- One table per Lua state, as a generated package loads once per state.
-- ---------------------------------------------------------------------

local FACTORIES = {}

-- A function of the options, or a class with new(options): the generated
-- main module is the class.
local function constructable(c)
  if type(c) == 'function' then
    return true
  end
  if type(c) ~= 'table' or c == M.NULL then
    return false
  end
  local ok, new = pcall(function()
    return c.new
  end)
  return ok and type(new) == 'function'
end

local function construct_with(c, opts)
  if type(c) == 'function' then
    return c(opts)
  end
  return c.new(opts)
end

-- Idempotent per api: the same pair again is a no-op, and a different
-- one is station_factory_conflict - silently picking one of two SDK
-- builds is not a thing to do quietly.
function M.provide(api, factory)
  local slug = tostring(api == nil and '' or api)
  factory = type(factory) == 'table' and factory or {}
  if not constructable(factory.construct) then
    error('station: provide("' .. slug .. '"): `construct` must be a function of the ' ..
      'options, or a class with new(options)', 2)
  end

  local prior = FACTORIES[slug]
  if prior ~= nil then
    if prior.construct == factory.construct and prior.config == factory.config then
      return prior
    end
    fail('station_factory_conflict',
      'two different factories registered for api "' .. slug .. '"; a process has ' ..
      'one build of an SDK, and picking between two silently is not a thing to do quietly')
  end

  local descriptor, warnings = M.normalize_descriptor(factory.config, nil)
  local entry = {
    api = slug,
    construct = factory.construct,
    config = factory.config,
    descriptor = descriptor,
    warnings = warnings,
  }
  FACTORIES[slug] = entry
  return entry
end

function M.factory_for(api)
  if api == nil then
    return nil
  end
  return FACTORIES[tostring(api)]
end

function M.provided()
  return sortedkeys(FACTORIES)
end

-- Test seam: the table outlives every Station.
function M.reset_factories()
  FACTORIES = {}
end


-- ---------------------------------------------------------------------
-- The loader (design station.md 6.3): `api.<slug>.package` names a
-- module, and require loads it. A generated lua SDK self-registers
-- nothing, so the factory is read off the module: the export, else the
-- fixed `SDK` alias, else Camel(slug)..'SDK', else the module itself,
-- which a generated main module is. Its config is the module's `config`,
-- else the generated `config_shared`.
-- ---------------------------------------------------------------------

M.DEFAULT_EXPORT = 'SDK'

-- 'stripe-eu' -> 'StripeEu'.
function M.camelify(slug)
  local out = {}
  for part in string.gmatch(tostring(slug == nil and '' or slug), '[A-Za-z0-9]+') do
    out[#out + 1] = upper(string.sub(part, 1, 1)) .. string.sub(part, 2)
  end
  return table.concat(out)
end

-- Only a module name, dot-separated identifiers, which require resolves
-- from the application's package.path: never a path, a URL or anything
-- relative, so a configured package stays inside what a reviewer sees.
function M.check_package(api, pkg)
  local p = type(pkg) == 'string' and pkg or ''
  local good = p ~= ''
  for segment in string.gmatch(p .. '.', '([^.]*)%.') do
    if string.find(segment, '^[A-Za-z_][A-Za-z0-9_%-]*$') == nil then
      good = false
    end
  end
  if not good then
    local ok, shown = pcall(M.canonical_serialize, pkg == nil and M.NULL or pkg)
    fail('station_sdk_load', 'api "' .. tostring(api) .. '": `package` must be a module ' ..
      'name resolved by require from the application\'s package.path, not a path or ' ..
      'URL: ' .. (ok and shown or tostring(pkg)))
  end
  return p
end

local function readconfig(api, holder)
  if type(holder) ~= 'table' or holder == M.NULL then
    return nil
  end
  for _, key in ipairs({ 'config', 'CONFIG' }) do
    local ok, found = pcall(function()
      return rawget(holder, key)
    end)
    found = ok and found or nil
    if type(found) == 'function' then
      local read, value = pcall(found)
      if not read then
        fail('station_sdk_load', 'api "' .. api .. '": the module\'s config could not ' ..
          'be read: ' .. tostring(value))
      end
      found = value
    end
    if M.ismap(found) then
      return found
    end
  end
  return nil
end

-- A generated SDK's modules are top-level names, so config_shared is
-- whichever generated SDK's tree is first on package.path.
local function sharedconfig(api)
  local shared = require_if_present('config_shared')
  if type(shared) ~= 'function' then
    return nil
  end
  local ok, config = pcall(shared)
  if not ok then
    fail('station_sdk_load', 'api "' .. api .. '": the module\'s config could not be ' ..
      'read: ' .. tostring(config))
  end
  if not M.ismap(config) then
    return nil
  end
  local slug = getk(getk(config, 'main'), 'slug')
  if slug ~= api then
    fail('station_sdk_load', 'api "' .. api .. '": the generated config_shared on ' ..
      'package.path is api "' .. tostring(slug) .. '"; a Lua state loads one generated ' ..
      'SDK, as its modules are top-level names')
  end
  return config
end

function M.factory_from_module(api, mod, exportname)
  api = tostring(api == nil and '' or api)
  local tried = {}
  local function pick(name)
    if type(name) ~= 'string' or name == '' then
      return nil
    end
    tried[#tried + 1] = name
    if type(mod) ~= 'table' or mod == M.NULL then
      return nil
    end
    local ok, found = pcall(function()
      return mod[name]
    end)
    return ok and constructable(found) and found or nil
  end

  local ctor = pick(exportname) or pick(M.DEFAULT_EXPORT) or pick(M.camelify(api) .. 'SDK')
  if ctor == nil and constructable(mod) then
    ctor = mod
  end
  if ctor == nil then
    fail('station_sdk_load', 'api "' .. api .. '": no SDK constructor found on the ' ..
      'module; tried [' .. table.concat(tried, ', ') .. '] and the module itself. Set ' ..
      '`export` to the exported name.')
  end

  local config = readconfig(api, mod) or readconfig(api, ctor) or sharedconfig(api)
  if config == nil then
    fail('station_sdk_load', 'api "' .. api .. '": the module exports a constructor but ' ..
      'no `config`, so its feature schema and transport roles cannot be read before ' ..
      'construction (§6.2)')
  end
  return { construct = ctor, config = config }
end

-- True once the api has a factory: the package registered one while it
-- loaded, or one was read off its exports.
local function load_sync(api, pkg, exportname)
  local name = M.check_package(api, pkg)
  if M.factory_for(api) ~= nil then
    return true
  end
  local ok, mod = pcall(require, name)
  if not ok then
    if M.is_station_error(mod) then
      error(mod, 0)
    end
    fail('station_sdk_load', 'api "' .. api .. '": package "' .. name ..
      '" could not be loaded: ' .. tostring(mod))
  end
  if M.factory_for(api) == nil then
    M.provide(api, M.factory_from_module(api, mod, exportname))
  end
  return true
end

M.load_sync = load_sync


-- ---------------------------------------------------------------------
-- The Station (design D1: the in-process hub, solo mode)
-- ---------------------------------------------------------------------

local Station = {}
Station.__index = Station
M.Station = Station

local AMBIENT = nil
local AMBIENT_OPTS = nil

-- Plugin definitions carry functions, so they are compared by name.
local function opts_key(opts)
  local keyed = opts == nil and {} or opts
  if type(keyed) == 'table' and type(keyed.plugins) == 'table' then
    keyed = shallowcopy(keyed)
    local names = {}
    for i, def in ipairs(opts.plugins) do
      names[i] = type(def) == 'table' and tostring(def.name) or tostring(def)
    end
    keyed.plugins = names
  end
  local ok, key = pcall(M.canonical_serialize, keyed)
  return ok and key or ''
end

-- Ambient instance (design station.md 10.2): open() is the idempotent
-- process-wide singleton; a second open() with conflicting options is
-- an error; M.new(opts) stays isolated for tests and multi-tenant
-- hosts. open() is non-blocking - solo involves no network, and the
-- deferred proxy probe must never change that.
function M.open(opts)
  local key = opts_key(opts)
  if AMBIENT ~= nil then
    if key ~= AMBIENT_OPTS then
      fail('station_open_conflict',
        'Station.open() was already called with different options')
    end
    return AMBIENT
  end
  AMBIENT = M.new(opts)
  AMBIENT_OPTS = key
  return AMBIENT
end

-- The ambient instance, or nil - never creates one. The generated
-- station feature binds through this when no explicit handle rides its
-- options (design station.md 3.1: binding is never implicit; only
-- open() creates the ambient instance).
function M.current()
  return AMBIENT
end

-- Test seam: drop the ambient instance.
function M.reset()
  AMBIENT = nil
  AMBIENT_OPTS = nil
end

local function reset_if(station)
  if AMBIENT == station then
    AMBIENT = nil
    AMBIENT_OPTS = nil
  end
end

function M.new(opts)
  opts = type(opts) == 'table' and opts or {}
  local self = setmetatable({}, Station)

  -- opts.config: a table is used verbatim; M.NULL (or false) means "no
  -- config, do not look for a file" - Lua cannot tell {config = nil}
  -- from absence, so the sentinel stands in for ts's explicit
  -- undefined-vs-null distinction.
  local config
  local incode = opts.config ~= nil
  if incode then
    if opts.config ~= M.NULL and opts.config ~= false then
      config = opts.config
    end
  else
    config = M.load_config(opts.folder)
  end

  -- Which side of the repo's review boundary the config came from (6.3):
  -- the explicit option, then a config in code, then where the file was.
  local scoped = opts.repo_scoped
  if scoped == nil then
    scoped = opts.repoScoped
  end
  if scoped ~= nil and scoped ~= M.NULL then
    self.repo_scoped = scoped ~= false
  else
    self.repo_scoped = incode or M.config_scope(opts.folder) ~= 'user'
  end

  -- Every fault in the file at once (design station.md 4.2). The profile
  -- reads the raw config: defaults synthesized into an overlay block
  -- would let it re-enable an instance the base declared inactive.
  if config ~= nil then
    M.validate_config(M.normalize_config(config))
  end

  self._is_station = true
  self.opts = opts
  self.raw = config
  self.profile = M.resolve_profile(config, M.select_profile(opts.profile))
  self.broker = SecretBroker.new(self.profile.providers, opts.plugins)
  self.buffer = EventBuffer.new()
  self.registry = {}
  self.order = {}
  -- sdk(name) caches; create() deliberately does not.
  self.clients = {}
  -- An assigned tag to the declared instance it stands for.
  self.alias_of = {}
  -- One descriptor per api, shared by its instances (7.4).
  self.descriptors = {}
  -- What each construction took out of the options it built, by the
  -- handle its activation entry carries, until registration (3.6).
  self.pending = setmetatable({}, { __mode = 'k' })
  self.closed = false

  local proxy = opts.proxy == nil and 'auto' or opts.proxy
  self.require_proxy = 'require' == proxy
  self.proxy_mode = ('off' == proxy or 'require' == proxy) and proxy or 'auto'
  self.warned = {}
  if 'off' ~= proxy then
    -- The probe settles at the next call into the station (2.1): absence
    -- warns once, naming the cause (14).
    local require_proxy = self.require_proxy
    local link = ProxyLink.new(proxy, function(cause)
      self:_emit({
        t = now_ms(), kind = 'station', meta = { warn = absent(require_proxy, cause) },
      })
    end, A.app_name())
    self.link = link
    self.buffer:tap(function(ev)
      link:queue_event(ev, ev.plugin)
    end)
  end

  -- Env-only honesty (design station.md 2.2): a chain naming stores
  -- this station has no sekreto for is said at open, not discovered at
  -- the first request.
  local missing = self.broker:unsupported_kinds()
  if #missing > 0 then
    self:_emit({
      t = now_ms(), kind = 'station',
      meta = {
        warn = 'sekreto is not loaded: provider kind(s) [' ..
          table.concat(missing, ', ') .. '] are unavailable in solo mode - secrets ' ..
          'are env-only (§2.2), and resolution reaching such a provider fails ' ..
          'rather than falling through. A generated SDK carries sekreto with its ' ..
          '`secrets` feature',
      },
    })
  end

  return self
end

-- --- binding forms (design station.md 3.1) ---

-- The activation entry. The station handle rides the options as a
-- FUNCTION closure: the generated make_options deep-clones and merges
-- its options, and a plain-table handle could be flattened to a copy on
-- the way through - a function passes by reference, so the handle
-- survives (the perl port's device, for the same reason).
-- It rides in the SDK's options, which an app may dump: no caller key.
-- sdkgen's ordered form: a sequence of { name = ..., ... } entries, or
-- a list tagged as one, which may be empty.
local function feature_list(feature)
  if type(feature) ~= 'table' then
    return false
  end
  return jsontype(feature) == 'array' or (#feature > 0 and type(feature[1]) == 'table')
end

-- The caller's own station options, from a feature map or the list.
local function station_entry_of(feature)
  if feature_list(feature) then
    for _, entry in ipairs(feature) do
      if type(entry) == 'table' and entry.name == 'station' then
        local own = shallowcopy(entry)
        own.name = nil
        return own
      end
    end
    return {}
  end
  return shallowcopy(getk(feature, 'station'))
end

-- A list is init order as given, so station takes its pinned place
-- itself: straight after `test`, else first.
local function with_station(feature, own)
  local entry = station_entry_of(feature)
  for k, v in pairs(own) do
    entry[k] = v
  end
  if not feature_list(feature) then
    local out = shallowcopy(feature)
    out.station = entry
    return out
  end
  local rest, at = {}, 0
  for _, f in ipairs(feature) do
    if not (type(f) == 'table' and f.name == 'station') then
      rest[#rest + 1] = f
      if at == 0 and type(f) == 'table' and f.name == 'test' then
        at = #rest
      end
    end
  end
  entry.name = 'station'
  table.insert(rest, at + 1, entry)
  return rest
end

-- The names a caller gives: its own `as` and `instance` over its station
-- entry's.
local function named_of(opts, ident)
  local names = station_entry_of(getk(opts, 'feature'))
  for _, key in ipairs({ 'as', 'instance' }) do
    local v = getk(opts, key)
    if v ~= nil then
      names[key] = v
    end
  end
  for k, v in pairs(ident or {}) do
    names[k] = v
  end
  return names
end

-- An unnamed connect learns its api from the SDK's config during
-- construction: too late for the block's options or base to reach the SDK.
local function warn_unapplied(self, client, given)
  local entry = self:_bound_entry(client)
  local block = entry and self:block_for(entry.name)
  if block == nil then
    return
  end
  local declared = getk(block, 'options')
  local missed = {}
  for _, key in ipairs(M.ismap(declared) and sortedkeys(declared) or {}) do
    if given[key] == nil then
      missed[#missed + 1] = key
    end
  end
  if getk(block, 'base') ~= nil and given.base == nil then
    missed[#missed + 1] = 'base'
  end
  table.sort(missed)
  if #missed == 0 then
    return
  end
  self:_emit({
    t = now_ms(), kind = 'station', plugin = entry.name, api = entry.api,
    meta = {
      warn = 'instance "' .. entry.name .. '" declares options ['
        .. table.concat(missed, ', ') .. '] that reach the SDK only when the '
        .. 'instance is named before construction; pass { instance: "'
        .. entry.name .. '" }',
    },
  })
end

-- 3.6: what a construction path hands the SDK's constructor. The values
-- it takes out wait for the registration that names them.
local function assemble(self, ref, names, given, carry)
  local sdkopts = shallowcopy(ref == nil and given or M.instance_options(self:block_for(ref), given))
  sdkopts.as = nil
  sdkopts.instance = nil
  local factory = ref ~= nil and M.factory_for(M.refapi(ref)) or nil
  local auth = factory ~= nil and factory.descriptor.auth or nil
  local stripped = M.strip(auth, auth ~= nil, sdkopts, ref == nil and '' or M.placeholder_for(ref))
  local options = stripped.options

  -- The handle is the activation entry's closure, so it rides options an
  -- app may serialise and names this construction alone.
  local handle = function()
    return self
  end
  self.pending[handle] = { taken = stripped.taken, named = ref ~= nil }

  -- `as` and `instance` are station's own: they ride the feature entry,
  -- never the SDK's options, which a generated SDK checks as closed.
  local own = shallowcopy(names)
  own.active = true
  own.station = handle
  own.calleropts = stripped.calleropts
  local out = shallowcopy(options)
  out.feature = with_station(options.feature, own)
  if carry then
    -- The carried adapter rides extend for SDKs generated WITHOUT the
    -- station feature; when the generated class exists the constructor
    -- uses it and the extend copy's bind is made inert by _bound_entry.
    local extend = {}
    if type(options.extend) == 'table' then
      for i, f in ipairs(options.extend) do
        extend[i] = f
      end
    end
    extend[#extend + 1] = M.adapter_feature(handle, stripped.calleropts)
    out.extend = extend
  end
  return out
end

local function construct(self, SDK, opts)
  if self.closed then
    fail('station_no_plugin', 'station is closed')
  end
  opts = type(opts) == 'table' and opts or {}
  if not constructable(SDK) then
    fail('station_no_plugin', 'connect: not a constructable SDK')
  end
  local names = {}
  for _, key in ipairs({ 'as', 'instance' }) do
    if getk(opts, key) ~= nil then
      names[key] = opts[key]
    end
  end
  local ref = M.named_ref(named_of(opts))
  local client = construct_with(SDK, assemble(self, ref, names, opts, true))
  if ref == nil then
    warn_unapplied(self, client, opts)
  end
  return client
end

-- connect(SDK, opts): station constructs the SDK itself, activating the
-- adapter with 3.3 ordering (the generated make_options hoists a
-- map-form station entry to just after test).
function Station:connect(SDK, opts)
  return construct(self, SDK, opts)
end

-- adopt(SDK, opts): the retrofit path - construction-time sugar, not
-- post-hoc attachment (design 3.1). In lua it is the same construction
-- as connect, which takes a resident credential out of the options.
function Station:adopt(SDK, opts)
  return construct(self, SDK, opts)
end

-- Inverted binding (design station.md 3.1): build the plain options map
-- a generated constructor already accepts - the handle and the
-- activation entry. options(name, extra) names the instance first, so the
-- declared block's options and base reach the SDK.
function Station:options(a, b)
  local named = type(a) == 'string'
  local given = named and b or a
  given = type(given) == 'table' and given or {}

  local names = {}
  for _, key in ipairs({ 'as', 'instance' }) do
    if getk(given, key) ~= nil then
      names[key] = given[key]
    end
  end
  if named then
    names.instance = a
  end
  return assemble(self, M.named_ref(named_of(given, names)), names, given, false)
end

-- --- registration (design station.md 3 item 1, called by the adapter) ---

-- The registry entry whose client IS this object, or nil. Used by
-- feature_binding for idempotency: connect/adopt activate the station
-- entry AND ride the carried adapter on extend, so on an SDK whose
-- generated features carry a real station feature class the same
-- construction reaches feature_binding twice - the second arrival must
-- no-op, while a genuinely second client of the same SDK class still
-- fails _register's slug check (design 10.2).
function Station:_bound_entry(client)
  if client == nil then
    return nil
  end
  for _, name in ipairs(self.order) do
    local entry = self.registry[name]
    if entry ~= nil and entry.client == client then
      return entry
    end
  end
  return nil
end

-- The declared instance an assigned tag stands for, or the name itself:
-- create('stripe$prod') registers `stripe$1`, configured as `stripe$prod`.
function Station:declared_ref(name)
  return self.alias_of[name] or name
end

-- The block that governs an instance: its own if declared, else its
-- api's, so an imperative instance never written into config still
-- takes the api's secret, base and policy.
function Station:block_for(name)
  return M.block_of(self.profile, self:declared_ref(name))
end

-- Normalized with no per-instance features, once per api: the shared
-- value holds what is stable across the api's instances.
function Station:describe(config)
  local slug = getk(getk(config, 'main'), 'slug')
  if type(slug) == 'string' and slug ~= '' and self.descriptors[slug] ~= nil then
    local hit = self.descriptors[slug]
    return hit[1], hit[2]
  end
  local descriptor, warnings = M.normalize_descriptor(config, nil)
  self.descriptors[descriptor.slug] = { descriptor, warnings }
  return descriptor, warnings
end

function Station:_register(client, config, options, _calleropts, fopts)
  fopts = type(fopts) == 'table' and fopts or {}

  local descriptor, warnings = self:describe(config)
  local api = descriptor.slug

  -- Keyed by the instance (7.1): two clients of one api is ordinary, two
  -- bindings of one instance is the error it always was.
  local name = M.instance_ref(api, fopts)
  if self.registry[name] ~= nil then
    fail('station_bound_twice',
      'instance "' .. name .. '" is already registered; binding one client ' ..
      'twice is an error (§10.2)')
  end

  local block = self:block_for(name)
  local auth = descriptor.auth
  local declared = self:declared_ref(name)
  local option = M.secret_option(declared, fopts.secret)
  local rung = M.rung_of(auth, M.switched_off(options), getk(block, 'resolve'))

  -- Secret name precedence: the feature option (in-code, design
  -- station.md 9 config.options.secret) replaces the block's names
  -- whole, and a position neither names takes the name derived from the
  -- DECLARED instance, so every client create() makes of one instance
  -- shares its cache entry (5.3).
  local secretnames = {}
  if rung ~= 'none' then
    for i = 1, #auth.credential do
      secretnames[i] = M.secretname_of(declared, i - 1, getk(block, 'secret'), option)
    end
  end
  local binding = {
    plugin = name,
    api = api,
    placeholder = rung ~= 'none' and M.placeholder_for(name) or nil,
    secretname = secretnames[1],
    rung = rung,
  }

  self.registry[name] = {
    name = name,
    api = api,
    slug = api,
    descriptor = descriptor,
    rung = rung,
    client = client,
    warnings = warnings,
    secretname = secretnames[1],
    secretnames = secretnames,
    place = M.place_of(auth, options, rung),
  }
  self.order[#self.order + 1] = name
  if self.link ~= nil then
    self.link:bind(name, descriptor, declared)
  end

  for _, warning in ipairs(warnings) do
    self:_emit({
      t = now_ms(), kind = 'station', plugin = name, api = api,
      meta = { warn = warning },
    })
  end
  self:_settle_credentials(name, api, auth, options, rung, fopts)
  self:_emit({
    t = now_ms(), kind = 'construct', plugin = name, api = api,
    meta = { name = descriptor.name, version = descriptor.version, rung = rung },
  })

  return binding, block
end

function Station:_hoist(name, value, index)
  self.broker:hoist(name, value, index)
end

-- What construction took out, now that the instance is known, and what the
-- SDK's options still hold: one warning for each (3.6).
function Station:_settle_credentials(name, api, auth, options, rung, fopts)
  local pending = type(fopts.station) == 'function' and self.pending[fopts.station] or nil
  local found = M.classify(auth, pending ~= nil and pending.taken or {}, options,
    M.placeholder_for(name), rung)
  local ids = M.credential_options(auth)
  local function warn(text)
    self:_emit({ t = now_ms(), kind = 'station', plugin = name, api = api, meta = { warn = text } })
  end

  local took = sortedkeys(found.hoisted)
  for _, option in ipairs(took) do
    for i, id in ipairs(ids) do
      if id == option then
        self.broker:hoist(name, found.hoisted[option], i - 1)
      end
    end
  end
  if #took > 0 then
    warn('a resident credential [' .. table.concat(took, ', ') .. '] was hoisted out of the ' ..
      'SDK\'s options into the broker, for instance "' .. name .. '", which places it on each ' ..
      'request; prefer configuring the secret name and letting sekreto resolve it')
  end

  for _, option in ipairs(found.kept) do
    self.broker:hold(tostring(M.option_value(options, option)))
  end
  -- The SDK sends a Basic pair it keeps as one value, which neither half matches.
  local function kept_at(index)
    for _, option in ipairs(found.kept) do
      if option == ids[index] then
        return tostring(M.option_value(options, option))
      end
    end
    return nil
  end
  if auth.kind == 'basic' and kept_at(1) ~= nil then
    self.broker:hold(basic_composite(kept_at(1), kept_at(2) or ''))
  end
  local said = {}
  if #found.kept > 0 then
    said[#said + 1] = 'the SDK\'s options [' .. table.concat(found.kept, ', ') .. '] hold a ' ..
      'credential station did not put there, which the SDK places itself and station holds ' ..
      'only to scrub' .. (auth.kind == 'hmac' and ', since station does not hold an hmac key' or '')
  end
  if #found.dropped > 0 then
    said[#said + 1] = 'construction took [' .. table.concat(found.dropped, ', ') .. '] out of ' ..
      'the SDK\'s options, and instance "' .. name .. '" does not use them'
  end
  if #said == 0 then
    return
  end
  local fix = ''
  if pending == nil then
    fix = '; construct the SDK through station to have it hold the credential'
  elseif not pending.named then
    fix = '; pass { instance: "' .. name .. '" } to name the instance before construction'
  end
  warn(table.concat(said, '; ') .. fix)
end

-- 16: an entity operation the allowlist does not admit, refused before its
-- request.
function Station:_denied(name, opctx)
  local policy = getk(getk(self:block_for(name), 'policy'), 'allow')
  local op = M.op_of(opctx)
  if policy == nil or op == nil or op.entity == nil then
    return nil
  end
  local code = M.allow_check(policy, op, nil)
  if code == 'ok' then
    return nil
  end
  local err = M.allow_refusal(code, name, op, nil)
  self:_emit_err(name, opctx, err)
  return err
end

-- A Basic credential is placed as one value, its second empty where no
-- store has it (5.3).
function Station:_credential_of(name, entry)
  local first = self.broker:value(name, entry.secretnames[1], 0)
  if entry.descriptor.auth.kind ~= 'basic' then
    return first
  end
  local second = ''
  if entry.secretnames[2] ~= nil then
    local ok, got = pcall(function()
      return self.broker:value(name, entry.secretnames[2], 1)
    end)
    if ok then
      second = got
    elseif not (M.is_station_error(got) and got.code == 'station_secret_no_value') then
      error(got, 0)
    end
  end
  local composite = basic_composite(first, second)
  self.broker:hold(composite)
  return composite
end

-- A request whose SDK placed its own credential needs no value (3.6).
local function carries(placeholder, url, def)
  return M.holds(url, def.headers, placeholder) or
    (type(def.url) == 'string' and M.holds(def.url, nil, placeholder))
end

-- 5.3: the placeholder where the SDK placed no credential, in the copy.
local function filled(name, entry, url, def)
  if entry == nil or entry.rung == 'none' or entry.place == false then
    return url, def
  end
  local defurl = type(def) == 'table' and type(def.url) == 'string' and def.url or nil
  local out = M.fill(entry.place, M.placeholder_for(name), url, defurl,
    type(def) == 'table' and def.headers or nil)
  local senddef = shallowcopy(def)
  senddef.headers = out.headers
  if defurl ~= nil then
    senddef.url = out.defurl
  end
  return out.url, senddef
end

-- --- the transport middleware (design station.md 3.3, 5.3) ---

-- ( host-with-port, hostname, path ) from a URL, stdlib patterns only.
-- Mirrors ts URL semantics: the host follows the LAST '@' and keeps a
-- non-default port, hostname strips the port, an empty path reads as '/'.
local function parse_url(fullurl)
  local url = type(fullurl) == 'string' and fullurl or ''
  local scheme, authority, path =
    string.match(url, '^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]*)([^?#]*)')
  if scheme == nil then
    return '', '', url
  end
  scheme = lower(scheme)
  authority = string.gsub(authority, '^.*@', '')
  local hostname, port = string.match(authority, '^(.*):(%d*)$')
  if hostname == nil then
    hostname = authority
  end
  hostname = lower(hostname)
  port = port ~= nil and port ~= '' and tostring(math.tointeger(tonumber(port))) or nil
  local default = scheme == 'http' and '80' or (scheme == 'https' and '443' or '')
  local host = hostname
  if port ~= nil and port ~= default then
    host = hostname .. ':' .. port
  end
  if path == nil or path == '' then
    path = '/'
  end
  return host, hostname, path
end

-- Build an operation-path error: the SDK's own error object when the
-- ctx can make one (so downstream err handling sees the shape every
-- other SDK error has), else a station error table.
local function op_error(fctx, code, message)
  if type(fctx) == 'table' and type(fctx.make_error) == 'function' then
    return fctx:make_error(code, code .. ': ' .. message)
  end
  return M.make_error(code, message)
end

local function op_error_from(fctx, err)
  if M.is_station_error(err) and type(fctx) == 'table' and
    type(fctx.make_error) == 'function' then
    return fctx:make_error(err.code, err.message)
  end
  return err
end

local function is_live(fctx)
  return type(fctx) == 'table' and type(fctx.client) == 'table' and
    fctx.client.mode == 'live'
end

local function corr_of(fctx)
  local st = type(fctx) == 'table' and fctx['station$'] or nil
  return type(st) == 'table' and st.corr or nil
end

-- The first value a header has under any case of its name.
local function header_value(headers, name)
  if type(headers) ~= 'table' then
    return nil
  end
  for _, key in ipairs(sortedkeys(headers)) do
    local value = headers[key]
    if type(key) == 'string' and lower(key) == name and value ~= nil then
      return value
    end
  end
  return nil
end

-- A declared Content-Length as parseInt reads it, else the octets of a body
-- the SDK's fetcher read whole.
local function bytes_of(res)
  if type(res) ~= 'table' then
    return 0
  end
  local declared = header_value(res.headers, 'content-length')
  if declared ~= nil then
    local n = (type(declared) == 'string' or type(declared) == 'number') and
      string.match(tostring(declared), '^[ \t-\r]*([+-]?%d+)') or nil
    return n ~= nil and math.floor(tonumber(n)) or 0
  end
  return type(res.body) == 'string' and #res.body or 0
end

-- Called by the adapter's wrap; `inner` is the transport that was
-- current at init time. Returns the SDK's (response, err) pair - err is
-- a value here, never a raise, matching every generated Lua seam.
function Station:_transport(slug, inner, fctx, fullurl, fetchdef)
  local link = self.link
  local entry = self.registry[slug]
  local rung = entry ~= nil and entry.rung or 'none'
  local live = is_live(fctx)

  local block = self:block_for(slug)
  local policy = type(block) == 'table' and
    type(block.policy) == 'table' and block.policy or {}

  -- 16: the allowlist, in every mode, before every other check.
  local allow = getk(policy, 'allow')
  if allow ~= nil then
    local op = M.op_of(fctx)
    local method = type(fetchdef) == 'table' and fetchdef.method or nil
    method = (method == nil or method == '') and 'GET' or tostring(method)
    local code = M.allow_check(allow, op, method)
    if code ~= 'ok' then
      local err = op_error_from(fctx, M.allow_refusal(code, slug, op, method))
      self:_emit_err(slug, fctx, err)
      return nil, err
    end
  end

  -- Fail-closed means traffic (design 2.1): under `require` every
  -- operation waits, bounded, for attachment - the operation path, never
  -- the constructor.
  if self.require_proxy and self:_routed(rung, live).raise ~= nil then
    return nil, self:_no_proxy_require(slug, fctx)
  end

  -- Policy mode (design station.md 16): `block` is the kill switch, and
  -- record, replay and mock need a proxy that serves them, so each fails
  -- closed here as `require` does.
  local policy_mode = policy.mode
  if policy_mode == nil or policy_mode == M.NULL then
    policy_mode = 'live'
  end
  if policy_mode ~= 'live' and live then
    local err
    if policy_mode == 'block' then
      err = op_error(fctx, 'station_blocked',
        'egress denied: plugin "' .. slug .. '" is policy mode "block", ' ..
        'the kill switch (§16)')
    else
      err = op_error(fctx, 'station_no_proxy',
        'policy mode "' .. tostring(policy_mode) .. '" for plugin "' .. slug ..
        '" needs ' .. ((link ~= nil and link:attached_now())
          and 'a proxy that serves it, and the attached one does not'
          or 'an attached proxy, and none is attached'))
    end
    self:_emit_err(slug, fctx, err)
    return nil, err
  end

  -- Egress policy (design station.md 16), solo half: the hosts
  -- allowlist is enforced at the seam every request crosses. When a
  -- policy is present the fetchdef asks for manual redirects - a 3xx is
  -- a response like any other, so a Location off the allowlist cannot
  -- pull an automatic credentialed follow-up to an unapproved host
  -- (design 8.2's rule at the library seam). NOTE the lua SDK's default
  -- luasocket transport follows GET redirects itself and ignores the
  -- redirect slot; an app-supplied system.fetch should honour it.
  local hosts = policy.hosts
  if type(hosts) ~= 'table' then
    hosts = nil
  end

  if hosts ~= nil and live then
    local _, hostname = parse_url(fullurl)
    local allowed = false
    for _, h in ipairs(hosts) do
      if h == hostname then
        allowed = true
        break
      end
    end
    if not allowed then
      local err = op_error(fctx, 'station_host_allow',
        'egress to "' .. hostname .. '" denied by the hosts policy of ' ..
        'plugin "' .. slug .. '"')
      self:_emit_err(slug, fctx, err)
      return nil, err
    end
  end

  local senddef = fetchdef
  if hosts ~= nil and live then
    senddef = shallowcopy(senddef)
    senddef.redirect = 'manual'
  end

  local route = self:_routed(rung, live)
  if route.raise ~= nil then
    if self.require_proxy then
      return nil, self:_no_proxy_require(slug, fctx)
    end
    return nil, self:_no_proxy_r2(slug, fctx)
  end
  if link ~= nil and 'forward' == route['then'] then
    return self:_via_proxy(link, slug, entry, inner, fctx, fullurl, senddef)
  end
  return self:_direct(slug, entry, inner, fctx, fullurl, senddef)
end

-- station-attach.md 1 and 4: how the operation goes, once a probe still in
-- flight has had its bounded wait.
function Station:_routed(rung, live)
  local link = self.link
  if link == nil then
    return A.route(self.proxy_mode, 'off', rung, live)
  end
  link:poke()
  local first = A.route(self.proxy_mode, link:link_state(), rung, live)
  if 'wait' ~= first['then'] then
    return first
  end
  link:attached(A.ATTACH_WAIT)
  return A.route(self.proxy_mode, link:link_state(true), rung, live)
end

function Station:_cause_of()
  local cause = self.link ~= nil and self.link:current_cause() or ''
  return '' == cause and '' or ' (' .. cause .. ')'
end

function Station:_no_proxy_require(slug, fctx)
  local err = op_error(fctx, 'station_no_proxy',
    'proxy: "require" is set and no proxy is attached' .. self:_cause_of())
  self:_emit_err(slug, fctx, err)
  return err
end

-- 14: an R2 instance never falls back to the library's own chain.
function Station:_no_proxy_r2(slug, fctx)
  local err = op_error(fctx, 'station_no_proxy',
    'instance "' .. slug .. '" resolves its secret through the proxy ' ..
    '(resolve: proxy), and no proxy is attached' .. self:_cause_of())
  self:_emit_err(slug, fctx, err)
  return err
end

function Station:_direct(slug, entry, inner, fctx, fullurl, senddef)
  local live = is_live(fctx)
  if live and entry ~= nil and 'R2' == entry.rung then
    return nil, self:_no_proxy_r2(slug, fctx)
  end

  local placeholder = M.placeholder_for(slug)
  local sendurl
  sendurl, senddef = filled(slug, entry, fullurl, senddef)
  local placed = false

  -- Injection: at the last boundary, below every recording feature, and
  -- never into mock transports (design 3.3) - in test/mock modes the
  -- placeholder rides through untouched, so real credentials never
  -- enter in-memory mock stores. Copy-on-inject (design 5.3): the
  -- generated request machinery shares references - fetchdef.headers IS
  -- spec.headers, and ctrl.explain holds the fetchdef - so the fetchdef
  -- and its headers map are duplicated before the swap; the object
  -- graph reachable from ctx/spec/ctrl keeps what the SDK put there.
  if live and entry ~= nil and 'R1' == entry.rung and carries(placeholder, sendurl, senddef) then
    local ok, value = pcall(self._credential_of, self, slug, entry)
    if not ok then
      local err = op_error_from(fctx, value)
      self:_emit_err(slug, fctx, err)
      return nil, err
    end

    senddef = shallowcopy(senddef)
    local headers
    local before = sendurl
    sendurl, headers = M.substitute(sendurl, senddef.headers, placeholder, value)
    senddef.headers = headers
    placed = sendurl ~= before
    local defurl = senddef.url
    if type(defurl) == 'string' then
      senddef.url = M.substitute(defurl, nil, placeholder, value)
      placed = placed or senddef.url ~= defurl
    end
  end

  local corr = corr_of(fctx)
  local started = now_ms()

  local ok, res, err = pcall(inner, fctx, sendurl, senddef)
  if not ok then
    -- The transport raised (not the SDK convention, but a wrap must not
    -- swallow it): record, then re-raise.
    self:_emit_http(slug, corr, fullurl, senddef, 0, started, 0)
    self:_emit_err(slug, fctx, res)
    error(self:_scrubbed(res, placed), 0)
  end

  if err ~= nil then
    self:_emit_http(slug, corr, fullurl, senddef, 0, started, 0)
    self:_emit_err(slug, fctx, err)
    return res, self:_scrubbed(err, placed)
  end

  return self:_responded(slug, corr, fullurl, senddef, res, started), nil
end

-- No response and no err is the transport failure the pipeline treats it as.
function Station:_responded(slug, corr, fullurl, senddef, res, started)
  if res == nil then
    self:_emit_http(slug, corr, fullurl, senddef, 0, started, 0)
    return nil
  end
  local status = 0
  if type(res) == 'table' and type(res.status) == 'number' then
    status = math.floor(res.status)
  end
  self:_emit_http(slug, corr, fullurl, senddef, status, started, bytes_of(res))
  return res
end

-- The envelope (design 8.2, station-attach.md 4). A gap the wire cannot
-- carry goes direct with a warning, or refuses where that would leak.
function Station:_via_proxy(link, slug, entry, inner, fctx, fullurl, senddef)
  local rung = entry ~= nil and entry.rung or 'none'
  local r2 = 'R2' == rung
  fullurl, senddef = filled(slug, entry, fullurl, senddef)
  local def = type(senddef) == 'table' and senddef or {}

  local function sideways(why)
    if A.aside(self.proxy_mode, rung).raise ~= nil then
      local err = op_error(fctx, 'station_no_proxy', why)
      self:_emit_err(slug, fctx, err)
      return nil, err
    end
    self:_warn_once(slug, why .. '; it goes directly instead')
    return self:_direct(slug, entry, inner, fctx, fullurl, senddef)
  end

  local sess = link:session(slug)
  if sess == nil then
    return sideways('instance "' .. slug .. '" is not registered with the proxy' ..
      self:_cause_of())
  end

  local value = ''
  if 'R1' == rung and carries(M.placeholder_for(slug), fullurl, def) then
    local ok, got = pcall(self._credential_of, self, slug, entry)
    if not ok then
      local err = op_error_from(fctx, got)
      self:_emit_err(slug, fctx, err)
      return nil, err
    end
    value = got
  end

  local corr = corr_of(fctx)
  local started = now_ms()
  local stream = type(def.transfer) == 'table' and 'read' == def.transfer.direction

  -- A grant comes only with a registration, so an approval given since the
  -- last one shows up only on the next.
  if r2 and sess.binding.grant == nil then
    sess = link:renew(slug) or sess
  end

  local attempt = 0
  while true do
    if r2 and link:ageing(sess) then
      sess = link:renew(slug) or sess
    end

    -- What a forward can carry is the binding's to say, and a renewal may
    -- change it.
    local carries = sess.binding.carries
    local put = A.placed(rung, fullurl, def.headers, M.placeholder_for(slug), value, carries)
    if put.gap ~= nil then
      return sideways('the credential of "' .. slug .. '" goes in the URL, where the proxy ' ..
        (r2 and 'cannot place it' or 'would capture it') .. ' (station-attach.md §7)')
    end
    local env = A.envelope_of(fullurl, def.method, put.headers, def.body, carries)
    if env == nil then
      return sideways('the request body of "' .. slug .. '" is ' ..
        (A.carried(carries, 'body') and 'neither text nor bytes' or 'not text') ..
        ', which the proxy cannot carry (station-attach.md §7)')
    end
    local secret = #put.redact > 0 or put.credential ~= nil

    if r2 and sess.binding.grant == nil then
      local state = sess.binding.state
      local err = op_error(fctx, 'station_no_proxy',
        'the proxy holds no grant for "' .. slug .. '": it reports state "' .. state ..
        '" and resolve "' .. sess.binding.resolve .. '"' ..
        ('pending' == state and '; approve it with `voxgig-station approve ' .. slug .. '`'
          or ''))
      self:_emit_err(slug, fctx, err)
      return nil, err
    end

    local out = link:forward(sess, corr, env, {
      grant = r2 and sess.binding.grant or nil,
      redact = put.redact,
      credential = put.credential,
      stream = stream,
      signal = def.signal,
    })

    if out.response ~= nil then
      return self:_responded(slug, corr, fullurl, def, out.response, started), nil
    end

    -- The upstream answered and its body could not be read, as a direct
    -- read may fail; or the caller cancelled.
    local failed = out.failed or (out.cancelled and 'request aborted' or nil)
    if failed ~= nil then
      self:_emit_http(slug, corr, fullurl, def, 0, started, 0)
      self:_emit_err(slug, fctx, failed)
      return nil, self:_scrubbed(failed, secret)
    end

    local next_step = A.after(self.proxy_mode, rung, attempt, out)
    local fresh = nil
    if 'renew' == next_step['then'] then
      fresh = link:renew(slug)
      if fresh == nil then
        next_step = A.after(self.proxy_mode, rung, attempt + 1, out)
      end
    end
    if fresh ~= nil then
      sess = fresh
      attempt = attempt + 1
    else
      if next_step.detach then
        link:lose(out.lost ~= nil and 'lost: ' .. out.message or 'refused: ' .. out.refused)
      end
      if 'direct' == next_step['then'] then
        return self:_direct(slug, entry, inner, fctx, fullurl, senddef)
      end
      if out.lost ~= nil then
        return self:_lost(slug, fctx, corr, fullurl, def, started, out, next_step, secret)
      end
      return self:_refused(slug, fctx, corr, fullurl, def, started, out, next_step)
    end
  end
end

-- A string error, as the SDK's own fetcher gives for a request that got no
-- answer.
function Station:_lost(slug, fctx, corr, fullurl, def, started, out, next_step, secret)
  self:_emit_http(slug, corr, fullurl, def, 0, started, 0)
  if next_step.raise ~= nil then
    local err = op_error(fctx, 'station_no_proxy',
      'the proxy was lost during the operation (' .. out.message .. ')')
    self:_emit_err(slug, fctx, err)
    return nil, err
  end
  local err = 'proxy lost during the operation: ' .. out.message
  self:_emit_err(slug, fctx, err)
  return nil, self:_scrubbed(err, secret)
end

function Station:_refused(slug, fctx, corr, fullurl, def, started, out, next_step)
  local message = self:redact(out.message ~= nil and tostring(out.message) or '')
  if next_step.raise == nil then
    self:_emit_http(slug, corr, fullurl, def, 0, started, 0)
    self:_emit_err(slug, fctx, message)
    return nil, message
  end
  local text
  if next_step.detach then
    text = 'the proxy refused the operation (' .. out.refused .. ': ' .. message .. ')'
  elseif next_step.raise == out.refused then
    text = message
  else
    text = 'the proxy refused a request this library built: ' .. message
  end
  local err = op_error(fctx, next_step.raise, text)
  self:_emit_err(slug, fctx, err)
  return nil, err
end

function Station:_warn_once(slug, warn)
  local key = slug .. '\0' .. warn
  if self.warned[key] then
    return
  end
  self.warned[key] = true
  self:_emit({
    t = now_ms(), kind = 'station', plugin = slug, api = M.refapi(slug),
    meta = { warn = warn },
  })
end

function Station:_granted(name, entry)
  local link = self.link
  if link == nil or entry == nil or not link:attached(A.ATTACH_WAIT) then
    return false
  end
  local sess = link:session(name)
  return sess ~= nil and sess.binding.grant ~= nil
end

-- A transport error may quote its URL, which carries a query-placed value,
-- and so may the cause an error table holds. Each table along the `cause`
-- chain has its string fields scrubbed in place; a link whose text still
-- reads unclean is cut off, and a head comes back as its scrubbed text.
function Station:_scrubbed(err, placed)
  if not placed then
    return err
  end
  local seen = {}
  local parent, link = nil, err
  while link ~= nil and not seen[link] do
    seen[link] = true
    if type(link) == 'table' then
      for key, val in next, link do
        if type(val) == 'string' then
          rawset(link, key, self:redact(val))
        end
      end
    end
    local clean = self:_scrubbed_text(link)
    if clean ~= link and parent == nil then
      return clean
    elseif clean ~= link then
      rawset(parent, 'cause', nil)
      break
    end
    parent = link
    link = type(link) == 'table' and rawget(link, 'cause') or nil
  end
  return err
end

function Station:_scrubbed_text(val)
  if val == nil or type(val) == 'string' then
    return val and self:redact(val)
  end
  local text = tostring(val)
  local clean = self:redact(text)
  return clean == text and val or clean
end

-- Op events from the hook bridge (design station.md 3 item 3).
-- PrePoint opens the operation; its first terminal stage alone emits.
function Station:_op_event(slug, ctx, outcome)
  local st = type(ctx) == 'table' and ctx['station$'] or nil
  if type(st) ~= 'table' or st.closed then
    return
  end
  st.closed = true

  -- ctx.op is the SDK's resolved Operation: name + entity, with '_' as
  -- the generated Lua SDKs' absence sentinel (core/context resolve_op).
  local op = type(ctx) == 'table' and type(ctx.op) == 'table' and ctx.op or {}
  local entity = type(op.entity) == 'string' and op.entity or ''
  if '_' == entity then
    entity = ''
  end
  if '' == entity and type(ctx) == 'table' and type(ctx.entity) == 'table' and
    type(ctx.entity.get_name) == 'function' then
    local ok, name = pcall(function()
      return ctx.entity:get_name()
    end)
    if ok and type(name) == 'string' then
      entity = name
    end
  end
  local opname = type(op.name) == 'string' and op.name or ''
  if '_' == opname then
    opname = ''
  end

  self:_emit({
    t = now_ms(), kind = 'op', plugin = slug, api = M.refapi(slug), corr = st.corr,
    op = {
      entity = entity,
      op = opname,
      outcome = outcome,
      durationMs = st.start ~= nil and (now_ms() - st.start) or 0,
    },
  })
end

-- --- the query/observe surface (design station.md 3.2, 6) ---

-- One row per LIVE instance, auto-tagged ones included; `slug` is the
-- api, which is what it always meant.
function Station:plugins()
  local out = {}
  for _, name in ipairs(self.order) do
    local entry = self.registry[name]
    local warnings = {}
    for i, w in ipairs(entry.warnings) do
      warnings[i] = w
    end
    out[#out + 1] = {
      name = entry.name,
      api = entry.api,
      slug = entry.api,
      descriptor = entry.descriptor,
      rung = entry.rung,
      secretname = entry.secretname,
      warnings = warnings,
    }
  end
  return out
end

-- An instance's name in, its api's shared descriptor out (7.4).
function Station:descriptor_of(name)
  local entry = name ~= nil and self.registry[name] or nil
  if entry == nil then
    fail('station_no_plugin', 'unknown plugin "' .. tostring(name) ..
      '"; known: [' .. table.concat(self.order, ', ') .. ']')
  end
  return entry.descriptor
end

function Station:canonical_descriptor(name)
  return M.canonical_serialize(self:descriptor_of(name))
end

-- --- the declarative front door (design station.md 6) ---

-- The instance, built on first call and CACHED: same name, same client.
function Station:sdk(name)
  name = tostring(name == nil and '' or name)
  local cached = self.clients[name]
  if cached ~= nil then
    return cached
  end
  local client = self:build(name, nil, nil)
  self.clients[name] = client
  return client
end

-- An UNCACHED client of a declared instance, registered under an
-- assigned tag, as one name binds one client.
function Station:create(name, overrides)
  name = tostring(name == nil and '' or name)
  return self:build(name, self:autotag(name), overrides)
end

-- The lowest positive integer tag no live OR declared instance holds:
-- a declaration reserves its name whether or not it has been built.
function Station:autotag(name)
  local api = M.refapi(name)
  local n = 1
  while true do
    local ref = api .. '$' .. n
    if self.registry[ref] == nil and getk(self.profile.sdk, ref) == nil then
      return ref
    end
    n = n + 1
  end
end

-- `station` joins the order alone, never the merge: without it a pin
-- against station would pass as vacuous.
local function order_pinned(merged)
  local fororder = M.map(shallowcopy(merged))
  fororder.station = M.map({ active = true })
  local ordered = M.resolve_order(fororder)
  M.check_pin(ordered)
  return ordered
end

function Station:build(name, as, overrides)
  if self.closed then
    fail('station_no_plugin', 'station is closed')
  end

  local block = getk(self.profile.sdk, name)
  if block == nil then
    fail('station_no_instance', 'no declared instance "' .. name .. '"; declared: [' ..
      table.concat(sortedkeys(self.profile.sdk), ', ') .. ']')
  end
  if getk(block, 'active') == false then
    fail('station_instance_inactive', 'instance "' .. name .. '" is declared with ' ..
      '`active: false`, which bars it from running while keeping it visible in instances()')
  end

  local entry = self:resolve_factory(M.refapi(name), block)

  -- Every path to a constructor comes through here, so the feature check
  -- does too, the call's own features included.
  local overmap = type(overrides) == 'table' and overrides or {}
  local given = M.featuremap(getk(overmap, 'feature'))
  local extra = M.map({})
  for fname, fentry in pairs(given) do
    if 'station' ~= fname then
      extra[fname] = fentry
    end
  end
  local merged = M.feature_merge({ self:features_of(name).merged, extra })
  local faults = M.feature_check(merged, entry.descriptor)
  if #faults > 0 then
    fail(faults[1].code, M.fault_messages(faults))
  end

  -- The list form carries the resolved order to the constructor. Station
  -- places its own entry, and a caller's per-call one rides on it.
  local ordered = {}
  for _, o in ipairs(order_pinned(merged)) do
    if 'station' ~= o.name then
      ordered[#ordered + 1] = o
    end
  end
  local feature = M.feature_compose(ordered)
  if M.ismap(given.station) then
    local own = M.map(shallowcopy(given.station))
    own.name = 'station'
    feature[#feature + 1] = own
  end

  local opts = M.instance_options(block, overmap)
  opts.feature = feature

  -- The alias, not its fields, so every lookup finds the declared block.
  if as ~= nil and as ~= name then
    self.alias_of[as] = name
  end

  -- The instance name reaches the adapter as on the imperative path
  -- (7.5), and the carried adapter rides extend, as on connect().
  local names = { instance = as or name }
  local ref = M.named_ref(named_of({ feature = feature }, names))
  return construct_with(entry.construct, assemble(self, ref, names, opts, true))
end

-- 6.2's paths in order: Station.provide, then the loader.
function Station:resolve_factory(api, block)
  local direct = M.factory_for(api)
  if direct ~= nil then
    return direct
  end
  local pkg = self:loader_package(api, block)
  if pkg ~= nil then
    load_sync(api, pkg, getk(block, 'export'))
    local loaded = M.factory_for(api)
    if loaded ~= nil then
      return loaded
    end
  end
  fail('station_no_factory', 'no factory for api "' .. api .. '"; either call ' ..
    'station.provide("' .. api .. '", { construct = ..., config = ... }), or set `api.' ..
    api .. '.package` so the loader can require it')
end

-- `package` names code, so it is honoured from repo-scoped config alone
-- (6.3); a user-level one is ignored with a warning.
function Station:loader_package(api, block)
  local pkg = getk(block, 'package')
  if type(pkg) ~= 'string' or pkg == '' or self.opts.load == false then
    return nil
  end
  if not self.repo_scoped then
    self:_emit({
      t = now_ms(), kind = 'station', plugin = api, api = api,
      meta = {
        warn = 'ignoring `package` for api "' .. api .. '": it came from a user-level ' ..
          'station.json, which is outside the repo\'s review boundary; everything else ' ..
          'in that config still applies',
      },
    })
    return nil
  end
  return pkg
end

-- require is synchronous, so load() is a preload at startup rather than
-- a step sdk() needs first.
function Station:load()
  if self.opts.load == false then
    return
  end
  for _, name in ipairs(sortedkeys(self.profile.sdk)) do
    local block = self.profile.sdk[name]
    local api = M.refapi(name)
    if getk(block, 'active') ~= false and M.factory_for(api) == nil then
      local pkg = self:loader_package(api, block)
      if pkg ~= nil then
        load_sync(api, pkg, getk(block, 'export'))
      end
    end
  end
end

-- The merged, ordered feature set of one instance, with the config level
-- that set each value (8.7): the last writer per feature and key wins.
function Station:features_of(name)
  local ref = self:declared_ref(name)
  local api = M.refapi(ref)

  local profiles = getk(self.raw, 'profiles')
  local base = getk(profiles, 'default')
  base = M.ismap(base) and base or {}
  local pname = self.profile.name
  local overlay = 'default' ~= pname and getk(profiles, pname) or nil
  overlay = M.ismap(overlay) and overlay or {}

  local levels = {
    'default.feature', 'default.api', 'default.sdk',
    pname .. '.feature', pname .. '.api', pname .. '.sdk',
  }
  local sources = M.feature_sources(base, overlay, api, ref)
  local from = M.map({})
  for i, src in ipairs(sources) do
    if M.ismap(src) then
      for fname, fentry in pairs(src) do
        if M.ismap(fentry) then
          from[fname] = from[fname] or M.map({})
          for key in pairs(fentry) do
            from[fname][key] = levels[i]
          end
        end
      end
    end
  end
  local merged = M.feature_merge(sources)

  -- The policy budget rides ratelimit (design station.md 16): rps is the
  -- bucket's refill rate, concurrency its burst. Policy wins on exactly
  -- the keys it sets.
  local budget = getk(getk(self:block_for(name), 'policy'), 'budget')
  if M.ismap(budget) then
    local entry = M.map(shallowcopy(M.ismap(merged.ratelimit) and merged.ratelimit or nil))
    from.ratelimit = from.ratelimit or M.map({})
    entry.active = true
    from.ratelimit.active = 'policy.budget'
    if getk(budget, 'rps') ~= nil then
      entry.rate = budget.rps
      from.ratelimit.rate = 'policy.budget'
    end
    if getk(budget, 'concurrency') ~= nil then
      entry.burst = budget.concurrency
      from.ratelimit.burst = 'policy.budget'
    end
    merged.ratelimit = entry
  end

  local ordered = order_pinned(merged)

  local names = M.list({})
  for i, o in ipairs(ordered) do
    names[i] = o.name
  end
  return { ordered = names, merged = merged, from = from }
end

-- The fleet view: instance by feature (8.7). A string is shorthand for
-- an instance or an api; `feature` narrows each row to that feature.
function Station:features(filter)
  local loose = type(filter) == 'string'
  local f = type(filter) == 'table' and filter or {}
  local rows = {}
  for _, row in ipairs(self:instances()) do
    local keep
    if loose then
      keep = row.name == filter or row.api == filter
    else
      keep = (f.instance == nil or row.name == f.instance or row.api == f.instance)
        and (f.api == nil or row.api == f.api)
    end
    if keep then
      local of = self:features_of(row.name)
      rows[#rows + 1] = {
        instance = row.name, api = row.api,
        ordered = of.ordered, merged = of.merged, from = of.from,
      }
    end
  end

  local want = f.feature
  if want == nil then
    return rows
  end
  local narrow = {}
  for _, row in ipairs(rows) do
    if row.merged[want] ~= nil then
      local ordered = M.list({})
      for _, n in ipairs(row.ordered) do
        if n == want then
          ordered[#ordered + 1] = n
        end
      end
      narrow[#narrow + 1] = {
        instance = row.instance, api = row.api, ordered = ordered,
        merged = M.map({ [want] = row.merged[want] }),
        from = M.map({ [want] = row.from[want] or M.map({}) }),
      }
    end
  end
  return narrow
end

-- Every ACTIVE declared instance resolved and built, for CI: failures
-- deferred to first use become one report. The feature check runs first
-- and builds nothing.
function Station:check()
  local ok, failed = {}, {}
  for _, row in ipairs(self:instances()) do
    if row.active then
      local faults = nil
      local good, err = pcall(function()
        local entry = M.factory_for(row.api)
        if entry ~= nil then
          local found = M.feature_check(self:features_of(row.name).merged, entry.descriptor)
          if #found > 0 then
            faults = found
          end
        end
        if faults == nil then
          self:sdk(row.name)
        end
      end)
      if not good then
        failed[#failed + 1] = {
          name = row.name,
          code = M.is_station_error(err) and err.code or nil,
          message = tostring(err),
        }
      elseif faults ~= nil then
        failed[#failed + 1] = {
          name = row.name, code = faults[1].code, message = M.fault_messages(faults),
        }
      else
        ok[#ok + 1] = row.name
      end
    end
  end
  return { ok = ok, failed = failed }
end

-- Resolve the secrets of the ACTIVE declared instances, or of exactly
-- the names given, inactive included (5.5). One lookup per distinct
-- secret name; a name nobody declared or registered is a miss.
function Station:warm(names)
  local wanted = {}
  if type(names) == 'table' then
    for i, n in ipairs(names) do
      wanted[i] = n
    end
  else
    for _, row in ipairs(self:instances()) do
      if row.active then
        wanted[#wanted + 1] = row.name
      end
    end
  end

  local warmed, missed, bysecret, secrets = {}, {}, {}, {}
  for _, name in ipairs(wanted) do
    local entry = self.registry[name]
    if entry == nil and getk(self.profile.sdk, name) == nil then
      missed[#missed + 1] = name
    elseif (entry ~= nil and 'R2' == entry.rung) or
        'proxy' == getk(self:block_for(name), 'resolve') then
      -- R2 runs no chain here: warm means the proxy holds a grant for it.
      local into = self:_granted(name, entry) and warmed or missed
      into[#into + 1] = name
    elseif self.broker:hoisted(name) then
      -- A hoisted credential answers for its own instance alone.
      warmed[#warmed + 1] = name
    else
      local secretname = entry ~= nil and entry.secretname or nil
      if secretname == nil then
        secretname = M.secretname_of(self:declared_ref(name), 0,
          getk(self:block_for(name), 'secret'))
      end
      if bysecret[secretname] == nil then
        bysecret[secretname] = {}
        secrets[#secrets + 1] = secretname
      end
      table.insert(bysecret[secretname], name)
    end
  end

  for _, secretname in ipairs(secrets) do
    local group = bysecret[secretname]
    local good = pcall(function()
      return self.broker:value(group[1], secretname)
    end)
    for _, name in ipairs(group) do
      local into = good and warmed or missed
      into[#into + 1] = name
    end
  end
  table.sort(warmed, bytes_less)
  table.sort(missed, bytes_less)
  return { warmed = warmed, missed = missed }
end

-- Every DECLARED instance (6.1): a lazily built one is active and not
-- yet live.
function Station:instances()
  local out = {}
  for _, name in ipairs(sortedkeys(self.profile.sdk)) do
    local block = self.profile.sdk[name]
    local entry = self.registry[name]
    out[#out + 1] = {
      name = name,
      api = M.refapi(name),
      active = getk(block, 'active') ~= false,
      live = entry ~= nil,
      rung = entry ~= nil and entry.rung or 'none',
      block = block,
    }
  end
  return out
end

function Station:events()
  return self.buffer:events()
end

function Station:tap(fn)
  return self.buffer:tap(fn)
end

function Station:status()
  local link = self.link
  if link ~= nil then
    link:poke()
  end
  local plugins = {}
  for _, p in ipairs(self:plugins()) do
    plugins[#plugins + 1] = { name = p.name, api = p.api, slug = p.slug, rung = p.rung }
  end
  local out = {
    mode = (link ~= nil and link:attached_now()) and 'attached' or 'solo',
    profile = self.profile.name,
    plugins = plugins,
    events = self.buffer:status(),
  }
  -- Env-only, stated where an operator will read it (design 2.2).
  if self.broker:env_only() then
    out.secrets = 'env-only'
  end
  if link ~= nil then
    out.proxy = link:status()
  end
  return out
end

function Station:redact(text)
  return self.broker:scrub(text)
end

function Station:refresh_secrets()
  self.broker:refresh()
end

-- close(): a warning for what validation cannot see - a typo'd key
-- silently configuring nothing is the worst outcome for a
-- secrets-and-policy file - then the proxy's queue flushed and its
-- sessions ended, bounded.
function Station:close()
  if self.closed then
    return
  end
  for _, warn in ipairs(self:_unused()) do
    self:_emit({ t = now_ms(), kind = 'station', meta = { warn = warn } })
  end
  self.closed = true
  reset_if(self)
  if self.link ~= nil then
    self.link:close()
  end
end

-- --- internals ---

function Station:_emit(ev)
  self.buffer:emit(ev)
end

-- A declared instance nothing built, and an api block whose free-form key
-- no instance shares.
function Station:_unused()
  local out, apis, built = {}, {}, {}
  for name in pairs(self.registry) do
    apis[M.refapi(name)] = true
    built[self:declared_ref(name)] = true
  end
  for _, ref in ipairs(sortedkeys(self.profile.sdk)) do
    apis[M.refapi(ref)] = true
    local block = self.profile.sdk[ref]
    if not built[ref]
        and not (type(block) == 'table' and block.active == false) then
      out[#out + 1] = 'declared instance "' .. ref .. '" was never built'
    end
  end
  for _, slug in ipairs(sortedkeys(self.profile.api or {})) do
    if not apis[slug] then
      out[#out + 1] = 'api block "' .. slug .. '" is referenced by no instance'
    end
  end
  return out
end

function Station:_emit_http(slug, corr, fullurl, fetchdef, status, started, bytes)
  local host, _, path = parse_url(fullurl)
  self:_emit({
    t = started, kind = 'http', plugin = slug, api = M.refapi(slug), corr = corr,
    http = {
      method = type(fetchdef) == 'table' and type(fetchdef.method) == 'string' and
        fetchdef.method or 'GET',
      host = host,
      path = path,
      status = status,
      durationMs = now_ms() - started,
      bytes = bytes,
    },
  })
end

function Station:_emit_err(slug, fctx, err)
  local st = type(fctx) == 'table' and type(fctx['station$']) == 'table' and
    fctx['station$'] or nil

  local code = nil
  if type(err) == 'table' and type(err.code) == 'string' and err.code ~= '' then
    code = err.code
  end

  -- The scrub keeps an upstream echo of a credential out of the event
  -- stream (design station.md 7 as revised: exact-value, no length
  -- floor).
  local message
  if type(err) == 'table' and getmetatable(err) == nil and err.msg ~= nil then
    message = tostring(err.msg)
  else
    message = tostring(err == nil and '' or err)
  end

  self:_emit({
    t = now_ms(), kind = 'error', plugin = slug, api = M.refapi(slug),
    corr = st ~= nil and st.corr or nil,
    err = { code = code, message = self:redact(message) },
  })
end


-- ---------------------------------------------------------------------
-- The adapter (design station.md 3), in ONE place: feature_binding() is
-- what both entry paths delegate to -
--  - the GENERATED station feature (sdkgen-station's lua template)
--    calls it from its init and forwards its hook methods;
--  - the library's carried adapter (adapter_feature, the adopt/connect
--    retrofit for SDKs generated without the feature) is a thin shell
--    over the same call.
-- Registration at init, wrap position verified, transport wrapped with
-- copy-on-inject, hooks bridged to op events. Anything changed here
-- changes both paths - which is the point.
-- ---------------------------------------------------------------------

local CORR_SEQ = 0

-- The station wrap marker (ts's __station__ property). Lua functions
-- carry no fields, so the mark lives in a weak-keyed table - keys are
-- garbage-collected with the functions, so entries are never stale.
local WRAP_MARK = setmetatable({}, { __mode = 'k' })

-- Resolve the station a binding names: a live handle, a function
-- closure (how connect/adopt/options ride the handle through the
-- generated make_options, whose clone/merge could flatten a plain
-- table), or nil.
local function resolve_station(handle)
  if type(handle) == 'table' and handle._is_station == true then
    return handle
  end
  if type(handle) == 'function' then
    local ok, station = pcall(handle)
    if ok and type(station) == 'table' and station._is_station == true then
      return station
    end
  end
  return nil
end

-- Resolve the station this activation binds to: an explicit handle in
-- the feature options (connect/adopt and st:options() pass one), else
-- the ambient instance. No station open -> nil: an activated feature
-- with no opened station is an inert no-op that emits nothing and fails
-- nothing (design station.md 3.1).
function M.feature_binding(ctx, fopts)
  fopts = type(fopts) == 'table' and fopts or {}

  local station = resolve_station(fopts.station)
  if station == nil then
    station = M.current()
  end
  if station == nil then
    return nil
  end

  local client = ctx.client

  -- Same construction, second arrival (generated feature + carried
  -- adapter both active on one client): the first bind won, this one is
  -- inert. See Station:_bound_entry.
  if station:_bound_entry(client) ~= nil then
    return nil
  end

  local utility = ctx.utility

  -- Position guard (design station.md 3.3): the wrap must sit
  -- immediately outside the base transport - inside retry/cache/
  -- ratelimit - or its http events stop being wire truth. Position in
  -- client.features IS init order, so verify it and fail loudly.
  --
  -- One lua-specific tolerance (the rb and perl ports', for the same
  -- reason): the generated _make_feature FALLS BACK to an inert base
  -- feature for unknown names, so an activated station entry on a
  -- pre-station SDK adds a stray named "base" (the ts constructor skips
  -- such names instead). A base feature has a no-op init - it can never
  -- wrap or record the transport - so strays are excluded from the
  -- order check, which keeps the guard's actual meaning: nothing that
  -- could wrap sits between the base transport and station.
  local names = {}
  local features = type(client) == 'table' and client.features or nil
  if type(features) == 'table' then
    for _, f in ipairs(features) do
      local name = nil
      if type(f) == 'table' then
        if type(f.name) == 'string' then
          name = f.name
        elseif type(f.get_name) == 'function' then
          local ok, got = pcall(function()
            return f:get_name()
          end)
          if ok and type(got) == 'string' then
            name = got
          end
        end
      end
      names[#names + 1] = name == nil and '' or name
    end
  end
  local order = {}
  for _, name in ipairs(names) do
    if 'base' ~= name then
      order[#order + 1] = name
    end
  end
  local self_at, test_at = nil, nil
  for i, name in ipairs(order) do
    if self_at == nil and 'station' == name then
      self_at = i
    end
    if test_at == nil and 'test' == name then
      test_at = i
    end
  end
  local expected = test_at == nil and 1 or test_at + 1
  if self_at == nil or self_at ~= expected then
    fail('station_wrap_order',
      'station must init immediately after the base transport; ' ..
      'feature order is [' .. table.concat(names, ', ') .. ']')
  end

  -- Registration reads the SDK's options and writes nothing into them:
  -- an SDK reads its options once, before any feature inits (3.6).
  local binding = station:_register(client, ctx.config, ctx.options, fopts.calleropts, fopts)
  local slug = binding.plugin

  -- Wrap the transport. Copy-on-inject (design station.md 5.3) happens
  -- inside Station:_transport; auth-inactive plugins skip credential
  -- planning but the wrap still observes.
  local inner = utility.fetcher
  if WRAP_MARK[inner] then
    fail('station_bound_twice',
      'plugin "' .. slug .. '" already carries a station wrap')
  end
  local wrapped = function(fctx, fullurl, fetchdef)
    return station:_transport(slug, inner, fctx, fullurl, fetchdef)
  end
  WRAP_MARK[wrapped] = true
  utility.fetcher = wrapped

  -- The hook bridge (design station.md 3 item 3): operation semantics
  -- correlated with the HTTP events via a per-operation id carried on
  -- the SDK's own ctx ('station$' - a plain table key). Plain-function
  -- fields taking the op ctx: callers use dot-call.
  local bridge = {
    slug = slug,

    PrePoint = function(opctx)
      CORR_SEQ = CORR_SEQ + 1
      opctx['station$'] = { corr = 'c' .. CORR_SEQ, start = now_ms() }
      -- The SDK short-circuits only on an error of its own making.
      local refused = station:_denied(slug, opctx)
      if refused ~= nil and type(opctx.out) == 'table' then
        opctx.out.point = op_error_from(opctx, refused)
      end
    end,

    PreDone = function(opctx)
      station:_op_event(slug, opctx, M.result_outcome(opctx))
    end,

    PreUnexpected = function(opctx)
      station:_op_event(slug, opctx, 'unexpected')
    end,
  }
  return bridge
end

function M.result_outcome(ctx)
  local result = type(ctx) == 'table' and ctx.result or nil
  if result == nil then
    return 'unknown'
  end
  if result.err ~= nil then
    return 'err'
  end
  if result.ok == false then
    return 'err'
  end
  return 'ok'
end

-- The carried adapter: the retrofit path for SDKs generated without the
-- station feature (design station.md 3.1 adopt). A duck-typed feature
-- table whose init/hooks delegate to feature_binding - it exists so
-- connect/adopt work on any regenerated SDK, and it must stay
-- behaviorally identical to the generated feature template in
-- sdkgen-station. State rides on `self`, never on upvalues: the
-- generated make_options CLONES options.extend, and the cloned table is
-- the instance whose methods actually run. The station handle is a
-- function field for the same reason (function refs survive the clone).
-- The generated constructor adds the active features, test first and the
-- rest by name, and only then the carried adapter, at its anchor or else
-- last.
function M.adapter_anchor(fmap)
  if type(fmap) ~= 'table' then
    return {}
  end
  local names = {}
  if feature_list(fmap) then
    for _, entry in ipairs(fmap) do
      if type(entry) == 'table' and type(entry.name) == 'string'
          and 'station' ~= entry.name and entry.active == true then
        names[#names + 1] = entry.name
      end
    end
  else
    for name, entry in pairs(fmap) do
      if type(name) == 'string' and 'station' ~= name and type(entry) == 'table'
          and entry.active == true then
        names[#names + 1] = name
      end
    end
    -- As the generated constructor sorts them, so by the locale.
    table.sort(names)
  end
  for _, name in ipairs(names) do
    if 'test' == name then
      return { __after__ = 'test' }
    end
  end
  if #names == 0 then
    return {}
  end
  return { __before__ = names[1] }
end

-- A construction path hands the handle its activation entry carries; a
-- caller may hand the Station.
function M.adapter_feature(station, calleropts)
  local handle = station
  if type(station) ~= 'function' then
    handle = function()
      return station
    end
  end
  local feature = {
    name = 'station',
    version = '0.0.1',
    active = true,
    _binding = nil,
    _station = handle,
    _calleropts = calleropts,
    _options = M.adapter_anchor(type(calleropts) == 'table' and calleropts.feature or nil),
  }

  function feature.get_name(self)
    return self.name
  end

  function feature.get_version(self)
    return self.version
  end

  function feature.get_active(self)
    return self.active
  end

  function feature.init(self, ctx, fopts)
    local merged = shallowcopy(fopts)
    merged.station = self._station
    merged.calleropts = self._calleropts
    self._binding = M.feature_binding(ctx, merged)
  end

  function feature.PrePoint(self, ctx)
    if self._binding ~= nil then
      self._binding.PrePoint(ctx)
    end
  end

  function feature.PreDone(self, ctx)
    if self._binding ~= nil then
      self._binding.PreDone(ctx)
    end
  end

  function feature.PreUnexpected(self, ctx)
    if self._binding ~= nil then
      self._binding.PreUnexpected(ctx)
    end
  end

  return feature
end


return M
