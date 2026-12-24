-- RUN: lua5.4 test/declarative.lua
-- RUN-SOME: lua5.4 test/declarative.lua 'sdk caches'
--
-- The declarative front door (station design 6.2, 6.3, 6.4, 8.7): the
-- cases that need a constructor to call. The pure halves are the
-- corpus's.

package.path = 'src/?.lua;' .. package.path
dofile((arg[0]:match('^(.*)/') or '.') .. '/structhome.lua')
local SEKRETO = dofile((arg[0]:match('^(.*)/') or '.') .. '/sekretohome.lua')

local st = require('voxgig_station')

local ONLY = arg[1]
local PASSCOUNT = 0
local FAILCOUNT = 0

-- The broker reads the environment through os.getenv, which Lua cannot
-- set: a case writes ENV instead.
local ENV = {}
local getenv = os.getenv
os.getenv = function(key)
  local v = ENV[key]
  if v == false then
    return nil
  end
  if v ~= nil then
    return v
  end
  return getenv(key)
end

local SECRET = 'STATIONTEST_ONE_APIKEY'

local function testcase(name, body)
  if ONLY ~= nil and name ~= ONLY then
    return
  end
  st.reset()
  st.reset_factories()
  ENV = {}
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

-- A case for one broker: the suite runs once with sekreto, once without.
local function modecase(mode, name, body)
  if ('sekreto' == mode) == (SEKRETO ~= nil) then
    testcase(name, body)
  elseif ONLY == nil or ONLY == name then
    print('skip - ' .. name .. ': runs ' .. ('sekreto' == mode and 'with' or 'without') .. ' sekreto')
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

local function has(text, part)
  return type(text) == 'string' and string.find(text, part, 1, true) ~= nil
end

-- The code and message of what body raised, or '' and '' when it did not.
local function failure(body)
  local ok, err = pcall(body)
  if ok then
    return '', ''
  end
  if st.is_station_error(err) then
    return err.code, err.message
  end
  return '?', tostring(err)
end

local function joined(list, key)
  local out = {}
  for i, v in ipairs(list) do
    out[i] = key == nil and tostring(v) or tostring(v[key])
  end
  return table.concat(out, ',')
end

