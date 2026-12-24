-- RUN: lua5.4 test/conform.lua
-- RUN-SOME: lua5.4 test/conform.lua secretname
--
-- The station conformance suite: the pure-contract half of the design's
-- (station.md 13) corpus, from spec/station.json, through voxgig/omni -
-- the same file every port runs. Sections that need live SDK machinery
-- (event correlation) live in the unit suite's fake-seam
-- harness (test/station.lua) and, end to end, in generated-SDK runs;
-- the corpus carries what a port can prove with no SDK present.
--
-- No third-party test framework: a failing omni check raises an
-- OmniError table, printed here and reflected in the exit code (omni's
-- own lua harness pattern).
--
-- omni is a sibling checkout, not a published rock: found via
-- $OMNI_HOME, else the usual workspace locations.

package.path = 'src/?.lua;test/?.lua;' .. package.path

-- Locate the voxgig/omni checkout (the convention sekreto and the other
-- station ports use).
local function omnihome()
  -- The env var is APPENDED rather than written as the first element:
  -- an unset OMNI_HOME is nil, and a nil at index 1 makes `ipairs` stop
  -- immediately - so every sibling-checkout fallback below it was
  -- skipped, and the suite could only ever run with OMNI_HOME set. That
  -- is exactly the CI case (the other ports rely on the fallbacks), and
  -- it read as a port failure rather than a lookup bug.
  local candidates = {
    '../omni',
    '../../omni',
    '/workspace/omni',
    '/workspace/voxgig/omni',
    '/home/user/omni',
  }
  local declared = os.getenv('OMNI_HOME')
  if declared ~= nil and declared ~= '' then
    table.insert(candidates, 1, declared)
  end

  for _, candidate in ipairs(candidates) do
    local marker = io.open(candidate .. '/spec/fib.json', 'r')
    if marker ~= nil then
      marker:close()
      return candidate
    end
  end
  error('station: voxgig/omni not found - set OMNI_HOME', 0)
end

local OMNI = omnihome()
package.path = OMNI .. '/lua/src/?.lua;' .. package.path

dofile((arg[0]:match('^(.*)/') or '.') .. '/structhome.lua')
dofile((arg[0]:match('^(.*)/') or '.') .. '/sekretohome.lua')

local runner = require('runner')
local u = require('util')
local st = require('voxgig_station')

-- The station spec, wherever this port is running from (lua/ or the
-- repo root).
local function specfile()
  local dir = '.'
  for _ = 1, 8 do
    local cand = dir .. '/spec/station.json'
    local handle = io.open(cand, 'r')
    if handle ~= nil then
      handle:close()
      return cand
    end
    dir = dir .. '/..'
  end
  error('station: spec/station.json not found', 0)
end

-- ---------------------------------------------------------------------
-- Bridges between omni's value model (u.map/u.list/u.NULL) and the
-- library's (plain tables tagged st.map/st.list, st.NULL). Spec nulls
-- arrive as omni's NULL sentinel (or NULLMARK); restore them so a
-- subject sees what the spec means - kept for `canonical` and an SDK's
-- config (st.NULL), dropped for other config-shaped inputs (absent),
-- exactly as the ts/rb conform tests denull.
-- ---------------------------------------------------------------------

local function tostation(val, keepnull)
  if u.isabsent(val) then
    return nil
  end
  if u.isnull(val) or u.NULLMARK == val then
    if keepnull then
      return st.NULL
    end
    return nil
  end
  if u.islist(val) then
    local out = st.list({})
    for i, v in ipairs(val) do
      local conv = tostation(v, keepnull)
      out[i] = conv == nil and st.NULL or conv
    end
    return out
  end
  if u.ismap(val) then
    local out = st.map({})
    for k, v in pairs(val) do
      local conv = tostation(v, keepnull)
      if conv ~= nil then
        out[k] = conv
      end
    end
    return out
  end
  return val
end

