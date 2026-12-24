-- station-attach.md 8: a fake proxy that speaks the wire, run as a process of
-- its own (test/fakeproxy.lua), and an SDK in miniature bound to the station
-- by the carried adapter. perl/t/lib/StationAttachKit.pm is the kit this one
-- ports. Lua sets no environment variable, so os.getenv answers from an
-- overlay the cases set.

local here = arg[0]:match('^(.*)/') or '.'
package.path = here .. '/../src/?.lua;' .. package.path
dofile(here .. '/structhome.lua')
dofile(here .. '/sekretohome.lua')

local socket = require('socket')
local st = require('voxgig_station')

local K = { st = st, socket = socket }

K.ATTACH_TOKEN = 'token-attach-5f1e2d3c4b5a6978'
K.ATTACH_VALUE = 'sk_live_attach_1'

local LUA = os.getenv('LUA') or 'lua5.4'

-- --- the environment ---

local overlay = {}
local real_getenv = os.getenv
os.getenv = function(name)
  local value = overlay[name]
  if value == false then
    return nil
  end
  if value ~= nil then
    return value
  end
  return real_getenv(name)
end

-- --- a case: a scope that undoes what it set up, in reverse ---

local ONLY = arg[1]
local passed, failed = 0, 0
local cleanups, stations = {}, {}

