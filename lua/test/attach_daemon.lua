-- RUN: lua5.4 test/attach_daemon.lua
--
-- station-attach.md 8: the library against the real daemon from proxy/,
-- built with `make -C proxy build`. It skips, naming why, when absent.
-- perl/t/attach_daemon.t is the suite this one ports.

local here = arg[0]:match('^(.*)/') or '.'
local BIN = os.getenv('STATION_PROXY_BIN')
if BIN == nil or BIN == '' then
  BIN = here .. '/../../proxy/voxgig-station'
end

if not pcall(require, 'socket') then
  print('SKIP - the daemon suite: luasocket is not installed')
  os.exit(0)
end
local present = io.open(BIN, 'r')
if present == nil then
  print('SKIP - the daemon suite: no daemon at ' .. BIN .. ' (make -C proxy build)')
  os.exit(0)
end
present:close()

local K = dofile(here .. '/attachkit.lua')
local st = K.st
local socket = K.socket
local http = require('socket.http')
local ltn12 = require('ltn12')
local case, check, eq, same, like = K.case, K.check, K.eq, K.same, K.like
local must = K.must

local DAEMON_VALUE = 'sk_live_daemon_7'

local function slurp(file)
  local handle = io.open(file, 'rb')
  if handle == nil then
    return nil
  end
  local text = handle:read('a')
  handle:close()
  return text
end

local function token_in(file)
  return (string.gsub(slurp(file) or '', '%s+$', ''))
end

-- The daemon's own API, as a client of it calls it.
local Wire = {}
Wire.__index = Wire

local function wire(url, token)
  return setmetatable({ url = url, token = token }, Wire)
end

