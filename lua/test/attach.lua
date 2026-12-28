-- RUN: lua5.4 test/attach.lua
-- RUN-SOME: lua5.4 test/attach.lua 'a lost proxy'
--
-- station-attach.md 8: the library against a fake proxy that speaks the
-- wire. perl/t/attach.t is the suite this one ports, with its wire cases,
-- as this port reads the wire itself. It needs luasocket, as the link does.

if not pcall(require, 'socket') then
  print('SKIP - the attach suite: luasocket is not installed')
  os.exit(0)
end

local K = dofile((arg[0]:match('^(.*)/') or '.') .. '/attachkit.lua')
local st = K.st
local A = st.attach
local case, check, eq, same, like = K.case, K.check, K.eq, K.same, K.like
local must, station_error = K.must, K.station_error
local ATTACH_TOKEN, ATTACH_VALUE = K.ATTACH_TOKEN, K.ATTACH_VALUE

local function unhex(hex)
  return (string.gsub(hex, '%x%x', function(x) return string.char(tonumber(x, 16)) end))
end

local function pid()
  local file = assert(io.open('/proc/self/stat', 'r'))
  local line = file:read('l')
  file:close()
  return tonumber(string.match(line, '^(%d+)'))
end

local function via_proxy()
  return { acme = { resolve = 'proxy' } }
end

local GRANTED = [[
  return { binding = function() return granted('g1') end }
]]

local PENDING = [[
  return { binding = function()
    return { state = 'pending', resolve = 'library', ttlSeconds = 300 }
  end }
]]

local CARRIES = [[
  return { binding = function() return carries_binding() end }
]]

