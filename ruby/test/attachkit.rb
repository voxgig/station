# frozen_string_literal: true

# station-attach.md 8: a fake proxy that speaks the wire and records what
# it is sent, and an SDK in miniature bound to the station by the carried
# adapter. python/tests/attachkit.py is the kit this one ports.

require_relative 'isolate'

require 'fileutils'
require 'json'
require 'openssl'
require 'socket'
require 'tmpdir'
require 'uri'

require 'minitest/autorun'

require_relative 'helper'

ATTACH_TOKEN = 'token-attach-5f1e2d3c4b5a6978'
ATTACH_VALUE = 'sk_live_attach_1'

VIA_PROXY = { 'acme' => { 'resolve' => 'proxy' } }.freeze

def hmac_hex(key, text)
  OpenSSL::HMAC.hexdigest('SHA256', key, text)
end

def wire_failure(code, message)
  { 'error' => { 'code' => code, 'message' => message } }
end

def write_token(home, token = ATTACH_TOKEN)
  folder = File.join(home, '.voxgig', 'station')
  FileUtils.mkdir_p(folder, mode: 0o700)
  File.write(File.join(folder, 'token'), token + "\n")
end

Seen = Struct.new(:method, :path, :pairs, :body) do
  def get(name)
    values(name).first
  end

  def values(name)
    pairs.select { |key, _| key.casecmp?(name) }.map(&:last)
  end
end

# One request as the fake reads it off a connection.
FakeRequest = Struct.new(:method, :target, :pairs, :body) do
  def header(name)
    found = pairs.find { |key, _| key.casecmp?(name) }
    found&.last
  end
end

# The next request on a connection, or nil at its end.
def read_http_request(conn, buf)
  until (at = buf.index("\r\n\r\n"))
    buf << conn.readpartial(16_384)
  end
  lines = buf.slice!(0, at + 4).split("\r\n")
  method, target = lines.shift.split(' ')
  pairs = lines.map { |line| line.split(':', 2).map(&:strip) }
  length = (pairs.find { |key, _| key.casecmp?('content-length') }&.last || '0').to_i
  buf << conn.readpartial(16_384) while buf.bytesize < length
  FakeRequest.new(method, target, pairs, buf.slice!(0, length))
rescue EOFError
  nil
end

