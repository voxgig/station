-- RUN: lua5.4 test/construct.lua
-- RUN-SOME: lua5.4 test/construct.lua 'auth switched off places nothing'
--
-- A port of typescript/test/construct.test.ts, which is canonical.

package.path = 'src/?.lua;' .. package.path
dofile((arg[0]:match('^(.*)/') or '.') .. '/structhome.lua')
dofile((arg[0]:match('^(.*)/') or '.') .. '/sekretohome.lua')

local st = require('voxgig_station')

local ONLY = arg[1]
local PASSCOUNT = 0
local FAILCOUNT = 0

-- Lua sets no environment variable: a case writes ENV instead.
local ENV = {}
local getenv = os.getenv
os.getenv = function(key)
  local v = ENV[key]
  if v ~= nil then
    return v
  end
  return getenv(key)
end

local function testcase(name, body)
  if ONLY ~= nil and name ~= ONLY then
    return
  end
  st.reset()
  st.reset_factories()
  ENV = {}
  local ok, err = pcall(body)
  st.reset_factories()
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

-- Sorted keys, functions shown as such: what a dump of the value shows.
local function shows(v)
  if type(v) == 'function' then
    return 'function'
  end
  if type(v) ~= 'table' then
    return tostring(v)
  end
  local keys = {}
  for k in pairs(v) do
    keys[#keys + 1] = tostring(k)
  end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local x = v[k]
    if x == nil then
      x = v[tonumber(k)]
    end
    parts[#parts + 1] = k .. '=' .. shows(x)
  end
  return '{' .. table.concat(parts, ',') .. '}'
end

local function deepcopy(v)
  if type(v) ~= 'table' then
    return v
  end
  local out = {}
  for k, x in pairs(v) do
    out[k] = deepcopy(x)
  end
  return out
end

local VALUE = 'sk-live 1'
local ENCODED = 'sk-live%201'

local function station_entry(feature)
  if type(feature) ~= 'table' then
    return {}
  end
  if #feature > 0 then
    for _, f in ipairs(feature) do
      if type(f) == 'table' and f.name == 'station' then
        return f
      end
    end
    return {}
  end
  return type(feature.station) == 'table' and feature.station or {}
end

-- An SDK that reads its options once, when it is constructed (design 3.6),
-- so a feature that writes them later reaches nothing. Its auth step places
-- what it read, as `auth` says.
local function table_sdk(slug, extra, auth)
  local config = {
    main = { slug = slug, name = slug, version = '1.0.0', target = 'lua' },
    options = { auth = { prefix = 'Bearer' }, server = {} },
    entity = {},
  }
  for k, v in pairs(extra) do
    config[k] = v
  end
  local wire = {}

  local SDK = {}
  SDK.__index = SDK

  function SDK.new(options)
    options = options or {}
    local self = setmetatable({}, SDK)
    local rest = {}
    for k, v in pairs(options) do
      if k ~= 'feature' and k ~= 'extend' then
        rest[k] = v
      end
    end
    self.features = { { name = 'station' } }
    self.mode = 'live'
    self._table = deepcopy(rest)
    local own = deepcopy(rest)
    own.feature = options.feature
    self.ctx = {
      client = self, config = config, options = own,
      utility = { fetcher = function(_f, url, def)
        wire[#wire + 1] = { url = url, headers = def.headers }
        return { status = 200 }, nil
      end },
    }
    for _, f in ipairs(options.extend or {}) do
      if f.name == 'station' then
        f:init(self.ctx, station_entry(options.feature))
      end
    end
    return self
  end

  function SDK:table()
    return self._table
  end

  function SDK:call(op)
    local placed = auth(self._table)
    local url = 'https://api.example.com/v1/notes' .. (placed.query == nil and '' or '?' .. placed.query)
    local headers = { accept = 'application/json' }
    for k, v in pairs(placed.headers or {}) do
      headers[k] = v
    end
    return self.ctx.utility.fetcher({ client = self, op = op }, url,
      { method = 'GET', url = url, headers = headers })
  end

  return SDK, config, wire
end

local function bearer(t)
  if t.apikey == nil then
    return {}
  end
  return { headers = { authorization = 'Bearer ' .. t.apikey } }
end

local function provide(slug, SDK, config)
  st.provide(slug, { construct = function(o) return SDK.new(o) end, config = config })
end

local function warns(station, plugin)
  local out = {}
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'station' and ev.plugin == plugin and type(ev.meta) == 'table'
        and ev.meta.warn ~= nil then
      out[#out + 1] = ev.meta.warn
    end
  end
  return out
end

local function some(list, ...)
  local needles = { ... }
  for _, text in ipairs(list) do
    local all = true
    for _, needle in ipairs(needles) do
      if string.find(text, needle, 1, true) == nil then
        all = false
      end
    end
    if all then
      return true
    end
  end
  return false
end

local function authorizations(wire)
  local out = {}
  for _, w in ipairs(wire) do
    out[#out + 1] = tostring(w.headers.authorization)
  end
  return table.concat(out, '|')
end

testcase('a known instance gets the placeholder at construction, and its resident key is hoisted',
  function()
    local SDK, config, wire = table_sdk('notes', {}, bearer)
    provide('notes', SDK, config)
    local station = st.new({ config = st.NULL, proxy = 'off' })

    local client = station:connect(SDK, { instance = 'notes', apikey = VALUE })
    checkeq(client:table().apikey, '[station:notes]')
    local before = shows(client.ctx.options)
    client:call()
    checkeq(shows(client.ctx.options), before, 'nothing is written into the options')

    checkeq(authorizations(wire), 'Bearer ' .. VALUE)
    check(some(warns(station, 'notes'), '[apikey]', 'hoisted'))
    check(not string.find(st.canonical_serialize(station:events()), VALUE, 1, true))
    station:close()
  end)

testcase('an unnamed connect takes the key out, and the transport places it', function()
  local SDK, _, wire = table_sdk('notes', {}, bearer)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { apikey = VALUE })
  checkeq(client:table().apikey, nil, 'the SDK never holds the key')
  client:call()
  checkeq(authorizations(wire), 'Bearer ' .. VALUE)
  station:close()
end)

testcase("sdk() and options() hand the constructor no credential of the caller's", function()
  ENV.NOTES_APIKEY = VALUE
  local SDK, config, wire = table_sdk('notes', {}, bearer)
  provide('notes', SDK, config)
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = { notes = { base = 'https://eu.example.com' } } } },
  } })

  local built = station:sdk('notes')
  checkeq(built:table().apikey, '[station:notes]')
  checkeq(built:table().base, 'https://eu.example.com', 'the profile base reaches the constructor')
  built:call()

  local options = station:options('notes$spare', { token = 'stray', apikey = 'resident' })
  checkeq(options.apikey, '[station:notes$spare]')
  checkeq(options.token, nil)
  checkeq(options.feature.station.calleropts.apikey, nil)

  checkeq(authorizations(wire), 'Bearer ' .. VALUE)
  station:close()
