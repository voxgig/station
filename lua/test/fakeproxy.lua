-- RUN: started by test/attachkit.lua, never by hand.
--
-- station-attach.md 8: a fake proxy that speaks the wire and records what it
-- is sent. It runs as a process of its own, as the library runs in the
-- test's only thread, and serves every connection at once from one loop.
-- arg[1] names a Lua chunk that returns its options; arg[2] is a port, or 0.
--
-- proof is good (the default), none, wrong or latin1; stall names paths whose
-- body never ends, trickle those sent a byte at a time. binding(n) answers
-- the nth registration, events(n) gives the nth batch's status, and
-- forward(env, req, n) the nth forward as { status, pairs, body }.
-- delay(path, body, n) gives the milliseconds to wait before answering the
-- nth request on a path, and a client that hangs up meanwhile is a cut. drop names paths whose request is read and then
-- left unanswered. api(req) answers as the API behind a proxy would,
-- with { pairs, body }, and a length to declare in place of the body's,
-- which closes short of it. raw = { bytes, hold } is a server written by hand.
-- policy(instance, version, n) answers the nth long-poll with { version },
-- { status }, { cut }, or nil, which holds it until the client hangs up;
-- awaits(name, ms) holds one until the test signals name.
-- GET /__seen answers what was recorded, as a Lua chunk; GET /__signal?name
-- signals name.

local here = arg[0]:match('^(.*)/') or '.'
package.path = here .. '/../src/?.lua;' .. package.path
dofile(here .. '/structhome.lua')

local socket = require('socket')
local st = require('voxgig_station')

local TOKEN = 'token-attach-5f1e2d3c4b5a6978'

local PHRASE = {
  [200] = 'OK', [201] = 'Created', [204] = 'No Content', [400] = 'Bad Request',
  [401] = 'Unauthorized', [403] = 'Forbidden', [404] = 'Not Found', [502] = 'Bad Gateway',
}

local function wire_failure(code, message)
  return { error = { code = code, message = message } }
end

local function granted(grant, ttl)
  return {
    state = 'approved', resolve = 'proxy', ttlSeconds = 300, grant = grant,
    grantTtlSeconds = ttl or 900,
  }
end

local function carries_binding()
  return {
    state = 'approved', resolve = 'library', ttlSeconds = 300,
    carries = st.list({ 'body', 'url' }),
  }
end

local function encode(value)
  return st.canonical_serialize(value)
end


local function now()
  return socket.gettime() * 1000
end

-- The process id, or with `parent`, its parent's, from /proc/self/stat.
local function process(parent)
  local file = io.open('/proc/self/stat', 'r')
  if file == nil then
    return nil
  end
  local line = file:read('l') or ''
  file:close()
  if not parent then
    return tonumber(string.match(line, '^(%d+)'))
  end
  return tonumber(string.match(line, '%) %S+ (%d+)'))
end

local seen, cut, counts, signals = {}, {}, {}, {}

local function count(name)
  counts[name] = (counts[name] or 0) + 1
  return counts[name]
end

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

local function header(pairs_, name)
  for _, pair in ipairs(pairs_) do
    if string.lower(pair[1]) == name then
      return pair[2]
    end
  end
  return nil
end

-- Whether the test signalled `name` within `ms`.
local function awaits(name, ms)
  local due = now() + ms
  while not signals[name] do
    if now() >= due then
      return false
    end
    coroutine.yield('t', nil, math.min(due, now() + 10))
  end
  return true
end

local helpers = setmetatable({
  st = st, granted = granted, wire_failure = wire_failure,
  carries_binding = carries_binding, encode = encode, header = header, TOKEN = TOKEN,
  awaits = awaits,
}, { __index = _G })
local opt = assert(loadfile(arg[1], 't', helpers))()

-- --- a task per connection, moved on by the loop below ---

local function recv(conn)
  while true do
    local data, err, partial = conn:receive(65536)
    local got = data or partial
    if got ~= nil and got ~= '' then
      return got
    end
    if err ~= 'timeout' then
      return nil
    end
    coroutine.yield('r', conn)
  end
end

local function send_all(conn, data)
  local at = 1
  while at <= #data do
    local last, err, partial = conn:send(data, at)
    if last ~= nil then
      at = last + 1
    elseif err == 'timeout' then
      at = (partial or at - 1) + 1
      coroutine.yield('w', conn)
    else
      return false
    end
  end
  return true
end

-- Whether `ms` passed before the client hung up.
local function held(conn, ms)
  local due = now() + ms
  while now() < due do
    coroutine.yield('r', conn, due)
    local got, err, partial = conn:receive(4096)
    if got == nil and (partial == nil or partial == '') and err ~= 'timeout' then
      return false
    end
  end
  return true
