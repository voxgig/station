-- RUN: lua5.4 test/station.lua
-- RUN-SOME: lua5.4 test/station.lua inject
--
-- Focused unit tests for the Lua station library, framework-free (the
-- omni lua harness pattern). The corpus (test/conform.lua) pins the
-- pure contracts; this suite drives the SDK-facing seams through a fake
-- client that reproduces the generated Lua SDKs' exact conventions:
-- (res, err) multi-return transport, client.mode, client.features init
-- order, duck-typed hook methods, and the 'station$' per-op slot.

package.path = 'src/?.lua;' .. package.path
dofile((arg[0]:match('^(.*)/') or '.') .. '/structhome.lua')
local SEKRETO = dofile((arg[0]:match('^(.*)/') or '.') .. '/sekretohome.lua')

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

-- Expect fn to raise a station error with the given code.
local function checkfails(code, fn)
  local ok, err = pcall(fn)
  check(not ok, 'expected a raised ' .. code)
  check(type(err) == 'table' and err.code == code,
    'expected code ' .. code .. ', got: ' .. tostring(err))
end

-- Does any string anywhere in v (keys included) contain needle?
local function holds(v, needle)
  if type(v) == 'string' then
    return string.find(v, needle, 1, true) ~= nil
  end
  if type(v) == 'table' then
    for k, x in pairs(v) do
      if holds(k, needle) or holds(x, needle) then
        return true
      end
    end
  end
  return false
end