end)

testcase('sdkgen 5.0.0: a query scheme is filled where the SDK placed nothing', function()
  local SDK, _, wire = table_sdk('orbit', {
    needs = { 'apikey' },
    options = { auth = { name = 'key', prefix = '' }, server = {} },
    schemes = { { kind = 'apikey', name = 'KeyQuery', needs = { 'apikey' },
      auth = { ['in'] = 'query', name = 'key', prefix = '' } } },
  }, function() return {} end)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { apikey = VALUE })
  client:call()
  checkeq(wire[1].url, 'https://api.example.com/v1/notes?key=' .. ENCODED)
  checkeq(wire[1].headers.authorization, nil)
  station:close()
end)

testcase('sdkgen 5.0.0 Basic: both values hoisted, placed as one composite', function()
  local SDK, config, wire = table_sdk('lob', {
    needs = { 'username', 'password' },
    options = { auth = { prefix = 'Basic' }, server = {} },
    schemes = { { kind = 'basic', name = 'BasicAuth', needs = { 'username', 'password' },
      auth = { prefix = 'Basic' } } },
  }, function(t)
    if t.username == nil then
      return {}
    end
    return { headers = { authorization = 'Basic (the SDK)' } }
  end)
  provide('lob', SDK, config)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { instance = 'lob', username = 'alice',
    password = 'open sesame' })
  checkeq(client:table().username, nil)
  checkeq(client:table().password, nil)
  client:call()
  checkeq(wire[1].headers.authorization, 'Basic YWxpY2U6b3BlbiBzZXNhbWU=')
  checkeq(station:plugins()[1].secretname, 'lob.apikey')
  station:close()
