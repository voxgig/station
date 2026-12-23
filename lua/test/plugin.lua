-- RUN: lua5.4 test/plugin.lua
-- RUN-SOME: lua5.4 test/plugin.lua 'plugin: a band orders by its value and keeps it'
--
-- W8.4: the ref grammar, the feature order and the option ladder are
-- voxgig/plugin's, from the copy of its lua port the module carries.
-- These hold station's side of each call.

package.path = 'src/?.lua;' .. package.path
dofile((arg[0]:match('^(.*)/') or '.') .. '/structhome.lua')
dofile((arg[0]:match('^(.*)/') or '.') .. '/sekretohome.lua')

local st = require('voxgig_station')

local ONLY = arg[1]
local PASSCOUNT = 0
local FAILCOUNT = 0

local function testcase(name, body)
  if ONLY ~= nil and name ~= ONLY then
    return
  end
  st.reset()
  local ok, err = pcall(body)
  if ok then
    PASSCOUNT = PASSCOUNT + 1
    print('ok   - ' .. name)
  else
    FAILCOUNT = FAILCOUNT + 1
    print('FAIL - ' .. name)
    print('       ' .. tostring(err))
  end
end

local function check(cond, msg)
  if not cond then
    error(msg or 'check failed', 2)
  end
end

local function checkeq(got, want, msg)
  if got ~= want then
    error((msg or 'not equal') .. '\n  expected: ' .. tostring(want) ..
      '\n  actual:   ' .. tostring(got), 2)
  end
end

-- The error body raised, which must be station's.
local function raised(body)
  local ok, err = pcall(body)
  check(not ok, 'expected a raise')
  check(st.is_station_error(err), 'expected a station error, got: ' .. tostring(err))
  return err
end