local function keylist(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  return table.concat(keys, ',')
end

-- ---------------------------------------------------------------------
-- A fake generated SDK: the exact seams the adapter touches.
-- ---------------------------------------------------------------------

-- An embedded config like the one every generated Lua SDK carries
-- (post-MainMeta: main.slug/version/target present).
local function make_config(overrides)
  overrides = overrides or {}
  local config = {
    main = {
      name = 'Taskpad',
      slug = 'taskpad',
      version = '1.0.0',
      target = 'lua',
    },
    feature = { test = {} },
    options = {
      base = 'http://localhost:8901',
      auth = { prefix = 'Bearer' },
      headers = {},
      entity = { task = {} },
    },
    entity = {
      task = {
        fields = { { name = 'title', kind = 'String' } },
        op = {
          load = {
            points = {
              { method = 'GET', orig = '/api/task/:task_id',
                parts = { 'api', 'task', ':task_id' } },
            },
          },
        },
      },
    },
  }
  for k, v in pairs(overrides) do
    config[k] = v
  end
  return config
end

-- Build a fake client + ctx and run the adapter's init the way the
-- generated constructor does (feature_add order, then feature_init).
-- `spec.features` is the pre-station features array (names only);
-- station's adapter is inserted per its own _options.__after__.
local function bind(station, spec)
  spec = spec or {}
  local config = spec.config or make_config()

  local options = spec.options or { apikey = '', base = 'http://localhost:8901' }
  options.feature = options.feature or {}
  if options.feature.station == nil then
    options.feature.station = { active = true }
  end

  local inner_calls = {}
  local inner = spec.inner or function(_fctx, fullurl, fetchdef)
    inner_calls[#inner_calls + 1] = { url = fullurl, fetchdef = fetchdef }
    return { status = 200, headers = { ['content-length'] = '2' },
      json = function() return {} end, body = '{}' }, nil
  end

  local utility = { fetcher = inner }

  local client = { mode = spec.mode or 'live', features = {}, options = options }

  local ctx = { client = client, utility = utility,
    options = options, config = config }

  for _, name in ipairs(spec.features or { 'test' }) do
    client.features[#client.features + 1] = { name = name }
  end

  local adapter = st.adapter_feature(station, spec.calleropts)

  -- The generated feature_add: honour _options.__after__.
  -- spec.no_position simulates a map-form activation with no station
  -- ordering splice (a pre-splice make_options): plain append.
  local placed = false
  if not spec.no_position then
    for i, f in ipairs(client.features) do
      if f.name == adapter._options.__after__ then
        table.insert(client.features, i + 1, adapter)
        placed = true
        break
      end
    end
  end
  if not placed then
    client.features[#client.features + 1] = adapter
  end

  -- The generated feature_init: init when the options entry is active.
  adapter:init(ctx, options.feature.station)

  -- What construction would have hoisted, for a binding made without it.
  if spec.held ~= nil then
    station:_hoist(adapter._binding.slug, spec.held)
  end

  return {
    adapter = adapter, client = client, ctx = ctx, utility = utility,
    options = options, inner_calls = inner_calls, config = config,
  }
end

-- ---------------------------------------------------------------------
-- Pure pieces
-- ---------------------------------------------------------------------

testcase('identity', function()
  checkeq(st.envtoken('gnarly-pets'), 'GNARLY_PETS')
  checkeq(st.envtoken('-lead-trail-'), 'LEAD_TRAIL')
  checkeq(st.secretname_default('voxgig-solardemo'), 'voxgig_solardemo.apikey')
  checkeq(st.envkey('voxgig_solardemo.apikey'), 'VOXGIG_SOLARDEMO_APIKEY')
  checkeq(st.placeholder_for('taskpad'), '[station:taskpad]')
  check(st.validname('api.token'))
  check(not st.validname('Not A Name'))
  check(not st.validname(''))
  check(st.known_code('station_wrap_order'))
  check(not st.known_code('station_made_up'))
end)

-- JSON.parse's answers, each text it takes beside JSON.stringify's text of
-- what it read.
testcase('a text is JSON if JSON.parse takes it', function()
  for _, case in ipairs({
    { '0', '0' }, { '-0', '0' }, { '-1.50', '-1.5' }, { '1E5', '100000' }, { '1e+05', '100000' },
    { '0.5e-0', '0.5' }, { '0e0', '0' }, { '1e400', 'null' }, { '-1.5e-400', '0' },
    { '9007199254740993.0', '9007199254740992' }, { '0.1', '0.1' }, { '1234.5678e-2', '12.345678' },
    { '1.5e99999999999999999999', 'null' }, { '1.25e-99999999999999999999', '0' },
    { '0.0e99999999999999999999', '0' }, { '\t\r\n null \n', 'null' }, { '[ ]', '[]' },
    { '{\r\n}', '{}' }, { '"/* 1 // 2"', '"/* 1 // 2"' },
    { '"\\"\\\\\\/\\b\\f\\n\\r\\t\\u00E9"', '"\\"\\\\/\\b\\f\\n\\r\\té"' },
    { '"\x7f\u{2028}\u{ffff}"', '"\x7f\u{2028}\u{ffff}"' }, { '"a\\u0000b"', '"a\\u0000b"' },
    { '{"a":1,"b":2,"a":3}', '{"a":3,"b":2}' },
  }) do
    checkeq(st.canonical_serialize(st.parse_config(case[1])), case[2], case[1])
  end
  checkeq(tostring(st.parse_config('-120')), '-120', 'an integer text is an integer')

  for _, text in ipairs({
    '+1', '01', '-01', '00', '1.', '.5', '-.5', '1.e5', '1e', '1e+', '1e+-5', '1e5.5', '-', '--1',
    '1-2', '1.2.3', '0x10', '1_000', '1,5', 'NaN', 'Infinity', '-Infinity', 'nul', 'nulls', 'True',
    '"a\tb"', '"a\nb"', '"a\r\nb"', '"\0"', '"\x1f"', '"\\v"', '"\\x41"', '"\\\'"', '"\\0"',
    '"\\u12"', '"\\u12G4"', '"\\u+123"', '"\\u 123"', '"a', '"\\"', "'a'", '[1,]', '[,1]', '[1 2]',
    '[1', '[1}', '{"a":1,}', '{,}', '{"a":}', '{"a"}', '{"a" 1}', '{a:1}', '{1:2}', '1 // c',
    '/* c */1', '1 1', '\u{a0}1', '\x0b1', '\u{feff}1', '1\0', '', ' ',
  }) do
    local took, err = pcall(st.parse_config, text)
    check(not took and 'station_config_invalid' == err.code, 'not refused: ' .. text)
  end
end)

testcase('canonical', function()
  checkeq(st.canonical_serialize(st.map({ b = 1, a = 2 })), '{"a":2,"b":1}')
  checkeq(st.canonical_serialize(st.list({})), '[]')
  checkeq(st.canonical_serialize(st.map({})), '{}')
  checkeq(st.canonical_serialize(st.map({ x = st.NULL })), '{"x":null}')
  -- Real Lua 5.3+ lexes this as an int64 and the corpus pins it; guard
  -- for JS-hosted validation VMs (fengari) whose numbers are doubles.
  if math.type(9007199254740991) == 'integer' then
    checkeq(st.canonical_serialize(9007199254740991), '9007199254740991')
  end
  checkeq(st.canonical_serialize('a"b\\c\n'), '"a\\"b\\\\c\\n"')
  checkeq(st.canonical_serialize(true), 'true')
  checkeq(st.canonical_serialize(nil), 'null')
  -- Untagged non-empty sequences read as lists; bytewise key order.
  checkeq(st.canonical_serialize({ 3, 1, 2 }), '[3,1,2]')
  checkeq(st.canonical_serialize(st.map({ ['é'] = 1, e = 2 })), '{"e":2,"é":1}')
  -- JavaScript holds no such byte: it reads one as U+FFFD.
  checkeq(st.canonical_serialize(st.map({ ['a\xFF'] = '\xFFé\xC3' })), '{"a\u{FFFD}":"\u{FFFD}é\u{FFFD}"}')
end)

testcase('an escaped surrogate with no partner in an answer reads as U+FFFD', function()
  for _, case in ipairs({
    { '\\ud83d', '\u{FFFD}' }, { '\\uDE00x\\ud83d\\ud83d', '\u{FFFD}x\u{FFFD}\u{FFFD}' },
    { '\\ud83d\\ude00', '\u{1F600}' }, { '\\\\ud83d', '\\ud83d' },
  }) do
    local failure = st.attach.wire_error('{"error":{"code":"c","message":"' .. case[1] .. '"}}')
    checkeq(failure.message, case[2], case[1])
  end
end)

testcase('canonical: a number is written as the canonical writes it', function()
  for _, case in ipairs({
    { 9223372036854775807.0, '9223372036854776000' },
    { -9223372036854775808.0, '-9223372036854776000' },
    { 9007199254740991.0, '9007199254740991' },
    { 4611686018427387904.0, '4611686018427388000' },
    { 18446744073709551615.0, '18446744073709552000' },
    { 1e19, '10000000000000000000' },
    { 1e20, '100000000000000000000' },
    { 1e21, '1e+21' },
    { 9.5e21, '9.5e+21' },
    { 1.5e300, '1.5e+300' },
    { 1.7976931348623157e308, '1.7976931348623157e+308' },
    { 5e-324, '5e-324' },
    { 2 ^ -44, '5.684341886080802e-14' },
    { 1e-7, '1e-7' },
    { -2.5e-10, '-2.5e-10' },
    { 0.000001, '0.000001' },
    { 0.1 + 0.2, '0.30000000000000004' },
    { 123456.789, '123456.789' },
    { -123.456, '-123.456' },
    { 1.5, '1.5' },
    { 100.0, '100' },
    { 0.0, '0' },
    { -0.0, '0' },
    { math.huge, 'null' },
    { -math.huge, 'null' },
    { 0 / 0, 'null' },
    { math.maxinteger, '9223372036854776000' },
    { math.mininteger, '-9223372036854776000' },
    { 9007199254740993, '9007199254740992' },
    { 100, '100' },
  }) do
    checkeq(st.canonical_serialize(case[1]), case[2], case[2])
  end

  -- The text of an int64's maximum is an integer here, and 1e400 is infinity.
  checkeq(st.canonical_serialize(st.parse_json('{ "limit": 9223372036854775807, "over": 1e400 }')),
    '{"limit":9223372036854776000,"over":null}')

  -- A header holds String(value), which spells out a number that is not finite.
  checkeq(st.attach.header_text(math.huge), 'Infinity')
  checkeq(st.attach.header_text(-math.huge), '-Infinity')
  checkeq(st.attach.header_text(0 / 0), 'NaN')
  checkeq(st.attach.header_text(2 ^ 63), '9223372036854776000')
  checkeq(st.canonical_serialize(st.attach.envelope_headers({ none = {}, map = st.map({}), list = { 'a' } })),
    '{"list":["a"],"map":"[object Object]","none":[]}')
end)

-- The suite runs in Turkish too, whose capital of `i` is not `I`, which
-- sorts `Zed` after `apple`, and whose decimal point is a comma.
testcase('letters, order and numbers follow no locale', function()
  local A = st.attach
  checkeq(st.camelify('indigo-sky'), 'IndigoSky')
  checkeq(A.header({ 'STATION-ID', 'x' }, 'station-id'), 'x')
  checkeq(table.concat(A.redact_names({ 'x_a', 'x1', 'X-API-Key' }), ' '), 'x-api-key x1 x_a')
  checkeq(st.canonical_serialize(A.envelope_of('http://pad.test/', 'options',
    { ['ACCEPT-ENCODING'] = 'gzip', half = 1.5 }, 2.5, {})),
    '{"body":"2.5","headers":{"half":"1.5"},"method":"OPTIONS","url":"http://pad.test/"}')
  checkeq(st.parse_config('{"v":1.' .. string.rep('5', 250) .. '}').v, 14 / 9)
  local nines = string.rep('9', 400)
  checkeq(st.canonical_serialize(st.parse_config('{"a":1.25e-9223372036854775807,"b":0.0e' ..
    nines .. ',"c":1.5e' .. nines .. ',"d":1.5e-' .. nines .. '}')), '{"a":0,"b":0,"c":null,"d":0}')

  local descriptor = st.normalize_descriptor({
    main = { name = 0.5, slug = 1.5, version = 2.5, target = 3.5 },
    options = { base = 4.5, auth = { prefix = 5.5 }, server = { Zed = 6.5, apple = 7.5 } },
    entity = { pet = { op = { load = { points = { { method = 8.5, orig = 9.5 } } } } } },
    feature = { retry = { transport = 10.5 } },
  })
  checkeq(st.canonical_serialize(descriptor),
    '{"auth":{"active":true,"credential":[{"option":"apikey","secretname":"1_5.apikey"}],' ..
    '"kind":"apikey","prefix":"5.5","secretname":"1_5.apikey"},"base":"4.5",' ..
    '"entities":{"pet":{"fields":{},"ops":{"load":{"points":[{"method":"8.5","params":[],' ..
    '"path":"9.5"}]}}}},"envtoken":"1_5","features":[{"active":false,"name":"retry",' ..
    '"transport":"10.5"}],"name":"0.5","server":[{"name":"Zed","value":"6.5"},' ..
    '{"name":"apple","value":"7.5"}],"slug":"1.5","station":1,"target":"3.5","version":"2.5"}')
end)

-- This port runs no `config` section yet, so the raw-text cases it
-- carries are pinned here.
testcase('config: an unpaired surrogate escape is refused', function()
  for _, literal in ipairs({
    '"joplin$a\\ud800"', '"x\\uDC00y"', '"\\ud83d\\ud83d"', '"\\ude00\\ud83d"',
  }) do
    local ok, err = pcall(st.parse_config,
      '{"station": 1, "profiles": {' .. literal .. ': {}}}')
    check(not ok, 'refused: ' .. literal)
    checkeq(err.code, 'station_config_invalid', 'code')
    checkeq(err.message, 'station_config_invalid: station.json has an unpaired ' ..
      'surrogate escape in ' .. literal, 'message')
  end
  local config = st.parse_config('{"pair": "\\ud83d\\ude00", "text": "\\\\ud800"}')
  checkeq(config.pair, '\xF0\x9F\x98\x80', 'an escaped pair is one character')
  checkeq(config.text, '\\ud800', 'an escaped backslash is no escape')

  local dir = os.tmpname()
  os.remove(dir)
  os.execute('mkdir -p ' .. dir .. '/.git')
  local file = dir .. '/station.json'
  local handle = io.open(file, 'w')
  handle:write('{"station": 1, "profiles": {"x\\ud800": {}}}')
  handle:close()
  local lok, lerr = pcall(st.load_config, dir)
  os.execute('rm -rf ' .. dir)
  check(not lok, 'load_config refuses it')
  checkeq(lerr.message, 'station_config_invalid: station.json at ' .. file ..
    ' has an unpaired surrogate escape in "x\\ud800"', 'message')
end)

-- The corpus is JSON text, so it cannot carry these bytes.
testcase('config: station.json is read as UTF-8, and refused when it is not', function()
  local dir = os.tmpname()
  os.remove(dir)
  os.execute('mkdir -p ' .. dir .. '/.git')
  local file = dir .. '/station.json'
  local function load(text)
    local handle = io.open(file, 'wb')
    handle:write(text)
    handle:close()
    return pcall(st.load_config, dir)
  end
  local function doc(note)
    return '{"station": 1, "profiles": {"default": {"sdk": {"joplin": ' ..
      '{"options": {"note": "' .. note .. '"}}}}}}'
  end
  local results = {}
  for _, note in ipairs({ '\xC3\xA9\xF0\x9F\x98\x80', '\xE9', '\xC0\xAF',
    '\xED\xA0\x80', '\xF4\x90\x80\x80', '\xF0\x9F\x98' }) do
    results[#results + 1] = { load(doc(note)) }
  end
  local bomok, bomerr = load('\xEF\xBB\xBF' .. doc('ok'))
  os.execute('rm -rf ' .. dir)

  check(results[1][1], 'raw UTF-8 loads')
  local note = results[1][2].profiles.default.sdk.joplin.options.note
  checkeq(note, '\xC3\xA9\xF0\x9F\x98\x80', 'raw UTF-8 reads as its bytes')
  checkeq(utf8.len(note), 2, 'two characters')
  for i = 2, #results do
    check(not results[i][1], 'refused: case ' .. i)
    checkeq(results[i][2].code, 'station_config_invalid', 'code')
    checkeq(results[i][2].message, 'station_config_invalid: station.json at ' .. file ..
      ' is not UTF-8', 'message')
  end
  check(not bomok, 'a byte order mark is refused')
  checkeq(bomerr.code, 'station_config_invalid', 'code')
  check(string.find(bomerr.message, ' is not valid JSON: ', 1, true) ~= nil, bomerr.message)
end)

testcase('parse_json', function()
  local v = st.parse_json('{"a":[1,2],"b":null,"c":"x\\u00e9","d":{}}')
  checkeq(v.a[2], 2)
  checkeq(v.b, st.NULL)
  checkeq(v.c, 'x\195\169')
  check(st.ismap(v.d))
  check(st.islist(v.a))
  checkeq(st.parse_json('9007199254740991'), 9007199254740991)
  check(not pcall(st.parse_json, '{'))
end)

testcase('profile', function()
  local config = st.parse_json([[{
    "station": 1,
    "profiles": {
      "default": {
        "secrets": { "providers": [ { "kind": "env" }, { "kind": "dotenv" } ] },
        "sdk": { "a": { "base": "http://a" }, "b": { "base": "http://b" } }
      },
      "prod": {
        "secrets": { "providers": [ { "kind": "hashicorp" } ] },
        "sdk": { "a": { "secret": "custom.name" } }
      }
    }
  }]])

  -- secrets.providers replaces wholesale; sdk instances merge per ref,
  -- shallow, base then overlay (design station.md 3.3, 3.5).
  local prod = st.resolve_profile(config, 'prod')
  checkeq(#prod.providers, 1)
  checkeq(prod.providers[1].kind, 'hashicorp')
  checkeq(prod.sdk.a.base, 'http://a')
  checkeq(prod.sdk.a.secret, 'custom.name')
  checkeq(prod.sdk.b.base, 'http://b')

  -- Block defaults land AFTER the merge, only where the key is absent,
  -- and `active` is a real boolean (design 3.3, 4.2).
  checkeq(prod.sdk.b.active, true)
  check(st.ismap(prod.sdk.b.feature), 'feature defaults to an empty map')

  local dflt = st.resolve_profile(config, 'default')
  checkeq(#dflt.providers, 2)

  -- No config at all: the one-provider env chain (today's behavior).
  local bare = st.resolve_profile(nil, 'default')
  checkeq(#bare.providers, 1)
  checkeq(bare.providers[1].kind, 'env')

  -- A malformed configured name fails at profile load, not first
  -- request (design station.md 14).
  checkfails('station_secret_name', function()
    st.resolve_profile({ station = 1, profiles = {
      default = { sdk = { a = { secret = 'Not A Name' } } } } }, 'default')
  end)
end)

testcase('events', function()
  local buffer = st.EventBuffer.new(3)
  for i = 1, 5 do
    buffer:emit({ t = i, kind = 'station' })
  end
  local events = buffer:events()
  checkeq(#events, 3)
  checkeq(events[1].t, 3)
  checkeq(buffer:status().dropped, 2)

  local seen = {}
  local untap = buffer:tap(function(ev) seen[#seen + 1] = ev end)
  local boom = buffer:tap(function() error('tap boom') end)
  buffer:emit({ t = 6, kind = 'station' })
  checkeq(#seen, 1, 'a throwing tap must not fail the emit')
  untap()
  boom()
  buffer:emit({ t = 7, kind = 'station' })
  checkeq(#seen, 1)
end)

testcase('broker', function()
  local broker = st.SecretBroker.new({ { kind = 'env' } })

  -- Unset env var: a miss, with sekreto's meaning kept.
  checkfails('station_secret_no_value', function()
    broker:value('no-such-plugin', 'no_such_xyz_station_secret.apikey')
  end)

  -- Hoisted values win, and scrub is exact-value with NO length floor -
  -- every occurrence goes, even mid-word (the ts reference's split/join
  -- semantics: the promise is absolute, readability is not the goal).
  broker:hoist('taskpad', 'k')
  checkeq(broker:value('taskpad', 'taskpad.apikey'), 'k')
  checkeq(broker:scrub('key k here'), '[redacted]ey [redacted] here')
  broker:refresh()
  checkeq(broker:value('taskpad', 'taskpad.apikey'), 'k',
    'hoisted overrides survive refresh')

  -- A name sekreto's grammar refuses is an error even where no store is asked.
  checkfails('station_secret_error', function()
    st.SecretBroker.new({}):value('taskpad', 'Bad Name')
  end)
end)

testcase('broker-scrub-forms', function()
  -- Every form of every held value is matched against the original text.
  for _, held in ipairs({ { '%', 'secret!' }, { 'secret!', '%' } }) do
    local broker = st.SecretBroker.new({})
    broker:hoist('a', held[1])
    broker:hoist('b', held[2])
    checkeq(broker:scrub('token=secret%21'), 'token=[redacted]', held[1] .. ' ' .. held[2])
  end

  local broker = st.SecretBroker.new({})
  broker:hoist('a', 'ab!')
  broker:hoist('b', '!c')
  checkeq(broker:scrub('x=ab%21c&y=!c'), 'x=[redacted]&y=[redacted]',
    'forms that overlap in the text are one span')
end)

testcase('ambient', function()
  local a = st.open({ config = st.NULL })
  checkeq(st.current(), a)
  checkeq(st.open({ config = st.NULL }), a, 'open is idempotent for equal options')
  checkfails('station_open_conflict', function()
    st.open({ profile = 'prod', config = st.NULL })
  end)
  st.reset()
  checkeq(st.current(), nil)
  local isolated = st.new({ config = st.NULL })
  check(isolated ~= nil)
  checkeq(st.current(), nil, 'new() never becomes ambient')
end)

-- ---------------------------------------------------------------------
-- The adapter through the fake SDK seams
-- ---------------------------------------------------------------------

testcase('register', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station)

  local plugins = station:plugins()
  checkeq(#plugins, 1)
  checkeq(plugins[1].slug, 'taskpad')
  checkeq(plugins[1].rung, 'R1')
  checkeq(plugins[1].descriptor.envtoken, 'TASKPAD')
  checkeq(plugins[1].descriptor.auth.secretname, 'taskpad.apikey')
  checkeq(plugins[1].descriptor.target, 'lua')

  -- Registration writes nothing into the SDK's options; the transport
  -- places the placeholder where the SDK put none.
  checkeq(b.options.apikey, '')
  b.client.mode = 'test'
  b.utility.fetcher({ client = b.client }, 'http://localhost:8901/api/task/x',
    { method = 'GET', headers = {} })
  checkeq(b.inner_calls[1].fetchdef.headers.authorization, 'Bearer [station:taskpad]')

  -- The canonical descriptor serializes (a smoke of tagging: entities
  -- is an object, server an array).
  local canon = station:canonical_descriptor('taskpad')
  check(string.find(canon, '"server":[]', 1, true) ~= nil, canon)
  check(string.find(canon, '"entities":{"task"', 1, true) ~= nil, canon)

  checkfails('station_no_plugin', function()
    station:descriptor_of('nope')
  end)

  -- A construct event was emitted.
  local found = false
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'construct' and ev.plugin == 'taskpad' then
      found = true
    end
  end
  check(found, 'expected a construct event')
end)

testcase('inject', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, { held = 'real-secret', options = {
    apikey = '[station:taskpad]', base = 'http://localhost:8901' } })

  -- Drive the wrapped transport the way the pipeline does.
  local fctx = { client = b.client }
  local fetchdef = { method = 'GET',
    headers = { authorization = 'Bearer [station:taskpad]' } }
  local res, err = b.utility.fetcher(fctx, 'http://localhost:8901/api/task/x', fetchdef)
  checkeq(err, nil)
  checkeq(res.status, 200)

  -- The wire saw the real value...
  checkeq(#b.inner_calls, 1)
  checkeq(b.inner_calls[1].fetchdef.headers.authorization, 'Bearer real-secret')
  -- ...and copy-on-inject kept it out of the caller's object graph
  -- (ctrl.explain holds this fetchdef by reference).
  checkeq(fetchdef.headers.authorization, 'Bearer [station:taskpad]')

  -- The value never appears in redacted text either - exact-value, no
  -- length floor.
  checkeq(station:redact('oops real-secret leaked'), 'oops [redacted] leaked')

  -- One wire-truth http event, correlated when PrePoint ran.
  local httpev = nil
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      httpev = ev
    end
  end
  check(httpev ~= nil, 'expected an http event')
  checkeq(httpev.http.status, 200)
  checkeq(httpev.http.host, 'localhost:8901')
  checkeq(httpev.http.path, '/api/task/x')
  checkeq(httpev.http.bytes, 2)
end)

testcase('query-inject', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, { held = 'tok!en 1', options = {
    apikey = '[station:taskpad]', base = 'http://localhost:8901' } })

  local url = 'http://localhost:8901/api/task/x?fields=id%2Ctitle&token=' ..
    '%5Bstation%3Ataskpad%5D'
  local fetchdef = { url = url, method = 'GET', headers = {} }
  local res, err = b.utility.fetcher({ client = b.client }, url, fetchdef)
  checkeq(err, nil)
  check(res ~= nil)

  local wire = 'http://localhost:8901/api/task/x?fields=id%2Ctitle&token=tok%21en%201'
  checkeq(b.inner_calls[1].url, wire, 'the value reaches the wire encoded')
  checkeq(b.inner_calls[1].fetchdef.url, wire, 'the sent fetchdef url agrees')
  checkeq(fetchdef.url, url, "the caller's fetchdef keeps the placeholder")
  check(not holds(station:events(), 'tok%21en%201'), 'no encoded value in events')
  check(not holds(station:events(), 'tok!en 1'), 'no raw value in events')
end)

testcase('query-error-scrubbed', function()
  local url = 'http://localhost:8901/api/task/x?token=%5Bstation%3Ataskpad%5D'
  local sent = 'tok%21en%201'

  -- An error value (the SDKs' convention), and a raised one.
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, {
    held = 'tok!en 1', options = { apikey = '[station:taskpad]', base = 'http://localhost:8901' },
    inner = function(_fctx, fullurl)
      return nil, { msg = 'failed: GET ' .. fullurl }
    end,
  })
  local res, err = b.utility.fetcher({ client = b.client }, url,
    { url = url, headers = {} })
  checkeq(res, nil)
  check(type(err) == 'table' and type(err.msg) == 'string', 'an error value')
  check(string.find(err.msg, sent, 1, true) == nil, err.msg)
  check(string.find(err.msg, '[redacted]', 1, true) ~= nil, err.msg)
  check(not holds(station:events(), sent), 'no encoded value in events')

  local station2 = st.new({ config = st.NULL, proxy = 'off' })
  local b2 = bind(station2, {
    held = 'tok!en 1', options = { apikey = '[station:taskpad]', base = 'http://localhost:8901' },
    inner = function(_fctx, fullurl)
      error('failed: GET ' .. fullurl, 0)
    end,
  })
  local ok, raised = pcall(b2.utility.fetcher, { client = b2.client }, url,
    { url = url, headers = {} })
  check(not ok, 'the raise propagates')
  check(string.find(raised, sent, 1, true) == nil, raised)
  check(string.find(raised, '[redacted]', 1, true) ~= nil, raised)
  check(not holds(station2:events(), sent), 'no encoded value in events')
end)

testcase('query-error-cause-scrubbed', function()
  local url = 'http://localhost:8901/api/task/x?token=%5Bstation%3Ataskpad%5D'
  local sent = 'tok%21en%201'

  -- Its text is built from an upvalue, where no scrub reaches.
  local function opaque(fullurl)
    return setmetatable({}, { __tostring = function() return 'GET ' .. fullurl end })
  end
  local function fail(make)
    local station = st.new({ config = st.NULL, proxy = 'off' })
    local b = bind(station, {
      held = 'tok!en 1', options = { apikey = '[station:taskpad]', base = 'http://localhost:8901' },
      inner = function(_fctx, fullurl) return nil, make(fullurl) end,
    })
    local _, err = b.utility.fetcher({ client = b.client }, url,
      { url = url, headers = {} })
    return err
  end

  local err = fail(function(fullurl)
    return { msg = 'fetch failed', cause = { msg = 'refused', url = fullurl } }
  end)
  check(type(err.cause) == 'table', 'the cause is kept')
  check(string.find(err.cause.url, sent, 1, true) == nil, err.cause.url)
  check(string.find(err.cause.url, '[redacted]', 1, true) ~= nil, err.cause.url)

  err = fail(function(fullurl)
    return { msg = 'fetch failed', cause = opaque(fullurl) }
  end)
  checkeq(err.cause, nil, 'a cause that cannot be scrubbed is cut off')

  err = fail(opaque)
  check(type(err) == 'string' and string.find(err, sent, 1, true) == nil,
    'an error that cannot be scrubbed comes back as its text')
end)

testcase('defurl-error-scrubbed', function()
  -- The request URL carries no placeholder; only the fetchdef's own url does.
  local url = 'http://localhost:8901/api/task/x'
  local defurl = url .. '?token=%5Bstation%3Ataskpad%5D'
  local sent = 'tok%21en%201'

  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, {
    held = 'tok!en 1', options = { apikey = '[station:taskpad]', base = 'http://localhost:8901' },
    inner = function(_fctx, _fullurl, fetchdef)
      return nil, { msg = 'failed: GET ' .. fetchdef.url }
    end,
  })
  local _, err = b.utility.fetcher({ client = b.client }, url,
    { url = defurl, headers = {} })
  check(type(err) == 'table' and type(err.msg) == 'string', 'an error value')
  check(string.find(err.msg, sent, 1, true) == nil, err.msg)
  check(string.find(err.msg, '[redacted]', 1, true) ~= nil, err.msg)

  local station2 = st.new({ config = st.NULL, proxy = 'off' })
  local b2 = bind(station2, {
    held = 'tok!en 1', options = { apikey = '[station:taskpad]', base = 'http://localhost:8901' },
    inner = function(_fctx, _fullurl, fetchdef)
      error('failed: GET ' .. fetchdef.url, 0)
    end,
  })
  local ok, raised = pcall(b2.utility.fetcher, { client = b2.client }, url,
    { url = defurl, headers = {} })
  check(not ok, 'the raise propagates')
  check(string.find(raised, sent, 1, true) == nil, raised)
  check(string.find(raised, '[redacted]', 1, true) ~= nil, raised)
end)

testcase('connect-keeps-station-keys', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local built = nil
  local SDK = { new = function(options) built = options end }

  station:connect(SDK, { as = 'spare', base = 'http://x' })
  checkeq(keylist(built), 'base,extend,feature', 'the SDK options')
  checkeq(built.feature.station.as, 'spare', 'as rides the feature entry')

  station:connect(SDK, { instance = 'taskpad$spare' })
  checkeq(keylist(built), 'extend,feature', 'the SDK options')
  checkeq(built.feature.station.instance, 'taskpad$spare',
    'instance rides the feature entry')
end)

local NOTES_CONFIG = {
  station = 1,
  profiles = { default = { sdk = { notes = {
    base = 'http://127.0.0.1:9',
    options = { headers = { ['x-api-version'] = '2022-06-28' }, prefix = '/v1' },
  } } } },
}

testcase('connect-applies-declared-options', function()
  local station = st.new({ config = NOTES_CONFIG, proxy = 'off' })
  local seen = {}
  local SDK = { new = function(options)
    local plain = {}
    for k, v in pairs(options) do
      if k ~= 'feature' and k ~= 'extend' then
        plain[k] = v
      end
    end
    seen[#seen + 1] = plain
    return plain
  end }

  station:connect(SDK, { instance = 'notes' })
  station:adopt(SDK, { instance = 'notes' })
  station:connect(SDK, { feature = { station = { instance = 'notes' } } })
  checkeq(#seen, 3, 'three constructions')
  for _, one in ipairs(seen) do
    checkeq(keylist(one), 'base,headers,prefix', 'the block options reach the SDK')
    checkeq(one.base, 'http://127.0.0.1:9')
    checkeq(one.headers['x-api-version'], '2022-06-28')
    checkeq(one.prefix, '/v1')
  end

  -- The caller wins per top-level key, as in a declared build.
  station:connect(SDK, { as = 'notes$', headers = { ['x-caller'] = 'yes' },
    suffix = '.json' })
  checkeq(keylist(seen[4]), 'base,headers,prefix,suffix', 'merged keys')
  checkeq(keylist(seen[4].headers), 'x-caller', 'a map value replaces wholesale')
  checkeq(seen[4].suffix, '.json')
end)

testcase('connect-unnamed-warns', function()
  local station = st.new({
    config = { station = 1, profiles = { default = { sdk = { taskpad = {
      options = { headers = { ['x-api-version'] = '1' } },
    } } } } },
    proxy = 'off',
  })
  -- A generated SDK runs its extend features as it constructs, so the
  -- registry holds the client connect returns.
  local SDK = { new = function(options)
    local client = { mode = 'live', features = { { name = 'test' } }, options = options }
    local ctx = { client = client, options = options, config = make_config(),
      utility = { fetcher = function() return { status = 200 }, nil end } }
    for _, f in ipairs(options.extend) do
      client.features[#client.features + 1] = f
      f:init(ctx, options.feature.station)
    end
    return client
  end }

  local client = station:connect(SDK, { prefix = '/mine' })
  check(station:_bound_entry(client) ~= nil, 'bound')
  local warns = {}
  for _, ev in ipairs(station:events()) do
    if ev.plugin == 'taskpad' and ev.meta ~= nil and ev.meta.warn ~= nil then
      warns[#warns + 1] = ev.meta.warn
    end
  end
  checkeq(#warns, 1, 'one warning')
  check(string.find(warns[1], '[headers]', 1, true) ~= nil, warns[1])
  check(string.find(warns[1], '{ instance: "taskpad" }', 1, true) ~= nil, warns[1])
end)

testcase('mock-no-inject', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, {
    mode = 'test',
    held = 'real-secret', options = { apikey = '[station:taskpad]', base = 'http://x' },
  })

  local fctx = { client = b.client }
  local fetchdef = { headers = { authorization = 'Bearer [station:taskpad]' } }
  b.utility.fetcher(fctx, 'http://x/api/task', fetchdef)

  -- Injection is skipped when the base transport is a mock: real
  -- credentials never enter in-memory mock stores (design 3.3).
  checkeq(b.inner_calls[1].fetchdef.headers.authorization,
    'Bearer [station:taskpad]')
end)

testcase('binding-finds-a-credential', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, { options = { apikey = 'resident-9', base = 'http://x' } })
  checkeq(b.options.apikey, 'resident-9', 'the binding writes nothing')

  local warns = {}
  for _, ev in ipairs(station:events()) do
    if ev.plugin == 'taskpad' and ev.meta ~= nil and ev.meta.warn ~= nil then
      warns[#warns + 1] = ev.meta.warn
    end
  end
  checkeq(#warns, 1, 'one warning')
  check(string.find(warns[1], '[apikey]', 1, true) ~= nil, warns[1])
  check(string.find(warns[1], 'through station', 1, true) ~= nil, warns[1])

  -- The SDK places what it holds; station places nothing over it, and
  -- scrubs it.
  b.utility.fetcher({ client = b.client }, 'http://x/api/task',
    { method = 'GET', headers = { authorization = 'Bearer resident-9' } })
  checkeq(b.inner_calls[1].fetchdef.headers.authorization, 'Bearer resident-9')
  checkeq(station:redact('Bearer resident-9'), 'Bearer [redacted]')
end)

local function allow_station(profile)
  return st.new({ proxy = 'off', config = { station = 1, profiles = { default = profile } } })
end

-- An operation context as the generated Lua SDK builds it.
local function opctx(entity, name, reqmatch)
  return { op = { entity = entity, name = name, input = 'match' },
    reqmatch = reqmatch or {}, out = {},
    make_error = function(_, code, msg)
      return { is_sdk_error = true, code = code, msg = msg }
    end }
end

testcase('allow-prepoint', function()
  local station = allow_station({ sdk = { taskpad = { policy = {
    allow = { op = { 'load', 'task.list' } } } } } })
  local b = bind(station)
  local binding = b.adapter._binding

  local refused = opctx('task', 'create')
  binding.PrePoint(refused)
  check(refused.out.point.is_sdk_error, 'an SDK error, which make_point short-circuits on')
  checkeq(refused.out.point.code, 'station_op_allow')
  checkeq(refused.out.point.msg, 'station_op_allow: operation "task.create" denied by ' ..
    'the allow.op policy of plugin "taskpad"')

  for _, name in ipairs({ 'load', 'list' }) do
    local admitted = opctx('task', name)
    binding.PrePoint(admitted)
    checkeq(admitted.out.point, nil, 'task.' .. name)
  end

  local acted = opctx('task', 'create', { ['$action'] = 'adopt' })
  binding.PrePoint(acted)
  checkeq(acted.out.point.msg, 'station_op_allow: operation "task.create:adopt" denied by ' ..
    'the allow.op policy of plugin "taskpad"')

  -- Raw access is the transport's to check, with its method.
  local raw = opctx('_', 'direct')
  binding.PrePoint(raw)
  checkeq(raw.out.point, nil, 'direct')

  local codes = {}
  for _, ev in ipairs(station:events()) do
    if 'error' == ev.kind then
      codes[#codes + 1] = ev.err.code
    end
  end
  checkeq(table.concat(codes, ','), 'station_op_allow,station_op_allow')
end)

testcase('allow-transport-in-test-mode', function()
  local station = allow_station({ sdk = { taskpad = { policy = {
    allow = { op = { 'task.load', 'direct' }, method = { 'get' } } } } } })
  local b = bind(station, { mode = 'test' })
  local function send(op, method)
    return b.utility.fetcher({ client = b.client, op = op }, 'https://api.x.com/v1',
      { method = method, headers = {} })
  end

  checkeq(send({ entity = 'task', name = 'load' }, 'GET').status, 200)
  checkeq(send({ entity = '_', name = 'direct' }, 'GET').status, 200)
  local _, err = send({ entity = 'task', name = 'remove' }, 'GET')
  checkeq(err.code, 'station_op_allow')
  _, err = send({ entity = '_', name = 'direct' }, 'POST')
  checkeq(err.code, 'station_method_allow')
  _, err = send(nil, 'DELETE')
  checkeq(err.code, 'station_method_allow')
  checkeq(#b.inner_calls, 2, 'a refused request reaches no transport')
end)

testcase('allow-api-level-reaches-a-tagged-instance', function()
  local station = allow_station({ api = { taskpad = { policy = {
    allow = { method = { 'GET' } } } } } })
  local b = bind(station, { options = { apikey = '', feature = {
    station = { active = true, as = 'eu' } } } })
  local _, err = b.utility.fetcher({ client = b.client }, 'https://api.x.com/v1',
    { method = 'POST', headers = {} })
  checkeq(err.message, 'station_method_allow: method "POST" denied by the ' ..
    'allow.method policy of plugin "taskpad$eu"')
end)

testcase('http-whole-without-userinfo', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, { mode = 'test' })
  for _, url in ipairs({ 'https://u:s3cret@h x/y', 'https://u:p@h:99999/x' }) do
    b.utility.fetcher({ client = b.client }, url, { method = 'GET', headers = {} })
  end
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      local shown = ev.http.host .. ' ' .. ev.http.path
      check(string.find(shown, 's3cret', 1, true) == nil, shown)
      check(string.find(shown, 'u:p@', 1, true) == nil, shown)
    end
  end
end)

testcase('http-userinfo-to-last-at', function()
  local cases = {
    { 'https://u:p@ss@h/x', 'h', '/x' },
  }
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station, { mode = 'test' })
  for _, c in ipairs(cases) do
    b.utility.fetcher({ client = b.client }, c[1], { method = 'GET', headers = {} })
  end

  local got = {}
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      got[#got + 1] = ev.http.host .. ' ' .. ev.http.path
    end
  end
  local want = {}
  for _, c in ipairs(cases) do
    want[#want + 1] = c[2] .. ' ' .. c[3]
  end
  checkeq(table.concat(got, ' | '), table.concat(want, ' | '),
    'host and path of each request')
end)

testcase('secret-miss', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  -- No resident credential, nothing in the environment for this slug:
  -- the operation fails (nil, err) with the miss code - never a raise
  -- on the transport path.
  local config = make_config({ main = {
    name = 'NoSuchXyzStation', slug = 'no-such-xyz-station',
    version = '0.0.1', target = 'lua' } })
  local b = bind(station, { config = config,
    options = { apikey = '', base = 'http://x' } })

  local res, err = b.utility.fetcher({ client = b.client }, 'http://x/api', {
    headers = { authorization = '[station:no-such-xyz-station]' } })
  checkeq(res, nil)
  check(type(err) == 'table' and err.code == 'station_secret_no_value',
    'expected station_secret_no_value, got: ' .. tostring(err))
  checkeq(#b.inner_calls, 0, 'the wire must not be reached without a credential')
end)

testcase('order', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  -- A wrapping feature between the base transport and station (a
  -- map-form activation with no ordering splice): the position guard
  -- fails loudly (design 3.3).
  checkfails('station_wrap_order', function()
    bind(station, { features = { 'test', 'retry' }, no_position = true })
  end)

  -- An inert base stray (the lua _make_feature fallback on a
  -- pre-station SDK) is tolerated wherever it lands: it can never wrap.
  local station2 = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station2, { features = { 'test', 'base' }, no_position = true })
  check(b.adapter._binding ~= nil, 'base strays must not trip the guard')
end)

testcase('bound-twice', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station)

  -- Same client, second arrival (generated feature + carried adapter):
  -- inert, not an error.
  local second = st.adapter_feature(station, nil)
  second:init(b.ctx, { active = true })
  checkeq(second._binding, nil)

  -- A genuinely different client of the same SDK: the slug check fails.
  checkfails('station_bound_twice', function()
    bind(station)
  end)
end)

testcase('inert-without-station', function()
  st.reset()
  -- No handle, no ambient instance: the adapter is a no-op that emits
  -- nothing and fails nothing (design 3.1).
  local adapter = st.adapter_feature(nil, nil)
  local ctx = { client = { mode = 'live', features = {} },
    utility = { fetcher = function() end }, options = {}, config = make_config() }
  adapter:init(ctx, { active = true })
  checkeq(adapter._binding, nil)
  adapter:PrePoint({})
  adapter:PreDone({})
end)

testcase('hooks', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local b = bind(station)
  local bridge = b.adapter._binding

  local opctx = { client = b.client, op = { entity = 'task', name = 'load' } }
  bridge.PrePoint(opctx)
  check(type(opctx['station$']) == 'table')
  local corr = opctx['station$'].corr
  check(type(corr) == 'string' and corr ~= '')

  opctx.result = { ok = true }
  bridge.PreDone(opctx)

  local opev = nil
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'op' then
      opev = ev
    end
  end
  check(opev ~= nil, 'expected an op event')
  checkeq(opev.op.entity, 'task')
  checkeq(opev.op.op, 'load')
  checkeq(opev.op.outcome, 'ok')
  checkeq(opev.corr, corr)

  -- The '_' absence sentinel reads as empty; err results read as err.
  checkeq(st.result_outcome({ result = { ok = false } }), 'err')
  checkeq(st.result_outcome({ result = { err = 'x' } }), 'err')
  checkeq(st.result_outcome({}), 'unknown')
  local unopened = { op = { entity = '_', name = '_' } }
  bridge.PrePoint(unopened)
  bridge.PreUnexpected(unopened)
  local last = station:events()
  local ev = last[#last]
  checkeq(ev.op.entity, '')
  checkeq(ev.op.outcome, 'unexpected')
end)

testcase('hosts-policy', function()
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = { taskpad = {
      policy = { hosts = { 'api.good.example' } } } } } },
  } })
  local b = bind(station)

  local res, err = b.utility.fetcher({ client = b.client },
    'http://evil.example/api/task', { headers = {} })
  checkeq(res, nil)
  check(type(err) == 'table' and err.code == 'station_host_allow',
    'expected station_host_allow, got: ' .. tostring(err))
  checkeq(#b.inner_calls, 0)

  -- An allowed host passes, with manual redirects asked of the
  -- transport.
  station.broker:hoist('taskpad', 'v')
  local res2 = b.utility.fetcher({ client = b.client },
    'http://api.good.example/api/task', { headers = {} })
  check(res2 ~= nil)
  checkeq(b.inner_calls[1].fetchdef.redirect, 'manual')
end)

testcase('hosts-policy-hostname', function()
  -- An IPv6 host keeps its brackets, and neither a port nor the userinfo,
  -- a raw `@` in its password among it, reaches the host.
  local cases = {
    { '[::1]', 'http://[::1]:8080/x', true },
    { '[::1]', 'http://[::2]:8080/x', false },
    { 'api.test', 'https://api.test:443/x', true },
    { 'api.test', 'https://evil.test:443/x', false },
    { 'api.test', 'https://u:p@ss@api.test/x', true },
    { 'api.test', 'https://api.test:x@evil.test/x', false },
    { 'api.test', 'https://API.TEST/x', true },
    { 'api.test', 'https://EVIL.TEST/x', false },
  }
  for _, c in ipairs(cases) do
    local station = st.new({ proxy = 'off', config = {
      station = 1,
      profiles = { default = { sdk = { taskpad = { policy = { hosts = { c[1] } } } } } },
    } })
    local b = bind(station)
    station.broker:hoist('taskpad', 'v')
    local _, err = b.utility.fetcher({ client = b.client }, c[2], { headers = {} })
    local code = type(err) == 'table' and err.code or nil
    checkeq(code, (not c[3]) and 'station_host_allow' or nil, c[1] .. ' against ' .. c[2])
  end
end)

local function mode_request(policy, mode)
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = { taskpad = { policy = policy } } } },
  } })
  local b = bind(station)
  station.broker:hoist('taskpad', 'v')
  b.client.mode = mode or 'live'
  local _, err = b.utility.fetcher({ client = b.client },
    'http://api.good.example/api/task', { headers = {} })
  return station, err, #b.inner_calls
end

testcase('policy-mode-block', function()
  for _, policy in ipairs({ { mode = 'block' },
    { mode = 'block', hosts = { 'api.good.example' } } }) do
    local station, err, calls = mode_request(policy)
    checkeq(calls, 0, 'the transport is not called')
    checkeq(type(err) == 'table' and err.code or nil, 'station_blocked', 'code')
    check(nil ~= string.find(err.message, 'mode "block"', 1, true), err.message)
    local codes = {}
    for _, ev in ipairs(station:events()) do
      if 'error' == ev.kind then
        codes[#codes + 1] = ev.err.code
      end
    end
    checkeq(table.concat(codes, ','), 'station_blocked', 'one error event')
  end
end)

testcase('policy-from-the-api-block', function()
  -- An instance with no sdk block of its own takes its api's policy.
  for _, c in ipairs({
    { { mode = 'block' }, 'http://api.good.example/api/task', 'station_blocked' },
    { { hosts = { 'api.good.example' } }, 'http://evil.example/api/task', 'station_host_allow' },
  }) do
    local station = st.new({ proxy = 'off', config = {
      station = 1,
      profiles = { default = { api = { taskpad = { policy = c[1] } } } },
    } })
    local b = bind(station)
    station.broker:hoist('taskpad', 'v')
    local _, err = b.utility.fetcher({ client = b.client }, c[2], { headers = {} })
    checkeq(type(err) == 'table' and err.code or nil, c[3], c[3])
  end
end)

testcase('policy-mode-needs-proxy', function()
  for _, mode in ipairs({ 'record', 'replay', 'mock' }) do
    local _, err, calls = mode_request({ mode = mode })
    checkeq(calls, 0, mode .. ': the transport is not called')
    checkeq(type(err) == 'table' and err.code or nil, 'station_no_proxy', mode)
  end
end)

testcase('policy-mode-live', function()
  for _, c in ipairs({ { { mode = 'live' }, 'live' },
    { { hosts = { 'api.good.example' } }, 'live' }, { { mode = 'block' }, 'test' } }) do
    local _, err, calls = mode_request(c[1], c[2])
    checkeq(err, nil, 'no error')
    checkeq(calls, 1, 'the transport is called')
  end
end)

testcase('require-proxy', function()
  local station = st.new({ config = st.NULL, proxy = 'require' })
  local b = bind(station)

  -- Fail-closed means traffic (design 2.1): construction succeeded,
  -- every operation fails on the operation path.
  local res, err = b.utility.fetcher({ client = b.client },
    'http://x/api', { headers = {} })
  checkeq(res, nil)
  check(type(err) == 'table' and err.code == 'station_no_proxy',
    'expected station_no_proxy, got: ' .. tostring(err))
end)

-- The link with no luasocket, in a process that cannot load it.
testcase('a link without luasocket is solo, naming why', function()
  local home = os.tmpname()
  os.remove(home)
  os.execute('mkdir -p "' .. home .. '/.voxgig/station"')
  local token = io.open(home .. '/.voxgig/station/token', 'w')
  token:write('a-token\n')
  token:close()
  local here = arg[0]:match('^(.*)/') or '.'
  local script = home .. '/run.lua'
  local handle = io.open(script, 'w')
  handle:write([[
    package.preload.socket = function() error('module not found', 0) end
    package.path = ']] .. here .. [[/../src/?.lua;' .. package.path
    dofile(']] .. here .. [[/structhome.lua')
    local st = require('voxgig_station')
    for _, proxy in ipairs({ 'auto', 'require' }) do
      local station = st.new({ config = st.NULL, proxy = proxy })
      for _, ev in ipairs(station:events()) do
        print(ev.meta.warn)
      end
      print(station:status().proxy.state)
      local res, err = station:_transport('acme', function() return { status = 200 }, nil end,
        { client = { mode = 'live' } }, 'http://api.test/x', { method = 'GET', headers = {} })
      print(res ~= nil and res.status or err.message)
      station:close()
      print(station:status().proxy.state)
    end
  ]])
  handle:close()
  local pipe = io.popen('HOME="' .. home .. '" VOXGIG_STATION_URL= ' ..
    (os.getenv('LUA') or 'lua5.4') .. ' ' .. script .. ' 2>&1')
  local out = pipe:read('a')
  pipe:close()
  os.execute('rm -rf "' .. home .. '"')
  local cause = 'not found: lua attaches with luasocket, which is not installed'
  checkeq(out, table.concat({
    'proxy absent (' .. cause .. '); running solo', 'solo', '200', 'closed',
    'proxy not attached (' .. cause .. '); every operation fails station_no_proxy until it is',
    'solo', 'station_no_proxy: proxy: "require" is set and no proxy is attached (' .. cause .. ')',
    'closed', '',
  }, '\n'), 'each goes as solo does, naming why')
end)

testcase('noauth', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local config = make_config()
  config.options.auth = nil
  local b = bind(station, { config = config,
    options = { base = 'http://x' } })

  checkeq(station:plugins()[1].rung, 'none')
  check(b.options.apikey == nil or b.options.apikey == '',
    'no placeholder is planted for auth-inactive plugins')

  -- The wrap still observes.
  b.utility.fetcher({ client = b.client }, 'http://x/api', { headers = {} })
  local httpev = nil
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      httpev = ev
    end
  end
  check(httpev ~= nil, 'auth-inactive plugins still get wire-truth events')
end)

testcase('legacy-config', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local config = make_config({ main = { name = 'VoxgigSolardemo' } })
  bind(station, { config = config, options = { apikey = '', base = 'http://x' } })

  local plugin = station:plugins()[1]
  checkeq(plugin.slug, 'voxgigsolardemo')
  checkeq(plugin.descriptor.version, '0.0.0')
  checkeq(plugin.descriptor.target, 'unknown')
  checkeq(#plugin.warnings, 1)
end)

local function chainstation(providers, plugins)
  return st.new({ proxy = 'off', plugins = plugins, config = {
    station = 1, profiles = { default = { secrets = { providers = providers } } },
  } })
end

local function envonlywarnings(station)
  local out = {}
  for _, ev in ipairs(station:events()) do
    local warn = ev.meta ~= nil and ev.meta.warn or ''
    if string.find(warn, 'env%-only') ~= nil then
      out[#out + 1] = warn
    end
  end
  return out
end

modecase('env-only', 'env-only-says-so', function()
  local station = chainstation({ { kind = 'env' }, { kind = 'hashicorp' }, { kind = 'dotenv' },
    { kind = 'Keychain' } })
  local warned = envonlywarnings(station)
  checkeq(#warned, 1, 'an env-only station must say so when the chain names other stores')
  check(string.find(warned[1], 'sekreto is not loaded', 1, true) ~= nil, warned[1])
  check(string.find(warned[1], '[Keychain, dotenv, hashicorp]', 1, true) ~= nil, warned[1])
  checkeq(station:status().secrets, 'env-only')
  checkeq(#envonlywarnings(chainstation({ { kind = 'env' } })), 0, 'an env chain needs no sekreto')
end)

modecase('sekreto', 'sekreto resolves the chain, and nothing says env-only', function()
  local station = chainstation({ { kind = 'env' }, { kind = 'dotenv', file = '/nonexistent/.env' } })
  checkeq(#envonlywarnings(station), 0)
  checkeq(station:status().secrets, nil)
  checkfails('station_secret_no_value', function()
    station.broker:value('taskpad', 'no_such_xyz_station_secret.apikey')
  end)
end)

modecase('sekreto', 'a chain naming a kind not handed in is refused at open', function()
  local ok, err = pcall(chainstation, { { kind = 'env' }, { kind = 'hashicorp' } })
  check(not ok, 'expected a refusal')
  checkeq(err.code, 'station_secret_error')
  check(string.find(err.message, 'unknown provider kind: hashicorp', 1, true) ~= nil, err.message)
  check(string.find(err.message, 'plugins option', 1, true) ~= nil, err.message)
  check(st.current() == nil, 'a refused chain leaves no ambient station')
end)

-- The SDK's copy goes first: the plugin definitions its config lists were
-- built against it.
modecase('sekreto', 'the broker takes a generated SDK\'s sekreto before a checkout\'s', function()
  local real = require('sekreto')
  local built = 0
  package.loaded['feature.secrets.sekreto'] = setmetatable({
    sekreto = function(options)
      built = built + 1
      return real.sekreto(options)
    end,
  }, { __index = real })
  local ok, err = pcall(function()
    local broker = st.SecretBroker.new({ { kind = 'env' } })
    checkeq(built, 1)
    checkfails('station_secret_no_value', function()
      broker:value('taskpad', 'no_such_xyz_station_secret.apikey')
    end)
  end)
  package.loaded['feature.secrets.sekreto'] = nil
  if not ok then
    error(err, 0)
  end
end)

-- Plugin definitions carry functions, so a second open compares them by name.
testcase('open compares plugin definitions by name', function()
  local function def(name)
    return { name = name, define = function() end }
  end
  local config = st.parse_config('{ "station": 1 }')
  local first = st.open({ config = config, proxy = 'off', plugins = { def('probe') } })
  check(st.open({ config = config, proxy = 'off', plugins = { def('probe') } }) == first)
  checkfails('station_open_conflict', function()
    st.open({ config = config, proxy = 'off', plugins = { def('other') } })
  end)
  checkfails('station_open_conflict', function()
    st.open({ config = config, proxy = 'off' })
  end)
end)

testcase('close-unused', function()
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = {
      api = { taskpad = {}, tsakpad = {}, pets = {}, billing = {} },
      sdk = { taskpad = {}, ['taskpad$us'] = {}, ['pets$off'] = { active = false } },
    } },
  } })
  bind(station, {})
  local billing = make_config()
  billing.main.name = 'Billing'
  billing.main.slug = 'billing'
  bind(station, { config = billing })
  local before = #station:events()
  station:close()
  local warns = {}
  for i, ev in ipairs(station:events()) do
    if i > before and ev.kind == 'station' and ev.meta ~= nil and ev.meta.warn ~= nil then
      warns[#warns + 1] = ev.meta.warn
    end
  end
  checkeq(table.concat(warns, '|'), 'declared instance "taskpad$us" was never built|'
    .. 'api block "tsakpad" is referenced by no instance')
end)

testcase('close', function()
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = { typo = { base = 'http://x' } } } },
  } })
  station:close()
  local warned = false
  for _, ev in ipairs(station:events()) do
    if ev.meta ~= nil and ev.meta.warn == 'declared instance "typo" was never built' then
      warned = true
    end
  end
  check(warned, 'close() warns of a declared instance never built')

  checkfails('station_no_plugin', function()
    station:connect({ new = function() end }, {})
  end)
end)

testcase('profile-base', function()
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = { taskpad = {
      base = 'http://from-profile' } } } },
  } })
  -- A named instance is constructed with the profile's base (design 3.5
  -- rung 4 over 1), and the caller's own (rung 7) beats it.
  checkeq(station:options('taskpad', {}).base, 'http://from-profile')
  checkeq(station:options('taskpad', { base = 'http://mine' }).base, 'http://mine')

  -- The binding writes no base into the SDK's options.
  local b = bind(station, { calleropts = {},
    options = { apikey = '', base = 'http://localhost:8901' } })
  checkeq(b.options.base, 'http://localhost:8901')
end)

testcase('options-form', function()
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local options = station:options({ base = 'http://mine' })
  checkeq(options.base, 'http://mine')
  checkeq(options.feature.station.active, true)
  check(type(options.feature.station.station) == 'function',
    'the handle rides as a function closure')
  checkeq(options.feature.station.station(), station)
end)

-- What an SDK generated without the station feature does when it is
-- constructed: make_options' feature order, the constructor's loops,
-- feature_add's anchors and feature_init, as sdkgen's lua templates
-- write them. The lua factory answers a name it has no class for with an
-- inert `base` feature. `statuses` scripts the wire, one per attempt.
local function generated_sdk(statuses)
  local known = { cache = true, retry = true, test = true }
  local sent = {}
  local config = make_config()

  local function make_feature(name)
    local f = { name = known[name] and name or 'base' }
    function f.get_name(self)
      return self.name
    end
    function f.init(self, ctx)
      local inner = ctx.utility.fetcher
      if 'test' == self.name then
        ctx.utility.fetcher = function()
          return { status = 200, headers = {} }, nil
        end
      elseif 'retry' == self.name then
        ctx.utility.fetcher = function(c, url, def)
          local res, err = inner(c, url, def)
          for _ = 1, 2 do
            if err ~= nil or res.status ~= 503 then
              break
            end
            res, err = inner(c, url, def)
          end
          return res, err
        end
      else
        ctx.utility.fetcher = function(c, url, def)
          return inner(c, url, def)
        end
      end
    end
    return f
  end

  local function featureorder(fmap)
    local names = {}
    for k, _ in pairs(fmap) do
      if type(k) == 'string' then
        names[#names + 1] = k
      end
    end
    table.sort(names)
    local order = {}
    for _, n in ipairs(names) do
      if 'test' == n then
        order[1] = 'test'
      end
    end
    for _, n in ipairs(names) do
      if 'test' ~= n then
        order[#order + 1] = n
      end
    end
    local si, ti = nil, nil
    for i, n in ipairs(order) do
      if 'station' == n then
        si = i
      end
    end
    if si ~= nil then
      table.remove(order, si)
      for i, n in ipairs(order) do
        if 'test' == n then
          ti = i
        end
      end
      table.insert(order, ti == nil and 1 or ti + 1, 'station')
    end
    return order
  end

  local function feature_add(features, f)
    local fopts = f._options or {}
    local before, after, replace = fopts.__before__, fopts.__after__, fopts.__replace__
    if before or after or replace then
      for i, ef in ipairs(features) do
        if before == ef.name then
          table.insert(features, i, f)
          return
        elseif after == ef.name then
          table.insert(features, i + 1, f)
          return
        elseif replace == ef.name then
          features[i] = f
          return
        end
      end
    end
    features[#features + 1] = f
  end

  local SDK = {}
  function SDK.new(options)
    local fmap = type(options.feature) == 'table' and options.feature or {}
    local live = not (type(fmap.test) == 'table' and fmap.test.active == true)
    local self = { mode = live and 'live' or 'test', features = {}, options = options }
    self.utility = { fetcher = function(_c, url)
      sent[#sent + 1] = url
      return { status = statuses[#sent] or 200, headers = {} }, nil
    end }
    local ctx = { client = self, utility = self.utility, options = options, config = config }

    for _, fname in ipairs(featureorder(fmap)) do
      if type(fmap[fname]) == 'table' and fmap[fname].active == true then
        feature_add(self.features, make_feature(fname))
      end
    end
    for _, f in ipairs(options.extend or {}) do
      feature_add(self.features, f)
    end
    for _, f in ipairs(self.features) do
      local fopts = fmap[f.name]
      if type(fopts) == 'table' and fopts.active == true then
        f:init(ctx, fopts)
      end
    end

    function self.list()
      local opctx = { client = self, utility = self.utility, options = options,
        config = config, op = { entity = 'task', name = 'list' } }
      for _, f in ipairs(self.features) do
        if type(f.PrePoint) == 'function' then
          f:PrePoint(opctx)
        end
      end
      local res, err = self.utility.fetcher(opctx, 'http://localhost:8901/api/task',
        { method = 'GET', headers = {} })
      opctx.result = { ok = err == nil and res.status == 200, err = err }
      for _, f in ipairs(self.features) do
        if type(f.PreDone) == 'function' then
          f:PreDone(opctx)
        end
      end
      return res
    end
    return self
  end

  return SDK, sent
end

local function placed(client)
  local names = {}
  for _, f in ipairs(client.features) do
    if 'base' ~= f.name then
      names[#names + 1] = f.name
    end
  end
  return table.concat(names, ',')
end

local function wire(station)
  local out = {}
  for _, ev in ipairs(station:events()) do
    if 'http' == ev.kind then
      out[#out + 1] = 'http ' .. tostring(ev.http.status)
    elseif 'op' == ev.kind then
      out[#out + 1] = 'op ' .. ev.op.outcome
    end
  end
  return table.concat(out, ',')
end

local function anchorof(fmap)
  local got = st.adapter_anchor(fmap)
  local keys = {}
  for k, v in pairs(got) do
    keys[#keys + 1] = k .. '=' .. v
  end
  table.sort(keys)
  return table.concat(keys, ',')
end

testcase('adapter-anchor', function()
  checkeq(anchorof(nil), '')
  checkeq(anchorof({}), '')
  checkeq(anchorof({ station = { active = true } }), '')
  checkeq(anchorof({ retry = { active = true } }), '__before__=retry')
  checkeq(anchorof({ retry = { active = true }, cache = { active = true } }), '__before__=cache')
  checkeq(anchorof({ cache = { active = false }, retry = { active = true } }), '__before__=retry')
  checkeq(anchorof({ station = { active = true }, timeout = { active = true } }),
    '__before__=timeout')
  checkeq(anchorof({ test = { active = true }, retry = { active = true } }), '__after__=test')
  checkeq(anchorof({ test = { active = false }, retry = { active = true } }), '__before__=retry')
  -- sdkgen's ordered list form: list order is init order.
  checkeq(anchorof({ { name = 'retry', active = true } }), '__before__=retry')
  checkeq(anchorof({ { name = 'retry', active = true }, { name = 'cache', active = true } }),
    '__before__=retry')
  checkeq(anchorof({ { name = 'retry', active = true }, { name = 'test', active = true } }),
    '__after__=test')
  checkeq(anchorof({ { name = 'station', active = true }, { name = 'retry' } }), '')
  -- The generated constructor sorts a map's names with table.sort.
  local first = { 'Zed', 'apple' }
  table.sort(first)
  checkeq(anchorof({ Zed = { active = true }, apple = { active = true } }),
    '__before__=' .. first[1])
end)

testcase('options-keeps-the-list-form', function()
  local station = st.new({ proxy = 'off', config = {
    station = 1,
    profiles = { default = { sdk = {
      taskpad = {}, ['taskpad$eu'] = { options = { prefix = '/eu' } },
    } } },
  } })
  local function names(feature)
    local out = {}
    for _, f in ipairs(feature) do
      out[#out + 1] = f.name
    end
    return table.concat(out, ',')
  end

  local bare = station:options({ feature = { { name = 'retry', active = true } } }).feature
  checkeq(names(bare), 'station,retry')
  checkeq(bare[1].active, true)

  local tested = station:options({ feature = {
    { name = 'test', active = true }, { name = 'retry', active = true } } }).feature
  checkeq(names(tested), 'test,station,retry')

  local moved = station:options({ feature = {
    { name = 'retry', active = true },
    { name = 'station', instance = 'taskpad$eu' },
    { name = 'test', active = true },
  } })
  checkeq(names(moved.feature), 'retry,test,station')
  checkeq(moved.feature[3].instance, 'taskpad$eu')

  -- connect reads the instance from the list, so its block reaches the SDK.
  local seen
  station:connect(function(o)
    seen = o
    return {}
  end, { feature = { { name = 'station', instance = 'taskpad$eu' } } })
  checkeq(seen.prefix, '/eu')
  checkeq(names(seen.feature), 'station')
end)

testcase('placement-live-retry', function()
  local SDK, sent = generated_sdk({ 503, 200 })
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local client = station:connect(SDK, { apikey = 'real-secret',
    feature = { retry = { active = true } } })

  checkeq(placed(client), 'station,retry')
  client.list()
  checkeq(#sent, 2)
  checkeq(wire(station), 'http 503,http 200,op ok')
end)

testcase('placement-live-two-features', function()
  local SDK = generated_sdk({})
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local client = station:adopt(SDK, { apikey = 'real-secret',
    feature = { retry = { active = true }, cache = { active = true } } })
  checkeq(placed(client), 'station,cache,retry')
end)

testcase('placement-test-mode', function()
  local SDK = generated_sdk({})
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local client = station:connect(SDK, {
    feature = { test = { active = true }, retry = { active = true } } })
  checkeq(placed(client), 'test,station,retry')
end)

testcase('placement-alone', function()
  local SDK = generated_sdk({})
  local station = st.new({ config = st.NULL, proxy = 'off' })
  checkeq(placed(station:connect(SDK, { apikey = 'real-secret' })), 'station')
end)

-- Like holds, for a graph that may loop back on itself.
local function holds_once(v, needle, seen)
  seen = seen or {}
  if type(v) == 'string' then
    return string.find(v, needle, 1, true) ~= nil
  end
  if type(v) ~= 'table' or seen[v] then
    return false
  end
  seen[v] = true
  for k, x in pairs(v) do
    if holds_once(k, needle, seen) or holds_once(x, needle, seen) then
      return true
    end
  end
  return false
end

testcase('exposure-adopt', function()
  local secret = 'exposure-key-101'
  local SDK = generated_sdk({})
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local client = station:adopt(SDK, { apikey = secret })
  client.list()

  checkeq(client.options.feature.station.calleropts.apikey, nil, 'the entry keeps no key')
  check(not holds_once(client.options, secret), 'the options hold no secret')
end)

testcase('exposure-inverted', function()
  local secret = 'exposure-key-101'
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local options = station:options({ apikey = secret })
  checkeq(options.apikey, nil, 'construction takes the key out')
  check(not holds_once(options, secret), 'the options hold no secret')
end)

print('\n' .. PASSCOUNT .. ' passed, ' .. FAILCOUNT .. ' failed')

os.exit(0 == FAILCOUNT and 0 or 1)