end

-- The client hangs up, or the fake is stopped.
local function gone(conn)
  while recv(conn) ~= nil do
  end
end

-- Whether every byte went before the client hung up.
local function dribbled(conn, data)
  for i = 1, #data do
    if not send_all(conn, string.sub(data, i, i)) then
      return false
    end
    coroutine.yield('r', conn, now() + 300)
    local got, err, partial = conn:receive(4096)
    if got == nil and (partial == nil or partial == '') and err ~= 'timeout' then
      return false
    end
  end
  return true
end

local function read_request(conn)
  local buf = ''
  while not string.find(buf, '\r\n\r\n', 1, true) do
    local got = recv(conn)
    if got == nil then
      return nil
    end
    buf = buf .. got
  end
  local at = string.find(buf, '\r\n\r\n', 1, true)
  local head, rest = string.sub(buf, 1, at - 1), string.sub(buf, at + 4)
  local lines = {}
  for line in string.gmatch(head .. '\r\n', '(.-)\r\n') do
    lines[#lines + 1] = line
  end
  local method, target = string.match(table.remove(lines, 1), '^(%S+) (%S+)')
  local pairs_ = {}
  for _, line in ipairs(lines) do
    local name, value = string.match(line, '^([^:]*):(.*)$')
    pairs_[#pairs_ + 1] = { name or line, string.match(value or '', '^%s*(.-)%s*$') }
  end
  local length = tonumber(header(pairs_, 'content-length') or '0') or 0
  while #rest < length do
    local got = recv(conn)
    if got == nil then
      return nil
    end
    rest = rest .. got
  end
  return { method = method, target = target, pairs = pairs_, body = string.sub(rest, 1, length) }
end

local function respond(conn, path, status, pairs_, body, declared)
  local data = body or ''
  local head = { 'HTTP/1.1 ' .. status .. ' ' .. (PHRASE[status] or 'Status') }
  for _, pair in ipairs(pairs_) do
    head[#head + 1] = pair[1] .. ': ' .. pair[2]
  end
  head[#head + 1] = 'Content-Length: ' .. (declared or #data)
  head[#head + 1] = 'Connection: close'
  local out = table.concat(head, '\r\n') .. '\r\n\r\n'

  if contains(opt.stall, path) then
    send_all(conn, out .. string.sub(data, 1, 4))
    gone(conn)
    cut[#cut + 1] = path
    return
  end
  if contains(opt.trickle, path) then
    send_all(conn, out)
    if not dribbled(conn, data) then
      cut[#cut + 1] = path
    end
    return
  end
  send_all(conn, out .. data)
end

local function answer(conn, path, status, value, extra)
  local pairs_ = { { 'Content-Type', 'application/json' } }
  for _, pair in ipairs(extra or {}) do
    pairs_[#pairs_ + 1] = pair
  end
  respond(conn, path, status, pairs_, encode(value))
end

local function quoted(value)
  if type(value) == 'table' then
    local parts = {}
    for k, v in pairs(value) do
      parts[#parts + 1] = '[' .. quoted(k) .. ']=' .. quoted(v)
    end
    return '{' .. table.concat(parts, ',') .. '}'
  end
  if type(value) == 'string' then
    return string.format('%q', value)
  end
  return tostring(value)
end

local function serve(conn)
  local req = read_request(conn)
  if req == nil then
    return
  end
  local path, query = string.match(req.target, '^([^?]*)%??(.*)$')
  if path == '/__seen' then
    respond(conn, path, 200, {}, 'return ' .. quoted({ seen = seen, cut = cut }))
    return
  end
  if path == '/__signal' then
    signals[query] = true
    respond(conn, path, 200, {}, '')
    return
  end
  seen[#seen + 1] = { method = req.method, path = path, query = query, pairs = req.pairs, body = req.body }

  if opt.delay ~= nil then
    local ms = opt.delay(path, req.body, count('path' .. path))
    if ms ~= nil and ms > 0 and not held(conn, ms) then
      cut[#cut + 1] = path
      return
    end
  end

  if contains(opt.drop, path) then
    return
  end
  if opt.api ~= nil then
    local pairs_, body, declared = opt.api(req)
    return respond(conn, path, 200, pairs_, body, declared)
  end
  if opt.raw ~= nil then
    send_all(conn, opt.raw[1])
    if (opt.raw[2] or 0) > 0 then
      held(conn, opt.raw[2])
    end
    return
  end

  if path == '/v1/health' then
    local nonce = string.match('&' .. query, '&nonce=([^&]*)') or ''
    local proof = opt.proof or 'good'
    local extra = {}
    if proof == 'latin1' then
      extra = { { 'Station-Proof', string.rep('\xc3\xa9', 64) } }
    elseif proof == 'wrong' then
      extra = { { 'Station-Proof', st.attach.proof('not-the-token', nonce) } }
    elseif proof == 'good' then
      extra = { { 'Station-Proof', st.attach.proof(TOKEN, nonce) } }
    end
    return answer(conn, path, 200, { ok = true, protocol = 1 }, extra)
  end

  if header(req.pairs, 'authorization') ~= 'Bearer ' .. TOKEN or
      header(req.pairs, 'station-protocol') ~= '1' then
    return answer(conn, path, 401, wire_failure('station_token_allow', 'no'))
  end

  if path == '/v1/register' then
    local n = count('register')
    local binding = opt.binding ~= nil and opt.binding(n) or
      { state = 'approved', resolve = 'library', ttlSeconds = 300 }
    return answer(conn, path, 200, { session = 's' .. n, binding = binding })
  end
  if path == '/v1/events' then
    local status = opt.events ~= nil and opt.events(count('events')) or 200
    if status == 404 then
      return answer(conn, path, 404, wire_failure('station_no_session', 'gone'))
    end
    local lines = 0
    for line in string.gmatch(req.body, '[^\n]+') do
      lines = lines + (line ~= '' and 1 or 0)
    end
    return answer(conn, path, 200, { accepted = lines })
  end
  if path == '/v1/session' then
    return answer(conn, path, 200, { ok = true, removed = true })
  end
  local segment = string.match(path, '^/v1/policy/(.*)$')
  if segment ~= nil then
    local instance = string.gsub(segment, '%%(%x%x)', function(hex)
      return string.char(tonumber(hex, 16))
    end)
    local version = tonumber(string.match('&' .. query, '&version=(%d+)'))
    local got = opt.policy ~= nil and opt.policy(instance, version, count('policy')) or nil
    if got == nil then
      gone(conn)
      cut[#cut + 1] = path
      return
    end
    if got.cut then
      return
    end
    if got.status ~= nil then
      return answer(conn, path, got.status, wire_failure('station_no_route', 'no'))
    end
    return answer(conn, path, 200, { ref = instance, version = got.version, state = 'approved' })
  end
  if path == '/v1/forward' then
    local n = count('forward')
    local ok, env = pcall(st.parse_json, req.body)
    env = ok and type(env) == 'table' and env or {}
    local out = {
      200,
      {
        { 'Station-Status', '201' },
        { 'Station-Up-Content-Type', 'application/json' },
        { 'Station-Up-X-Rep', 'a' },
        { 'Station-Up-X-Rep', 'b' },
      },
      encode({ echo = env.url }),
    }
    if opt.forward ~= nil then
      out = opt.forward(env, req, n)
    end
    return respond(conn, path, out[1], out[2], out[3])
  end
  return answer(conn, path, 404, wire_failure('station_no_route', path))
end

-- --- the loop ---

local server = assert(socket.bind('127.0.0.1', tonumber(arg[2]) or 0, 64))
server:settimeout(0)
local _, port = server:getsockname()
io.stdout:write(port .. ' ' .. tostring(process()) .. '\n')
io.stdout:flush()

local parent = process(true)
local stop_at = now() + 120000
local tasks = {}

local function resume(task)
  local ok, want, sock, at = coroutine.resume(task.co)
  if not ok then
    io.stderr:write('fake proxy: ' .. tostring(want) .. '\n')
  end
  if coroutine.status(task.co) == 'dead' then
    task.conn:close()
    return false
  end
  task.want, task.sock, task.at = want, sock, at
  return true
end

while process(true) == parent and now() < stop_at do
  local readers, writers = { server }, {}
  local wait = 0.05
  local at_now = now()
  for _, task in ipairs(tasks) do
    if task.want == 'r' then
      readers[#readers + 1] = task.sock
    elseif task.want == 'w' then
      writers[#writers + 1] = task.sock
    end
    if task.at ~= nil then
      wait = math.max(0, math.min(wait, (task.at - at_now) / 1000))
    end
  end
  local readable, writable = socket.select(readers, writers, wait)

  if readable[server] then
    local conn = server:accept()
    if conn ~= nil then
      conn:settimeout(0)
      local task = { conn = conn, co = coroutine.create(function() serve(conn) end) }
      if resume(task) then
        tasks[#tasks + 1] = task
      end
    end
  end

  at_now = now()
  local live = {}
  for _, task in ipairs(tasks) do
    local ready = (task.want == 'r' and readable[task.sock])
      or (task.want == 'w' and writable[task.sock])
      or (task.at ~= nil and at_now >= task.at)
    if not ready or resume(task) then
      live[#live + 1] = task
    end
  end
  tasks = live
end