local function polls_from(fake)
  local out = {}
  for _, call in ipairs(fake:calls('/v1/policy/acme')) do
    out[#out + 1] = tonumber(string.match(call.query or '', 'version=(%d+)'))
  end
  return out
end

local function states(station)
  local out = {}
  for _, sess in ipairs(station:status().proxy.sessions) do
    out[#out + 1] = sess.state
  end
  return out
end

local function ended(fake, sid)
  for _, call in ipairs(fake:calls('/v1/session')) do
    if call.method == 'DELETE' and call:get('Station-Session') == sid then
      return true
    end
  end
  return false
end

-- Calls into the station for a while, as an application would, so a link
-- that would poll again has its chance.
local function idle(station, ms)
  local stop = K.mono() + ms
  while K.mono() < stop do
    station:status()
    K.sleep(10)
  end
end

case('carries the operation as an envelope', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)

  local opctx = h:op()
  h:start(opctx)
  local res = must(h, 'http://api.test/notes?q=1', nil, opctx)
  eq(res.status, 201, 'the upstream status')
  eq(res.statusText, 'OK', 'the text the fetcher gives')
  eq(res.headers['x-rep'], 'a, b', 'a repeated header, joined')
  eq(res.headers['content-type'], 'application/json', 'the upstream type')
  eq(res.body, '{"echo":"http://api.test/notes?q=1"}', 'the body')
  eq(res.json().echo, 'http://api.test/notes?q=1', 'the body, parsed')
  eq(res.unreadable, false, 'readable')
  eq(#direct, 0, 'nothing goes direct')
  h:done(opctx, 'note', 'list')

  local reg = K.env_of(fake:nth('/v1/register', 0))
  eq(reg.instance, 'acme', 'the instance')
  eq(reg.process.lang, 'lua', 'the language')
  eq(reg.process.pid, pid(), 'the process')
  eq(reg.process.app, 'attach.lua', 'the application, by its main script')
  eq(reg.descriptor.slug, 'acme', 'the descriptor')

  local fwd = fake:nth('/v1/forward', 0)
  local https = K.http_events(station)
  eq(#https, 1, 'one http event')
  eq(https[1].http.status, 201, 'of the upstream status')
  eq(https[1].http.bytes, #res.body, 'counting the body, which declares no length')
  eq(fwd:get('Station-Session'), 's1', 'the session')
  eq(fwd:get('Station-Plugin'), 'acme', 'the instance')
  check(https[1].corr ~= nil, 'the operation has a correlation id')
  eq(fwd:get('Station-Corr'), https[1].corr, 'which the forward carries')
  eq(fwd:get('Station-Redact'), 'authorization', 'the header holding the value is named')
  same(fwd:all_of('Station-Grant'), {}, 'no grant')
  local env = K.env_of(fwd)
  eq(env.url, 'http://api.test/notes?q=1', 'the url')
  eq(env.method, 'GET', 'the method')
  same(env.headers, { authorization = 'Bearer ' .. ATTACH_VALUE }, 'the headers')
  eq(env.body, '', 'no body')
  for _, call in ipairs(fake:all()) do
    same(call:all_of('User-Agent'), {}, 'the wire carries no agent of its own: ' .. call.path)
  end
  check(not K.events_hold(station, ATTACH_VALUE), 'no event carries the value')

  station:close()
  local ended = fake:calls('/v1/session')
  eq(#ended, 1, 'close ends the session')
  eq(ended[1].method, 'DELETE', 'by DELETE')
  eq(ended[1]:get('Station-Session'), 's1', 'naming it')
  check(#fake:batches_with('acme') > 0, 'the events reached the proxy')
  for _, call in ipairs(fake:all()) do
    if call.path ~= '/v1/forward' then
      check(not string.find(call.body, ATTACH_VALUE, 1, true),
        'only the envelope carries the value: ' .. call.path)
    end
    check(1 ~= string.find(call.path, '/v1/policy/', 1, true),
      'a binding without a version starts no poll')
  end
end)

case('events reach the proxy in a batch while the station is open', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
  K.wait_until('the batch', 3000, function() return #fake:batches_with('acme') > 0 end)
  eq(fake:batches_with('acme')[1]:get('Station-Session'), 's1', "the batch's session")
  eq(station:status().mode, 'attached', 'still attached')
end)

case('a batch the proxy answers 404 registers its session again', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      events = function(n) return n == 1 and 404 or 200 end,
      binding = function()
        return { state = 'approved', resolve = 'library', ttlSeconds = 300, version = 1 }
      end,
      policy = function() return nil end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
  K.wait_until('a second registration', 3000, function()
    return fake:count('/v1/register') == 2
  end)
  check(station:status().proxy.events.dropped > 0, 'its batch is dropped')
  eq(must(h, 'http://api.test/x').status, 201, 'the next operation goes through')
  eq(fake:nth('/v1/forward', 1):get('Station-Session'), 's2', 'under the new session')
  eq(station:status().mode, 'attached', 'still attached')
  K.wait_until('the new session polls', 3000, function()
    return fake:count('/v1/policy/acme') == 2
  end)
  K.wait_until("the forgotten session's poll is cut", 1000, function()
    return #fake:cuts() == 1
  end)
  same(fake:cuts(), { '/v1/policy/acme' }, "the forgotten session's poll ends with it")
end)

case('without a token is solo at once', function()
  K.with_token('')
  local station = K.attach_station()
  same(K.warns(station), { 'proxy absent (not found); running solo' },
    'one warning, naming the cause')
  eq(station:status().mode, 'solo', 'solo')
  eq(station:status().proxy.state, 'solo', 'the link is solo')
end)

for _, c in ipairs({ { 'wrong', 'is wrong' }, { 'none', 'is missing' },
  { 'latin1', 'is not ascii' } }) do
  case('a proxy whose proof ' .. c[2] .. ' reads as absence', function()
    K.with_token(ATTACH_TOKEN)
    local fake = K.start_fake("return { proof = '" .. c[1] .. "' }")
    local station = K.attach_station({ proxy = fake.url })
    K.solo(station)
    same(K.warns(station), { 'proxy absent (proof-of-token failed); running solo' }, 'the cause')
    local h, direct = K.bound_acme(station)
    eq(must(h, 'http://api.test/x').body, 'direct', 'the operation goes direct')
    eq(#direct, 1, 'once')
    eq(direct[1].def.headers.authorization, 'Bearer ' .. ATTACH_VALUE,
      'with the credential placed')
    check(fake:count('/v1/health') > 0, 'the probe reached it')
    for _, call in ipairs(fake:all()) do
      eq(call.path, '/v1/health', 'nothing but the probe reaches it')
    end
  end)
end

case('an https url runs solo, as lua attaches over http only', function()
  K.with_token(ATTACH_TOKEN)
  local station = K.attach_station({ proxy = 'https://127.0.0.1:9' })
  K.solo(station)
  same(K.warns(station),
    { 'proxy absent (not found: lua attaches over http only); running solo' }, 'the cause')
end)

case("a name's addresses are tried in turn until one answers", function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local dns = require('socket').dns
  local system = dns.getaddrinfo
  -- The fake listens on 127.0.0.1 alone, so neither address before it answers.
  dns.getaddrinfo = function(name)
    if 'proxy.example' == name then
      return {
        { family = 'inet6', addr = '::1' },
        { family = 'inet', addr = '127.0.0.2' },
        { family = 'inet', addr = '127.0.0.1' },
      }
    end
    return system(name)
  end
  K.cleanup(function() dns.getaddrinfo = system end)
  local station = K.attach_station({ proxy = 'http://proxy.example:' .. fake.port })
  K.attached(station)
  local h = K.bound_acme(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
end)

case('require fails each operation naming the cause', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  fake:stop()
  K.set_env('VOXGIG_STATION_URL', fake.url)
  local station = K.attach_station({ proxy = 'require' })
  local h, direct = K.bound_acme(station)
  local err = station_error(h, 'http://api.test/x')
  eq(err.code, 'station_no_proxy', 'fails closed')
  like(err.message, '(not found)', 'naming the cause')
  eq(#direct, 0, 'no request leaves the process unproxied')
end)

case('require waits for the probe, then sends through the proxy', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  K.set_env('VOXGIG_STATION_URL', fake.url)
  local station = K.attach_station({ proxy = 'require' })
  local h, direct = K.bound_acme(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
  eq(#direct, 0, 'nothing goes direct')
end)

case('r2 never resolves in process', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(GRANTED)
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h = K.bound_acme(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
  local fwd = fake:nth('/v1/forward', 0)
  eq(fwd:get('Station-Grant'), 'g1', 'under the grant')
  same(fwd:all_of('Station-Redact'), {}, 'with nothing to redact')
  eq(K.env_of(fwd).headers.authorization, 'Bearer [station:acme]', 'the placeholder rides')
  eq(station:plugins()[1].rung, 'R2', 'rung R2')
end)

case('r2 without a proxy fails closed', function()
  K.with_token('')
  local station = K.attach_station({ sdk = via_proxy() })
  local h, direct = K.bound_acme(station)
  local err = station_error(h, 'http://api.test/x')
  eq(err.code, 'station_no_proxy', 'fails closed')
  like(err.message, 'resolve: proxy', 'naming the rule')
  eq(#direct, 0, 'never falls back to the chain')
end)

case('r2 pending approval fails closed naming the approval', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(PENDING)
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h = K.bound_acme(station)
  local err = station_error(h, 'http://api.test/x')
  eq(err.code, 'station_no_proxy', 'fails closed')
  like(err.message, 'voxgig-station approve acme', 'naming the approval')
  eq(fake:count('/v1/forward'), 0, 'nothing is forwarded')
end)

case('a policy mode the attached proxy does not serve fails closed, naming it', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake('return {}')
  local station = K.attach_station({ proxy = fake.url, sdk = { acme = { policy = { mode = 'record' } } } })
  K.attached(station)
  local h = K.bound_acme(station)
  local err = station_error(h, 'http://api.test/x')
  eq(err.code, 'station_no_proxy', 'fails closed')
  eq(err.message, 'station_no_proxy: policy mode "record" for plugin "acme" needs a proxy ' ..
    'that serves it, and the attached one does not', 'naming it')
  eq(fake:count('/v1/forward'), 0, 'nothing is forwarded')
end)

case("the proxy's refusals map onto the catalog", function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    local answers = {
      { 403, {}, '{"error":{"code":"station_host_allow","message":"egress denied"}}' },
      { 400, {}, '{"error":{"code":"station_forward_invalid","message":"bad envelope"}}' },
      { 502, {}, '{"error":{"code":"station_upstream","message":"upstream request failed: refused"}}' },
    }
    return { forward = function(_, _, n) return answers[n] end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)

  local host = station_error(h, 'http://api.test/x')
  eq(host.code, 'station_host_allow', 'a host refusal')
  eq(host.message, 'station_host_allow: egress denied', "with the proxy's message")
  eq(station_error(h, 'http://api.test/x').code, 'station_protocol', 'an envelope refused')

  local res, err = h:request('http://api.test/x')
  eq(res, nil, 'no response')
  eq(type(err), 'string', "an upstream failure is the fetcher's kind of error")
  like(err, 'upstream request failed', 'with its message')
  eq(station:status().mode, 'attached', 'a refusal is not a lost proxy')
end)

case('an expired grant re-registers once', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      binding = function()
        local b = granted('g')
        b.version = 1
        return b
      end,
      forward = function(_, _, n)
        if n == 1 then
          return { 403, {}, '{"error":{"code":"station_grant_expired","message":"expired"}}' }
        end
        return { 200, { { 'Station-Status', '200' } }, 'ok' }
      end,
      policy = function() return nil end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h = K.bound_acme(station)
  K.wait_until('a poll', 3000, function() return fake:count('/v1/policy/acme') == 1 end)
  eq(must(h, 'http://api.test/x').body, 'ok', 'the second forward answers')
  local sessions = {}
  for _, call in ipairs(fake:calls('/v1/forward')) do
    sessions[#sessions + 1] = call:get('Station-Session')
  end
  same(sessions, { 's1', 's2' }, 'under a fresh session')
  K.wait_until('the old session is ended', 3000, function() return ended(fake, 's1') end)
  K.wait_until('and its poll, while the new one holds', 3000, function()
    return fake:count('/v1/policy/acme') == 2 and #fake:cuts() == 1
  end)
  same(fake:cuts(), { '/v1/policy/acme' }, 'the renewal ends the old poll')
end)

case('a grant two thirds through its life is renewed before the next forward', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { binding = function(n) return granted('g' .. n, 1.5) end }
  ]])
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h = K.bound_acme(station)
  must(h, 'http://api.test/x')
  K.sleep(1100)
  must(h, 'http://api.test/y')
  local seen = {}
  for _, call in ipairs(fake:calls('/v1/forward')) do
    seen[#seen + 1] = call:get('Station-Session') .. ' ' .. call:get('Station-Grant')
  end
  same(seen, { 's1 g1', 's2 g2' }, 'the second forward goes under a renewed grant')
  eq(fake:count('/v1/register'), 2, 'by registering again')
end)

case('a lost proxy degrades r1 to direct', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  K.a_session(station)
  fake:stop()

  eq(must(h, 'http://api.test/x').body, 'direct', 'the operation goes direct')
  eq(#direct, 1, 'once')
  eq(station:status().mode, 'solo', 'the station is solo')
  eq(K.warns_with(station, 'proxy absent (lost: ECONNREFUSED)'), 1, 'naming the cause')
end)

-- The request may have reached the API, so it is not sent again directly.
case('a proxy lost once the request is sent fails the operation', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake("return { drop = { '/v1/forward' } }")
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  K.a_session(station)
  local res, err = h:request('http://api.test/x')
  eq(res, nil, 'no response')
  eq(type(err), 'string', "the fetcher's kind of error")
  like(err, 'proxy lost during the operation: ', 'naming the loss')
  eq(#direct, 0, 'not sent again directly')
  eq(station:status().mode, 'solo', 'the station is solo')
  eq(K.warns_with(station, 'proxy absent (lost: '), 1, 'naming the cause')
  eq(K.http_events(station)[1].http.status, 0, 'its event has no status')
end)

case('a credential in the url goes directly, with one warning', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  local fullurl = K.keyed_url(h)
  must(h, fullurl)
  must(h, fullurl)
  eq(#direct, 2, 'both go direct')
  eq(fake:count('/v1/forward'), 0, 'the proxy never sees it')
  eq(K.warns_with(station, 'goes in the URL'), 1, 'one warning')
end)

case('an r2 placeholder in the url fails closed', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(GRANTED)
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h, direct = K.bound_acme(station)
  local err = station_error(h, K.keyed_url(h))
  eq(err.code, 'station_no_proxy', 'fails closed')
  like(err.message, 'goes in the URL', 'naming the gap')
  eq(#direct, 0, 'nothing goes direct')
  eq(fake:count('/v1/forward'), 0, 'nothing is sent')
end)

case('a credential in the url rides as station-credential', function()
  K.with_token(ATTACH_TOKEN)
  local value = 'sk live/1&\xc3\xa9'
  local fake = K.start_fake(CARRIES)
  local station = K.attach_station({ proxy = fake.url, value = value })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  local fullurl = K.keyed_url(h, '&q=1')
  eq(must(h, fullurl).status, 201, 'through the proxy')
  eq(#direct, 0, 'nothing goes direct')
  local fwd = fake:nth('/v1/forward', 0)
  eq(fwd:get('Station-Credential'), 'sk%20live%2F1%26%C3%A9', 'the value, encoded for the query')
  eq(fwd:get('Station-Redact'), 'authorization', 'the header holding it is named')
  local env = K.env_of(fwd)
  eq(env.url, fullurl, 'the URL keeps its placeholder')
  eq(env.headers.authorization, 'Bearer ' .. value, 'the header holds the value')
  eq(K.warns_with(station, 'goes in the URL'), 0, 'no warning')
  check(not K.events_hold(station, 'sk%20live'), 'no event carries the value')
end)

case('an r2 placeholder in the url goes to a proxy that carries url', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { binding = function()
      local b = granted('g1')
      b.carries = st.list({ 'body', 'url' })
      return b
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h, direct = K.bound_acme(station)
  local fullurl = K.keyed_url(h)
  eq(must(h, fullurl).status, 201, 'through the proxy')
  eq(#direct, 0, 'nothing goes direct')
  local fwd = fake:nth('/v1/forward', 0)
  eq(fwd:get('Station-Grant'), 'g1', 'under the grant')
  same(fwd:all_of('Station-Credential'), {}, 'the library holds no value to send')
  eq(K.env_of(fwd).url, fullurl, 'the URL keeps its placeholder')
end)

case('bytes go as base64 to a proxy that carries body', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(CARRIES)
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)

  local function sent(extra)
    local before = fake:count('/v1/forward')
    extra.method = 'PUT'
    eq(must(h, 'http://api.test/up', extra).status, 201, 'through the proxy')
    return K.env_of(fake:nth('/v1/forward', before))
  end

  local raw = sent({ body = '\0\1\xfe\xff',
    headers = { ['content-type'] = 'application/octet-stream' } })
  same(raw.body, { base64 = 'AAH+/w==' }, 'bytes go as base64')
  eq(raw.headers['content-type'], 'application/octet-stream', 'with their type')
  eq(sent({ body = '{"a":1}' }).body, '{"a":1}', 'bytes that are UTF-8 stay text')
  eq(#direct, 0, 'nothing goes direct')
end)

case('bytes go directly past a proxy that does not carry body', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  local body = '\xff\xfe'
  must(h, 'http://api.test/up', { method = 'PUT', body = body })
  must(h, 'http://api.test/up', { method = 'PUT', body = body })
  eq(#direct, 2, 'both go direct')
  eq(fake:count('/v1/forward'), 0, 'the proxy never sees them')
  eq(direct[1].def.body, body, "the SDK's body goes as it was")
  eq(K.warns_with(station, 'is not text'), 1, 'one warning')
end)

-- The SDK's fetcher sends a body that is an ltn12 source as it reads it.
case('a streamed body is carried by no proxy', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(CARRIES)
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  local pulled = 0
  local body = function()
    pulled = pulled + 1
    return nil
  end
  must(h, 'http://api.test/up', { method = 'PUT', body = body })
  eq(#direct, 1, 'it goes direct')
  eq(fake:count('/v1/forward'), 0, 'the proxy never sees it')
  eq(direct[1].def.body, body, 'as the SDK gave it')
  eq(pulled, 0, 'the stream goes unread')
  eq(K.warns_with(station, 'neither text nor bytes'), 1, 'one warning')
end)

case('what a forward carries follows the renewed binding', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      binding = function(n)
        if n == 1 then
          return carries_binding()
        end
        return { state = 'approved', resolve = 'library', ttlSeconds = 300 }
      end,
      forward = function()
        return { 404, {}, '{"error":{"code":"station_no_session","message":"gone"}}' }
      end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  K.a_session(station)
  eq(must(h, K.keyed_url(h)).body, 'direct', 'the operation goes direct')
  eq(fake:count('/v1/forward'), 1,
    'the renewed proxy does not carry url, so the second attempt never reaches it')
  eq(#direct, 1, 'once')
  eq(direct[1].url, 'http://api.test/x?key=' .. ATTACH_VALUE, 'with the credential placed')
  eq(K.warns_with(station, 'goes in the URL'), 1, 'one warning')
end)

-- The fake sends bytes after the 204 all the same.
case('a status with no body gets an empty one', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { forward = function() return { 200, { { 'Station-Status', '204' } }, 'stray' } end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  local res = must(h, 'http://api.test/x', { method = 'DELETE' })
  eq(res.status, 204, 'the upstream status')
  eq(res.body, '', "an empty body, as the SDK's fetcher reads one")
  eq(res.json(), nil, 'no json')
  eq(res.unreadable, false, 'nothing unreadable')
  local https = K.http_events(station)
  eq(#https, 1, 'one http event')
  eq(https[1].http.bytes, 0, 'no bytes counted')
end)

-- A file transfer's download, as the fetcher's stream_once gives it.
case('a read that streams gets the source its fetcher gives', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { forward = function(env)
      local status = string.match(env.url, '/(%d+)$')
      return { 200, {
        { 'Station-Status', status },
        { 'Station-Up-Content-Length', status == '200' and '5' or '0' },
        { 'Station-Up-Content-Encoding', 'gzip' },
      }, status == '200' and 'bytes' or '' }
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  for _, status in ipairs({ 200, 204, 205, 304 }) do
    local res = must(h, 'http://api.test/file/' .. status,
      { transfer = { direction = 'read' } })
    eq(res.status, status, status .. ': the upstream status')
    eq(res.body, nil, status .. ': no body read whole')
    eq(res.json(), nil, status .. ': no json')
    eq(type(res.cancel), 'function', status .. ': a cancel')
    local chunks = {}
    while true do
      local chunk = res.stream()
      if chunk == nil then
        break
      end
      chunks[#chunks + 1] = chunk
    end
    same(chunks, status == 200 and { 'bytes' } or {},
      status .. ': the bytes as sent, not decoded, then the end')
  end
  local seen = {}
  for _, ev in ipairs(K.http_events(station)) do
    seen[#seen + 1] = ev.http.status .. ':' .. ev.http.bytes
  end
  same(seen, { '200:5', '204:0', '205:0', '304:0' }, 'the declared bytes of each')
  eq(#direct, 0, 'none direct')
end)

case('a body that is not JSON is unreadable, as its fetcher reads one', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    local bodies = { html = '<p>down</p>', trailing = '{"ok":true} x', blank = '  ', json = '{"ok":true}' }
    return { forward = function(env)
      return { 200, { { 'Station-Status', '200' } }, bodies[string.match(env.url, '/(%a+)$')] }
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  for _, each in ipairs({ { 'html', true }, { 'trailing', true }, { 'blank', false }, { 'json', false } }) do
    local res = must(h, 'http://api.test/u/' .. each[1])
    eq(res.unreadable, each[2], each[1])
    eq(res.json() ~= nil, each[1] == 'json', each[1] .. ': read as JSON only when it is')
  end
end)

case('a compressed answer read whole is decoded, as its fetcher decodes one', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    local function unhex(hex)
      return (string.gsub(hex, '%x%x', function(x) return string.char(tonumber(x, 16)) end))
    end
    local bodies = {
      gzip = { 'gzip', unhex('1f8b08000000000002ffab56cacf56b22a292a4dd551cacb2f4955b2524aafca2c50'
        .. 'aa0500f930908c19000000') },
      named = { 'gzip', unhex('1f8b08080000000002ff6e6f74652e6a736f6e00ab56cacf56b22a292a4dd551cacb'
        .. '2f4955b252ca4bcc4d4d51aa05008b3ea11f1a000000') },
      flagged = { 'X-GZIP', unhex('1f8b08160000000000ff07004142030078797a6120636f6d6d656e7400cad8'
        .. 'ab56cacf56b22a292a4dd551cacb2f4955b2524acb494c4f4f4d51aa0500c9e4e8291c000000') },
      deflate = { 'deflate', unhex('78daab56cacf56b22a292a4dd551cacb2f4955b2524a494dcb4904b26a0188'
        .. '7b098a') },
      raw = { 'deflate', unhex('ab56cacf56b22a292a4dd551cacb2f4955b2522a4a2c57aa0500') },
      stored = { 'deflate', unhex('7801011b00e4ff7b226f6b223a747275652c226e6f7465223a2273746f7265'
        .. '64227d7fdb0946') },
      dynamic = { 'deflate', unhex('78da0dc7b10d83001004c15e3e760574b35ad0c98181e01264d13b4c36ff'
        .. 'd98f6eb3cc7aedfcbece674ed6f78010288ac1124948a934b46ab426a636b6499ab6733fe3b52269') },
      flushed = { 'deflate', unhex('78daaa56cacf56b22a292a4dd551cacb2f4955b2524a03000000ffffcb29'
        .. '2dce484d51d251cacd2f020924a695a41629242a1457e6252b8065956a01144712f3') },
      broken = { 'deflate', 'not deflate' },
    }
    return { forward = function(env)
      local body = bodies[string.match(env.url, '/(%a+)$')]
      return { 200, {
        { 'Station-Status', '200' },
        { 'Station-Up-Content-Encoding', body[1] },
      }, body[2] }
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)

  local gz = must(h, 'http://api.test/z/gzip')
  eq(gz.body, '{"ok":true,"note":"gzip"}', 'gzip, decoded')
  eq(gz.json().note, 'gzip', 'and parsed')
  eq(gz.headers['content-encoding'], 'gzip', 'the header kept')
  for _, each in ipairs({
    { 'named', 'gzip naming its file' },
    { 'flagged', 'X-GZIP with an extra field, a comment and a header crc' },
    { 'deflate', 'deflate in its zlib wrapper' },
    { 'raw', 'deflate with no wrapper' },
    { 'stored', 'a stored block' },
    { 'dynamic', 'a block with its own codes' },
    { 'flushed', 'a block after an empty stored one, as a flush leaves it' },
  }) do
    eq(must(h, 'http://api.test/z/' .. each[1]).json().note, each[1], each[2])
  end
  eq(#must(h, 'http://api.test/z/dynamic').json().pad, 64, 'read to its end')

  local res, err = h:request('http://api.test/z/broken')
  eq(res, nil, 'a body that does not decode')
  eq(type(err), 'string', "is the fetcher's kind of error")
  like(err, 'response body is not valid deflate data: inflate: ', 'naming the coding')
  local https = K.http_events(station)
  eq(https[#https].http.status, 0, 'its event has no status, as a direct read that fails')
  eq(#direct, 0, 'none direct')
  eq(station:status().mode, 'attached', 'still attached')
end)

case("a caller's cancellation of a streamed read leaves the link as it was", function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { delay = function(path, _, n)
      return (path == '/v1/forward' and n == 1) and 3000 or 0
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  K.a_session(station)
  local stop = K.mono() + 200
  local started = K.mono()
  local res, err = h:request('http://api.test/file', {
    transfer = { direction = 'read' },
    signal = function() return K.mono() > stop end,
  })
  eq(res, nil, 'no response')
  eq(err, 'request aborted', "the fetcher's words for it")
  check(K.mono() - started < 2000, 'at the signal, not the answer')
  eq(station:status().mode, 'attached', 'still attached')
  K.wait_until('the forward cut', 3000, function() return fake:was_cut('/v1/forward') end)
  eq(must(h, 'http://api.test/x').status, 201, 'the next operation goes through')
  eq(#direct, 0, 'none direct')
end)

case('a whole read waits out the signal, as its fetcher does', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { delay = function(path) return path == '/v1/forward' and 400 or 0 end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  local res = must(h, 'http://api.test/x', { signal = function() return true end })
  eq(res.status, 201, 'answered')
end)

case('warm never resolves an r2 secret in process', function()
  K.with_token('')
  local station = K.attach_station({ sdk = {
    acme = { resolve = 'proxy' }, ['acme$later'] = { resolve = 'proxy' },
  } })
  K.bound_acme(station)
  same(station:warm({ 'acme', 'acme$later' }), { warmed = {}, missed = { 'acme', 'acme$later' } },
    'the environment holds ACME_APIKEY, so a local resolution would have warmed it')
end)

case('warm reports an r2 instance warm once the proxy holds a grant', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { binding = function(n) return granted('g' .. n) end }
  ]])
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  K.bound_acme(station)
  same(station:warm({ 'acme' }), { warmed = { 'acme' }, missed = {} }, 'warm')
  eq(fake:count('/v1/forward'), 0, 'nothing is sent')
end)

case('warm reports an r2 instance missed while its approval is pending', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(PENDING)
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  K.bound_acme(station)
  same(station:warm({ 'acme' }), { warmed = {}, missed = { 'acme' } },
    'a session without a grant is not warm')
  check(fake:count('/v1/register') > 0, 'it registered')
end)

case('an auto station reattaches once the proxy is back', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h, direct = K.bound_acme(station)
  K.a_session(station)
  fake:stop()
  must(h, 'http://api.test/x')
  eq(station:status().mode, 'solo', 'solo once the proxy is lost')

  -- A probe answered inside the call that starts it would carry that operation.
  local back = K.start_fake([[
    return { delay = function(path) return path == '/v1/health' and 300 or 0 end }
  ]], fake.port)
  K.sleep(1100)
  must(h, 'http://api.test/x')
  K.attached(station)
  K.a_session(station, 'a session again')
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy again')
  eq(#direct, 2, 'only the operations before reattaching go direct')
  check(back:count('/v1/forward') > 0, 'the proxy that came back carries it')
end)

case('a failed reprobe waits out the next backoff', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  K.a_session(station)
  fake:stop()
  must(h, 'http://api.test/x')
  eq(station:status().mode, 'solo', 'solo once the proxy is lost')

  local back = K.start_fake("return { proof = 'wrong' }", fake.port)
  K.sleep(1100)
  must(h, 'http://api.test/x')
  K.wait_until('one failed reprobe', 3000, function()
    return back:count('/v1/health') == 1 and station:status().proxy.state == 'solo'
  end)
  for _ = 1, 5 do
    must(h, 'http://api.test/x')
  end
  K.sleep(100)
  eq(back:count('/v1/health'), 1, 'the next probe waits for the doubled backoff')
end)

case('require reads the token file again before each reprobe', function()
  local home = K.with_token('')
  local fake = K.start_fake()
  K.set_env('VOXGIG_STATION_URL', fake.url)
  local station = K.attach_station({ proxy = 'require' })
  local h, direct = K.bound_acme(station)
  eq(station_error(h, 'http://api.test/x').code, 'station_no_proxy', 'no token, no proxy')

  K.write_token(home)
  K.sleep(1100)
  eq(must(h, 'http://api.test/x').status, 201, 'the token, read again, attaches it')
  eq(#direct, 0, 'nothing goes direct')
end)

case('heartbeats keep an idle session inside a short ttl', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { binding = function()
      return { state = 'approved', resolve = 'library', ttlSeconds = 0.3 }
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.bound_acme(station)
  K.a_session(station)
  K.wait_until('two heartbeats', 2000, function()
    local beats = 0
    for _, call in ipairs(fake:calls('/v1/events')) do
      if call.body == '' and call:get('Station-Session') == 's1' then
        beats = beats + 1
      end
    end
    return beats >= 2
  end)
end)

case('a create clone registers as the declared instance', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake(GRANTED)
  local config = K.sdk_config('acme')
  st.reset_factories()
  K.cleanup(st.reset_factories)
  st.provide('acme', {
    config = config,
    construct = function(options)
      local client = { mode = 'live', features = {}, options = options }
      for i, f in ipairs(options.feature or {}) do
        client.features[i] = { name = f.name }
      end
      client.utility = { fetcher = function()
        return { status = 200, headers = {}, body = 'direct' }, nil
      end }
      local entry = nil
      for _, f in ipairs(options.feature or {}) do
        if f.name == 'station' then
          entry = f
        end
      end
      st.feature_binding({ client = client, utility = client.utility, options = options,
        config = config }, entry)
      return client
    end,
  })
  local station = K.attach_station({ proxy = fake.url, sdk = { ['acme$prod'] = { resolve = 'proxy' } } })
  local client = station:create('acme$prod')
  local res, err = client.utility.fetcher({ client = client, utility = client.utility,
    options = client.options, config = config }, 'http://api.test/x',
    { method = 'GET', headers = { authorization = 'Bearer ' .. client.options.apikey } })
  eq(err, nil, 'no error')
  eq(res.status, 201, 'through the proxy')
  eq(K.env_of(fake:nth('/v1/register', 0)).instance, 'acme$prod', 'registered as the declared instance')
  eq(fake:nth('/v1/forward', 0):get('Station-Plugin'), 'acme$prod', 'and forwarded as it')
  eq(station:plugins()[1].name, 'acme$1', 'under its assigned tag')
end)

case('a probe that stalls after its headers fails at its deadline', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake("return { stall = { '/v1/health' } }")
  local station = K.attach_station({ proxy = fake.url })
  K.solo(station)
  same(K.warns(station), { 'proxy absent (not found: timed out); running solo' }, 'timed out')
  K.wait_until('the probe cut', 3000, function() return fake:was_cut('/v1/health') end)
end)

-- A byte comes sooner than any one read's own bound, so only the deadline
-- ends the read.
case('a probe answered a byte at a time fails at its deadline', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake("return { trickle = { '/v1/health' } }")
  local started = K.mono()
  local station = K.attach_station({ proxy = fake.url })
  K.solo(station)
  local took = K.mono() - started
  same(K.warns(station), { 'proxy absent (not found: timed out); running solo' }, 'timed out')
  check(took < 2000, 'at the probe deadline, not the trickle: ' .. took)
  K.wait_until('the probe cut', 3000, function() return fake:was_cut('/v1/health') end)
end)

case('a registration that stalls detaches at its deadline', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake("return { stall = { '/v1/register' } }")
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  K.bound_acme(station)
  K.solo(station, 7000)
  eq(K.warns_with(station, 'proxy absent (lost: timed out); running solo'), 1, 'lost, timed out')
  K.wait_until('the registration cut', 3000, function() return fake:was_cut('/v1/register') end)
end)

-- luasocket infers no type for a body, so the forward adds none; a type the
-- SDK names is kept.
case('a text body travels as the sdk sends it', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake()
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  local function env(n)
    return K.env_of(fake:nth('/v1/forward', n))
  end
  local function types(headers)
    local out = {}
    for name in pairs(headers) do
      if string.lower(name) == 'content-type' then
        out[#out + 1] = name
      end
    end
    return out
  end

  must(h, 'http://api.test/form', { method = 'POST', body = 'a=1' })
  eq(env(0).body, 'a=1', 'the body')
  same(types(env(0).headers), {}, 'with no type of its own')

  must(h, 'http://api.test/form', { method = 'POST', body = '{}',
    headers = { ['Content-Type'] = 'application/json' } })
  eq(env(1).headers['Content-Type'], 'application/json', 'a type the SDK names is kept')
  same(types(env(1).headers), { 'Content-Type' }, 'and is the only one')

  must(h, 'http://api.test/form', { method = 'PUT' })
  eq(env(2).body, '', 'a PUT with no body sends none')
  same(types(env(2).headers), {}, 'and no type')
end)

case('an approval given after registering takes effect at the next operation', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { binding = function(n)
      if n == 1 then
        return { state = 'pending', resolve = 'library', ttlSeconds = 300 }
      end
      return granted('g2')
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url, sdk = via_proxy() })
  local h = K.bound_acme(station)
  K.a_session(station)
  eq(must(h, 'http://api.test/x').status, 201, 'through the proxy')
  eq(fake:nth('/v1/forward', 0):get('Station-Grant'), 'g2', 'under the grant given since')
end)

case("a session polls its policy from the binding's version and registers again once it moves",
  function()
    K.with_token(ATTACH_TOKEN)
    local fake = K.start_fake([[
      return {
        binding = function(n)
          return { state = n == 1 and 'pending' or 'approved', resolve = 'library',
            ttlSeconds = 300, version = n }
        end,
        policy = function(_, _, n)
          if n == 1 and awaits('approved', 5000) then
            return { version = 2 }
          end
          return nil
        end,
      }
    ]])
    local station = K.attach_station({ proxy = fake.url })
    K.bound_acme(station)
    K.wait_until('a poll', 3000, function() return fake:count('/v1/policy/acme') == 1 end)
    same(states(station), { 'pending' }, 'pending while the policy holds')
    fake:signal('approved')
    K.wait_until('a poll from the version that moved', 3000, function()
      return fake:count('/v1/policy/acme') == 2
    end)
    same(polls_from(fake), { 1, 2 }, "each poll holds from its binding's version")
    same(states(station), { 'approved' }, 'the binding the policy now gives')
    K.wait_until('the session the old policy bound is ended', 3000, function()
      return ended(fake, 's1')
    end)
    same(fake:cuts(), {}, 'nothing is cut')
    local started = K.mono()
    station:close()
    check(K.mono() - started < 1000, 'close waits on no poll')
    K.wait_until('close ended the held poll', 1000, function() return #fake:cuts() == 1 end)
    same(fake:cuts(), { '/v1/policy/acme' }, 'close ends the held poll')
  end)

for _, failed in ipairs({ { 'refused', '{ status = 500 }' }, { 'cut short', '{ cut = true }' } }) do
  local how, answer = failed[1], failed[2]
  case('a poll answered at the same version is held again, and one ' .. how ..
    ' waits for the heartbeat', function()
    K.with_token(ATTACH_TOKEN)
    local fake = K.start_fake([[
      return {
        binding = function()
          return { state = 'approved', resolve = 'library', ttlSeconds = 300, version = 4 }
        end,
        policy = function(_, version, n)
          if n < 3 then
            return { version = version }
          end
          if n == 3 then
            return ]] .. answer .. [[

          end
          return nil
        end,
      }
    ]])
    local station = K.attach_station({ proxy = fake.url })
    K.bound_acme(station)
    K.wait_until('three polls', 3000, function() return fake:count('/v1/policy/acme') == 3 end)
    idle(station, 400)
    same(polls_from(fake), { 4, 4, 4 }, 'nothing polls again before the heartbeat')
    eq(fake:count('/v1/register'), 1, 'an unmoved version registers nothing')
    eq(station:status().mode, 'attached', 'a failed poll is not a lost proxy')
  end)
end

case('the heartbeat starts a refused poll again', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      binding = function()
        return { state = 'approved', resolve = 'library', ttlSeconds = 0.6, version = 1 }
      end,
      policy = function() return { status = 500 } end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.bound_acme(station)
  K.wait_until('three polls', 2000, function() return fake:count('/v1/policy/acme') >= 3 end)
end)

case('losing the proxy ends the held poll', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      binding = function()
        return { state = 'approved', resolve = 'library', ttlSeconds = 300, version = 1 }
      end,
      forward = function()
        return { 401, {}, '{"error":{"code":"station_token_allow","message":"no"}}' }
      end,
      policy = function() return nil end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  local h = K.bound_acme(station)
  K.wait_until('a poll', 3000, function() return fake:count('/v1/policy/acme') == 1 end)
  must(h, 'http://api.test/x')
  eq(station:status().mode, 'solo', 'the proxy is lost')
  K.wait_until('the poll is cut', 1000, function() return #fake:cuts() == 1 end)
  same(fake:cuts(), { '/v1/policy/acme' }, 'its poll ends')
end)

case('close ends a session and bounds its wait', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake("return { stall = { '/v1/session' } }")
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  K.bound_acme(station)
  K.a_session(station)
  local started = K.mono()
  station:close()
  local took = K.mono() - started
  eq(fake:count('/v1/session'), 1, 'the session is ended')
  check(took < 2000, 'close waits no longer than its bound: ' .. took)
  eq(station:status().proxy.state, 'closed', 'the link is closed')
end)

case('close sends the events queued behind a batch in flight', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { delay = function(path, body)
      return (path == '/v1/events' and string.find(body, '/one', 1, true)) and 400 or 0
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  local h = K.bound_acme(station)
  K.a_session(station)
  must(h, 'http://api.test/one')
  K.wait_until('the first batch', 3000, function()
    for _, p in ipairs(fake:posted_paths()) do
      if p == '/one' then
        return true
      end
    end
    return false
  end)
  must(h, 'http://api.test/two')
  station:close()
  same(fake:posted_paths(), { '/one', '/two' }, 'what was queued behind the batch is sent')
end)

case('a session that registers while the link closes is ended', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { delay = function(path, _, n)
      return (path == '/v1/register' and n == 2) and 200 or 0
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  K.bound_acme(station)
  K.a_session(station)
  K.bound_named(station, 'beta')
  K.wait_until('the second registration', 3000, function()
    return fake:count('/v1/register') == 2
  end)
  station:close()
  local ended = {}
  for _, call in ipairs(fake:calls('/v1/session')) do
    ended[#ended + 1] = call.method .. ' ' .. call:get('Station-Session')
  end
  table.sort(ended)
  same(ended, { 'DELETE s1', 'DELETE s2' }, 'both sessions are ended')
end)

case('a registration that settles while the link closes posts its events, then ends', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return { delay = function(path, _, n)
      return (path == '/v1/register' and n == 2) and 300 or 0
    end }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  K.bound_acme(station)
  K.a_session(station)
  K.bound_named(station, 'beta')
  K.wait_until('the second registration', 3000, function()
    return fake:count('/v1/register') == 2
  end)
  local started = K.mono()
  station:close()
  check(K.mono() - started < 1000, 'within the close\'s bound')
  local seen, posted, ended = fake:all(), nil, nil
  for i, call in ipairs(seen) do
    if call:get('Station-Session') == 's2' then
      if call.path == '/v1/events' and posted == nil then
        posted = i
      end
      if call.path == '/v1/session' and ended == nil then
        ended = i
      end
    end
  end
  check(posted ~= nil and ended ~= nil and posted < ended,
    'posted at ' .. tostring(posted) .. ', ended at ' .. tostring(ended))
  local queued = {}
  for _, ev in ipairs(station:events()) do
    if ev.plugin == 'beta' then
      queued[#queued + 1] = ev.kind .. ' beta'
    end
  end
  local got = {}
  for line in string.gmatch(posted and seen[posted].body or '', '[^\n]+') do
    local ev = st.parse_json(line)
    got[#got + 1] = ev.kind .. ' ' .. ev.plugin
  end
  local constructed = false
  for _, one in ipairs(queued) do
    constructed = constructed or one == 'construct beta'
  end
  check(constructed, 'beta queued ' .. table.concat(queued, ', '))
  same(got, queued, 'what was queued for its instance')
end)

-- lua's close runs in the caller's thread, so no event can be queued during
-- it; a registration that settles then is what could start a timer.
case('a session that registers while the link closes starts no heartbeat', function()
  K.with_token(ATTACH_TOKEN)
  local fake = K.start_fake([[
    return {
      binding = function(n)
        return { state = 'approved', resolve = 'library', ttlSeconds = n == 2 and 0.03 or 300 }
      end,
      delay = function(path, _, n)
        if path == '/v1/register' and n == 2 then
          return 200
        end
        return path == '/v1/session' and 300 or 0
      end,
    }
  ]])
  local station = K.attach_station({ proxy = fake.url })
  K.attached(station)
  K.bound_acme(station)
  K.a_session(station)
  K.bound_named(station, 'beta')
  K.wait_until('the second registration', 3000, function()
    return fake:count('/v1/register') == 2
  end)
  station:close()
  eq(fake:count('/v1/session'), 2, 'both sessions are ended')
  local beats = 0
  for _, call in ipairs(fake:calls('/v1/events')) do
    if call.body == '' then
      beats = beats + 1
    end
  end
  eq(beats, 0, 'and no heartbeat is sent')
end)

case('app_name: the file name of the main script', function()
  for _, c in ipairs({
    { '/srv/main.lua', 'main.lua' }, { 'main.lua', 'main.lua' }, { '', '' }, { '/', '' },
    { '/srv/app/', 'app' },
  }) do
    eq(A.app_name(c[1]), c[2], '"' .. c[1] .. '"')
  end
  eq(A.app_name(), 'attach.lua', 'arg[0] by default')
end)

-- --- the wire's framing, against a server written by hand ---

local function exchange(url, method)
  local ex = st.ProxyLink.Exchange.new({
    base = A.http_base(url),
    method = method or 'GET',
    path = '/v1/x',
    headers = {},
    timeout = 2000,
    now = K.mono(),
  })
  ex:step(K.mono())
  while not ex.done do
    local want = ex:want()
    K.socket.select(want == 'r' and { ex.sock } or {}, want == 'w' and { ex.sock } or {}, 0.05)
    ex:step(K.mono())
  end
  return ex
end

local function answered(bytes, hold)
  return K.start_fake('return { raw = { ' .. string.format('%q', bytes) .. ', ' ..
    tostring(hold or 0) .. ' } }').url
end

case('wire: a body framed by its length', function()
  local ex = exchange(answered('HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: 1\r\nX-A: 2\r\n\r\nhelloEXTRA'))
  eq(ex.error, nil, 'read')
  eq(ex.status, 200, 'status')
  eq(ex:body(), 'hello', 'the length, no more')
  same(ex.pairs, { 'Content-Length', '5', 'X-A', '1', 'X-A', '2' }, 'every header as sent, repeats kept')
end)

for _, c in ipairs({
  { "a coding other than chunked is framed by the connection's end",
    'HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nto the end', 'to the end' },
  { 'a chunked body',
    'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nT: 1\r\n\r\n',
    'abcde' },
  { "a body framed by the connection's end", 'HTTP/1.1 200 OK\r\n\r\nto the end', 'to the end' },
  { 'a 1xx answer is passed over',
    'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok', 'ok' },
}) do
  case('wire: ' .. c[1], function()
    local ex = exchange(answered(c[2]))
    eq(ex.error, nil, 'read')
    eq(ex:body(), c[3], 'body')
  end)
end

for _, c in ipairs({ { 'HEAD', 200 }, { 'GET', 204 }, { 'GET', 304 } }) do
  case('wire: ' .. c[1] .. ' ' .. c[2] .. ' has no body', function()
    local url = answered('HTTP/1.1 ' .. c[2] .. ' X\r\nContent-Length: 9\r\n\r\n', 3000)
    local started = K.mono()
    local ex = exchange(url, c[1])
    eq(ex.error, nil, 'read')
    eq(ex:body(), '', 'empty')
    check(K.mono() - started < 1000, 'no wait for a body that never comes')
  end)
end

for _, c in ipairs({
  { 'a status line that is not HTTP', 'SMTP ready\r\n\r\n', 'broken' },
  { 'a length that is not a number', 'HTTP/1.1 200 OK\r\nContent-Length: 1x\r\n\r\nx', 'broken' },
  { 'two lengths that disagree',
    'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx', 'broken' },
  { 'two lengths that agree',
    'HTTP/1.1 200 OK\r\nContent-Length: 2\r\ncontent-length: 2\r\n\r\nxx', 'broken' },
  { 'a length beside a transfer coding',
    'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nxx\r\n0\r\n\r\n',
    'broken' },
  { 'a chunk size that is not hex', 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n',
    'broken' },
  { 'a chunk size of more than fifteen digits',
    'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n' .. string.rep('1', 16) .. '\r\n', 'broken' },
  { 'a body cut short', 'HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort', 'cut' },
}) do
  case('wire: ' .. c[1] .. ' fails', function()
    local ex = exchange(answered(c[2]))
    eq((ex.error or {}).kind, c[3], 'refused')
  end)
end

case('wire: the policy poll names its instance percent-encoded', function()
  eq(A.policy_path('a b/\xc3\xa9', 3), '/v1/policy/a%20b%2F%C3%A9?version=3',
    'every byte outside the unreserved set')
end)

case('wire: a base without a host is no base', function()
  for _, url in ipairs({ 'http://:8299', 'http://user@:8299', 'http://h:99999', 'ftp://h' }) do
    eq(A.http_base(url), nil, url)
  end
  eq(A.http_base('https://h').port, 443, 'https default port')
  local v6 = A.http_base('http://[::1]:9/p/')
  eq(v6.hostname, '::1', 'an IPv6 host')
  eq(v6.path, '/p', 'the path without its slash')
end)

case('wire: the token file is read at each call, and only UTF-8', function()
  local home = K.with_token('')
  eq(A.read_token(), nil, 'no file')
  K.write_token(home, '  tok  ')
  eq(A.read_token(), 'tok', 'trimmed')
  K.write_token(home, '\xfft')
  eq(A.read_token(), nil, 'not UTF-8')
  K.write_token(home, '')
  eq(A.read_token(), nil, 'blank')
end)

K.finish()