local function toomni(val)
  if val == st.NULL then
    return u.NULL
  end
  if type(val) == 'table' then
    if st.islist(val) then
      local out = u.list({})
      for i, v in ipairs(val) do
        rawset(out, i, toomni(v))
      end
      return out
    end
    local out = u.map({})
    for k, v in pairs(val) do
      rawset(out, tostring(k), toomni(v))
    end
    return out
  end
  return val
end

-- ---------------------------------------------------------------------
-- The suite
-- ---------------------------------------------------------------------

local ONLY = arg[1]
local PASSCOUNT = 0
local FAILCOUNT = 0

local function testcase(name, body)
  if ONLY ~= nil and name ~= ONLY then
    return
  end
  local ok, err = pcall(body)
  if ok then
    PASSCOUNT = PASSCOUNT + 1
    print('ok   - ' .. name)
  else
    FAILCOUNT = FAILCOUNT + 1
    print('FAIL - ' .. name)
    print(runner.errmessage(err))
  end
end

local R = runner.makeRunner(specfile())('station')

local function feature_driver(vin)
  if u.has(vin, 'check') then
    local faults = st.feature_check(tostation(u.get(vin, 'check'), true),
      { features = tostation(u.get(vin, 'features'), true) })
    local rows = st.list({})
    for i, f in ipairs(faults) do
      rows[i] = st.map({ code = f.code, feature = f.feature, key = f.key,
        message = u.has(vin, 'message') and f.message or nil })
    end
    return toomni(rows)
  end
  if u.has(vin, 'merged') then
    local ordered = st.resolve_order(tostation(u.get(vin, 'merged'), true))
    st.check_pin(ordered)
    local names = st.list({})
    for i, o in ipairs(ordered) do
      names[i] = o.name
    end
    return toomni(names)
  end
  return toomni(st.feature_merge(st.feature_sources(tostation(u.get(vin, 'base'), true),
    tostation(u.get(vin, 'overlay'), true), u.get(vin, 'api'), u.get(vin, 'ref'))))
end