# proof is good (the default), none, wrong or latin1. stall names paths
# answered with headers and the first bytes of a body that never ends;
# trickle, paths whose body comes a byte at a time; hold, forwards counted
# from 1 that are never answered; closes, an answer that closes its
# connection, as a server does when asked to; delay, the milliseconds to
# wait before answering a request, given its path, its body and its count
# on that path from 1, a wait a stop cuts short; policy, a long-poll's
# answer, given its instance, the version it holds from and its count from
# 1: a version, a status, a cut, or nil, which holds it until it is cut;
# raw, what goes out for the JSON an answer would have been, given its path.
class FakeProxy
  attr_reader :port, :url

  def initialize(proof: 'good', binding: nil, forward: nil, stall: [], trickle: [],
                 hold: [], closes: false, delay: nil, policy: nil, raw: nil, port: 0)
    @proof = proof
    @binding = binding
    @forward = forward
    @stall = stall
    @trickle = trickle
    @hold = hold
    @closes = closes
    @delay = delay
    @policy = policy
    @raw = raw
    @polls = 0
    @mu = Mutex.new
    @released = false
    @release_cv = ConditionVariable.new
    @stop_cv = ConditionVariable.new
    @counts = Hash.new(0)
    @seen = []
    @cut = []
    @sessions = 0
    @forwards = 0
    @conns = {}.compare_by_identity
    @stopped = false
    @server = TCPServer.new('127.0.0.1', port)
    @port = @server.addr[1]
    @url = 'http://127.0.0.1:' + @port.to_s
    @accepting = Thread.new { accept_all }
  end

  def stop
    conns = @mu.synchronize do
      next nil if @stopped

      @stopped = true
      @stop_cv.broadcast
      @conns.keys
    end
    return if conns.nil?

    release
    begin
      @server.close
    rescue IOError
      nil
    end
    conns.each { |conn| shut(conn) }
    @accepting.join(2)
  end

  # The held forwards end, unanswered.
  def release
    @mu.synchronize do
      @released = true
      @release_cv.broadcast
    end
  end

  def calls(path)
    @mu.synchronize { @seen.select { |call| path == call.path } }
  end

  def all
    @mu.synchronize { @seen.dup }
  end

  # The paths of the http events posted to /v1/events, in the order posted.
  def posted_paths
    calls('/v1/events').flat_map do |call|
      call.body.split("\n").reject(&:empty?).map { |line| JSON.parse(line) }
          .select { |event| 'http' == event['kind'] }.map { |event| event['http']['path'] }
    end
  end

  def was_cut(path)
    @mu.synchronize { @cut.include?(path) }
  end

  def cuts
    @mu.synchronize { @cut.dup }
  end

  def open_connections
    @mu.synchronize { @conns.length }
  end

  private

  def accept_all
    Thread.current.report_on_exception = false
    loop do
      conn = @server.accept
      stopped = @mu.synchronize do
        @conns[conn] = true
        @stopped
      end
      shut(conn) if stopped
      Thread.new(conn) { |one| serve(one) }
    end
  rescue IOError, SystemCallError
    nil
  end

  def serve(conn)
    Thread.current.report_on_exception = false
    buf = ''.b
    loop do
      req = read_http_request(conn, buf)
      break if req.nil? || !handle(conn, req)
    end
  rescue IOError, SystemCallError
    nil
  ensure
    @mu.synchronize { @conns.delete(conn) }
    begin
      conn.close
    rescue IOError
      nil
    end
  end

  # Whether the connection serves another request.
  def handle(conn, req)
    uri = URI.parse(req.target)
    path = uri.path
    body = req.body.dup.force_encoding(Encoding::UTF_8).scrub
    n = @mu.synchronize do
      @seen << Seen.new(req.method, path, req.pairs, body)
      @counts[path] += 1
    end
    ms = @delay.nil? ? 0 : @delay.call(path, body, n)
    return false if ms.positive? && !waited(ms)

    if '/v1/health' == path
      nonce = URI.decode_www_form(uri.query.to_s).to_h['nonce'].to_s
      extra = case @proof
              # What a server writing UTF-8 into a header sends.
              when 'latin1' then [['Station-Proof', ('é' * 64).b]]
              when 'wrong' then [['Station-Proof', hmac_hex('not-the-token', nonce)]]
              when 'none' then []
              else [['Station-Proof', hmac_hex(ATTACH_TOKEN, nonce)]]
              end
      return answer(conn, path, 200, { 'ok' => true, 'protocol' => 1 }, extra)
    end
    if 'Bearer ' + ATTACH_TOKEN != req.header('authorization') || '1' != req.header('station-protocol')
      return answer(conn, path, 401, wire_failure('station_token_allow', 'no'))
    end

    case path
    when '/v1/register'
      n = @mu.synchronize { @sessions += 1 }
      binding = @binding.nil? ? { 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300 } :
        @binding.call(n)
      answer(conn, path, 200, { 'session' => 's' + n.to_s, 'binding' => binding })
    when '/v1/events'
      answer(conn, path, 200, { 'accepted' => req.body.split("\n").reject(&:empty?).length })
    when '/v1/session'
      answer(conn, path, 200, { 'ok' => true, 'removed' => true })
    when '/v1/forward'
      forward(conn, req, path)
    when %r{\A/v1/policy/}
      policy_answer(conn, path, uri)
    else
      answer(conn, path, 404, wire_failure('station_no_route', path))
    end
  end

  def policy_answer(conn, path, uri)
    instance = path.delete_prefix('/v1/policy/').gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }
    version = JSON.parse(URI.decode_www_form(uri.query.to_s).to_h['version'].to_s)
    n = @mu.synchronize { @polls += 1 }
    got = @policy&.call(instance, version, n)
    if got.nil?
      gone(conn)
      @mu.synchronize { @cut << path }
      return false
    end
    if got['cut']
      shut(conn)
      return false
    end
    return answer(conn, path, got['status'], wire_failure('station_no_route', 'no')) if got.key?('status')

    answer(conn, path, 200, { 'ref' => instance, 'version' => got['version'], 'state' => 'approved' })
  end

  # Whether the wait ran its course: a stop cuts it short.
  def waited(ms)
    stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ms / 1000.0
    @mu.synchronize do
      until @stopped
        left = stop - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return true if left <= 0

        @stop_cv.wait(@mu, left)
      end
      false
    end
  end

  def answer(conn, path, status, value, extra = [])
    text = JSON.generate(value)
    text = @raw.call(path, text) unless @raw.nil?
    respond(conn, path, status, [%w[Content-Type application/json]] + extra, text)
  end

  def forward(conn, req, path)
    n = @mu.synchronize { @forwards += 1 }
    if @hold.include?(n)
      @mu.synchronize { @release_cv.wait(@mu, 30) unless @released }
      shut(conn)
      return false
    end
    env = begin
      JSON.parse(req.body)
    rescue JSON::ParserError
      {}
    end
    status = 200
    pairs = [%w[Station-Status 201], %w[Station-Up-Content-Type application/json],
             %w[Station-Up-X-Rep a], %w[Station-Up-X-Rep b]]
    body = JSON.generate({ 'echo' => env['url'] })
    status, pairs, body = @forward.call(env, req, n) unless @forward.nil?
    respond(conn, path, status, pairs, body)
  end

  def respond(conn, path, status, pairs, body)
    data = body.to_s.b
    head = ['HTTP/1.1 ' + status.to_s + ' ' + (Net::HTTP::STATUS_CODES[status] || 'Status')]
    pairs.each { |name, value| head << name.to_s.b + ': '.b + value.to_s.b }
    head << 'Content-Length: ' + data.bytesize.to_s
    head << 'Connection: close' if @closes
    conn.write((head.map(&:b).join("\r\n") + "\r\n\r\n").b)
    if @stall.include?(path)
      conn.write(data.byteslice(0, 4))
      gone(conn)
    elsif @trickle.include?(path)
      return !@closes if dribbled(conn, data)
    else
      conn.write(data)
      return !@closes
    end
    @mu.synchronize { @cut << path }
    false
  end

  # The client hangs up, or stop() does it for them.
  def gone(conn)
    loop { conn.readpartial(4096) }
  rescue EOFError, IOError, SystemCallError
    nil
  end

  # Whether every byte went before the client hung up.
  def dribbled(conn, data)
    data.each_byte do |byte|
      conn.write(byte.chr)
      next if IO.select([conn], nil, nil, 0.3).nil?
      return false if conn.read_nonblock(4096, exception: false).nil?
    end
    true
  rescue IOError, SystemCallError
    false
  end

  def shut(conn)
    conn.shutdown(Socket::SHUT_RDWR)
  rescue IOError, SystemCallError
    nil
  end