function Wire:call(method, path, body)
  local headers = { authorization = 'Bearer ' .. self.token, ['station-protocol'] = '1' }
  local source = nil
  if body ~= nil then
    local text = st.canonical_serialize(body)
    headers['content-type'] = 'application/json'
    headers['content-length'] = tostring(#text)
    source = ltn12.source.string(text)
  end
  local out = {}
  local ok, status = http.request({
    url = self.url .. path, method = method, headers = headers, source = source,
    sink = ltn12.sink.table(out),
  })
  assert(ok, 'the daemon: ' .. tostring(status))
  return st.parse_json(table.concat(out))
end

local function holds_none(what, value)
  check(not string.find(K.dump(value), DAEMON_VALUE, 1, true), what .. ' holds none of the value')
end

local function free_port()
  local server = assert(socket.bind('127.0.0.1', 0))
  local _, port = server:getsockname()
  server:close()
  return port
end

local function spawn(args, home, out)
  local pipe = assert(io.popen('HOME="' .. home .. '" ' .. BIN .. ' ' .. args ..
    ' </dev/null >' .. (out or '/dev/null') .. ' 2>/dev/null & echo $!'))
  local pid = pipe:read('l')
  pipe:close()
  K.cleanup(function()
    os.execute('kill -9 ' .. pid .. ' 2>/dev/null')
  end)
  return pid
end

local function home()
  local dir = K.tempdir('station-daemon')
  K.cleanup(function()
    os.execute('rm -rf "' .. dir .. '"')
  end)
  return dir
end

local function healthy(url)
  local ok, status = http.request(url .. '/v1/health')
  return ok ~= nil and status == 200
end

-- A daemon whose config declares `sdk`, in front of an API that answers
-- with `answer`, Lua source for the fake's `api`.
local function with_daemon(sdk, answer)
  local dir = home()
  local config = dir .. '/station.json'
  K.put(config, st.canonical_serialize({ station = 1, profiles = { default = { sdk = sdk } } }))
  local api = K.start_fake('return { api = ' .. answer .. ' }')

  local addr = '127.0.0.1:' .. free_port()
  spawn('run --listen ' .. addr .. ' --config ' .. config, dir)
  local token_file = dir .. '/.voxgig/station/token'
  K.wait_until('the daemon', 10000, function()
    return slurp(token_file) ~= nil and healthy('http://' .. addr)
  end)

  K.set_env('HOME', dir)
  K.set_env('VOXGIG_STATION_URL', '')
  K.set_env('ACME_APIKEY', DAEMON_VALUE)
  return 'http://' .. addr, api, wire('http://' .. addr, token_in(token_file))
end

-- The daemon in testkit mode: its clock moves only when told, and the
-- transcript answers for the API, so nothing reaches a network.
local function with_testkit(config, transcript)
  local dir = home()
  local config_file = dir .. '/station.json'
  local transcript_file = dir .. '/transcript.json'
  local out = dir .. '/testkit.out'
  K.put(config_file, st.canonical_serialize(config))
  K.put(transcript_file, st.canonical_serialize(transcript))
  spawn('testkit --config ' .. config_file .. ' --transcript ' .. transcript_file ..
    ' --session-ttl 1h', dir, out)

  local line
  K.wait_until('testkit announcing itself', 10000, function()
    line = string.match(slurp(out) or '', '^([^\n]*)\n')
    return line ~= nil
  end)
  local announced = st.parse_json(line)

  K.set_env('HOME', dir)
  K.set_env('VOXGIG_STATION_URL', '')
  return wire(announced.url, token_in(announced.tokenFile))
end

local function daemon_station(proxy, config)
  local station = K.watch(st.new({ proxy = proxy, config = config or st.NULL }))
  K.cleanup(function()
    station:close()
  end)
  K.wait_until('attached', 5000, function()
    return station:status().mode == 'attached'
  end)
  return station
end

local function bound_to_daemon(station)
  return K.bound_acme(station, function(_, fullurl)
    error('nothing may go direct: ' .. fullurl, 0)
  end)
end

local function session_ids(daemon)
  local out = {}
  for _, s in ipairs(daemon:call('GET', '/v1/status').sessions or {}) do
    out[#out + 1] = s.session
  end
  return out
end

-- The API echoes the credential back: design 15's capture case.
case('forwards, captures without the credential, and ends the session', function()
  local url, api, daemon = with_daemon({ acme = { capture = 'full' } }, [[
    function(req)
      return { { 'Content-Type', 'text/plain' }, { 'X-Rep', 'a' }, { 'X-Rep', 'b' } },
        'you sent ' .. header(req.pairs, 'authorization')
    end
  ]])
  local station = daemon_station(url)
  local h = bound_to_daemon(station)

  local opctx = h:op()
  h:start(opctx)
  local res = must(h, api.url .. '/echo', nil, opctx)
  eq(res.status, 200, 'the status')
  eq(res.headers['x-rep'], 'a, b', 'repeated headers joined')
  eq(res.body, 'you sent Bearer ' .. DAEMON_VALUE, 'the API got the real value')

  local captures = daemon:call('GET', '/v1/traffic?plugin=acme').captures
  eq(#captures, 1, 'one capture')
  local capture = captures[1]
  local corr = K.http_events(station)[1].corr
  check(corr ~= nil, 'the http event has a corr')
  eq(capture.corr, corr, 'the capture has the same corr')
  eq(capture.status, 200, "the capture's status")
  eq(capture.depth, 'full', 'Station-Redact let the daemon keep the bodies')
  holds_none('the capture', capture)

  like(K.dump(daemon:call('GET', '/v1/status')), 'acme', "the session is live in the daemon's status")
  station:close()
  check(not string.find(K.dump(daemon:call('GET', '/v1/status').sessions), 'acme', 1, true),
    'close ended the session')
end)

case('places a credential in the query and carries bytes, capturing neither', function()
  local url, api, daemon = with_daemon({ acme = { capture = 'full' } }, [[
    function(req)
      return { { 'Content-Type', 'text/plain' } }, 'you sent ' .. req.target
    end
  ]])
  local station = daemon_station(url)
  local h = bound_to_daemon(station)

  local target = api.url .. '/up?key=' .. K.uri_component(h.options.apikey)
  local sent = '\0\xff\xfe\1'
  local res = must(h, target, { method = 'PUT', body = sent,
    headers = { ['content-type'] = 'application/octet-stream' } })
  eq(res.status, 200, 'the status')
  eq(res.body, 'you sent /up?key=' .. DAEMON_VALUE, 'the API got the value in its query')
  local bodies = {}
  for _, call in ipairs(api:all()) do
    bodies[#bodies + 1] = call.body
  end
  same(bodies, { sent }, 'and the bytes as the SDK sent them')

  local capture = daemon:call('GET', '/v1/traffic?plugin=acme').captures[1]
  eq(capture.reqUrl, target, 'the capture keeps the placeholder')
  eq(capture.reqBinary, true, 'reqBinary')
  eq(capture.reqBodyBytes, 4, 'reqBodyBytes')
  eq(capture.replayable, false, 'not replayable')
  eq(capture.reqBody, nil, 'bytes are recorded by their size alone')
  eq(capture.resBody, 'you sent /up?key=[redacted]', 'the answer redacted')
  holds_none('the capture', capture)
end)

case('fails the read of a body the API cuts short, and stays attached', function()
  local url, api, daemon = with_daemon({ acme = {} }, [[
    function(req)
      if req.target == '/short' then
        return {}, '{"partial":"seven', 100
      elseif req.target == '/gzip' then
        return { { 'Content-Encoding', 'gzip' } }, 'this is not gzip'
      end
      return {}, 'whole'
    end
  ]])
  local station = daemon_station(url)
  local h = bound_to_daemon(station)
  for _, path in ipairs({ '/short', '/gzip' }) do
    local res, err = h:request(api.url .. path)
    check(err ~= nil, 'the read of ' .. path .. ' through the proxy fails too, not ' .. K.dump(res))
  end
  eq(station:status().mode, 'attached', 'a body that failed is not a lost proxy')
  eq(must(h, api.url .. '/whole').body, 'whole', 'the next call reads whole')
  local failed = 0
  for _, capture in ipairs(daemon:call('GET', '/v1/traffic?plugin=acme').captures) do
    if string.find(capture.reason or '', 'upstream body failed', 1, true) then
      failed = failed + 1
    end
  end
  eq(failed, 2, 'the daemon recorded both failures')
end)

case('renews a grant the testkit clock expires, and sends once more', function()
  local exchanges = st.list({})
  for _, name in ipairs({ 'first', 'second' }) do
    exchanges[#exchanges + 1] = {
      name = name,
      request = {
        method = 'GET', url = 'https://api.acme.test/item',
        headers = { authorization = 'Bearer ' .. DAEMON_VALUE },
      },
      response = { headers = { ['content-type'] = 'text/plain' }, body = name },
    }
  end
  local daemon = with_testkit({
    station = 1,
    profiles = { default = {
      secrets = { providers = st.list({
        { kind = 'memory', values = { ACME_APIKEY = DAEMON_VALUE } },
      }) },
      sdk = { acme = {
        resolve = 'proxy', capture = 'full', policy = { hosts = st.list({ 'api.acme.test' }) },
      } },
    } },
  }, { transcript = 1, exchanges = exchanges })

  daemon:call('POST', '/v1/approve/acme')
  local station = daemon_station(daemon.url,
    { station = 1, profiles = { default = { sdk = { acme = { resolve = 'proxy' } } } } })
  local h = bound_to_daemon(station)
  check(not string.find(h.options.apikey, DAEMON_VALUE, 1, true),
    'the application never holds the value')

  eq(must(h, 'https://api.acme.test/item').body, 'first', 'the first answer')
  local before = {}
  for _, id in ipairs(session_ids(daemon)) do
    before[id] = true
  end

  local clock = daemon:call('POST', '/v1/testkit/clock', { advance = '16m' }).clock
  eq(clock, '2026-01-01T00:16:00Z', 'the clock moved')
  eq(must(h, 'https://api.acme.test/item').body, 'second',
    'the daemon refused the expired grant, and the library renewed it and sent once more')

  local fresh = false
  for _, id in ipairs(session_ids(daemon)) do
    fresh = fresh or not before[id]
  end
  check(fresh, 'renewal registered a new session')
  local kit = daemon:call('GET', '/v1/testkit')
  local used = {}
  for _, ex in ipairs(kit.exchanges) do
    used[#used + 1] = ex.used == true
  end
  same(used, { true, true }, 'both exchanges used')
  eq(kit.unmatched, 0, 'every request the daemon sent was one the transcript expected')
  local traffic = daemon:call('GET', '/v1/traffic?plugin=acme')
  eq(#traffic.captures, 2, 'two captures')
  holds_none('the traffic', traffic)
end)

case('an approval and a revocation reach a running station through its policy poll', function()
  local daemon = with_testkit({
    station = 1,
    profiles = { default = {
      secrets = { providers = st.list({
        { kind = 'memory', values = { ACME_APIKEY = DAEMON_VALUE } },
      }) },
      sdk = { acme = {
        resolve = 'proxy', capture = 'full', policy = { hosts = st.list({ 'api.acme.test' }) },
      } },
    } },
  }, { transcript = 1, exchanges = st.list({ {
    name = 'item',
    request = {
      method = 'GET', url = 'https://api.acme.test/item',
      headers = { authorization = 'Bearer ' .. DAEMON_VALUE },
    },
    response = { headers = { ['content-type'] = 'text/plain' }, body = 'item' },
  } }) })
  local station = daemon_station(daemon.url,
    { station = 1, profiles = { default = { sdk = { acme = { resolve = 'proxy' } } } } })
  local h = bound_to_daemon(station)
  local function state()
    local out = {}
    for _, sess in ipairs(station:status().proxy.sessions) do
      out[#out + 1] = sess.state
    end
    return table.concat(out, ',')
  end
  K.wait_until('pending', 5000, function() return state() == 'pending' end)
  local pending = {}
  for _, id in ipairs(session_ids(daemon)) do
    pending[id] = true
  end

  daemon:call('POST', '/v1/approve/acme')
  K.wait_until('approved', 5000, function() return state() == 'approved' end)
  K.wait_until('the session the pending policy bound is ended', 5000, function()
    return #session_ids(daemon) == 1
  end)
  local approved = session_ids(daemon)
  check(not pending[approved[1]], 'the approval registered the instance again, before any call')

  eq(must(h, 'https://api.acme.test/item').body, 'item', 'the call answers')
  same(session_ids(daemon), approved, 'the call went with the grant that registration brought')

  daemon:call('DELETE', '/v1/grants/acme')
  K.wait_until('registered again', 5000, function()
    local now = session_ids(daemon)
    return #now == 1 and now[1] ~= approved[1]
  end)
  eq(state(), 'approved',
    'a revocation ends the grant, and the instance registers again under its approval')
end)

K.finish()
