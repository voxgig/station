# frozen_string_literal: true

# RUN: ruby test/attach_daemon_test.rb
#
# station-attach.md 8: the library against the real daemon from proxy/,
# built with `make -C proxy build`. It skips, naming why, when absent.
# python/tests/test_attach_daemon.py is the suite this one ports.

require 'net/http'

require_relative 'attachkit'

DAEMON_VALUE = 'sk_live_daemon_7'

def daemon_bin
  found = ENV.fetch('STATION_PROXY_BIN', '')
  '' == found ? File.expand_path(File.join(__dir__, '..', '..', 'proxy', 'voxgig-station')) : found
end

# The daemon's own API, as a client of it calls it.
class Wire
  attr_reader :url

  def initialize(url, token)
    @url = url
    @token = token
  end

  def call(method, path, body = nil)
    uri = URI.parse(@url)
    Net::HTTP.start(uri.hostname, uri.port, open_timeout: 10, read_timeout: 10) do |http|
      req = Net::HTTPGenericRequest.new(method, !body.nil?, true, path,
                                        { 'Authorization' => 'Bearer ' + @token, 'Station-Protocol' => '1' })
      unless body.nil?
        req.body = JSON.generate(body)
        req['Content-Type'] = 'application/json'
      end
      JSON.parse(http.request(req).body)
    end
  end
end

# An API on loopback that answers 200 with what `answer` gives for each
# request: [header pairs, text], and a length to declare in place of the
# text's, which sends the text and closes short of it.
class ApiServer
  attr_reader :url

  def initialize(answer)
    @answer = answer
    @server = TCPServer.new('127.0.0.1', 0)
    @url = 'http://127.0.0.1:' + @server.addr[1].to_s
    @accepting = Thread.new do
      Thread.current.report_on_exception = false
      loop { Thread.new(@server.accept) { |conn| serve(conn) } }
    rescue IOError, SystemCallError
      nil
    end
  end

  def stop
    @server.close
  rescue IOError
    nil
  end

  private

  def serve(conn)
    Thread.current.report_on_exception = false
    req = read_http_request(conn, ''.b)
    return if req.nil?

    pairs, text, declared = @answer.call(req, req.body)
    data = text.b
    head = ['HTTP/1.1 200 OK'] + pairs.map { |name, value| name + ': ' + value } +
           ['Content-Length: ' + (declared || data.bytesize).to_s, 'Connection: close']
    conn.write((head.join("\r\n") + "\r\n\r\n").b + data)
  rescue IOError, SystemCallError
    nil
  ensure
    conn.close
  end
end