function K.cleanup(undo)
  cleanups[#cleanups + 1] = undo
end

function K.case(name, body)
  if ONLY ~= nil and not string.find(name, ONLY, 1, true) then
    return
  end
  cleanups, stations = {}, {}
  st.reset()
  local ok, err = xpcall(body, debug.traceback)
  for i = #cleanups, 1, -1 do
    local good, why = pcall(cleanups[i])
    if not good then
      print('       cleanup: ' .. tostring(why))
    end
  end
  if ok then
    passed = passed + 1
    print('ok   - ' .. name)
  else
    failed = failed + 1
    print('FAIL - ' .. name)
    print('       ' .. tostring(err))
  end
end

function K.finish()
  print('')
  print(passed .. ' passed, ' .. failed .. ' failed')
  os.exit(failed == 0 and 0 or 1)
end

local function shown(v)
  if type(v) == 'table' and type(v.message) == 'string' then
    return v.message
  end
  return tostring(v)
end

function K.check(cond, msg)
  if not cond then
    error(msg or 'check failed', 2)
  end
end

function K.eq(got, want, msg)
  if got ~= want then
    error((msg or 'not equal') .. '\n  expected: ' .. shown(want) ..
      '\n  actual:   ' .. shown(got), 2)
  end
end

local function dump(v)
  if type(v) ~= 'table' then
    return type(v) == 'string' and string.format('%q', v) or tostring(v)
  end
  local keys = {}
  for k in pairs(v) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = tostring(k) .. '=' .. dump(v[k])
  end
  return '{' .. table.concat(parts, ',') .. '}'
end
K.dump = dump

function K.same(got, want, msg)
  if dump(got) ~= dump(want) then
    error((msg or 'not the same') .. '\n  expected: ' .. dump(want) ..
      '\n  actual:   ' .. dump(got), 2)
  end
end

function K.like(text, part, msg)
  if type(text) ~= 'string' or not string.find(text, part, 1, true) then
    error((msg or 'no match') .. '\n  expected to hold: ' .. part ..
      '\n  actual:   ' .. shown(text), 2)
  end
end

function K.set_env(name, value)
  local prior = overlay[name]
  K.cleanup(function()
    overlay[name] = prior
  end)
  overlay[name] = value == nil and false or value
end

function K.mono()
  return socket.gettime() * 1000
end

function K.sleep(ms)
  socket.sleep(ms / 1000)
end

local function run(command)
  local ok = os.execute(command)
  return ok == true or ok == 0
end

local function tempdir(prefix)
  local file = os.tmpname()
  os.remove(file)
  local dir = file .. '-' .. prefix
  assert(run('mkdir -p ' .. dir), 'mkdir ' .. dir)
  return dir
end
K.tempdir = tempdir

function K.put(file, text)
  run('mkdir -p "' .. (file:match('^(.*)/') or '.') .. '"')
  local handle = assert(io.open(file, 'wb'))
  handle:write(text)
  handle:close()
end

function K.write_token(home, token)
  run('mkdir -p -m 700 "' .. home .. '/.voxgig/station"')
  K.put(home .. '/.voxgig/station/token', (token or K.ATTACH_TOKEN) .. '\n')
end

-- A home of the case's own, holding the token when one is given, so no
-- proxy on this machine takes part.
function K.with_token(token)
  local home = tempdir('station-attach')
  K.cleanup(function()
    run('rm -rf "' .. home .. '"')
  end)
  if token ~= '' then
    K.write_token(home, token)
  end
  K.set_env('HOME', home)
  K.set_env('VOXGIG_STATION_URL', '')
  return home
end

-- encodeURIComponent, over the bytes of the text.
function K.uri_component(text)
  return (string.gsub(text, "[^A-Za-z0-9%-_.!~*'()]", function(c)
    return string.format('%%%02X', string.byte(c))
  end))
end

-- --- the fake proxy ---

local Fake = {}
Fake.__index = Fake

-- `source` is a Lua chunk returning the fake's options; see test/fakeproxy.lua.
function K.start_fake(source, port)
  local dir = tempdir('station-fake')
  local opts = dir .. '/opts.lua'
  K.put(opts, source or 'return {}')
  local pipe = assert(io.popen('exec ' .. LUA .. ' ' .. here .. '/fakeproxy.lua ' .. opts ..
    ' ' .. tostring(port or 0), 'r'))
  local line = pipe:read('l') or ''
  local got_port, pid = string.match(line, '^(%d+) (%d+)$')
  assert(got_port ~= nil, 'the fake proxy did not start: ' .. line)
  local fake = setmetatable({
    pipe = pipe, pid = pid, dir = dir, port = tonumber(got_port),
    url = 'http://127.0.0.1:' .. got_port,
  }, Fake)
  K.cleanup(function()
    fake:stop()
  end)
  return fake
end

-- What the fake recorded, read over its control path.
function Fake:records()
  if self.final ~= nil then
    return self.final
  end
  local conn = assert(socket.tcp())
  conn:settimeout(5)
  assert(conn:connect('127.0.0.1', self.port))
  conn:send('GET /__seen HTTP/1.1\r\nHost: fake\r\nConnection: close\r\n\r\n')
  local text = conn:receive('*a')
  conn:close()
  local body = string.match(text or '', '\r\n\r\n(.*)$')
  return assert(load(body or 'return { seen = {}, cut = {} }'))()
end

function Fake:stop()
  if self.pid == nil then
    return
  end
  local ok, records = pcall(self.records, self)
  self.final = ok and records or { seen = {}, cut = {} }
  run('kill -9 ' .. self.pid .. ' 2>/dev/null')
  self.pipe:close()
  self.pid = nil
end

local Seen = {}
Seen.__index = Seen

function Seen:all_of(name)
  local out = {}
  for _, pair in ipairs(self.pairs) do
    if string.lower(pair[1]) == string.lower(name) then
      out[#out + 1] = pair[2]
    end
  end
  return out
end

function Seen:get(name)
  return self:all_of(name)[1]
end

function Fake:all()
  local out = {}
  for _, rec in ipairs(self:records().seen) do
    out[#out + 1] = setmetatable(rec, Seen)
  end
  return out
end

function Fake:calls(path)
  local out = {}
  for _, rec in ipairs(self:all()) do
    if rec.path == path then
      out[#out + 1] = rec
    end
  end
  return out
end

function Fake:count(path)
  return #self:calls(path)
end

function Fake:nth(path, n)
  return self:calls(path)[n + 1]
end

function Fake:signal(name)
  local conn = assert(socket.tcp())
  conn:settimeout(5)
  assert(conn:connect('127.0.0.1', self.port))
  conn:send('GET /__signal?' .. name .. ' HTTP/1.1\r\nHost: fake\r\nConnection: close\r\n\r\n')
  conn:receive('*a')
  conn:close()
end

function Fake:cuts()
  return self:records().cut
end

function Fake:was_cut(path)
  for _, p in ipairs(self:records().cut) do
    if p == path then
      return true
    end
  end
  return false
end

-- The paths of the http events posted to /v1/events, in order.
function Fake:posted_paths()
  local out = {}
  for _, call in ipairs(self:calls('/v1/events')) do
    for line in string.gmatch(call.body, '[^\n]+') do
      local ok, ev = pcall(st.parse_json, line)
      if ok and type(ev) == 'table' and ev.kind == 'http' then
        out[#out + 1] = ev.http.path
      end
    end
  end
  return out
end

function Fake:batches_with(plugin)
  local out = {}
  for _, call in ipairs(self:calls('/v1/events')) do
    for line in string.gmatch(call.body, '[^\n]+') do
      local ok, ev = pcall(st.parse_json, line)
      if ok and type(ev) == 'table' and ev.plugin == plugin then
        out[#out + 1] = call
        break
      end
    end
  end
  return out
end

function K.env_of(call)
  return st.parse_json(call.body)
end

-- --- the library side ---

function K.sdk_config(slug)
  return {
    main = { name = slug:sub(1, 1):upper() .. slug:sub(2), slug = slug, version = '0.0.1',
      target = 'lua' },
    feature = {},
    options = { base = 'http://api.test', auth = { prefix = 'Bearer' }, entity = {} },
    entity = {},
  }
end

-- A station each wait calls into.
function K.watch(station)
  stations[#stations + 1] = station
  return station
end

-- A station of the case's own: ACME_APIKEY is the value the env chain finds.
function K.attach_station(a)
  a = a or {}
  K.set_env('ACME_APIKEY', a.value or K.ATTACH_VALUE)
  local profile = {}
  if a.sdk ~= nil then
    profile.sdk = a.sdk
  end
  local opts = { config = { station = 1, profiles = { default = profile } } }
  opts.proxy = a.proxy
  local station = K.watch(st.new(opts))
  K.cleanup(function()
    station:close()
  end)
  return station
end

-- The link moves only when the application calls into the station, so a
-- wait calls in, as an application would.
function K.wait_until(what, ms, cond)
  local stop = K.mono() + ms
  while true do
    for _, station in ipairs(stations) do
      station:status()
    end
    if cond() then
      return true
    end
    if K.mono() > stop then
      error(what .. ': not met in ' .. ms .. 'ms', 2)
    end
    K.sleep(10)
  end
end

function K.attached(station)
  return K.wait_until('attached', 3000, function()
    return station:status().mode == 'attached'
  end)
end

function K.solo(station, ms)
  return K.wait_until('solo', ms or 3000, function()
    return station:status().proxy.state == 'solo'
  end)
end

function K.a_session(station, what)
  return K.wait_until(what or 'a session', 3000, function()
    return #station:status().proxy.sessions > 0
  end)
end

function K.warns(station)
  local out = {}
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'station' and type(ev.meta) == 'table' and type(ev.meta.warn) == 'string' then
      out[#out + 1] = ev.meta.warn
    end
  end
  return out
end

function K.warns_with(station, part)
  local n = 0
  for _, warn in ipairs(K.warns(station)) do
    if string.find(warn, part, 1, true) then
      n = n + 1
    end
  end
  return n
end

function K.http_events(station)
  local out = {}
  for _, ev in ipairs(station:events()) do
    if ev.kind == 'http' then
      out[#out + 1] = ev
    end
  end
  return out
end

function K.events_hold(station, text)
  return string.find(dump(station:events()), text, 1, true) ~= nil
end

-- One SDK bound to the station as the carried adapter binds it, sending as
-- the SDK's pipeline does: the placeholder in its auth header, as station's
-- construction plants it.
local Harness = {}
Harness.__index = Harness

function K.bound_named(station, slug, fetcher)
  local direct = {}
  local base = fetcher or function(_fctx, fullurl, fetchdef)
    direct[#direct + 1] = { url = fullurl, def = fetchdef }
    return {
      status = 200, statusText = 'OK', headers = {},
      json = function() return nil end, body = 'direct',
    }, nil
  end
  local options = { apikey = st.placeholder_for(slug), feature = { station = { active = true } } }
  local client = { mode = 'live', features = {}, options = options }
  local h = setmetatable({
    client = client,
    utility = { fetcher = base },
    options = options,
    config = K.sdk_config(slug),
    adapter = st.adapter_feature(station, nil),
  }, Harness)
  client.features[1] = h.adapter
  h.adapter:init(h:op(), { active = true })
  return h, direct
end

function K.bound_acme(station, fetcher)
  return K.bound_named(station, 'acme', fetcher)
end

-- An operation's context, as the pipeline hands it to a hook and to the
-- transport.
function Harness:op(point)
  return {
    client = self.client, utility = self.utility, options = self.options,
    config = self.config, point = point,
  }
end

function Harness:start(opctx)
  self.adapter:PrePoint(opctx)
end

function Harness:done(opctx, entity, name)
  opctx.op = { entity = entity, name = name }
  opctx.result = { ok = true }
  self.adapter:PreDone(opctx)
end

function Harness:request(fullurl, extra, opctx)
  local headers = { authorization = 'Bearer ' .. self.options.apikey }
  local fetchdef = { method = 'GET' }
  for key, value in pairs(extra or {}) do
    if key == 'headers' then
      for name, v in pairs(value) do
        headers[name] = v
      end
    else
      fetchdef[key] = value
    end
  end
  fetchdef.headers = headers
  return self.utility.fetcher(opctx or self:op(), fullurl, fetchdef)
end

function K.must(h, fullurl, extra, opctx)
  local res, err = h:request(fullurl, extra, opctx)
  if err ~= nil then
    error('send ' .. fullurl .. ': ' .. shown(err), 2)
  end
  return res
end

function K.station_error(h, fullurl, extra)
  local _, err = h:request(fullurl, extra)
  if not st.is_station_error(err) then
    error('send ' .. fullurl .. ': expected a station error, got ' .. shown(err), 2)
  end
  return err
end

function K.keyed_url(h, rest)
  return 'http://api.test/x?key=' .. K.uri_component(h.options.apikey) .. (rest or '')
end

return K