end)

local LOB = {
  needs = { 'username', 'password' },
  options = { auth = { prefix = 'Basic' }, server = {} },
  schemes = { { kind = 'basic', name = 'BasicAuth', needs = { 'username', 'password' },
    auth = { prefix = 'Basic' } } },
}

local function places_nothing()
  return {}
end

-- Each composite the case can send, by the user and password in it.
local BASIC = {
  ['alice:open sesame'] = 'Basic YWxpY2U6b3BlbiBzZXNhbWU=',
  ['alice:derived'] = 'Basic YWxpY2U6ZGVyaXZlZA==',
  ['root:derived'] = 'Basic cm9vdDpkZXJpdmVk',
  ['root:open sesame'] = 'Basic cm9vdDpvcGVuIHNlc2FtZQ==',
}

testcase('Basic: the profile names both credentials by position, and the feature option replaces them whole',
  function()
    local function sent(secret, opts)
      st.reset_factories()
      ENV = { LOB_USER = 'alice', LOB_PASS = 'open sesame', LOB_ADMIN = 'root', LOB_SECRET = 'derived' }
      local SDK, config, wire = table_sdk('lob', LOB, places_nothing)
      provide('lob', SDK, config)
      local station = st.new({ proxy = 'off', config = {
        station = 1, profiles = { default = { sdk = { lob = { secret = secret } } } },
      } })
      local client = opts == nil and station:sdk('lob') or station:connect(SDK, opts)
      client:call()
      local first = station:plugins()[1].secretname
      station:close()
      return first .. ' ' .. wire[1].headers.authorization
    end
    checkeq(sent(st.list({ 'lob.user', 'lob.pass' })), 'lob.user ' .. BASIC['alice:open sesame'])
    checkeq(sent(st.list({ 'lob.user' })), 'lob.user ' .. BASIC['alice:derived'])
    checkeq(sent('lob.user'), 'lob.user ' .. BASIC['alice:derived'])
    checkeq(sent(st.list({ 'lob.user', 'lob.pass' }),
      { instance = 'lob', feature = { station = { secret = 'lob.admin' } } }),
      'lob.admin ' .. BASIC['root:derived'])
    checkeq(sent(st.list({ 'lob.user', 'lob.pass' }),
      { instance = 'lob', feature = { station = { secret = '' } } }),
      'lob.user ' .. BASIC['alice:open sesame'])
    checkeq(sent('lob.user',
      { instance = 'lob', feature = { station = { secret = st.list({ 'lob.admin', 'lob.pass' }) } } }),
      'lob.admin ' .. BASIC['root:open sesame'])
  end)