class AttachDaemonTest < AttachCase
  def setup
    @bin = daemon_bin
    skip('no daemon at ' + @bin + ' (make -C proxy build)') unless File.file?(@bin)
  end

  def holds_none(what, value)
    refute_includes JSON.generate(value), DAEMON_VALUE, what + ' holds the value'
  end

  def home
    home = Dir.mktmpdir('station-daemon-')
    cleanup { FileUtils.rm_rf(home) }
    home
  end

  def spawn(args, home, out = File::NULL)
    pid = Process.spawn({ 'HOME' => home }, @bin, *args, in: File::NULL, out: out, err: File::NULL)
    cleanup do
      Process.kill('KILL', pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end
    pid
  end

  # A daemon whose config declares `sdk`, in front of an API that answers
  # with `answer`.
  def with_daemon(sdk, answer)
    home = home()
    config = File.join(home, 'station.json')
    File.write(config, JSON.generate({ 'station' => 1, 'profiles' => { 'default' => { 'sdk' => sdk } } }))

    api = ApiServer.new(answer)
    cleanup { api.stop }

    free = TCPServer.new('127.0.0.1', 0)
    port = free.addr[1]
    free.close
    addr = '127.0.0.1:' + port.to_s
    spawn(['run', '--listen', addr, '--config', config], home)

    token_file = File.join(home, '.voxgig', 'station', 'token')
    wait_until('the daemon', 10_000) do
      File.file?(token_file) && begin
        Net::HTTP.start('127.0.0.1', port, open_timeout: 1, read_timeout: 1) do |http|
          '200' == http.get('/v1/health').code
        end
      rescue StandardError
        false
      end
    end
    wire = Wire.new('http://' + addr, File.read(token_file).strip)

    set_env('HOME', home)
    set_env('VOXGIG_STATION_URL', '')
    set_env('ACME_APIKEY', DAEMON_VALUE)
    ['http://' + addr, api.url, wire]
  end

  # The daemon in testkit mode: its clock moves only when told, and the
  # transcript answers for the API, so nothing reaches a network.
  def with_testkit(config, transcript)
    home = home()
    config_file = File.join(home, 'station.json')
    transcript_file = File.join(home, 'transcript.json')
    File.write(config_file, JSON.generate(config))
    File.write(transcript_file, JSON.generate(transcript))
    out, into = IO.pipe
    cleanup { out.close }
    spawn(['testkit', '--config', config_file, '--transcript', transcript_file, '--session-ttl', '1h'],
          home, into)
    into.close

    lines = Queue.new
    Thread.new do
      lines << out.gets
      out.each_line { nil }
    rescue IOError
      nil
    end
    line = lines.pop(timeout: 10)
    flunk('testkit printed nothing in 10s') if line.nil?
    announced = JSON.parse(line)

    set_env('HOME', home)
    set_env('VOXGIG_STATION_URL', '')
    Wire.new(announced['url'], File.read(announced['tokenFile']).strip)
  end

  def daemon_station(proxy, config = nil)
    st = VoxgigStation::Station.new('proxy' => proxy, 'config' => config)
    cleanup { st.close }
    wait_until('attached', 5000) { 'attached' == st.status['mode'] }
    st
  end

  def bound_to_daemon(st)
    Harness.new(st, 'acme', ->(_fctx, fullurl, _fetchdef) { flunk('nothing may go direct: ' + fullurl) })
  end

  def session_ids(wire)
    (wire.call('GET', '/v1/status')['sessions'] || []).map { |one| one['session'] }
  end

  # The API echoes the credential back: design 15's capture case.
  def test_forwards_captures_without_the_credential_and_ends_the_session
    answer = lambda do |req, _raw|
      [[%w[Content-Type text/plain], %w[X-Rep a], %w[X-Rep b]], 'you sent ' + req.header('Authorization').to_s]
    end
    url, api, wire = with_daemon({ 'acme' => { 'capture' => 'full' } }, answer)
    st = daemon_station(url)
    h = bound_to_daemon(st)

    opctx = h.op
    h.start(opctx)
    res = must(h, api + '/echo', nil, opctx)
    assert_equal 200, res['status']
    assert_equal 'a, b', res['headers']['x-rep']
    assert_equal 'you sent Bearer ' + DAEMON_VALUE, body_text(res), 'the API got the real value'

    captures = wire.call('GET', '/v1/traffic?plugin=acme')['captures']
    assert_equal 1, captures.length
    capture = captures[0]
    corr = http_events(st)[0]['corr']
    refute_nil corr
    assert_equal corr, capture['corr']
    assert_equal 200, capture['status']
    assert_equal 'full', capture['depth'], 'Station-Redact let the daemon keep the bodies'
    holds_none('the capture', capture)

    assert_includes JSON.generate(wire.call('GET', '/v1/status')), 'acme', "the session is live in the daemon's status"
    st.close
    refute_includes JSON.generate(wire.call('GET', '/v1/status')['sessions']), 'acme', 'close ended the session'
  end

  def test_places_a_credential_in_the_query_and_carries_bytes_capturing_neither
    got = []
    answer = lambda do |req, raw|
      got << raw
      [[%w[Content-Type text/plain]], 'you sent ' + req.target]
    end
    url, api, wire = with_daemon({ 'acme' => { 'capture' => 'full' } }, answer)
    st = daemon_station(url)
    h = bound_to_daemon(st)

    target = api + '/up?key=' + URI.encode_www_form_component(h.options['apikey'])
    sent = "\x00\xff\xfe\x01".b
    res = must(h, target, { 'method' => 'PUT', 'body' => sent,
                            'headers' => { 'content-type' => 'application/octet-stream' } })
    assert_equal 200, res['status']
    assert_equal 'you sent /up?key=' + DAEMON_VALUE, body_text(res), 'the API got the value in its query'
    assert_equal [sent], got, 'and the bytes as the SDK sent them'

    capture = wire.call('GET', '/v1/traffic?plugin=acme')['captures'][0]
    assert_equal target, capture['reqUrl'], 'the capture keeps the placeholder'
    assert_equal true, capture['reqBinary']
    assert_equal 4, capture['reqBodyBytes']
    assert_equal false, capture['replayable']
    refute capture.key?('reqBody'), 'bytes are recorded by their size alone'
    assert_equal 'you sent /up?key=[redacted]', capture['resBody']
    holds_none('the capture', capture)
  end

  def test_fails_the_read_of_a_body_the_api_cuts_short_and_stays_attached
    answer = lambda do |req, _raw|
      case req.target
      when '/short' then [[], '{"partial":"seven', 100]
      when '/gzip' then [[%w[Content-Encoding gzip]], 'this is not gzip']
      else [[], 'whole']
      end
    end
    url, api, wire = with_daemon({ 'acme' => {} }, answer)
    st = daemon_station(url)
    h = bound_to_daemon(st)
    %w[/short /gzip].each do |path|
      res, err = h.request(api + path)
      refute_nil err, 'the read of ' + path + ' through the proxy fails too, not ' + res.inspect
    end
    assert_equal 'attached', st.status['mode'], 'a body that failed is not a lost proxy'
    assert_equal 'whole', body_text(must(h, api + '/whole'))
    reasons = wire.call('GET', '/v1/traffic?plugin=acme')['captures'].map { |c| c['reason'].to_s }
    assert_equal 2, reasons.count { |r| r.include?('upstream body failed') }, 'the daemon recorded both failures: ' + reasons.inspect
  end

  def test_renews_a_grant_the_testkit_clock_expires_and_sends_once_more
    exchanges = %w[first second].map do |name|
      {
        'name' => name,
        'request' => { 'method' => 'GET', 'url' => 'https://api.acme.test/item',
                       'headers' => { 'authorization' => 'Bearer ' + DAEMON_VALUE } },
        'response' => { 'headers' => { 'content-type' => 'text/plain' }, 'body' => name },
      }
    end
    wire = with_testkit({ 'station' => 1, 'profiles' => { 'default' => {
                          'secrets' => { 'providers' => [
                            { 'kind' => 'memory', 'values' => { 'ACME_APIKEY' => DAEMON_VALUE } },
                          ] },
                          'sdk' => { 'acme' => { 'resolve' => 'proxy', 'capture' => 'full',
                                                 'policy' => { 'hosts' => ['api.acme.test'] } } },
                        } } }, { 'transcript' => 1, 'exchanges' => exchanges })

    wire.call('POST', '/v1/approve/acme')
    st = daemon_station(wire.url, { 'station' => 1, 'profiles' => { 'default' => {
                          'sdk' => { 'acme' => { 'resolve' => 'proxy' } },
                        } } })
    h = bound_to_daemon(st)
    refute_includes h.options['apikey'], DAEMON_VALUE, 'the application never holds the value'

    assert_equal 'first', body_text(must(h, 'https://api.acme.test/item'))
    before = session_ids(wire)

    clock = wire.call('POST', '/v1/testkit/clock', { 'advance' => '16m' })['clock']
    assert_equal '2026-01-01T00:16:00Z', clock
    assert_equal 'second', body_text(must(h, 'https://api.acme.test/item')),
                 'the daemon refused the expired grant, and the library renewed it and sent once more'

    assert session_ids(wire).any? { |one| !before.include?(one) }, 'renewal registered a new session'
    kit = wire.call('GET', '/v1/testkit')
    assert_equal [true, true], kit['exchanges'].map { |one| one['used'] }
    assert_equal 0, kit['unmatched'], 'every request the daemon sent was one the transcript expected'
    traffic = wire.call('GET', '/v1/traffic?plugin=acme')
    assert_equal 2, traffic['captures'].length
    holds_none('the traffic', traffic)
  end

  def test_an_approval_and_a_revocation_reach_a_running_station_through_its_policy_poll
    wire = with_testkit({ 'station' => 1, 'profiles' => { 'default' => {
                          'secrets' => { 'providers' => [
                            { 'kind' => 'memory', 'values' => { 'ACME_APIKEY' => DAEMON_VALUE } },
                          ] },
                          'sdk' => { 'acme' => { 'resolve' => 'proxy', 'capture' => 'full',
                                                 'policy' => { 'hosts' => ['api.acme.test'] } } },
                        } } }, { 'transcript' => 1, 'exchanges' => [{
                          'name' => 'item',
                          'request' => { 'method' => 'GET', 'url' => 'https://api.acme.test/item',
                                         'headers' => { 'authorization' => 'Bearer ' + DAEMON_VALUE } },
                          'response' => { 'headers' => { 'content-type' => 'text/plain' }, 'body' => 'item' },
                        }] })
    st = daemon_station(wire.url, { 'station' => 1, 'profiles' => { 'default' => {
                          'sdk' => { 'acme' => { 'resolve' => 'proxy' } },
                        } } })
    h = bound_to_daemon(st)
    state = -> { st.status['proxy']['sessions'].map { |s| s['state'] }.join(',') }
    wait_until('pending', 5000) { 'pending' == state.call }
    pending = session_ids(wire)

    wire.call('POST', '/v1/approve/acme')
    wait_until('approved', 5000) { 'approved' == state.call }
    wait_until('the session the pending policy bound is ended', 5000) { 1 == session_ids(wire).length }
    approved = session_ids(wire)
    refute_includes pending, approved[0], 'the approval registered the instance again, before any call'

    assert_equal 'item', body_text(must(h, 'https://api.acme.test/item'))
    assert_equal approved, session_ids(wire), 'the call went with the grant that registration brought'

    wire.call('DELETE', '/v1/grants/acme')
    wait_until('registered again', 5000) do
      now = session_ids(wire)
      1 == now.length && !approved.include?(now[0])
    end
    assert_equal 'approved', state.call,
                 'a revocation ends the grant, and the instance registers again under its approval'
  end
end