-- The `after` entry is its own outcome: `lost` or `refused` beside the rest.
local function degrade_driver(vin)
  local d = tostation(vin, false)
  local A = st.attach
  if d.open ~= nil then
    return toomni(A.opening(d.open.proxy, d.open.env, d.open.token))
  end
  if d.probe ~= nil then
    return toomni(A.probe_request(d.probe.token, d.probe.nonce))
  end
  if d.handshake ~= nil then
    local h = d.handshake
    return toomni(A.verdict(h.token, h.nonce, h.health))
  end
  if d.route ~= nil then
    local r = d.route
    return toomni(A.route(r.proxy, r.link, r.rung, r.live))
  end
  if d.aside ~= nil then
    return toomni(A.aside(d.aside.proxy, d.aside.rung))
  end
  if d.after ~= nil then
    local a = d.after
    return toomni(A.after(a.proxy, a.rung, a.attempt, a))
  end
  if d.reprobe ~= nil then
    return A.reprobes(d.reprobe.proxy, d.reprobe.ever)
  end
  local waits, wait = st.list({}), A.BACKOFF_MIN
  while #waits < d.backoff do
    waits[#waits + 1] = wait
    wait = A.next_backoff(wait)
  end
  return toomni(waits)
end

local function envelope_driver(vin)
  local d = tostation(vin, false)
  local A = st.attach
  if d.answer ~= nil then
    local raw = {}
    for _, pair in ipairs(d.answer.headers or {}) do
      raw[#raw + 1] = pair[1]
      raw[#raw + 1] = pair[2]
    end
    return toomni(A.answer_of(raw, d.answer.body))
  end
  local r = d.request
  local body = r.body
  if type(body) == 'table' then
    body = (string.gsub(body.hex, '%x%x', function(h) return string.char(tonumber(h, 16)) end))
  end
  local sent = A.envelope_of(r.url, r.method, r.headers, body, r.carries)
  if sent == nil then
    return toomni(st.map({ gap = 'body' }))
  end
  local forward = A.forward_headers(r.session, r.instance, r.corr, r.grant, r.redact,
    r.credential)
  return toomni(st.map({
    headers = A.wire_headers(r.token, '/v1/forward', forward),
    envelope = sent,
  }))
end

-- One instance of a fake SDK, solo: one request through its transport, or one
-- operation through its hooks. The events of that kind, less clock and corr.
local function event_driver(vin)
  local d = tostation(vin, false)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local options = { apikey = '', feature = { station = { active = true } } }
  local utility = { fetcher = function()
    return { status = 200, headers = { ['content-length'] = '0' } }, nil
  end }
  local client = { mode = 'test', features = {}, options = options }
  local ctx = { client = client, utility = utility, options = options, config = {
    main = { name = d.plugin, slug = d.plugin, version = '1.0.0' },
    feature = {}, options = {}, entity = {},
  } }
  local adapter = st.adapter_feature(station)
  client.features[1] = adapter
  adapter:init(ctx, options.feature.station)

  local kind = d.http and 'http' or 'op'
  if d.http then
    utility.fetcher({ client = client }, d.http.url, { method = d.http.method, headers = {} })
  else
    local opctx = { op = { entity = d.op.entity, name = d.op.name } }
    for _, stage in ipairs(d.op.stages) do
      local hook, outcome = stage:match('^([^:]+):?(.*)$')
      if outcome ~= '' then
        opctx.result = { ok = outcome == 'ok' }
      end
      adapter._binding[hook](opctx)
    end
  end

  local keys = kind == 'http' and { 'method', 'host', 'path', 'status' }
    or { 'entity', 'op', 'outcome' }
  local shown = st.list({})
  for _, ev in ipairs(station:events()) do
    if ev.kind == kind then
      local body = st.map({})
      for _, key in ipairs(keys) do
        body[key] = ev[kind][key]
      end
      shown[#shown + 1] = st.map({ kind = kind, plugin = ev.plugin, api = ev.api, [kind] = body })
    end
  end
  station:close()
  return toomni(shown)
end

local function copied(t)
  local out = st.map({})
  for k, v in pairs(t or {}) do
    out[k] = v
  end
  return out
end

-- One request through a fake SDK's transport, the SDK built with `options`
-- and the broker holding `held`: what the inner transport is handed, and what
-- the SDK's own fetchdef and options hold after the request.
local function inject_driver(vin)
  local d = tostation(vin, false)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local options = d.options
  local sent
  local utility = { fetcher = function(_, url, def)
    sent = st.map({ url = url, defurl = def.url, headers = copied(def.headers) })
    return { status = 200, headers = { ['content-length'] = '0' } }, nil
  end }
  local config = copied(d.config)
  config.main = { name = d.plugin, slug = d.plugin, version = '1.0.0' }
  config.feature = {}
  config.entity = {}
  local client = { mode = d.mode, features = {}, options = options }
  local ctx = { client = client, utility = utility, options = options, config = config }
  for i, value in ipairs(d.held) do
    station:_hoist(d.plugin, value, i - 1)
  end
  local adapter = st.adapter_feature(station)
  client.features[1] = adapter
  adapter:init(ctx, { active = true })

  local fetchdef = copied(d.fetchdef)
  fetchdef.headers = copied(d.fetchdef.headers)
  utility.fetcher({ client = client }, d.url, fetchdef)
  station:close()
  return toomni(st.map({
    sent = sent,
    kept = st.map({ headers = fetchdef.headers, options = options, url = fetchdef.url }),
  }))
end

-- A transport failure shaped as the SDK's error, whose text is its message.
local WireError = { __tostring = function(self) return self.msg end }

-- Held values over a text, or one request through a fake SDK's transport
-- with its credential resident or kept in its own options, which fails
-- quoting a header where one is named: the failure as the SDK sees it, and
-- the http and error events station recorded.
local function scrub_driver(vin)
  local d = tostation(vin, false)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  if d.text ~= nil then
    for i, value in ipairs(d.held) do
      station:_hoist('held' .. (i - 1), value)
    end
    local out = station:redact(d.text)
    station:close()
    return out
  end

  local answer = d.answer
  local options = d.options or { feature = {} }
  local utility = { fetcher = function(_, url, def)
    if answer.fail then
      local quoted = answer.quote == nil and '' or
        ' ' .. answer.quote .. ': ' .. tostring(def.headers[answer.quote])
      return nil, setmetatable({ code = 'fetch_transport',
        msg = 'failed: GET ' .. url .. ' (' .. tostring(def.url) .. ')' .. quoted }, WireError)
    end
    return { status = math.tointeger(answer.status) or answer.status, body = answer.body,
      headers = { ['content-length'] = tostring(#answer.body) } }, nil
  end }
  local client = { mode = 'live', features = {}, options = options }
  local config = copied(d.config)
  config.options = config.options or { server = {}, auth = { prefix = 'Bearer' } }
  config.main = { name = d.plugin, slug = d.plugin, version = '1.0.0' }
  config.feature = {}
  config.entity = {}
  local ctx = { client = client, utility = utility, options = options, config = config }
  if d.apikey ~= nil then
    station:_hoist(d.plugin, d.apikey)
  end
  local adapter = st.adapter_feature(station, {})
  client.features[1] = adapter
  adapter:init(ctx, { active = true })

  local _, err = utility.fetcher({ client = client }, d.url, d.fetchdef)
  local every = st.canonical_serialize(station:events())
  local events = st.list({})
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      events[#events + 1] = st.map({ kind = 'http', status = ev.http.status })
    elseif ev.kind == 'error' then
      events[#events + 1] = st.map({ kind = 'error', message = ev.err.message })
    end
  end
  local out = st.map({ events = events, clean = every == station:redact(every) })
  if err ~= nil then
    out.err = tostring(err)
  end
  station:close()
  return toomni(out)
end

-- One request through a fake SDK's transport with no proxy to reach, as the
-- operation `op` where it is given: refused, with its error event, or sent,
-- with its http event.
local function solo_driver(vin)
  local d = tostation(vin, false)
  local sdk = st.map({})
  if d.block ~= nil then
    sdk[d.plugin] = d.block
  end
  local station = st.new({ proxy = d.proxy,
    config = { station = 1, profiles = { default = { sdk = sdk } } } })
  local options = { feature = { station = { active = true } } }
  local sent = 0
  local utility = { fetcher = function()
    sent = sent + 1
    return { status = 200, headers = { ['content-length'] = '0' } }, nil
  end }
  local sdkopts = { server = {} }
  if d.auth then
    sdkopts.auth = { prefix = 'Bearer' }
  end
  local client = { mode = d.mode, features = {}, options = options }
  local ctx = { client = client, utility = utility, options = options, config = {
    main = { name = d.plugin, slug = d.plugin, version = '1.0.0' },
    feature = {}, options = sdkopts, entity = {},
  } }
  local adapter = st.adapter_feature(station)
  client.features[1] = adapter
  adapter:init(ctx, options.feature.station)

  local _, err = utility.fetcher({ client = client, op = d.op }, d.url,
    { method = 'GET', headers = {} })
  local events = st.list({})
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      events[#events + 1] = st.map({ kind = 'http', status = ev.http.status })
    elseif ev.kind == 'error' then
      events[#events + 1] = st.map({ kind = 'error', code = ev.err.code, message = ev.err.message })
    end
  end
  local out = st.map({ sent = sent, events = events })
  if err ~= nil then
    out.err = tostring(err)
  end
  station:close()
  return toomni(out)
end

-- A fake SDK whose features init in the order given, each wrapping the
-- transport the one before it left, then each request as one operation: what
-- reached the wire, and the http and op events station saw.
local function order_driver(vin)
  local d = tostation(vin, false)
  local station = st.new({ config = st.NULL, proxy = 'off' })
  local options = { apikey = '', feature = { station = { active = true } } }
  local function answer(status)
    return { status = status, headers = { ['content-length'] = '0' } }, nil
  end
  local sent = 0
  local utility = { fetcher = function()
    sent = sent + 1
    local scripted = d.statuses[sent]
    return answer(scripted and (math.tointeger(scripted) or scripted) or 200)
  end }
  local mode = 'live'
  for _, name in ipairs(d.features) do
    if name == 'test' then
      mode = 'test'
    end
  end
  local client = { mode = mode, features = {}, options = options }
  local ctx = { client = client, utility = utility, options = options, config = {
    main = { name = d.plugin, slug = d.plugin, version = '1.0.0' },
    feature = {}, options = { server = {} }, entity = {},
  } }
  local adapter = st.adapter_feature(station)
  for at, name in ipairs(d.features) do
    client.features[at] = name == 'station' and adapter or { name = name }
  end

  local ok, err = pcall(function()
    for _, name in ipairs(d.features) do
      local inner = utility.fetcher
      if name == 'station' then
        adapter:init(ctx, options.feature.station)
      elseif name == 'test' then
        utility.fetcher = function()
          return answer(200)
        end
      elseif name == 'retry' then
        utility.fetcher = function(fctx, url, def)
          local res, ferr = inner(fctx, url, def)
          local again = 0
          while again < 2 and res and res.status == 503 do
            res, ferr = inner(fctx, url, def)
            again = again + 1
          end
          return res, ferr
        end
      elseif name == 'cache' then
        local memo = {}
        utility.fetcher = function(fctx, url, def)
          if memo[url] == nil then
            memo[url] = { inner(fctx, url, def) }
          end
          return memo[url][1], memo[url][2]
        end
      end
    end
  end)
  if not ok then
    station:close()
    error(err, 0)
  end

  for _ = 1, d.requests do
    local opctx = { client = client, op = { entity = 'note', name = 'list' } }
    adapter._binding.PrePoint(opctx)
    local res = utility.fetcher(opctx, 'https://api.example.com/v1/notes',
      { method = 'GET', headers = {} })
    opctx.result = { ok = res.status < 400 }
    adapter._binding.PreDone(opctx)
  end

  local events = st.list({})
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      events[#events + 1] = st.map({ kind = 'http', status = ev.http.status })
    elseif ev.kind == 'op' then
      events[#events + 1] = st.map({ kind = 'op', outcome = ev.op.outcome })
    end
  end
  station:close()
  return toomni(st.map({ sent = sent, events = events }))
end

-- One driver per section this port RUNS, registered by iterating this
-- table; `sections-covered` holds it, with PENDING, to the corpus.
local DRIVERS = {
  { 'secretname', function(vin)
    local slug = u.get(vin, 'slug')
    local secretname = st.secretname_of(slug, tostation(u.get(vin, 'index')) or 0,
      tostation(u.get(vin, 'secret')), tostation(u.get(vin, 'option')))
    return u.map({
      envtoken = st.envtoken(slug),
      secretname = secretname,
      envkey = st.envkey(secretname),
    })
  end },

  { 'placeholder', function(slug)
    return st.placeholder_for(slug)
  end },

  { 'substitute', function(vin)
    local url, headers = st.substitute(u.get(vin, 'url'),
      tostation(u.get(vin, 'headers'), false),
      u.get(vin, 'placeholder'), u.get(vin, 'value'))
    return toomni({ url = url, headers = headers })
  end },

  { 'construct', function(vin)
    local spec = tostation(vin, true)
    return toomni(st.construct(spec, st.placeholder_for(spec.plugin)))
  end },

  { 'fill', function(vin)
    local d = tostation(vin, false)
    return toomni(st.fill(d.place, d.placeholder, d.url, d.defurl, d.headers))
  end },

  { 'allow', function(vin)
    return st.allow_check(tostation(u.get(vin, 'allow'), true),
      tostation(u.get(vin, 'op'), false), tostation(u.get(vin, 'method'), false))
  end },

  { 'descriptor', function(vin)
    local config = tostation(u.get(vin, 'config'), true)
    local feature = tostation(u.get(vin, 'feature'), false)
    local descriptor = st.normalize_descriptor(config, feature)
    return toomni(descriptor)
  end },

  { 'descriptorwarnings', function(vin)
    local config = tostation(u.get(vin, 'config'), true)
    local feature = tostation(u.get(vin, 'feature'), false)
    local _, warnings = st.normalize_descriptor(config, feature)
    return #warnings
  end },

  { 'canonical', function(vin)
    return st.canonical_serialize(tostation(vin, true))
  end },

  -- A string is the file's text, which open() parses before it
  -- normalizes and validates.
  { 'config', function(vin)
    local raw = type(vin) == 'string' and st.parse_config(vin) or tostation(vin, true)
    return toomni(st.validate_config(st.normalize_config(raw)))
  end },

  -- The 3.3 merge. A `ref` asks for the options that named instance is
  -- constructed with.
  { 'instance', function(vin)
    local config = tostation(u.get(vin, 'config'), true)
    local profile = st.resolve_profile(config, u.get(vin, 'profile'))
    local ref = u.get(vin, 'ref')
    if type(ref) ~= 'string' then
      return toomni(profile)
    end
    local opts = tostation(u.get(vin, 'opts'), false)
    return toomni(st.instance_options(st.block_of(profile, ref), opts))
  end },

  { 'feature', feature_driver },

  -- The 6.1 `as` rule: pure over (api, opts), so it is corpus-shaped
  -- even though it decides a registry key.
  { 'instanceref', function(vin)
    return st.instance_ref(u.get(vin, 'api'), tostation(u.get(vin, 'opts'), true))
  end },

  { 'errors', function(code)
    return st.known_code(code)
  end },

  { 'event', event_driver },
  { 'inject', inject_driver },
  { 'order', order_driver },
  { 'scrub', scrub_driver },
  { 'solo', solo_driver },

  { 'degrade', degrade_driver },
  { 'envelope', envelope_driver },

  { 'redact', function(vin)
    local d = tostation(vin, false)
    return toomni(st.attach.placed(d.rung, d.url, d.headers, d.placeholder,
      d.value == nil and '' or d.value, d.carries))
  end },
}

-- A section this port does not run, named with the reason.
local PENDING = {}

for _, driver in ipairs(DRIVERS) do
  testcase(driver[1], function()
    R.runset(R.set(driver[1]), driver[2])
  end)
end

local function readfile(path)
  local handle = assert(io.open(path, 'r'))
  local text = handle:read('a')
  handle:close()
  return text
end

-- Read directly, not through the runner, which resolves a named
-- section and would hide one it never resolved.
testcase('sections-covered', function()
  local spec = st.parse_json(readfile(specfile()))
  local present = {}
  for name in pairs(spec.primary.station) do
    present[#present + 1] = name
  end
  table.sort(present)
  local covered = {}
  for _, driver in ipairs(DRIVERS) do
    covered[#covered + 1] = driver[1]
  end
  for name in pairs(PENDING) do
    covered[#covered + 1] = name
  end
  table.sort(covered)
  local want, got = table.concat(present, ', '), table.concat(covered, ', ')
  if want ~= got then
    error('sections in spec/station.json [' .. want .. '] vs sections run or pinned ' ..
      'pending [' .. got .. ']', 0)
  end
end)

-- The module carries the shape, as it travels alone into an SDK.
testcase('shape-copy', function()
  local spec = readfile(string.gsub(specfile(), 'station%.json$', 'config-shape.json'))
  if spec ~= st.config_shape_text() then
    error('lua/src/voxgig_station.lua carries a config shape that differs from ' ..
      'spec/config-shape.json: run `make sync-shape`', 0)
  end
end)

print('\n' .. PASSCOUNT .. ' passed, ' .. FAILCOUNT .. ' failed')

os.exit(0 == FAILCOUNT and 0 or 1)