end

# --- the library side ---

def sdk_config(slug)
  {
    'main' => { 'name' => slug.capitalize, 'slug' => slug, 'version' => '0.0.1', 'target' => 'rb' },
    'feature' => {},
    'options' => { 'base' => 'http://api.test', 'auth' => { 'prefix' => 'Bearer' }, 'entity' => {} },
    'entity' => {},
  }
end

class AttachClient
  attr_accessor :mode, :features, :options

  def initialize(mode = 'live')
    @mode = mode
    @features = []
  end
end

class AttachUtility
  attr_accessor :fetcher

  def initialize(fetcher)
    @fetcher = fetcher
  end
end

class AttachCtx
  attr_accessor :client, :utility, :options, :config, :op, :result, :entity

  def initialize(client, utility, options, config)
    @client = client
    @utility = utility
    @options = options
    @config = config
  end
end

# An operation's context, as the pipeline hands it to a hook and to the
# transport.
class AttachOp
  attr_accessor :client, :point, :op, :entity, :result

  def initialize(client, point = nil)
    @client = client
    @point = point
  end
end

AttachOpName = Struct.new(:entity, :name)
AttachResult = Struct.new(:ok, :err)

# One SDK bound to the station as the carried adapter binds it, sending as
# the SDK's pipeline does: the placeholder in its auth header, as station's
# construction plants it.
class Harness
  attr_reader :client, :utility, :options, :ctx, :adapter

  def initialize(st, slug, fetcher)
    @client = AttachClient.new
    @utility = AttachUtility.new(fetcher)
    @options = { 'apikey' => VoxgigStation.placeholder_for(slug) }
    @ctx = AttachCtx.new(@client, @utility, @options, sdk_config(slug))
    @adapter = VoxgigStation.adapter_feature(st, nil)
    @client.features << @adapter
    @adapter.init(@ctx, { 'active' => true })
  end

  def op(point = nil)
    AttachOp.new(@client, point)
  end

  def start(opctx)
    @adapter.PrePoint(opctx)
  end

  def done(opctx, entity, name)
    opctx.op = AttachOpName.new(entity, name)
    opctx.result = AttachResult.new(true, nil)
    @adapter.PreDone(opctx)
  end

  def fetch(fullurl, fetchdef, opctx = nil)
    @utility.fetcher.call(opctx || op, fullurl, fetchdef)
  end

  def request(fullurl, extra = nil, opctx = nil)
    headers = { 'authorization' => 'Bearer ' + @options['apikey'] }
    fetchdef = { 'method' => 'GET' }
    (extra || {}).each do |key, value|
      if 'headers' == key
        headers.merge!(value)
      else
        fetchdef[key] = value
      end
    end
    fetchdef['headers'] = headers
    fetch(fullurl, fetchdef, opctx)
  end