local function starts(text, prefix)
  return string.sub(text, 1, #prefix) == prefix
end

local canon = st.canonical_serialize

local function order_of(text)
  local out = {}
  for i, row in ipairs(st.resolve_order(st.parse_json(text))) do
    out[i] = row.name
  end
  return table.concat(out, ',')
end

local function banded(band)
  return { order = { band = band } }
end

-- The shortest text that reads back as v, a float marked as one.
local function numtext(v)
  if math.type(v) == 'integer' then
    return string.format('%d', v)
  end
  for digits = 1, 17 do
    local text = string.gsub(string.format('%.' .. digits .. 'g', v), ',', '.')
    if tonumber(text) == v then
      return string.find(text, '[.e]') and text or text .. '.0'
    end
  end
end

-- A shape node that takes a map: `$MAP`, a map of its own, or a `$NOF`
-- with such an alternative.
local function mapish(node)
  if '`$MAP`' == node then
    return true
  end
  if st.islist(node) then
    if '`$NOF`' ~= node[1] then
      return false
    end
    for i = 3, #node do
      if mapish(node[i]) then
        return true
      end
    end
    return false
  end
  return st.ismap(node)
end

-- The map-valued keys of a block under `api` or `sdk`, in the grammar,
-- sorted.
local function map_keys(level)
  local block = st.config_shape().profiles['`$CHILD`'][level]['`$CHILD`']
  local out = {}
  for key, node in pairs(block) do
    if mapish(node) then
      out[#out + 1] = key
    end
  end
  table.sort(out)
  return out
end

testcase('plugin: a name outside the ref grammar orders like any other', function()
  checkeq(order_of('{ "two words": { "order": { "after": "Cache!" } }, "Cache!": {}, ' ..
    '"retry": { "order": { "before": "two words" } } }'), 'Cache!,retry,two words')

  -- A constraint names a feature, and plugin would match a ref's name
  -- part too.
  checkeq(order_of('{ "cache$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} }'),
    'cache$eu,log,cache')

  -- `f1` is no feature here, and is the ref the second one goes under.
  checkeq(order_of('{ "first": { "order": { "after": "f1" } }, "second": {}, ' ..
    '"f1": { "active": false } }'), 'first,second')

  local err = raised(function()
    order_of('{ "Z!": { "order": { "after": "x y" } }, "x y": { "order": { "after": "Z!" } }, ' ..
      '"free": {} }')
  end)
  checkeq(err.code, 'station_feature_order')
  checkeq(err.message,
    'station_feature_order: feature ordering constraints form a cycle among [Z!, x y]')
end)

testcase('plugin: a band orders by its value and keeps it', function()
  local rows = st.resolve_order({
    far = banded(1e12),
    test = {},
    station = {},
    whole = banded(7),
    retry = banded(0.5),
    late = banded(0.1 + 0.2),
    soon = banded(0.3),
    cache = banded(-3),
    log = {},
    flat = banded(0.0),
    minus = banded(-0.0),
    trace = {},
  })
  local out = {}
  for i, row in ipairs(rows) do
    out[i] = row.name .. ':' .. numtext(row.band)
  end
  checkeq(table.concat(out, ' '), 'cache:-3 flat:0.0 log:0 minus:-0.0 trace:0 soon:0.3 ' ..
    'late:0.30000000000000004 retry:0.5 whole:7 station:100 test:200 far:1e+12')
end)

-- A rank is small whatever the band, and an integer and a float are
-- told apart exactly.
testcase('plugin: a band of any size orders and keeps it', function()
  local rows = st.resolve_order({
    huge = banded(1e300),
    edge = banded(2.0 ^ 63),
    max = banded(math.maxinteger),
    mid = {},
    min = banded(math.mininteger),
    tiny = banded(-1e300),
  })
  local names, bands = {}, {}
  for i, row in ipairs(rows) do
    names[i] = row.name
    bands[i] = numtext(row.band)
  end
  checkeq(table.concat(names, ','), 'tiny,min,mid,max,edge,huge')
  checkeq(table.concat(bands, ' '), '-1e+300 -9223372036854775808 0 ' ..
    '9223372036854775807 9.223372036854776e+18 1e+300')

  -- Only code can supply NaN. It is below nothing, and nothing is below
  -- it, so it shares the lowest rank.
  local out = {}
  for i, row in ipairs(st.resolve_order({ b = banded(0 / 0), a = banded(-1), c = banded(1) })) do
    out[i] = row.name
  end
  checkeq(table.concat(out, ','), 'a,b,c')
end)

testcase('plugin: a feature freed late takes its place', function()
  -- `alpha` waits for `zed`, then goes ahead of `beta`, which was ready
  -- first.
  checkeq(order_of('{ "alpha": { "order": { "after": "zed" } }, "beta": {}, ' ..
    '"zed": { "order": { "band": -1 } } }'), 'zed,alpha,beta')

  -- Past nine features a position is two digits long.
  local merged, names = {}, {}
  for i = 0, 11 do
    merged['n' .. i] = {}
    names[#names + 1] = 'n' .. i
  end
  table.sort(names)
  local out = {}
  for i, row in ipairs(st.resolve_order(merged)) do
    out[i] = row.name
  end
  checkeq(table.concat(out, ','), table.concat(names, ','))
end)

testcase('plugin: a code-supplied block hands the SDK its values as given', function()
  local function greet(name)
    return 'hi ' .. name
  end
  local Tally = {}
  Tally.__index = Tally
  function Tally.count(self)
    return self.n
  end
  local tally = setmetatable({ n = 3 }, Tally)
  local hosts = st.list({ 'b', 'a' })
  local given = {
    zeta = 1e300,
    big = math.maxinteger,
    nested = { m = { z = true, a = false }, third = 0.1 + 0.2 },
    hosts = hosts,
    greet = greet,
    tally = tally,
    none = st.NULL,
    minus = -0.0,
    empty = {},
    [1] = 'one',
    [true] = 'yes',
  }
  local features = { zz = {}, aa = { retries = 2 } }
  local config = {
    station = 1,
    profiles = {
      default = {
        api = { pad = { base = 'http://base', options = { kept = 'base', zeta = 1 } } },
      },
      live = { sdk = { pad = { options = given, feature = features } } },
    },
  }

  local profile = st.resolve_profile(config, 'live')
  local block = profile.sdk.pad
  local options = block.options

  -- The overlay's options take the place of the base's, whole, and a
  -- map holds its string keys.
  local keys = {}
  for key in pairs(options) do
    keys[#keys + 1] = tostring(key)
  end
  table.sort(keys)
  checkeq(table.concat(keys, ','), 'big,empty,greet,hosts,minus,nested,none,tally,zeta')
  checkeq(options.zeta, 1e300)
  checkeq(canon(block.feature), '{"aa":{"retries":2},"zz":{}}')
  checkeq(math.type(options.big), 'integer')
  checkeq(options.big, math.maxinteger)
  checkeq(1 / options.minus, -math.huge)
  check(rawequal(options.none, st.NULL), 'a present null stays one')
  check(rawequal(options.hosts, hosts), 'a list goes as itself')
  check(rawequal(options.greet, greet), 'a function goes as itself')
  check(rawequal(options.tally, tally), 'an object goes as itself')
  checkeq(options.tally:count(), 3)
  checkeq(options.greet('pad'), 'hi pad')
  checkeq(canon(options.nested), '{"m":{"a":false,"z":true},"third":0.30000000000000004}')
  checkeq(canon(options.empty), '{}')

  -- A map comes back as station's, which dkjson writes as an object
  -- however empty.
  for _, map in ipairs({ block, options, options.empty, options.nested.m }) do
    checkeq(getmetatable(map).__jsontype, 'object')
  end
  checkeq(block.base, 'http://base')

  -- The api level is a report of its own, and holds no instance's block.
  checkeq(canon(profile.api.pad), '{"base":"http://base","options":{"kept":"base","zeta":1}}')
end)

testcase('plugin: a profile resolved without validation refuses a key no ref can be', function()
  for _, case in ipairs({ { 'sdk', 'bad key' }, { 'api', 'a b' } }) do
    local level, key = case[1], case[2]
    local err = raised(function()
      st.resolve_profile({ station = 1, profiles = { default = { [level] = { [key] = {} } } } },
        'default')
    end)
    checkeq(err.code, 'station_instance_api')
    local want = 'station_instance_api: profile "default" ' .. level .. ' "' .. key .. '"'
    check(starts(err.message, want), err.message)
  end

  -- Both faults, in one refusal.
  local both = raised(function()
    st.resolve_profile(st.parse_json('{ "station": 1, "profiles": { "default": { "sdk": ' ..
      '{ "bad key": {} } }, "live": { "api": { "a b": {} } } } }'), 'default')
  end)
  check(string.find(both.message, 'sdk "bad key"', 1, true), both.message)
  check(string.find(both.message, '; profile "live" api "a b"', 1, true), both.message)
end)

testcase('plugin: a ladder refusal is station\'s own', function()
  local err = raised(function()
    st.ladder('bad ref', '', st.ladder_doc('', {}, {}, {}, {}))
  end)
  checkeq(err.code, 'station_instance_api')
  check(starts(err.message, 'station_instance_api: plugin/plugin_bad_name: '), err.message)
end)

testcase('plugin: every map-valued block key replaces, and only those', function()
  -- plugin merges a map deeply unless the shape says otherwise, so a
  -- map-valued key missing here would widen an overlay silently.
  local shape = st.block_shape()
  local keys = {}
  for key, rule in pairs(shape) do
    keys[#keys + 1] = key
    checkeq(canon(rule), '{"$MERGE":"replace"}', key)
  end
  table.sort(keys)
  for _, level in ipairs({ 'api', 'sdk' }) do
    local want = map_keys(level)
    check(#want > 0, level)
    checkeq(table.concat(keys, ','), table.concat(want, ','), level)
  end

  for _, key in ipairs(map_keys('sdk')) do
    local profile = st.resolve_profile(st.parse_json(
      '{ "station": 1, "profiles": { "default": { "api": { "pad": { "' .. key .. '": ' ..
      '{ "a": 1, "b": { "c": 2 } } } }, "sdk": { "pad": {} } }, ' ..
      '"live": { "api": { "pad": { "' .. key .. '": { "b": { "d": 3 } } } } } } }'), 'live')
    checkeq(canon(profile.sdk.pad[key]), '{"b":{"d":3}}', 'sdk ' .. key)
    checkeq(canon(profile.api.pad[key]), '{"b":{"d":3}}', 'api ' .. key)
  end
end)

testcase('plugin: a block that is no map is skipped', function()
  local config = st.parse_json('{ "station": 1, "profiles": { ' ..
    '"default": { "api": { "pad": 5, "pod": { "base": "http://pod" } }, ' ..
    '"sdk": { "pad": "text", "pod": [1], "pid": { "base": "http://pid" } } }, ' ..
    '"live": { "api": { "pod": true }, "sdk": { "pod": null } } } }')

  -- An object is no block either, though only code can supply one; a
  -- map dkjson decoded is.
  config.profiles.live.sdk.pud = setmetatable({ base = 'http://pud' }, { __index = {} })
  config.profiles.live.sdk.pid = setmetatable({ secret = 'pid.live' }, { __jsontype = 'object' })
  local profile = st.resolve_profile(config, 'live')

  checkeq(canon(profile.api), '{"pad":{},"pod":{"base":"http://pod"}}')
  checkeq(canon(profile.sdk), '{"pad":{"active":true,"feature":{}},' ..
    '"pid":{"active":true,"base":"http://pid","feature":{},"secret":"pid.live"},' ..
    '"pod":{"active":true,"base":"http://pod","feature":{}},' ..
    '"pud":{"active":true,"feature":{}}}')
end)

testcase('plugin: the selected profile overlays the base and no other does', function()
  local config = st.parse_json('{ "station": 1, "profiles": { ' ..
    '"default": { "api": { "pad": { "base": "http://api", "secret": "pad.base" } }, ' ..
    '"sdk": { "pad$eu": { "base": "http://eu" } } }, ' ..
    '"live": { "api": { "pad": { "base": "http://live" } }, ' ..
    '"sdk": { "pad$eu": { "secret": "pad.live" } } }, ' ..
    '"other": { "api": { "pad": { "base": "http://other" } }, ' ..
    '"sdk": { "pad$eu": { "base": "http://other-eu" } } } } }')

  -- base.api + base.sdk + overlay.api + overlay.sdk, lowest first: the
  -- overlay's api block outranks the base's sdk block.
  local live = st.resolve_profile(config, 'live')
  checkeq(canon(live.sdk['pad$eu']),
    '{"active":true,"base":"http://live","feature":{},"secret":"pad.live"}')
  checkeq(canon(live.api.pad), '{"base":"http://live","secret":"pad.base"}')

  local base = st.resolve_profile(config, 'default')
  checkeq(canon(base.sdk['pad$eu']),
    '{"active":true,"base":"http://eu","feature":{},"secret":"pad.base"}')
  checkeq(canon(base.api.pad), '{"base":"http://api","secret":"pad.base"}')
end)

testcase('plugin: a name reaches the grammar whole', function()
  check(not st.check_name('a\0b'))
  check(not st.check_tag('1\0'))
  check(not st.check_name(nil))
  check(not st.check_tag(nil))
  check(not st.check_name(7))
  check(not st.check_tag(7))
  check(not st.check_name({}))
  check(not st.check_tag(false))
  check(not st.check_name(''))
  check(st.check_tag(''))
  check(st.check_name(string.rep('a', 1024)))
  check(not st.check_name(string.rep('a', 1025)))
  check(st.check_tag(string.rep('0', 1024)))
  check(not st.check_tag(string.rep('0', 1025)))

  -- A letter is an ASCII letter, and a byte that is not UTF-8 is no
  -- letter either.
  for _, name in ipairs({ 'caf\u{e9}', 'cafe\u{301}', '\u{212a}', '\u{ff41}', '\xff',
    'caf\xe9', 'a\xc0\x80' }) do
    check(not st.check_name(name), name)
    check(not st.check_tag(name), name)
    checkeq(raised(function()
      st.instance_ref(name, {})
    end).code, 'station_instance_api')
  end
end)

-- A generated SDK installs this module as one file, and finds plugin
-- under plugin's own names only where its `secrets` feature carries it.
testcase('plugin: the module carries plugin, and loads with nothing else on the path', function()
  local first = -1
  while arg[first - 1] ~= nil do
    first = first - 1
  end
  local lua = arg[first]
  local script = "package.path = 'src/?.lua'; package.cpath = ''; " ..
    "local st = require('voxgig_station'); " ..
    "assert(st.check_name('a') and not st.check_tag('a b')); " ..
    "assert('b' == st.resolve_order({ a = { order = { after = 'b' } }, b = {} })[1].name); " ..
    "assert('x' == st.resolve_profile({ station = 1, profiles = { default = " ..
    "{ sdk = { pad = { base = 'x' } } } } }, 'default').sdk.pad.base); " ..
    "for name in pairs(package.loaded) do " ..
    "assert(not string.find(name, 'plugin', 1, true), name) end; " ..
    "io.write('carried')"
  local pipe = io.popen(lua .. " -e \"" .. script .. "\" 2>&1")
  local out = pipe:read('a')
  pipe:close()
  checkeq(out, 'carried')
end)

print('')
print(PASSCOUNT .. ' passed, ' .. FAILCOUNT .. ' failed')
if FAILCOUNT > 0 then
  os.exit(1)
end