local function warnings(events)
  local out = {}
  for _, ev in ipairs(events) do
    local warn = type(ev.meta) == 'table' and ev.meta.warn or nil
    if type(warn) == 'string' then
      out[#out + 1] = warn
    end
  end
  return out
end

-- A station over one profile, the env provider first: `extra` is the
-- rest of the profile, as JSON text.
local function config_station(text, opts)
  opts = opts or {}
  opts.config = st.parse_config(text)
  opts.proxy = 'off'
  return st.new(opts)
end

local function profile_station(extra)
  return config_station('{ "station": 1, "profiles": { "default": { "secrets": ' ..
    '{ "providers": [ { "kind": "env" } ] }' .. (extra or '') .. ' } } }')
end

local function sdk_config(name, slug, feature)
  return {
    main = { name = name, slug = slug, version = '0.0.1', target = 'lua' },
    feature = feature or { test = {} },
    options = {
      base = 'http://localhost:8000',
      auth = { prefix = '' },
      entity = { todo = {} },
    },
  }
end

-- A generated package's constructor, standing in: the client keeps the
-- options it was built with and its features in the order the list form
-- gives, and binds through the station entry, where the instance name
-- rides (design 7.5), as the generated feature does.
local function fake_construct(config, seen)
  return function(options)
    if seen ~= nil then
      seen[#seen + 1] = options
    end
    local names, byname = {}, {}
    if st.islist(options.feature) then
      for _, f in ipairs(options.feature) do
        names[#names + 1] = f.name
        byname[f.name] = f
      end
    else
      for k, v in pairs(options.feature or {}) do
        names[#names + 1] = k
        byname[k] = v
      end
      table.sort(names)
    end
    local client = { mode = 'live', features = {} }
    for i, n in ipairs(names) do
      client.features[i] = { name = n }
    end
    local utility = { fetcher = function()
      return { status = 200, headers = {} }, nil
    end }
    local ctx = { client = client, utility = utility, options = options, config = config }
    if byname.station == nil then
      st.fail('station_no_plugin', 'the options carry no station')
    end
    st.feature_binding(ctx, byname.station)
    client.names = joined(names)
    client.feature = byname
    client.options = options
    client.utility = utility
    return client
  end
end

local function provide(config, seen)
  config = config or sdk_config('Taskpad', 'taskpad')
  return st.provide(config.main.slug, { construct = fake_construct(config, seen), config = config })
end

-- One request through the instance's transport; the inner fetcher keeps
-- what reached the wire.
local function through(station, name, url, headers)
  local sent = {}
  local inner = function(_fctx, _url, fetchdef)
    sent[#sent + 1] = fetchdef
    return { status = 200, headers = {} }, nil
  end
  local res, err = station:_transport(name, inner, { client = { mode = 'live' } }, url,
    { method = 'GET', headers = headers or {} })
  return res, err, sent[1]
end

local function tempdir()
  local path = os.tmpname()
  os.remove(path)
  assert(os.execute('mkdir -p "' .. path .. '"'))
  return path
end

local function writefile(path, text)
  local handle = assert(io.open(path, 'w'))
  handle:write(text)
  handle:close()
end

-- Modules written for the loader to require, gone again after the case.
local function modules(files, body)
  local dir = tempdir()
  for name, text in pairs(files) do
    writefile(dir .. '/' .. name .. '.lua', text)
  end
  local path = package.path
  package.path = dir .. '/?.lua;' .. path
  local ok, err = pcall(body, dir)
  package.path = path
  for name in pairs(files) do
    package.loaded[name] = nil
  end
  os.execute('rm -rf "' .. dir .. '"')
  if not ok then
    error(err, 0)
  end
end

local PAD = [[
local Pad = {}
function Pad.new(options)
  return { options = options, built = 'pad' }
end
return Pad
]]

local function padconfig(slug)
  return 'main = { name = "Pad", slug = "' .. slug .. '", version = "0.0.1", target = "lua" }, ' ..
    'options = { base = "http://localhost:8000", auth = { prefix = "" } }, ' ..
    'feature = { test = {} }'
end


-- ---------------------------------------------------------------------
-- The factory table
-- ---------------------------------------------------------------------

testcase('provide is idempotent and conflicts loudly', function()
  local config = sdk_config('Taskpad', 'taskpad')
  local construct = fake_construct(config)
  local first = st.provide('taskpad', { construct = construct, config = config })
  local again = st.provide('taskpad', { construct = construct, config = config })
  checkeq(first, again, 'the same pair again is a no-op')
  checkeq(joined(st.provided()), 'taskpad')

  -- Normalized at provide time, so check() reads the feature schema with
  -- nothing constructed.
  checkeq(first.descriptor.slug, 'taskpad')

  checkeq(failure(function()
    st.provide('taskpad', { construct = function() end, config = config })
  end), 'station_factory_conflict')
  checkeq(failure(function()
    st.provide('taskpad', { construct = construct, config = sdk_config('Other', 'taskpad') })
  end), 'station_factory_conflict', 'one constructor with another config is another build')

  -- A generated main module is a class with new(options).
  local seen = nil
  local Pad = { new = function(options)
    seen = options
    return { pad = true }
  end }
  st.provide('pad', { construct = Pad, config = sdk_config('Pad', 'pad') })
  local station = profile_station(', "sdk": { "pad$eu": {} }')
  check(station:sdk('pad$eu').pad, 'built by new')
  checkeq(seen.feature[1].name, 'station', 'in sdkgen\'s list form, init order')
  checkeq(seen.feature[1].instance, 'pad$eu')

  local code, message = failure(function()
    st.provide('bad', { construct = 'nope', config = sdk_config('Bad', 'bad') })
  end)
  checkeq(code, '?')
  check(has(message, '`construct` must be a function'), message)
end)

testcase('order: an entry that is not a map is active unless it is false', function()
  checkeq(joined(st.resolve_order({ a = st.NULL, b = true, c = false }), 'name'), 'a,b')
end)

testcase('order: equal bands go by name, as a table keeps no declared order', function()
  local ordered = st.resolve_order({ zeta = {}, alpha = {}, mid = { order = { band = -1 } } })
  checkeq(joined(ordered, 'name'), 'mid,alpha,zeta')
end)

testcase('the declared order reaches the constructor as init order', function()
  provide(sdk_config('Taskpad', 'taskpad', { ratelimit = {}, retry = {}, test = {} }))
  local station = profile_station(', "sdk": { "taskpad": { "feature": { "retry": ' ..
    '{ "retries": 2 }, "ratelimit": { "order": { "before": "retry" } } } } }')

  -- ratelimit outside retry, so retry initialises first.
  checkeq(station:sdk('taskpad').names, 'station,retry,ratelimit')

  local tuned = station:create('taskpad', st.parse_config(
    '{ "feature": { "retry": { "retries": 5 }, "test": {} } }'))
  checkeq(tuned.names, 'test,station,retry,ratelimit', 'a per-call feature joins the order')
  checkeq(tuned.feature.retry.retries, 5, 'the per-call option wins')
  checkeq(tuned.feature.retry.active, true, 'merged entries stay active')

  local listed = station:create('taskpad', st.parse_config(
    '{ "feature": [{ "name": "retry", "retries": 7 }] }'))
  checkeq(listed.feature.retry.retries, 7, 'the list form is read too')
end)

testcase('close warns of what no instance used', function()
  provide()
  local station = profile_station(', "api": { "taskpad": { "base": "http://s" }, ' ..
    '"tsakpad": { "base": "http://t" }, "pets": {}, "billing": {} }, "sdk": { ' ..
    '"taskpad$eu": {}, "taskpad$us": {}, "taskpad$ca": {}, "pets$off": { "active": false } }')

  station:sdk('taskpad$eu')
  station:create('taskpad$ca')
  st.feature_binding({
    client = { mode = 'live', features = { { name = 'station' } } },
    config = sdk_config('Billing', 'billing'), options = {}, utility = {},
  }, { station = function() return station end, calleropts = {} })

  local before = #station:events()
  station:close()
  local after = {}
  for i, ev in ipairs(station:events()) do
    if i > before then
      after[#after + 1] = ev
    end
  end
  checkeq(table.concat(warnings(after), '|'),
    'declared instance "taskpad$us" was never built|' ..
    'api block "tsakpad" is referenced by no instance')
end)

testcase('sdk caches, create autotags, and the alias carries the block', function()
  provide()
  local station = profile_station(', "sdk": { "taskpad": { "base": "http://declared", ' ..
    '"secret": "declared.name", "policy": { "hosts": ["api.test"] } } }')

  local one = station:sdk('taskpad')
  checkeq(station:sdk('taskpad'), one, 'sdk() caches by name')

  -- The registry is keyed by the INSTANCE.
  checkeq(joined(station:plugins(), 'name'), 'taskpad')
  checkeq(station:plugins()[1].secretname, 'declared.name')

  -- create() is UNCACHED and takes the lowest free integer tag.
  local extra = station:create('taskpad')
  check(extra ~= one, 'create() is uncached')
  checkeq(joined(station:plugins(), 'name'), 'taskpad,taskpad$1')

  -- The alias carries the block, not just the secret: its hosts govern
  -- the tagged instance's transport.
  local tagged = station:plugins()[2]
  checkeq(tagged.secretname, 'declared.name', 'the name follows the DECLARED ref')
  checkeq(tagged.api, 'taskpad')
  checkeq(tagged.slug, 'taskpad')
  local _, err = through(station, 'taskpad$1', 'http://elsewhere.test/x')
  checkeq(err.code, 'station_host_allow')

  -- The status page names the instance each row is keyed by.
  local row = station:status().plugins[2]
  checkeq(row.name .. ' ' .. row.api .. ' ' .. row.slug, 'taskpad$1 taskpad taskpad')

  -- A tag a profile declares is never assigned to another client.
  local reserved = profile_station(', "sdk": { "taskpad": {}, "taskpad$1": {} }')
  reserved:create('taskpad')
  checkeq(joined(reserved:plugins(), 'name'), 'taskpad$2')
  checkeq(reserved:plugins()[1].secretname, st.secretname_default('taskpad'))
end)

testcase('build refuses unknown, inactive and factoryless instances', function()
  local station = profile_station(', "sdk": { "taskpad": {}, "off": { "active": false } }')

  local code, message = failure(function()
    station:sdk('nope')
  end)
  checkeq(code, 'station_no_instance')
  check(has(message, 'declared: [off, taskpad]'), message)

  checkeq(failure(function()
    station:sdk('off')
  end), 'station_instance_inactive')

  code, message = failure(function()
    station:sdk('taskpad')
  end)
  checkeq(code, 'station_no_factory')
  check(has(message, 'station.provide("taskpad"'), message)
  check(has(message, '`api.taskpad.package`'), message)

  station:close()
  checkeq(failure(function()
    station:sdk('taskpad')
  end), 'station_no_plugin')
end)


-- ---------------------------------------------------------------------
-- The loader
-- ---------------------------------------------------------------------

testcase('the loader requires the package and reads the factory off it', function()
  modules({
    stationtest_alias = 'return { SDK = (function()\n' .. PAD .. 'end)(), config = { ' ..
      padconfig('alias') .. ' } }',
    stationtest_named = 'return { Custom = (function()\n' .. PAD .. 'end)(), CONFIG = ' ..
      'function() return { ' .. padconfig('named') .. ' } end }',
    stationtest_camel = 'return { CamelCaseSDK = (function()\n' .. PAD .. 'end)(), ' ..
      'config = { ' .. padconfig('camel-case') .. ' } }',
  }, function()
    local station = profile_station(', "api": { ' ..
      '"alias": { "package": "stationtest_alias" }, ' ..
      '"named": { "package": "stationtest_named", "export": "Custom" }, ' ..
      '"camel-case": { "package": "stationtest_camel" } }, ' ..
      '"sdk": { "alias": {}, "named": {}, "camel-case": {} }')

    for _, name in ipairs({ 'alias', 'named', 'camel-case' }) do
      local client = station:sdk(name)
      checkeq(client.built, 'pad', name)
      checkeq(client.options.feature[1].instance, name, name)
    end
    checkeq(joined(st.provided()), 'alias,camel-case,named')
    checkeq(st.factory_for('named').descriptor.slug, 'named', 'the config came along')
  end)
end)

testcase('a generated module is its class, and its config is config_shared', function()
  modules({
    stationtest_gen_sdk = PAD,
    config_shared = 'local c = { ' .. padconfig('gen') .. ' }\nreturn function() return c end',
  }, function()
    local station = profile_station(', "api": { "gen": { "package": "stationtest_gen_sdk" } }, ' ..
      '"sdk": { "gen": {} }')
    checkeq(station:sdk('gen').built, 'pad')
    checkeq(st.factory_for('gen').descriptor.slug, 'gen')

    -- config_shared belongs to one generated SDK per Lua state.
    local other = profile_station(', "api": { "nope": { "package": "stationtest_gen_sdk" } }, ' ..
      '"sdk": { "nope": {} }')
    local code, message = failure(function()
      other:sdk('nope')
    end)
    checkeq(code, 'station_sdk_load')
    check(has(message, 'config_shared on package.path is api "gen"'), message)
  end)
end)

testcase('the loader says what it could not find', function()
  modules({
    stationtest_bare = 'return { config = { ' .. padconfig('bare') .. ' } }',
    stationtest_noconfig = PAD,
    stationtest_raises = 'error("broken at load")',
  }, function()
    local station = profile_station(', "api": { ' ..
      '"bare": { "package": "stationtest_bare" }, ' ..
      '"noconfig": { "package": "stationtest_noconfig" }, ' ..
      '"raises": { "package": "stationtest_raises" }, ' ..
      '"absent": { "package": "stationtest_absent" } }, ' ..
      '"sdk": { "bare": {}, "noconfig": {}, "raises": {}, "absent": {} }')

    local code, message = failure(function()
      station:sdk('bare')
    end)
    checkeq(code, 'station_sdk_load')
    check(has(message, 'tried [SDK, BareSDK] and the module itself'), message)

    code, message = failure(function()
      station:sdk('noconfig')
    end)
    checkeq(code, 'station_sdk_load')
    check(has(message, 'no `config`'), message)

    code, message = failure(function()
      station:sdk('raises')
    end)
    checkeq(code, 'station_sdk_load')
    check(has(message, 'broken at load'), message)

    code, message = failure(function()
      station:sdk('absent')
    end)
    checkeq(code, 'station_sdk_load')
    check(has(message, 'package "stationtest_absent" could not be loaded'), message)
  end)
end)

testcase('a package registering a conflicting factory says so in its own words', function()
  provide(sdk_config('Taskpad', 'taskpad'))
  modules({
    stationtest_conflict = 'local st = require("voxgig_station")\n' ..
      'st.provide("other", { construct = function() end, config = {} })\n' ..
      'st.provide("other", { construct = function() end, config = {} })\nreturn {}',
  }, function()
    local station = profile_station(', "api": { "other": { "package": ' ..
      '"stationtest_conflict" } }, "sdk": { "other": {} }')
    checkeq(failure(function()
      station:sdk('other')
    end), 'station_factory_conflict')
  end)
end)

testcase('package is a module name, never a path or a URL', function()
  for _, pkg in ipairs({ '', '.x', 'a..b', 'a.', '../x', '/abs', 'a/b', 'a\\b', '~x',
    'http://x', 'a b', '9lives' }) do
    local code, message = failure(function()
      st.check_package('pad', pkg)
    end)
    checkeq(code, 'station_sdk_load', pkg)
    check(has(message, 'must be a module name'), message)
  end
  for _, pkg in ipairs({ 'taskpad_sdk', 'acme.taskpad', 'solar-demo_sdk', '_x.y_1' }) do
    checkeq(st.check_package('pad', pkg), pkg)
  end

  local station = profile_station(', "api": { "pad": { "package": "../../etc/x" } }, ' ..
    '"sdk": { "pad": {} }')
  checkeq(failure(function()
    station:sdk('pad')
  end), 'station_sdk_load')
end)

testcase('a user-level package is ignored, with a warning', function()
  local home = tempdir()
  local repo = tempdir()
  assert(os.execute('mkdir -p "' .. home .. '/.voxgig" "' .. repo .. '/.git"'))
  writefile(home .. '/.voxgig/station.json', '{ "station": 1, "profiles": { "default": ' ..
    '{ "api": { "pad": { "package": "stationtest_never" } }, "sdk": { "pad": {} } } } }')
  ENV.HOME = home

  checkeq(st.config_scope(repo), 'user')
  local station = st.new({ folder = repo, proxy = 'off' })
  local code = failure(function()
    station:sdk('pad')
  end)
  checkeq(code, 'station_no_factory', 'the package was not required')
  local warned = warnings(station:events())
  checkeq(#warned, 1)
  check(has(warned[1], 'ignoring `package` for api "pad"'), warned[1])

  -- The explicit option outranks where the file was found.
  local scoped = st.new({ folder = repo, proxy = 'off', repo_scoped = true })
  checkeq(failure(function()
    scoped:sdk('pad')
  end), 'station_sdk_load', 'a repo-scoped config loads it')

  writefile(repo .. '/station.json', '{ "station": 1 }')
  checkeq(st.config_scope(repo), 'repo')
  ENV.HOME = false
  checkeq(st.config_scope(home), 'none')
  os.execute('rm -rf "' .. home .. '" "' .. repo .. '"')
end)

testcase('load = false turns the loader off, and load() preloads', function()
  modules({
    stationtest_pre = 'return { SDK = (function()\n' .. PAD .. 'end)(), config = { ' ..
      padconfig('pre') .. ' } }',
  }, function()
    local text = '{ "station": 1, "profiles": { "default": { "api": { "pre": ' ..
      '{ "package": "stationtest_pre" } }, "sdk": { "pre": {}, "pre$off": ' ..
      '{ "active": false } } } } }'

    local off = config_station(text, { load = false })
    off:load()
    checkeq(#st.provided(), 0)
    checkeq(failure(function()
      off:sdk('pre')
    end), 'station_no_factory')

    local station = config_station(text)
    station:load()
    checkeq(joined(st.provided()), 'pre', 'preloaded before any sdk()')
    checkeq(#station:plugins(), 0, 'nothing was built')
  end)
end)


-- ---------------------------------------------------------------------
-- Features (8.3-8.7)
-- ---------------------------------------------------------------------

testcase('features_of merges levels and records provenance', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { ' ..
    '"feature": { "retry": { "max": 1, "wait": 100 } }, ' ..
    '"api": { "taskpad": { "feature": { "retry": { "max": 2 } } } }, ' ..
    '"sdk": { "taskpad$test": { "feature": { "retry": { "max": 3 } } } } } } }')

  local set = station:features_of('taskpad$test')
  checkeq(set.merged.retry.max, 3)
  checkeq(set.merged.retry.wait, 100)
  checkeq(set.from.retry.max, 'default.sdk', 'last writer wins')
  checkeq(set.from.retry.wait, 'default.feature')

  -- The implicit `station` row is for ordering only.
  checkeq(joined(set.ordered), 'retry,station')
  checkeq(set.merged.station, nil)
end)

testcase('features_of takes the named profile over the default', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { "feature": ' ..
    '{ "retry": { "max": 1, "wait": 100 } } }, "eu": { "sdk": { "taskpad": { "feature": ' ..
    '{ "retry": { "max": 4 } } } } } } }', { profile = 'eu' })
  local set = station:features_of('taskpad')
  checkeq(set.merged.retry.max, 4, 'the overlay wins')
  checkeq(set.merged.retry.wait, 100, 'the base survives')
  checkeq(set.from.retry.max, 'eu.sdk')
  checkeq(set.from.retry.wait, 'default.feature')
end)

testcase('features_of composes the policy budget into ratelimit', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { "sdk": { ' ..
    '"taskpad": { "feature": { "ratelimit": { "spread": true } }, "policy": { "budget": ' ..
    '{ "rps": 5, "concurrency": 2 } } } } } } }')
  local set = station:features_of('taskpad')
  local rl = set.merged.ratelimit
  checkeq(rl.active, true)
  checkeq(rl.rate, 5)
  checkeq(rl.burst, 2)
  checkeq(rl.spread, true)
  checkeq(set.from.ratelimit.rate, 'policy.budget')
  checkeq(set.from.ratelimit.burst, 'policy.budget')
  checkeq(set.from.ratelimit.active, 'policy.budget')
end)

testcase('the feature check catches unknown features and options', function()
  local descriptor = st.normalize_descriptor(st.parse_config('{ "main": { "name": "Pad", ' ..
    '"slug": "pad" }, "feature": { "retry": { "options": { "max": 1, "maxDelay": 2, "maxage": 3 }, ' ..
    '"strict": true } } }'), nil)
  check(descriptor.features[1].options ~= nil, 'the schema rides the descriptor')

  local faults = st.feature_check(st.parse_config('{ "retry": { "active": true, ' ..
    '"retires": 5, "max": "three" }, "nope": {} }'), descriptor)
  checkeq(joined(faults, 'code'),
    'station_feature_unknown,station_feature_option,station_feature_option',
    'sorted by feature, then by option key')
  check(has(faults[1].message, 'it declares [retry]'), faults[1].message)
  check(has(faults[2].message, 'expects number, but found string'), faults[2].message)
  check(has(faults[3].message, 'declares no option "retires"; it declares [max, maxDelay, maxage]'),
    faults[3].message)
  for _, f in ipairs(faults) do
    check(f.key ~= 'active', 'reserved keys are never options')
  end
end)

testcase('the feature check reads optspec and strict', function()
  local descriptor = st.normalize_descriptor(st.parse_config('{ "main": { "name": "Joplin", ' ..
    '"slug": "joplin" }, "feature": { "test": { "options": { "active": false }, "optspec": ' ..
    '{ "entity": "`$MAP`", "net": "`$MAP`" }, "strict": false, "transport": "base" }, ' ..
    '"retry": { "options": { "retries": 2 } } } }'), nil)

  local accepted = st.parse_config('{ "test": { "active": true, "entity": { "note": {} }, ' ..
    '"net": { "offline": true } }, "retry": { "retires": 5 } }')
  checkeq(#st.feature_check(accepted, descriptor), 0)

  local faults = st.feature_check(st.parse_config('{ "test": { "net": "offline" } }'),
    descriptor)
  checkeq(#faults, 1)
  check(has(faults[1].message, 'expects map, but found string'), faults[1].message)
end)

testcase('build runs the feature check', function()
  provide()
  local station = profile_station(', "sdk": { "taskpad": { "feature": { "nosuch": ' ..
    '{ "active": true } } } }')
  local code, message = failure(function()
    station:sdk('taskpad')
  end)
  checkeq(code, 'station_feature_unknown')
  check(has(message, 'no feature "nosuch"'), message)
  checkeq(#station:plugins(), 0, 'nothing was constructed')
end)

testcase('create holds the call\'s own order against station\'s pin', function()
  local seen = {}
  provide(sdk_config('Taskpad', 'taskpad', { ratelimit = {}, retry = {} }), seen)
  local station = profile_station(', "sdk": { "taskpad": {} }')

  for _, feature in ipairs({
    '{ "retry": { "order": { "after": "station" } } }',
    '[{ "name": "ratelimit", "order": { "band": 150 } }]',
  }) do
    local code = failure(function()
      station:create('taskpad', st.parse_config('{ "feature": ' .. feature .. ' }'))
    end)
    checkeq(code, 'station_feature_order', feature)
  end
  checkeq(#seen, 0, 'nothing was constructed')

  local kept = station:create('taskpad', st.parse_config('{ "feature": [{ "name": "retry", ' ..
    '"active": true }, { "name": "ratelimit", "order": { "before": "station" } }] }'))
  checkeq(kept.names, 'station,retry,ratelimit')
end)

testcase('create checks the call\'s own features before constructing', function()
  local seen = {}
  provide(sdk_config('Taskpad', 'taskpad', st.parse_config(
    '{ "retry": { "options": { "max": 3, "wait": 100 }, "strict": true }, "test": {} }')), seen)
  local station = profile_station(', "sdk": { "taskpad": {}, "taskpad$t": {} }')

  local code, message = failure(function()
    station:create('taskpad', st.parse_config('{ "feature": { "ratelimt": { "active": true } } }'))
  end)
  checkeq(code, 'station_feature_unknown')
  check(has(message, 'no feature "ratelimt"'), message)

  code, message = failure(function()
    station:create('taskpad$t', st.parse_config('{ "feature": [{ "name": "retry", "retires": 5 }] }'))
  end)
  checkeq(code, 'station_feature_option')
  check(has(message, 'no option "retires"'), message)
  checkeq(#seen, 0, 'nothing was constructed')

  -- Station's own entry is station's to place, so an SDK that declares no
  -- station feature still takes one per call, and the caller's keys ride
  -- on it.
  local made = station:create('taskpad', st.parse_config('{ "feature": { "station": ' ..
    '{ "active": true, "secret": "per.call" }, "retry": { "max": 5 } } }'))
  checkeq(#seen, 1)
  checkeq(made.feature.retry.max, 5, 'the per-call option reaches the SDK')
  checkeq(joined(station:plugins(), 'name'), 'taskpad$1')
  checkeq(station:plugins()[1].secretname, 'per.call')
end)

testcase('features_of answers an auto-tagged client from its declaration', function()
  provide(sdk_config('Taskpad', 'taskpad', { retry = {}, test = {} }))
  local station = profile_station(', "api": { "taskpad": { "feature": { "retry": ' ..
    '{ "active": true, "max": 1 } } } }, "sdk": { "taskpad$eu": { "feature": ' ..
    '{ "retry": { "max": 4 } } } }')

  local made = station:create('taskpad$eu')
  checkeq(made.feature.station.instance, 'taskpad$1', 'the tag')
  checkeq(made.feature.retry.max, 4, 'built from its declaration')

  local set = station:features_of('taskpad$1')
  checkeq(set.merged.retry.max, 4, 'the tag answers from the block it was built from')
  checkeq(set.from.retry.max, 'default.sdk')
  checkeq(set.from.retry.active, 'default.api')
end)

testcase('the features view narrows rows to the named feature', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { "sdk": { ' ..
    '"pad": { "feature": { "debug": { "level": 2 }, "retry": {} } }, ' ..
    '"pad$eu": { "feature": { "retry": {} } }, ' ..
    '"other": { "feature": { "debug": { "level": 9 } } } } } } }')

  checkeq(#station:features(), 3, 'one row per declared instance')

  -- The string shorthand is loose: this instance or this api.
  checkeq(joined(station:features('pad'), 'instance'), 'pad,pad$eu')

  local rows = station:features({ feature = 'debug' })
  checkeq(joined(rows, 'instance'), 'other,pad')
  checkeq(joined(rows[2].ordered), 'debug')
  checkeq(rows[2].merged.retry, nil, 'the row is narrowed to the feature')
  checkeq(rows[2].from.debug.level, 'default.sdk')

  checkeq(joined(station:features({ api = 'pad' }), 'instance'), 'pad,pad$eu')
  checkeq(joined(station:features({ instance = 'pad$eu' }), 'instance'), 'pad$eu')
end)


-- ---------------------------------------------------------------------
-- instances, check and warm
-- ---------------------------------------------------------------------

testcase('instances reports the declared, and check constructs the active', function()
  provide()
  local station = profile_station(', "sdk": { "taskpad": {}, "taskpad$off": ' ..
    '{ "active": false } }')

  local rows = station:instances()
  checkeq(joined(rows, 'name'), 'taskpad,taskpad$off', 'one row per DECLARED instance')
  checkeq(joined(rows, 'active'), 'true,false')
  checkeq(rows[1].live, false, 'declared, not yet live')

  local report = station:check()
  checkeq(joined(report.ok), 'taskpad')
  checkeq(#report.failed, 0)
  rows = station:instances()
  checkeq(rows[1].live, true, 'check() constructed it')
  checkeq(rows[1].rung, 'R1')
end)

testcase('check turns a deferred failure into one report', function()
  local station = profile_station(', "sdk": { "taskpad": {} }')
  local report = station:check()
  checkeq(#report.ok, 0)
  checkeq(report.failed[1].name, 'taskpad')
  checkeq(report.failed[1].code, 'station_no_factory')
end)

testcase('check reports a feature fault without constructing', function()
  provide()
  local station = profile_station(', "sdk": { "taskpad": { "feature": { "nosuch": ' ..
    '{ "active": true } } } }')
  local report = station:check()
  checkeq(report.failed[1].code, 'station_feature_unknown')
  check(has(report.failed[1].message, 'no feature "nosuch"'), report.failed[1].message)
  checkeq(#station:plugins(), 0, 'nothing was constructed')
end)

local SHARED = ', "api": { "taskpad": { "secret": "stationtest_one.apikey" } }'

testcase('warm resolves declared names and misses the rest', function()
  local blocks = SHARED .. ', "sdk": { "taskpad$eu": {}, "taskpad": {}, "taskpad$US": {}, ' ..
    '"taskpad$off": { "active": false } }'

  local cold = profile_station(blocks)
  local report = cold:warm()
  checkeq(joined(report.warmed), '')
  checkeq(joined(report.missed), 'taskpad,taskpad$US,taskpad$eu')

  ENV[SECRET] = 'v-one'
  local station = profile_station(blocks)
  checkeq(station:redact('[v-one]'), '[v-one]', 'nothing held before warm')
  report = station:warm()
  checkeq(joined(report.warmed), 'taskpad,taskpad$US,taskpad$eu')
  checkeq(joined(report.missed), '')
  checkeq(station:redact('[v-one]'), '[[redacted]]', 'warm resolved into the broker')

  -- An explicit name is an explicit request, inactive included.
  checkeq(joined(station:warm({ 'taskpad$off' }).warmed), 'taskpad$off')

  -- A name nobody declared is a miss, not a lookup.
  report = station:warm({ 'taskpad$prodd' })
  checkeq(joined(report.warmed), '')
  checkeq(joined(report.missed), 'taskpad$prodd')
end)

-- A hoisted credential answers for its own instance alone, so the
-- instance sharing its secret name warms only off the store.
testcase('warm answers a hoisted credential for its own instance alone', function()
  local blocks = SHARED .. ', "sdk": { "taskpad$a": {}, "taskpad$b": {} }'
  local function warm(names)
    local station = profile_station(blocks)
    station:_hoist('taskpad$a', 'sk-resident-a')
    return station:warm(names)
  end

  for _, names in ipairs({ { 'taskpad$a', 'taskpad$b' }, { 'taskpad$b', 'taskpad$a' } }) do
    local report = warm(names)
    checkeq(joined(report.warmed), 'taskpad$a')
    checkeq(joined(report.missed), 'taskpad$b')
  end

  ENV[SECRET] = 'v-one'
  checkeq(joined(warm({ 'taskpad$a', 'taskpad$b' }).warmed), 'taskpad$a,taskpad$b')
end)

testcase('warm asks for the first name a list of secret names writes', function()
  local blocks = ', "api": { "taskpad": { "secret": [ "stationtest_one.apikey", ' ..
    '"stationtest_one.pass" ] } }, "sdk": { "taskpad$a": {}, "taskpad$b": { "secret": [] } }'
  local function warm(env)
    ENV = env
    return profile_station(blocks):warm()
  end

  local report = warm({ [SECRET] = 'k', TASKPAD_B_APIKEY = 'b' })
  checkeq(joined(report.warmed), 'taskpad$a,taskpad$b')
  report = warm({ STATIONTEST_ONE_PASS = 'p', TASKPAD_B_APIKEY = 'b' })
  checkeq(joined(report.warmed), 'taskpad$b')
  checkeq(joined(report.missed), 'taskpad$a')
  report = warm({ [SECRET] = 'k' })
  checkeq(joined(report.warmed), 'taskpad$a')
  checkeq(joined(report.missed), 'taskpad$b')
end)

testcase('every instance sharing a secret reads the one value', function()
  ENV[SECRET] = 'v-one'
  provide()
  local station = profile_station(SHARED .. ', "sdk": { "taskpad": {}, "taskpad$eu": {} }')
  checkeq(joined(station:warm().warmed), 'taskpad,taskpad$eu')

  -- The variable that bootstrapped the cache is gone: each instance reads
  -- the value cached under the secret's name.
  ENV[SECRET] = false
  for _, name in ipairs({ 'taskpad', 'taskpad$eu' }) do
    station:sdk(name)
    local _, err, sent = through(station, name, 'http://localhost:8000/api/todo',
      { authorization = st.placeholder_for(name) })
    checkeq(err, nil, name)
    checkeq(sent.headers.authorization, 'v-one', name)
  end
end)


-- ---------------------------------------------------------------------
-- sekreto resolves the profile's chain (design station.md 5)
-- ---------------------------------------------------------------------

-- `providers` is JSON text; `extra` more sdk blocks beside the one
-- instance every case sends through.
local function chain_station(providers, plugins, extra)
  return config_station('{ "station": 1, "profiles": { "default": { "secrets": ' ..
    '{ "providers": ' .. providers .. ' }' .. SHARED .. ', "sdk": { "taskpad": {}' ..
    (extra or '') .. ' } } } }', { plugins = plugins })
end

local function send_one(station)
  station:sdk('taskpad')
  return through(station, 'taskpad', 'http://localhost:8000/api/todo',
    { authorization = st.placeholder_for('taskpad') })
end

local SCRATCH = {}

local function scratch()
  local dir = tempdir()
  SCRATCH[#SCRATCH + 1] = dir
  return dir
end

local function command_output(command)
  local pipe = io.popen(command)
  local out = pipe:read('a')
  pipe:close()
  return out
end

-- The mini vault's crypto is a native module: sekreto's own build of it,
-- else one built here, else nil and the vault cases skip.
local VAULTLIB = false

local function vaultlib()
  if VAULTLIB ~= false then
    return VAULTLIB
  end
  VAULTLIB = nil
  local built = SEKRETO .. '/lua/build/sekretovault.so'
  local found = io.open(built, 'r')
  if found ~= nil then
    found:close()
    VAULTLIB = built
  else
    local out = scratch() .. '/sekretovault.so'
    local cflags = command_output('pkg-config --cflags lua5.4 2>/dev/null')
    if '' == cflags then
      cflags = '-I/usr/include/lua5.4'
    end
    if os.execute('cc -std=c11 -O2 -fPIC -shared ' .. cflags:gsub('%s+$', '') ..
        ' -o "' .. out .. '" "' .. SEKRETO .. '/lua/native/sekretovault.c" -lcrypto 2>/dev/null') then
      VAULTLIB = out
    end
  end
  if VAULTLIB ~= nil then
    require('sekreto.plugins.minivault').VAULTLIB = VAULTLIB
  end
  return VAULTLIB
end

local function vaultcase(name, body)
  if SEKRETO ~= nil and (ONLY == nil or ONLY == name) and vaultlib() == nil then
    print('skip - ' .. name .. ': no sekretovault.so, and none builds here ' ..
      '(the lua5.4 headers and libcrypto)')
    return
  end
  modecase('sekreto', name, function()
    body(require('sekreto.plugins.minivault'))
  end)
end

local ROUNDS = 1000

local function vault(mv, dir)
  local file = dir .. '/app.skmv'
  local handle = mv.createvault({ file = file, passphrase = 'master-pass', iterations = ROUNDS })
  handle:set('stationtest_one.apikey', 'v-vault')
  handle:set('stationtest_two.apikey', 'v-two')
  return file, handle
end

modecase('sekreto', 'sekreto answers a dotenv, a file and a memory store, and says nothing of env-only',
  function()
    provide()
    local dir = scratch()
    writefile(dir .. '/.env', SECRET .. '=v-dotenv\n')
    os.execute('mkdir -p "' .. dir .. '/files"')
    writefile(dir .. '/files/' .. SECRET, 'v-file\n')

    local stores = {
      { '{ "kind": "dotenv", "file": "' .. dir .. '/.env" }', 'v-dotenv' },
      { '{ "kind": "file", "dir": "' .. dir .. '/files" }', 'v-file' },
      { '{ "kind": "memory", "values": { "' .. SECRET .. '": "v-memory" } }', 'v-memory' },
    }
    for _, store in ipairs(stores) do
      local station = chain_station('[ ' .. store[1] .. ' ]')
      local _, err, sent = send_one(station)
      checkeq(err, nil, store[1])
      checkeq(sent.headers.authorization, store[2], store[1])
      checkeq(station:status().secrets, nil)
      checkeq(joined(warnings(station:events())), '')
    end
  end)

testcase('an empty chain asks no store', function()
  provide()
  ENV[SECRET] = 'v-env'
  local _, err = send_one(chain_station('[]'))
  checkeq(type(err) == 'table' and err.code, 'station_secret_no_value')
end)

modecase('sekreto', 'a store that cannot be read fails the lookup, and an absent one is a miss', function()
  provide()
  local dir = scratch()
  assert(os.execute(('cd "%s" && mkdir -p folder/%s folder/.env locked/deep && ln -s loop loop && ' ..
    'touch plain && chmod 0 locked'):format(dir, SECRET)))
  local unread = { loop = true, ['loop/deep'] = true, folder = true }
  if not os.execute(('test -d "%s/locked/deep"'):format(dir)) then -- root enters any folder
    unread.locked, unread['locked/deep'] = true, true
  end
  local places = { 'absent/deep', 'plain', 'plain/deep' }
  for at in pairs(unread) do
    places[#places + 1] = at
  end
  for _, at in ipairs(places) do
    for _, store in ipairs({
      '{ "kind": "file", "dir": "%s/%s" }',
      '{ "kind": "dotenv", "file": "%s/%s/.env" }',
      '{ "kind": "dotenv", "file": "%s/%s" }',
    }) do
      store = store:format(dir, at)
      local _, err, sent = send_one(chain_station('[ ' .. store ..
        ', { "kind": "memory", "values": { "' .. SECRET .. '": "v-weaker" } } ]'))
      if unread[at] then
        checkeq(type(err) == 'table' and err.code, 'station_secret_error', store)
        check(err.message:find('provider cannot read', 1, true), err.message)
      else
        checkeq(err, nil, store)
        checkeq(sent.headers.authorization, 'v-weaker', store)
      end
    end
  end
  os.execute(('chmod 700 "%s/locked"'):format(dir))
end)

modecase('sekreto', 'a memory store: a list is its text, and a null falls through', function()
  provide()
  local store = '{ "kind": "memory", "values": { "' .. SECRET .. '": %s } }'
  for held, value in pairs({ ['[1, null, "a"]'] = '1,,a', ['null'] = 'v-weaker' }) do
    local chain = '[ ' .. store:format(held) .. ', ' .. store:format('"v-weaker"') .. ' ]'
    local _, err, sent = send_one(chain_station(chain))
    checkeq(err, nil, held)
    checkeq(sent.headers.authorization, value, held)
  end
end)

vaultcase('a mini vault answers once its definition is handed in, and a key reads only its grant',
  function(mv)
    provide()
    local file, handle = vault(mv, scratch())
    handle:grant({ key = 'ci', passphrase = 'ci-pass', names = { 'stationtest_one.apikey' },
      iterations = ROUNDS })

    local station = chain_station('[ { "kind": "minivault", "file": "' .. file .. '", ' ..
      '"vaultkey": "ci", "passphrase": "ci-pass" } ]', { mv.minivault },
      ', "taskpad$two": { "secret": "stationtest_two.apikey" }')
    local _, err, sent = send_one(station)
    checkeq(err, nil)
    checkeq(sent.headers.authorization, 'v-vault')
    local report = station:warm()
    checkeq(joined(report.warmed), 'taskpad')
    checkeq(joined(report.missed), 'taskpad$two')
  end)

modecase('sekreto', 'a chain naming a kind not handed in is refused at open, in sekreto\'s words',
  function()
    local code, message = failure(function()
      chain_station('[ { "kind": "minivault", "file": "x.skmv" } ]')
    end)
    checkeq(code, 'station_secret_error')
    check(has(message, 'unknown provider kind: minivault'), message)
    check(has(message, 'plugins option'), message)
  end)

-- A kind of the test's own reports the spec sekreto built from the profile.
modecase('sekreto', 'a provider\'s keys reach sekreto as its spec, nested auth and memory values among them',
  function()
    local seen
    local probe = require('sekreto').providerplugin('probe', function(spec)
      seen = spec
      return { lookup = function() return nil end, describe = function() return 'probe' end }
    end)

    chain_station('[ { "kind": "probe", "name": "vault1", "addr": "http://vault.test", ' ..
      '"kv": 1, "token": "t-probe", "gone": null, ' ..
      '"auth": { "method": "approle", "roleid": "r1", "secretid": "s-probe" }, ' ..
      '"values": { "B_KEY": "b", "A_KEY": 7.5 } } ]', { probe })

    checkeq(seen.kind, 'probe')
    checkeq(seen.name, 'vault1')
    checkeq(seen.addr, 'http://vault.test')
    checkeq(seen.kv, 1)
    check(rawget(seen, 'gone') == nil, 'a JSON null is no option')
    checkeq(seen.auth.method, 'approle')
    checkeq(seen.auth.roleid, 'r1')
    checkeq(seen.values.A_KEY, '7.5')
    checkeq(seen.values.B_KEY, 'b')
    check(getmetatable(seen.values) == nil, 'values are a plain table')

    local printed = tostring(seen)
    check(has(printed, 'token=[set]') and not has(printed, 't-probe'), printed)
    printed = tostring(seen.auth)
    check(has(printed, 'secretid=[set]') and not has(printed, 's-probe'), printed)
  end)

-- The env store behind holds the same name, so a fall-through would send
-- its value.
modecase('sekreto', 'a store that cannot answer fails the lookup and never falls through', function()
  provide()
  ENV[SECRET] = 'v-env'
  local broken = require('sekreto').providerplugin('broken', function()
    return {
      lookup = function() error(require('sekreto').SekretoError('sekreto: broken: unreachable'), 0) end,
      describe = function() return 'broken' end,
    }
  end)
  local station = chain_station('[ { "kind": "broken" }, { "kind": "env" } ]', { broken })
  local res, err, sent = send_one(station)
  checkeq(res, nil)
  checkeq(err.code, 'station_secret_error')
  check(has(err.message, 'sekreto: broken: unreachable'), err.message)
  checkeq(sent, nil, 'nothing reached the wire')
end)

vaultcase('a vault that cannot answer fails the lookup and never falls through', function(mv)
  provide()
  ENV[SECRET] = 'v-env'
  local dir = scratch()
  local file = vault(mv, dir)
  for _, spec in ipairs({
    '{ "kind": "minivault", "file": "' .. file .. '", "passphrase": "wrong-pass" }',
    '{ "kind": "minivault", "file": "' .. dir .. '/none.skmv", "passphrase": "x" }',
  }) do
    local station = chain_station('[ ' .. spec .. ', { "kind": "env" } ]', { mv.minivault })
    local res, err, sent = send_one(station)
    checkeq(res, nil, spec)
    checkeq(err.code, 'station_secret_error', spec)
    check(has(err.message, 'minivault'), err.message)
    checkeq(sent, nil, spec)
  end
end)

modecase('sekreto', 'a value rotated in a file store is read after refresh_secrets', function()
  provide()
  local dir = scratch()
  writefile(dir .. '/' .. SECRET, 'v-first')
  local station = chain_station('[ { "kind": "file", "dir": "' .. dir .. '" } ]')

  local _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-first')

  writefile(dir .. '/' .. SECRET, 'v-rotated')
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-first', 'cached')

  station:refresh_secrets()
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-rotated')
  checkeq(station:redact('v-first v-rotated'), '[redacted] [redacted]')
end)

vaultcase('a value rotated in the vault is read after refresh_secrets', function(mv)
  provide()
  local file, handle = vault(mv, scratch())
  local station = chain_station('[ { "kind": "minivault", "file": "' .. file .. '", ' ..
    '"passphrase": "master-pass" } ]', { mv.minivault })

  local _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-vault')

  handle:set('stationtest_one.apikey', 'v-rotated')
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-vault', 'cached')

  station:refresh_secrets()
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-rotated')
  checkeq(station:redact('v-vault v-rotated'), '[redacted] [redacted]')
end)

-- Both brokers read an env store under its prefix, and walk the chain in order.
testcase('env stores answer under their prefix, in chain order', function()
  provide()
  local station = chain_station('[ { "kind": "env", "prefix": "APP_" }, { "kind": "env" } ]')
  ENV[SECRET] = 'v-plain'
  local _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-plain')

  ENV['APP_' .. SECRET] = 'v-prefixed'
  station:refresh_secrets()
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, 'v-prefixed')

  ENV['APP_' .. SECRET] = ''
  station:refresh_secrets()
  _, _, sent = send_one(station)
  checkeq(sent.headers.authorization, '', 'an empty value is a hit')
end)

-- Without sekreto, as in an SDK whose `secrets` feature is off.
modecase('env-only', 'env-only: the chain\'s other kinds are said at open and refused at lookup',
  function()
    provide()
    ENV[SECRET] = 'v-env'
    local station = chain_station('[ { "kind": "env" }, { "kind": "minivault", "file": "x.skmv" } ]')

    checkeq(station:status().secrets, 'env-only')
    local warned = warnings(station:events())
    checkeq(#warned, 1)
    check(has(warned[1], 'sekreto is not loaded'), warned[1])
    check(has(warned[1], '[minivault]'), warned[1])

    local _, err, sent = send_one(station)
    checkeq(err, nil)
    checkeq(sent.headers.authorization, 'v-env')

    ENV[SECRET] = false
    station:refresh_secrets()
    local res
    res, err, sent = send_one(station)
    checkeq(res, nil)
    checkeq(err.code, 'station_secret_error')
    check(has(err.message, 'env-only'), err.message)
    check(has(err.message, '"minivault"'), err.message)
    checkeq(sent, nil)
  end)


-- ---------------------------------------------------------------------
-- The registry, keyed by instance (7.1-7.5)
-- ---------------------------------------------------------------------

testcase('the shared descriptor does not carry per-instance feature state', function()
  provide(sdk_config('Stripe', 'stripe', { retry = { options = { retries = 1 } } }))
  local station = profile_station(', "sdk": { "stripe$on": { "feature": { "retry": ' ..
    '{ "active": true } } }, "stripe$off": { "feature": { "retry": { "active": false } } } }')

  station:sdk('stripe$on')
  station:sdk('stripe$off')

  local shared = station:descriptor_of('stripe$on')
  checkeq(station:descriptor_of('stripe$off'), shared)
  checkeq(shared.features[1].name, 'retry')
  checkeq(shared.features[1].active, false, 'no per-instance activation')

  checkeq(station:features_of('stripe$on').merged.retry.active, true)
  checkeq(station:features_of('stripe$off').merged.retry.active, false)
end)

testcase('the block prefers the declared instance over the api', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { ' ..
    '"api": { "pad": { "base": "http://api", "policy": { "hosts": ["wide.test"] } } }, ' ..
    '"sdk": { "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } }')

  checkeq(station:options('pad$eu').base, 'http://api')
  local _, err = through(station, 'pad$eu', 'http://wide.test/x')
  checkeq(err.code, 'station_host_allow')

  -- Never declared: an imperative instance still gets the api block.
  checkeq(station:options('pad$adhoc').base, 'http://api')
  _, err = through(station, 'pad$adhoc', 'http://wide.test/x')
  checkeq(err, nil)
end)

testcase('one name binds one client', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { "sdk": ' ..
    '{ "pad$eu": {} } } } }')
  local function bind()
    return st.feature_binding({
      client = { mode = 'live', features = { { name = 'station' } } },
      config = sdk_config('Pad', 'pad'), options = {}, utility = {},
    }, { station = function() return station end, instance = 'pad$eu' })
  end

  checkeq(bind().slug, 'pad$eu')
  local code, message = failure(bind)
  checkeq(code, 'station_bound_twice')
  check(has(message, 'instance "pad$eu" is already registered'), message)
end)

testcase('an instance\'s events name its api', function()
  local station = config_station('{ "station": 1, "profiles": { "default": { "sdk": ' ..
    '{ "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } }')

  local _, err = through(station, 'pad$eu', 'http://eu.test/x')
  checkeq(err, nil)
  _, err = through(station, 'pad$eu', 'http://wide.test/x')
  check(err ~= nil, 'denied')

  local binding = st.feature_binding({
    client = { mode = 'live', features = { { name = 'station' } } },
    config = sdk_config('Pad', 'pad'), options = {}, utility = { fetcher = function() end },
  }, { station = function() return station end, instance = 'pad$eu' })
  local ctx = { op = { entity = 'note', name = 'load' }, result = { ok = true } }
  binding.PrePoint(ctx)
  binding.PreDone(ctx)

  local rows = {}
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' or ev.kind == 'error' or ev.kind == 'op' or ev.kind == 'construct' then
      rows[#rows + 1] = ev.kind .. ' ' .. tostring(ev.plugin) .. ' ' .. tostring(ev.api)
    end
  end
  checkeq(table.concat(rows, ','), 'http pad$eu pad,error pad$eu pad,' ..
    'construct pad$eu pad,op pad$eu pad')
end)

testcase('options names the instance on its station entry, and keeps it out of the SDK\'s',
  function()
    local station = config_station('{ "station": 1, "profiles": { "default": { "sdk": ' ..
      '{ "pad$eu": { "options": { "n": 1 } } } } } }')

    local seen = station:options('pad$eu', { m = 2 })
    checkeq(seen.n, 1)
    checkeq(seen.m, 2)
    checkeq(seen.feature.station.instance, 'pad$eu')
    checkeq(seen.instance, nil)

    -- The one-argument form is unchanged.
    local plain = station:options({ instance = 'pad$eu' })
    checkeq(plain.n, 1)
    checkeq(plain.instance, nil)
    checkeq(plain.feature.station.instance, 'pad$eu')

    -- A name the grammar refuses fails before anything is built.
    checkeq(failure(function()
      station:options('pad$e u')
    end), 'station_instance_api')
  end)


-- ---------------------------------------------------------------------
-- Validation at open (design station.md 4.2)
-- ---------------------------------------------------------------------

testcase('validation runs at open, and a failed open leaves no ambient', function()
  local bad = st.parse_config('{ "station": 1, "profiles": { "default": { "sdk": ' ..
    '{ "pad": { "secrets": "x" } } } } }')
  checkeq(failure(function()
    st.new({ config = bad, proxy = 'off' })
  end), 'station_config_invalid')
  checkeq(failure(function()
    st.open({ config = bad, proxy = 'off' })
  end), 'station_config_invalid')
  checkeq(st.current(), nil, 'no ambient after a failed open')

  -- Every fault in the file at once.
  local _, message = failure(function()
    st.new({ config = st.parse_config('{ "station": 2, "profiles": { "default": ' ..
      '{ "sdk": { "pad": { "base": 7 } } } } }'), proxy = 'off' })
  end)
  check(has(message, 'station'), message)
  check(has(message, 'base'), message)
end)

testcase('a config needs struct, and says so when none is loaded', function()
  local preload = {
    ['voxgig.struct'] = package.preload['voxgig.struct'],
    ['voxgig.struct.regex'] = package.preload['voxgig.struct.regex'],
  }
  local loaded = {
    ['voxgig.struct'] = package.loaded['voxgig.struct'],
    ['voxgig.struct.regex'] = package.loaded['voxgig.struct.regex'],
  }
  local path = package.path
  for name in pairs(preload) do
    package.preload[name] = nil
    package.loaded[name] = nil
  end
  package.path = 'src/?.lua'
  local ok, err = pcall(st.new, { config = st.parse_config('{ "station": 1 }'), proxy = 'off' })
  package.path = path
  for name in pairs(preload) do
    package.preload[name] = preload[name]
    package.loaded[name] = loaded[name]
  end

  check(not ok, 'a config with no struct to check it is refused')
  check(has(tostring(err), 'voxgig/struct is not loaded'), tostring(err))
  checkeq(st.new({ config = st.NULL, proxy = 'off' }).profile.name, 'default',
    'no config needs no struct')
end)

for _, dir in ipairs(SCRATCH) do
  os.execute('rm -rf "' .. dir .. '"')
end

print('\n' .. PASSCOUNT .. ' passed, ' .. FAILCOUNT .. ' failed')

os.exit(0 == FAILCOUNT and 0 or 1)