testcase('a station secret option that is not a name or a list of names fails construction', function()
  local SDK, config = table_sdk('lob', LOB, places_nothing)
  provide('lob', SDK, config)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local where = 'instance "lob" feature "station" option "secret": '
  for _, case in ipairs({
    { 3, 'station_secret_name: ' .. where .. 'secret name rejected by sekreto: 3' },
    { st.list({ 'lob.user', 7 }), 'station_secret_name: ' .. where .. 'second secret name rejected by sekreto: 7' },
    { st.list({ 'a.b', 'c.d', 'e.f' }), 'station_config_invalid: ' .. where .. 'secret lists 3 secret names' },
  }) do
    local ok, err = pcall(station.connect, station, SDK,
      { instance = 'lob', feature = { station = { secret = case[1] } } })
    check(not ok, 'construction refuses ' .. case[2])
    local message = tostring(err.message or err)
    check(string.sub(message, 1, #case[2]) == case[2], message)
  end
  station:close()
end)

testcase("hmac is the SDK's: its key stays, and station places nothing", function()
  local SDK, config, wire = table_sdk('vault', {
    needs = { 'key.id', 'key.secret' },
    options = { auth = { prefix = '' }, server = {} },
    schemes = { { kind = 'hmac', name = 'Signed', needs = { 'key.id', 'key.secret' } } },
  }, function(t)
    return { headers = { ['x-signature'] = 'signed:' .. tostring(t.key and t.key.id) } }
  end)
  provide('vault', SDK, config)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { instance = 'vault', key = { id = 'kid', secret = 'ks' } })
  checkeq(shows(client:table().key), '{id=kid,secret=ks}')
  client:call()
  checkeq(shows(wire[1].headers), '{accept=application/json,x-signature=signed:kid}')
  checkeq(station:plugins()[1].rung, 'none')
  check(some(warns(station, 'vault'), '[key.id, key.secret]', 'hmac'))
  checkeq(station:redact('kid:ks'), '[redacted]:[redacted]', 'the scrub holds a kept key')
  station:close()
end)

testcase('an unnamed connect keeps a name sdkgen derives, and says how to fix it', function()
  local SDK, _, wire = table_sdk('partner', {
    needs = { 'partnerkey' },
    options = { auth = { name = 'X-Partner-Key', prefix = '' }, server = {} },
    schemes = { { kind = 'apikey', name = 'Partner', needs = { 'partnerkey' },
      auth = { name = 'X-Partner-Key', prefix = '' } } },
  }, function(t)
    return { headers = { ['x-partner-key'] = t.partnerkey } }
  end)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { partnerkey = VALUE, username = 'u' })
  checkeq(client:table().partnerkey, VALUE)
  client:call()
  checkeq(wire[1].headers['x-partner-key'], VALUE, 'the SDK places what it holds')
  local said = table.concat(warns(station, 'partner'), ' | ')
  check(some({ said }, '[partnerkey]', '[username]', 'pass { instance: "partner" }'), said)
  station:close()
end)

testcase('auth switched off places nothing', function()
  local SDK, _, wire = table_sdk('notes', {}, bearer)
  local station = st.new({ config = st.NULL, proxy = 'off' })

  local client = station:connect(SDK, { auth = { active = false } })
  client:call()
  checkeq(shows(wire[1].headers), '{accept=application/json}')
  checkeq(station:plugins()[1].rung, 'none')
  station:close()
end)

-- A table whose every write raises, as a frozen options map does.
local function frozen(t)
  return setmetatable({}, {
    __index = t,
    __newindex = function() error('frozen', 2) end,
    __pairs = function() return next, t, nil end,
  })
end

testcase('a frozen options map binds: registration writes nothing', function()
  local _, config = table_sdk('notes', {}, bearer)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  st.feature_binding({
    client = { features = { { name = 'station' } }, mode = 'live' },
    utility = { fetcher = function() return { status = 200 }, nil end },
    options = frozen({ apikey = 'resident', feature = frozen({}) }),
    config = config,
  }, { station = station })
  checkeq(station:plugins()[1].name, 'notes')
  check(some(warns(station, 'notes'), '[apikey]', 'through station'))
  station:close()
end)

print('\n' .. PASSCOUNT .. ' passed, ' .. FAILCOUNT .. ' failed')

os.exit(0 == FAILCOUNT and 0 or 1)