end

# acme bound to the station; what goes around the proxy answers "direct".
def bound_acme(st)
  bound_named(st, 'acme')
end

def bound_named(st, slug)
  direct = []
  base = lambda do |_fctx, fullurl, fetchdef|
    direct << { 'url' => fullurl, 'def' => fetchdef }
    [{ 'status' => 200, 'statusText' => 'OK', 'headers' => {}, 'json' => -> {}, 'body' => 'direct' }, nil]
  end
  [Harness.new(st, slug, base), direct]
end

def body_text(res)
  body = res['body']
  return body if body.is_a?(String)
  raise 'body: ' + body.class.name unless body.respond_to?(:read)

  out = ''.b
  while (data = body.read(65_536))
    break if data.empty?

    out << data
  end
  body.close
  out.force_encoding(Encoding::UTF_8)
end

def warns(st)
  st.events.select { |e| 'station' == e['kind'] && e.dig('meta', 'warn').is_a?(String) }
    .map { |e| e['meta']['warn'] }
end

def warns_with(st, part)
  warns(st).count { |warn| warn.include?(part) }
end

def http_events(st)
  st.events.select { |e| 'http' == e['kind'] }
end

def env_of(call)
  JSON.parse(call.body)
end

def events_hold(st, text)
  JSON.generate(st.events).include?(text)
end

def carries_binding
  { 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300, 'carries' => %w[body url] }
end

def always(binding)
  ->(_n) { binding }
end

class AttachCase < Minitest::Test
  def teardown
    (@cleanups || []).reverse_each(&:call)
  end

  def cleanup(&blk)
    (@cleanups ||= []) << blk
  end

  def set_env(name, value)
    prior = ENV.fetch(name, nil)
    cleanup { ENV[name] = prior }
    ENV[name] = value
  end

  # A home of the test's own, holding the token when one is given, so no
  # proxy on this machine takes part.
  def with_token(token)
    home = Dir.mktmpdir('station-attach-')
    cleanup { FileUtils.rm_rf(home) }
    write_token(home, token) unless token.empty?
    set_env('HOME', home)
    set_env('VOXGIG_STATION_URL', '')
    home
  end

  def start_fake(**opts)
    fake = FakeProxy.new(**opts)
    cleanup { fake.stop }
    fake
  end

  def attach_station(proxy: nil, folder: nil, value: nil, sdk: nil)
    profile = { 'secrets' => { 'providers' => [
      { 'kind' => 'memory', 'values' => { 'ACME_APIKEY' => value || ATTACH_VALUE } },
    ] } }
    profile['sdk'] = sdk unless sdk.nil?
    opts = { 'config' => { 'station' => 1, 'profiles' => { 'default' => profile } } }
    opts['proxy'] = proxy unless proxy.nil?
    opts['folder'] = folder unless folder.nil?
    st = VoxgigStation::Station.new(opts)
    cleanup { st.close }
    st
  end

  def wait_until(what, ms)
    stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ms / 1000.0
    until yield
      flunk(what + ': not met in ' + ms.to_s + 'ms') if Process.clock_gettime(Process::CLOCK_MONOTONIC) > stop
      sleep(0.01)
    end
  end

  def attached(st)
    wait_until('attached', 3000) { 'attached' == st.status['mode'] }
  end

  def solo(st, ms = 3000)
    wait_until('solo', ms) { 'solo' == st.status['proxy']['state'] }
  end

  def a_session(st, what = 'a session')
    wait_until(what, 3000) { !st.status['proxy']['sessions'].empty? }
  end

  def must(h, fullurl, extra = nil, opctx = nil)
    res, err = h.request(fullurl, extra, opctx)
    flunk('send ' + fullurl + ': ' + err.inspect) unless err.nil?
    res
  end

  def code(h, fullurl, extra = nil)
    _res, err = h.request(fullurl, extra)
    flunk('send ' + fullurl + ': expected a station error, got ' + err.inspect) unless err.is_a?(VoxgigStation::StationError)
    err
  end
end
