# frozen_string_literal: true

# RUN: ruby test/attach_test.rb
#
# station-attach.md 8: the library against a fake proxy that speaks the
# wire. python/tests/test_attach.py is the suite this one ports.

require 'stringio'

require_relative 'attachkit'

# A generated rb SDK in miniature, its own client: features from `extend`,
# inited with the station entry of the feature list the station composed.
class AcmeSDK < AttachClient
  CONFIG = sdk_config('acme')

  attr_reader :utility

  def initialize(options)
    super()
    @options = options.dup
    @utility = AttachUtility.new(lambda do |_fctx, _fullurl, _fetchdef|
      [{ 'status' => 200, 'headers' => {}, 'body' => 'direct' }, nil]
    end)
    ctx = AttachCtx.new(self, @utility, @options, CONFIG)
    list = @options['feature'].is_a?(Array) ? @options['feature'] : []
    fopts = list.find { |f| f.is_a?(Hash) && 'station' == f['name'] } || {}
    (@options['extend'] || []).each do |f|
      @features << f
      f.init(ctx, fopts)
    end
  end
end

# A deadline whose time left follows a script, holding its last entry.
class ScriptedDeadline < VoxgigStation::ProxyLink::Deadline
  def initialize(script)
    @script = script
    super(1000, nil)
  end

  def left
    1 < @script.length ? @script.shift : @script.first
  end
end

class AttachTest < AttachCase
  def test_carries_the_operation_as_an_envelope
    home = with_token(ATTACH_TOKEN)
    app = File.join(home, 'app')
    FileUtils.mkdir_p(app)
    File.write(File.join(app, 'attach-app.gemspec'),
               "Gem::Specification.new do |spec|\n  spec.name = \"attach-app\"\nend\n")
    fake = start_fake
    st = attach_station(proxy: fake.url, folder: app)
    attached(st)
    h, direct = bound_acme(st)

    opctx = h.op
    h.start(opctx)
    res = must(h, 'http://api.test/notes?q=1', nil, opctx)
    assert_equal 201, res['status']
    assert_equal 'a, b', res['headers']['x-rep']
    assert_equal 'application/json', res['headers']['content-type']
    assert_equal '{"echo":"http://api.test/notes?q=1"}', body_text(res)
    assert_equal({ 'echo' => 'http://api.test/notes?q=1' }, res['json'].call)
    assert_equal 0, direct.length, 'nothing goes direct'
    h.done(opctx, 'note', 'list')

    reg = JSON.parse(fake.calls('/v1/register')[0].body)
    assert_equal 'acme', reg['instance']
    assert_equal 'ruby', reg['process']['lang']
    assert_equal Process.pid, reg['process']['pid']
    assert_equal 'attach-app', reg['process']['app']
    assert_equal 'acme', reg['descriptor']['slug']

    fwd = fake.calls('/v1/forward')[0]
    https = http_events(st)
    assert_equal [201], https.map { |e| e['http']['status'] }
    assert_equal 's1', fwd.get('Station-Session')
    assert_equal 'acme', fwd.get('Station-Plugin')
    refute_nil https[0]['corr']
    assert_equal https[0]['corr'], fwd.get('Station-Corr')
    assert_equal 'authorization', fwd.get('Station-Redact')
    assert_equal [], fwd.values('Station-Grant')
    assert_equal({
                   'url' => 'http://api.test/notes?q=1', 'method' => 'GET',
                   'headers' => { 'authorization' => 'Bearer ' + ATTACH_VALUE }, 'body' => '',
                 }, env_of(fwd))
    fake.all.each do |call|
      assert_equal [], call.values('User-Agent'), 'the wire carries no agent of its own: ' + call.path
    end
    refute events_hold(st, ATTACH_VALUE), 'no event carries the value'

    st.close
    ended = fake.calls('/v1/session')
    assert_equal 1, ended.length
    assert_equal 'DELETE', ended[0].method
    assert_equal 's1', ended[0].get('Station-Session')
    reached = fake.calls('/v1/events').any? do |call|
      call.body.split("\n").any? do |line|
        ev = JSON.parse(line)
        'http' == ev['kind'] && 'acme' == ev['plugin']
      rescue JSON::ParserError
        false
      end
    end
    assert reached, 'the events reached the proxy'
    fake.all.each do |call|
      next if '/v1/forward' == call.path

      refute_includes call.body, ATTACH_VALUE,
                      'only the envelope carries the value, and Station-Redact names it: ' + call.path
    end
    refute(fake.all.any? { |call| call.path.start_with?('/v1/policy/') },
           'a binding without a version starts no poll')
  end

  def test_without_a_token_is_solo_at_once
    with_token('')
    st = attach_station
    assert_equal ['proxy absent (not found); running solo'], warns(st)
    assert_equal 'solo', st.status['mode']
    assert_equal 'solo', st.status['proxy']['state']
  end

  def cannot_prove(proof)
    with_token(ATTACH_TOKEN)
    fake = start_fake(proof: proof)
    st = attach_station(proxy: fake.url)
    solo(st)
    assert_equal ['proxy absent (proof-of-token failed); running solo'], warns(st)
    h, direct = bound_acme(st)
    assert_equal 'direct', body_text(must(h, 'http://api.test/x'))
    assert_equal 1, direct.length
    assert_equal 'Bearer ' + ATTACH_VALUE, direct[0]['def']['headers']['authorization']
    fake.all.each do |call|
      assert_equal '/v1/health', call.path, 'nothing but the probe reaches it'
    end
  end

  def test_a_proxy_whose_proof_is_wrong_reads_as_absence
    cannot_prove('wrong')
  end

  def test_a_proxy_with_no_proof_reads_as_absence
    cannot_prove('none')
  end

  def test_a_proxy_whose_proof_is_not_ascii_reads_as_absence
    cannot_prove('latin1')
  end

  def test_require_fails_each_operation_naming_the_cause
    with_token(ATTACH_TOKEN)
    fake = start_fake
    fake.stop
    set_env('VOXGIG_STATION_URL', fake.url)
    st = attach_station(proxy: 'require')
    h, direct = bound_acme(st)
    err = code(h, 'http://api.test/x')
    assert_equal 'station_no_proxy', err.code
    assert_includes err.message, '(not found)'
    assert_equal 0, direct.length, 'no request leaves the process unproxied'
  end

  def test_require_waits_for_the_probe_then_sends_through_the_proxy
    with_token(ATTACH_TOKEN)
    fake = start_fake
    set_env('VOXGIG_STATION_URL', fake.url)
    st = attach_station(proxy: 'require')
    h, direct = bound_acme(st)
    assert_equal 201, must(h, 'http://api.test/x')['status']
    assert_equal 0, direct.length
  end

  def test_r2_never_resolves_in_process
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300,
                                        'grant' => 'g1', 'grantTtlSeconds' => 900 }))
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, = bound_acme(st)
    assert_equal 201, must(h, 'http://api.test/x')['status']
    fwd = fake.calls('/v1/forward')[0]
    assert_equal 'g1', fwd.get('Station-Grant')
    assert_equal [], fwd.values('Station-Redact')
    assert_equal 'Bearer [station:acme]', env_of(fwd)['headers']['authorization']
    assert_equal 'R2', st.plugins[0]['rung']
  end

  def test_r2_without_a_proxy_fails_closed
    with_token('')
    st = attach_station(sdk: VIA_PROXY)
    h, direct = bound_acme(st)
    err = code(h, 'http://api.test/x')
    assert_equal 'station_no_proxy', err.code
    assert_includes err.message, 'resolve: proxy'
    assert_equal 0, direct.length, 'never falls back to the chain'
  end

  def test_r2_pending_approval_fails_closed_naming_the_approval
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'pending', 'resolve' => 'library', 'ttlSeconds' => 300 }))
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, = bound_acme(st)
    err = code(h, 'http://api.test/x')
    assert_equal 'station_no_proxy', err.code
    assert_includes err.message, 'voxgig-station approve acme'
    assert_equal 0, fake.calls('/v1/forward').length, 'nothing is forwarded'
  end

  def test_the_proxys_refusals_map_onto_the_catalog
    with_token(ATTACH_TOKEN)
    answers = {
      'host' => [403, [], '{"error":{"code":"station_host_allow","message":"egress denied"}}'],
      'invalid' => [400, [], '{"error":{"code":"station_forward_invalid","message":"bad envelope"}}'],
      'upstream' => [502, [], '{"error":{"code":"station_upstream","message":"upstream request failed: refused"}}'],
    }
    state = { 'next' => 'host' }
    fake = start_fake(forward: ->(_env, _req, _n) { answers[state['next']] })
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)

    host = code(h, 'http://api.test/x')
    assert_equal 'station_host_allow', host.code
    assert_equal 'station_host_allow: egress denied', host.message

    state['next'] = 'invalid'
    assert_equal 'station_protocol', code(h, 'http://api.test/x').code

    state['next'] = 'upstream'
    _res, err = h.request('http://api.test/x')
    refute_nil err
    refute_kind_of VoxgigStation::StationError, err
    assert_includes err.message, 'upstream request failed'
    assert_equal 'attached', st.status['mode'], 'a refusal is not a lost proxy'
  end

  def test_an_expired_grant_re_registers_once
    with_token(ATTACH_TOKEN)
    forward = lambda do |_env, _req, n|
      next [403, [], '{"error":{"code":"station_grant_expired","message":"expired"}}'] if 1 == n

      [200, [%w[Station-Status 200]], 'ok']
    end
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300,
                                        'grant' => 'g', 'grantTtlSeconds' => 900, 'version' => 1 }),
                      forward: forward, policy: ->(_instance, _version, _n) {})
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, = bound_acme(st)
    wait_until('a poll', 3000) { 1 == fake.calls('/v1/policy/acme').length }
    assert_equal 'ok', body_text(must(h, 'http://api.test/x'))
    assert_equal %w[s1 s2], fake.calls('/v1/forward').map { |c| c.get('Station-Session') }
    wait_until('the old session is ended', 3000) { ended(fake, 's1') }
    wait_until('and its poll, while the new one holds', 3000) do
      2 == fake.calls('/v1/policy/acme').length && 1 == fake.cuts.length
    end
    assert_equal ['/v1/policy/acme'], fake.cuts
  end

  def test_a_grant_two_thirds_through_its_life_is_renewed_before_the_next_forward
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: lambda do |n|
      { 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300,
        'grant' => 'g' + n.to_s, 'grantTtlSeconds' => 1.5 }
    end)
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, = bound_acme(st)
    must(h, 'http://api.test/x')
    sleep(1.1)
    must(h, 'http://api.test/y')
    sent = fake.calls('/v1/forward').map { |c| [c.get('Station-Session'), c.get('Station-Grant')] }
    assert_equal [%w[s1 g1], %w[s2 g2]], sent
    assert_equal 2, fake.calls('/v1/register').length
  end

  def test_a_lost_proxy_degrades_r1_to_direct
    with_token(ATTACH_TOKEN)
    fake = start_fake(closes: true)
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    a_session(st)
    fake.stop

    assert_equal 'direct', body_text(must(h, 'http://api.test/x'))
    assert_equal 1, direct.length
    assert_equal 'solo', st.status['mode']
    assert warns(st).any? { |w| w.start_with?('proxy absent (lost: ECONNREFUSED)') }, warns(st).inspect
  end

  def test_a_credential_in_the_url_goes_directly_with_one_warning
    with_token(ATTACH_TOKEN)
    fake = start_fake
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    fullurl = 'http://api.test/x?key=' + URI.encode_www_form_component(h.options['apikey'])
    must(h, fullurl)
    must(h, fullurl)
    assert_equal 2, direct.length
    assert_equal 0, fake.calls('/v1/forward').length, 'the proxy never sees it'
    assert_equal 1, warns_with(st, 'goes in the URL'), warns(st).inspect
  end

  def test_an_r2_placeholder_in_the_url_fails_closed
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300,
                                        'grant' => 'g1', 'grantTtlSeconds' => 900 }))
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, direct = bound_acme(st)
    err = code(h, 'http://api.test/x?key=' + URI.encode_www_form_component(h.options['apikey']))
    assert_equal 'station_no_proxy', err.code
    assert_includes err.message, 'goes in the URL'
    assert_equal 0, direct.length
    assert_equal 0, fake.calls('/v1/forward').length, 'nothing is sent'
  end

  def test_a_credential_in_the_url_rides_as_station_credential
    with_token(ATTACH_TOKEN)
    value = 'sk live/1&é'
    fake = start_fake(binding: always(carries_binding))
    st = attach_station(proxy: fake.url, value: value)
    attached(st)
    h, direct = bound_acme(st)
    fullurl = 'http://api.test/x?key=' + URI.encode_www_form_component(h.options['apikey']) + '&q=1'
    assert_equal 201, must(h, fullurl)['status']
    assert_equal 0, direct.length
    fwd = fake.calls('/v1/forward')[0]
    assert_equal 'sk%20live%2F1%26%C3%A9', fwd.get('Station-Credential')
    assert_equal 'authorization', fwd.get('Station-Redact')
    env = env_of(fwd)
    assert_equal fullurl, env['url']
    assert_equal 'Bearer ' + value, env['headers']['authorization']
    assert_equal 0, warns_with(st, 'goes in the URL')
    refute events_hold(st, 'sk%20live'), 'no event carries the value'
  end

  def test_an_r2_placeholder_in_the_url_goes_to_a_proxy_that_carries_url
    with_token(ATTACH_TOKEN)
    binding = carries_binding.merge('resolve' => 'proxy', 'grant' => 'g1', 'grantTtlSeconds' => 900)
    fake = start_fake(binding: always(binding))
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, direct = bound_acme(st)
    fullurl = 'http://api.test/x?key=' + URI.encode_www_form_component(h.options['apikey'])
    assert_equal 201, must(h, fullurl)['status']
    assert_equal 0, direct.length
    fwd = fake.calls('/v1/forward')[0]
    assert_equal 'g1', fwd.get('Station-Grant')
    assert_equal [], fwd.values('Station-Credential'), 'the library holds no value to send'
    assert_equal fullurl, env_of(fwd)['url']
  end

  def test_bytes_go_as_base64_to_a_proxy_that_carries_body
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always(carries_binding))
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)

    sent = lambda do |extra|
      before = fake.calls('/v1/forward').length
      extra['method'] = 'PUT'
      assert_equal 201, must(h, 'http://api.test/up', extra)['status']
      env_of(fake.calls('/v1/forward')[before])
    end

    raw = sent.call({ 'body' => "\x00\x01\xfe\xff".b,
                      'headers' => { 'content-type' => 'application/octet-stream' } })
    assert_equal({ 'base64' => 'AAH+/w==' }, raw['body'])
    assert_equal 'application/octet-stream', raw['headers']['content-type']
    assert_equal '{"a":1}', sent.call({ 'body' => '{"a":1}'.b })['body'], 'bytes that are UTF-8 stay text'
    assert_equal 0, direct.length, 'nothing goes direct'
  end

  def test_bytes_go_directly_past_a_proxy_that_does_not_carry_body
    with_token(ATTACH_TOKEN)
    fake = start_fake
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    body = "\xff\xfe".b
    must(h, 'http://api.test/up', { 'method' => 'PUT', 'body' => body })
    must(h, 'http://api.test/up', { 'method' => 'PUT', 'body' => body })
    assert_equal 2, direct.length
    assert_equal 0, fake.calls('/v1/forward').length, 'the proxy never sees it'
    assert_same body, direct[0]['def']['body'], "the SDK's body goes as it was"
    assert_equal 1, warns_with(st, 'is not text'), warns(st).inspect
  end

  def test_a_stream_is_carried_by_no_proxy
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always(carries_binding))
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    body = StringIO.new("\x01".b)
    must(h, 'http://api.test/up', { 'method' => 'PUT', 'body' => body })
    assert_equal 1, direct.length
    assert_equal 0, fake.calls('/v1/forward').length
    assert_equal 0, body.pos, 'the stream goes unread'
    assert_equal 1, warns_with(st, 'neither text nor bytes'), warns(st).inspect
  end

  def test_what_a_forward_carries_follows_the_renewed_binding
    with_token(ATTACH_TOKEN)
    fake = start_fake(
      binding: ->(n) { 1 == n ? carries_binding : { 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300 } },
      forward: ->(_env, _req, _n) { [404, [], '{"error":{"code":"station_no_session","message":"gone"}}'] }
    )
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    a_session(st)
    res = must(h, 'http://api.test/x?key=' + URI.encode_www_form_component(h.options['apikey']))
    assert_equal 'direct', body_text(res)
    assert_equal 1, fake.calls('/v1/forward').length,
                 'the renewed proxy does not carry url, so the second attempt never reaches it'
    assert_equal ['http://api.test/x?key=' + ATTACH_VALUE], direct.map { |d| d['url'] }
    assert_equal 1, warns_with(st, 'goes in the URL'), warns(st).inspect
  end

  # The fake sends bytes after the 204 all the same.
  def test_a_status_with_no_body_gets_an_empty_one
    with_token(ATTACH_TOKEN)
    fake = start_fake(forward: ->(_env, _req, _n) { [200, [%w[Station-Status 204]], 'stray'] })
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)
    res = must(h, 'http://api.test/x', { 'method' => 'DELETE' })
    assert_equal 204, res['status']
    assert_nil res['body'], 'Net::HTTP reads no body for a 204'
    assert_nil res['json'].call
    assert_equal [0], http_events(st).map { |e| e['http']['bytes'] }
  end

  def test_a_raw_success_with_no_body_reaches_the_sdk_as_its_fetcher_gives_one
    _fake, st, h, direct, opctx = raw_operation(forward: lambda do |env, _req, _n|
      [200, [['Station-Status', env['url'].split('/').last]], '']
    end)
    [204, 205, 304].each do |status|
      res = must(h, 'http://api.test/raw/' + status.to_s, nil, opctx)
      assert_equal status, res['status']
      assert_nil res['body'], 'read whole, as the fetcher reads every body'
      assert_nil res['json'].call
    end
    assert_equal [[204, 0], [205, 0], [304, 0]],
                 http_events(st).map { |e| [e['http']['status'], e['http']['bytes']] }
    assert_equal 0, direct.length
  end

  def test_a_raw_answer_streams_under_400_and_is_read_whole_from_it
    _fake, _st, h, direct, opctx = raw_operation(forward: lambda do |env, _req, _n|
      status = env['url'].split('/').last
      [200, [['Station-Status', status], %w[Station-Up-Content-Type application/json]], '{"status":' + status + '}']
    end)
    moved = must(h, 'http://api.test/raw/302', nil, opctx)
    refute moved.key?('json')
    refute_kind_of String, moved['body']
    assert_equal '{"status":302}', body_text(moved)
    refused = must(h, 'http://api.test/raw/400', nil, opctx)
    assert_equal '{"status":400}', refused['body']
    assert_equal({ 'status' => 400 }, refused['json'].call)
    assert_equal 0, direct.length
  end

  def raw_operation(**opts)
    with_token(ATTACH_TOKEN)
    fake = start_fake(**opts)
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    opctx = h.op({ 'response' => { 'kind' => 'raw' } })
    h.start(opctx)
    [fake, st, h, direct, opctx]
  end

  def exchange_of(body)
    body.instance_variable_get(:@source).instance_variable_get(:@io).instance_variable_get(:@source)
  end

  def test_a_raw_answer_reaches_the_sdk_as_a_stream_it_reads_in_parts
    fake, st, h, direct, opctx = raw_operation
    res = must(h, 'http://api.test/x', nil, opctx)
    assert_equal 201, res['status']
    refute res.key?('json')
    assert_operator 1, :<=, fake.open_connections, 'the relayed answer holds its connection'
    body = res['body']
    out = body.read(4)
    assert_equal '{"ec', out
    assert_equal [], http_events(st), 'counted as the SDK reads it'
    while (data = body.read(5))
      out += data
    end
    assert_equal '{"echo":"http://api.test/x"}', out
    assert_equal [out.bytesize], http_events(st).map { |e| e['http']['bytes'] }
    assert_equal '', body.read
    wait_until('the relayed connection closed', 3000) { 0 == fake.open_connections }
    h.done(opctx, 'note', 'load')
    assert_equal 1, http_events(st).length
    assert_equal 0, direct.length
  end

  def test_a_whole_read_of_a_raw_answer_ends_its_connection
    fake, st, h, direct, opctx = raw_operation
    res = must(h, 'http://api.test/y', nil, opctx)
    data = res['body'].read
    assert_equal '{"echo":"http://api.test/y"}', data
    assert_equal [data.bytesize], http_events(st).map { |e| e['http']['bytes'] }
    wait_until('the relayed connection closed', 3000) { 0 == fake.open_connections }
    assert_equal 0, direct.length
  end

  def test_a_raw_answer_is_counted_however_the_sdk_reads_it
    lines = "one\ntwo\nthree\nfour\nfive\nsix\n"
    fake, st, h, direct, opctx = raw_operation(forward: ->(_env, _req, _n) { [200, [%w[Station-Status 200]], lines] })
    body = must(h, 'http://api.test/x', nil, opctx)['body']
    got = body.gets
    got += body.readpartial(4)
    got += body.read(3)
    got += body.getbyte.chr
    got += body.readline
    assert_equal [], http_events(st), 'not before the end'
    body.read_body { |piece| got += piece }
    assert_equal lines, got
    assert_equal [lines.bytesize], http_events(st).map { |e| e['http']['bytes'] }
    assert_nil body.gets, 'the end stays the end'
    wait_until('the relayed connection closed', 3000) { 0 == fake.open_connections }
    assert_equal 0, direct.length
  end

  def test_a_raw_answer_read_by_line_is_counted_at_its_end
    lines = "one\ntwo\nthree\n"
    _fake, st, h, _direct, opctx = raw_operation(forward: ->(_env, _req, _n) { [200, [%w[Station-Status 200]], lines] })
    body = must(h, 'http://api.test/x', nil, opctx)['body']
    got = []
    body.each { |line| got << line }
    assert_equal %W[one\n two\n three\n], got
    assert_equal [lines.bytesize], http_events(st).map { |e| e['http']['bytes'] }
  end

  def test_a_raw_answer_that_ends_its_connection_ends_it_when_closed_part_read
    fake, st, h, _direct, opctx = raw_operation(stall: ['/v1/forward'], closes: true)
    body = must(h, 'http://api.test/x', nil, opctx)['body']
    assert_equal '{"ec', body.read(4)
    body.close
    wait_until('the relayed connection cut', 3000) { fake.was_cut('/v1/forward') }
    assert_equal [4], http_events(st).map { |e| e['http']['bytes'] }
    ex = exchange_of(body)
    assert_kind_of VoxgigStation::ProxyLink::Exchange, ex
    assert ex.instance_variable_get(:@tcp).closed?, 'the socket the answer took is closed, not left to the collector'
    assert_raises(IOError) { body.read(1) }
  end

  def test_closing_a_raw_answer_ends_a_read_waiting_on_it
    fake, _st, h, _direct, opctx = raw_operation(stall: ['/v1/forward'])
    body = must(h, 'http://api.test/x', nil, opctx)['body']
    assert_equal '{"ec', body.read(4)
    reader = Thread.new do
      body.read(10)
    rescue IOError => e
      e
    end
    sleep(0.2)
    closer = Thread.new { body.close }
    closer.join(3)
    reader.join(3)
    refute closer.alive?, 'the close returns'
    refute reader.alive?, 'the read ends'
    assert_kind_of IOError, reader.value
    wait_until('the relayed connection cut', 3000) { fake.was_cut('/v1/forward') }
  end

  def test_warm_never_resolves_an_r2_secret_in_process
    with_token('')
    st = attach_station(sdk: { 'acme' => { 'resolve' => 'proxy' }, 'acme$later' => { 'resolve' => 'proxy' } })
    bound_acme(st)
    assert_equal({ 'warmed' => [], 'missed' => %w[acme acme$later] }, st.warm(%w[acme acme$later]),
                 'the memory store holds ACME_APIKEY, so a local resolution would have warmed it')
  end

  def test_an_auto_station_reattaches_once_the_proxy_is_back
    with_token(ATTACH_TOKEN)
    fake = start_fake(closes: true)
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    a_session(st)
    fake.stop
    must(h, 'http://api.test/x')
    assert_equal 'solo', st.status['mode']

    back = start_fake(port: fake.port)
    sleep(1.1)
    must(h, 'http://api.test/x')
    attached(st)
    a_session(st, 'a session again')
    assert_equal 201, must(h, 'http://api.test/x')['status']
    assert_equal 2, direct.length, 'only the operations before reattaching go direct'
    assert_operator 0, :<, back.calls('/v1/forward').length
  end

  def test_a_failed_reprobe_waits_out_the_next_backoff
    with_token(ATTACH_TOKEN)
    fake = start_fake(closes: true)
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)
    a_session(st)
    fake.stop
    must(h, 'http://api.test/x')
    assert_equal 'solo', st.status['mode']

    back = start_fake(proof: 'wrong', port: fake.port)
    sleep(1.1)
    must(h, 'http://api.test/x')
    wait_until('one failed reprobe', 3000) do
      1 == back.calls('/v1/health').length && 'solo' == st.status['proxy']['state']
    end
    5.times { must(h, 'http://api.test/x') }
    sleep(0.1)
    assert_equal 1, back.calls('/v1/health').length, 'the next probe waits for the doubled backoff'
  end

  def test_require_reads_the_token_file_again_before_each_reprobe
    home = with_token('')
    fake = start_fake
    set_env('VOXGIG_STATION_URL', fake.url)
    st = attach_station(proxy: 'require')
    h, direct = bound_acme(st)
    assert_equal 'station_no_proxy', code(h, 'http://api.test/x').code

    write_token(home)
    sleep(1.1)
    assert_equal 201, must(h, 'http://api.test/x')['status']
    assert_equal 0, direct.length
  end

  def test_heartbeats_keep_an_idle_session_inside_a_short_ttl
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 0.3 }))
    st = attach_station(proxy: fake.url)
    bound_acme(st)
    a_session(st)
    wait_until('two heartbeats', 2000) do
      2 <= fake.calls('/v1/events').count { |c| '' == c.body && 's1' == c.get('Station-Session') }
    end
  end

  def test_a_create_clone_registers_as_the_declared_instance
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300,
                                        'grant' => 'g1', 'grantTtlSeconds' => 900 }))
    VoxgigStation.reset_factories
    cleanup { VoxgigStation.reset_factories }
    VoxgigStation.provide('acme', { 'construct' => ->(o) { AcmeSDK.new(o) }, 'config' => AcmeSDK::CONFIG })
    st = attach_station(proxy: fake.url, sdk: { 'acme$prod' => { 'resolve' => 'proxy' } })
    client = st.create('acme$prod')
    res, err = client.utility.fetcher.call(
      AttachOp.new(client), 'http://api.test/x',
      { 'method' => 'GET', 'headers' => { 'authorization' => 'Bearer ' + client.options['apikey'] } }
    )
    assert_nil err
    assert_equal 201, res['status']
    reg = JSON.parse(fake.calls('/v1/register')[0].body)
    assert_equal 'acme$prod', reg['instance']
    assert_equal 'acme$prod', fake.calls('/v1/forward')[0].get('Station-Plugin')
    assert_equal ['acme$1'], st.plugins.map { |p| p['name'] }
  end

  def test_a_probe_that_stalls_after_its_headers_fails_at_its_deadline
    with_token(ATTACH_TOKEN)
    fake = start_fake(stall: ['/v1/health'])
    st = attach_station(proxy: fake.url)
    solo(st)
    assert_equal ['proxy absent (not found: timed out); running solo'], warns(st)
    wait_until('the probe cut', 3000) { fake.was_cut('/v1/health') }
  end

  # A byte comes sooner than each read's own bound, so only the deadline
  # ends the read.
  def test_a_probe_answered_on_a_closing_connection_fails_at_its_deadline
    with_token(ATTACH_TOKEN)
    fake = start_fake(trickle: ['/v1/health'], closes: true)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    st = attach_station(proxy: fake.url)
    solo(st)
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal ['proxy absent (not found: timed out); running solo'], warns(st)
    assert_operator took, :<, 2.0, 'at the probe deadline, not the trickle'
    wait_until('the probe cut', 3000) { fake.was_cut('/v1/health') }
  end

  # A wait may end a hair short of the deadline, and the next turn finds it
  # passed.
  def test_a_deadline_whose_wait_ends_just_short_of_it_still_fires
    deadline = ScriptedDeadline.new([1e-6, -1e-6])
    wait_until('the deadline fires', 3000) { deadline.fired? }
  ensure
    deadline&.stop
  end

  def test_a_registration_that_stalls_detaches_at_its_deadline
    with_token(ATTACH_TOKEN)
    fake = start_fake(stall: ['/v1/register'])
    st = attach_station(proxy: fake.url)
    attached(st)
    bound_acme(st)
    solo(st, 7000)
    assert_includes warns(st), 'proxy absent (lost: timed out); running solo'
    wait_until('the registration cut', 3000) { fake.was_cut('/v1/register') }
  end

  # The SDK's transport runs to its end, and the pipeline reads a set
  # signal after it: a forward the signal outlived is no lost proxy.
  def test_a_callers_cancellation_leaves_the_link_attached
    with_token(ATTACH_TOKEN)
    fake = start_fake(hold: [1])
    st = attach_station(proxy: fake.url)
    attached(st)
    h, direct = bound_acme(st)
    a_session(st)

    cancelled = [false]
    signal = -> { cancelled[0] }
    sender = Thread.new { h.request('http://api.test/x', { 'signal' => signal }) }
    wait_until('the forward', 3000) { fake.calls('/v1/forward').length.positive? }
    cancelled[0] = true
    fake.release
    refute_nil sender.join(10), 'the send returns'
    res, err = sender.value
    assert_nil res
    assert_equal 'request aborted', err.message
    assert_equal 'attached', st.status['mode']
    assert_equal 1, st.status['proxy']['sessions'].length
    assert_equal 201, must(h, 'http://api.test/x')['status']
    assert_equal 0, direct.length, 'nothing goes around the proxy'
    assert_equal [], warns(st).select { |w| w.start_with?('proxy absent') }
  end

  # Net::HTTP sends a body that names no type as a form, and so does the
  # forward; a type the SDK names is kept.
  def test_a_text_body_travels_as_the_sdk_sends_it
    with_token(ATTACH_TOKEN)
    fake = start_fake
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)
    must(h, 'http://api.test/form', { 'method' => 'POST', 'body' => 'a=1' })
    env = env_of(fake.calls('/v1/forward')[0])
    assert_equal 'a=1', env['body']
    assert_equal 'application/x-www-form-urlencoded', env['headers']['content-type']

    must(h, 'http://api.test/form', { 'method' => 'POST', 'body' => '{}',
                                      'headers' => { 'Content-Type' => 'application/json' } })
    env = env_of(fake.calls('/v1/forward')[1])
    assert_equal 'application/json', env['headers']['Content-Type']
    assert_equal ['Content-Type'], env['headers'].keys.select { |k| 'content-type' == k.downcase }

    must(h, 'http://api.test/form', { 'method' => 'PUT' })
    env = env_of(fake.calls('/v1/forward')[2])
    assert_equal ['', 'application/x-www-form-urlencoded'], [env['body'], env['headers']['content-type']],
                 'Net::HTTP sends a PUT an empty body, with the type'

    must(h, 'http://api.test/form', { 'method' => 'DELETE' })
    refute env_of(fake.calls('/v1/forward')[3])['headers'].key?('content-type'), 'no body, no type'
  end

  def test_an_approval_given_after_registering_takes_effect_at_the_next_operation
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: lambda do |n|
      if 1 == n
        { 'state' => 'pending', 'resolve' => 'library', 'ttlSeconds' => 300 }
      else
        { 'state' => 'approved', 'resolve' => 'proxy', 'ttlSeconds' => 300, 'grant' => 'g2',
          'grantTtlSeconds' => 900 }
      end
    end)
    st = attach_station(proxy: fake.url, sdk: VIA_PROXY)
    h, = bound_acme(st)
    a_session(st)
    assert_equal 201, must(h, 'http://api.test/x')['status']
    assert_equal 'g2', fake.calls('/v1/forward')[0].get('Station-Grant')
  end

  def test_a_session_polls_its_policy_from_the_bindings_version_and_registers_again_once_it_moves
    with_token(ATTACH_TOKEN)
    polled = Queue.new
    approved = Queue.new
    policy = lambda do |instance, version, n|
      polled << [instance, version]
      next { 'version' => 2 } if 1 == n && !approved.pop(timeout: 5).nil?

      nil
    end
    fake = start_fake(binding: lambda { |n|
      { 'state' => 1 == n ? 'pending' : 'approved', 'resolve' => 'library', 'ttlSeconds' => 300, 'version' => n }
    }, policy: policy)
    st = attach_station(proxy: fake.url)
    bound_acme(st)
    wait_until('a poll', 3000) { 1 == polled.size }
    assert_equal ['pending'], states(st)
    approved << true
    wait_until('a poll from the version that moved', 3000) { 2 == polled.size }
    assert_equal [['acme', 1], ['acme', 2]], [polled.pop, polled.pop]
    assert_equal ['approved'], states(st)
    wait_until('the session the old policy bound is ended', 3000) { ended(fake, 's1') }
    assert_empty fake.cuts
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    st.close
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.0, 'close waits on no poll'
    wait_until('close ended the held poll', 1000) { 1 == fake.cuts.length }
    assert_equal ['/v1/policy/acme'], fake.cuts
  end

  def test_a_policy_that_moves_while_its_instance_registers_registers_it_again
    with_token(ATTACH_TOKEN)
    polled = Queue.new
    fake = start_fake(binding: lambda { |n|
      { 'state' => 1 == n ? 'pending' : 'approved', 'resolve' => 'library', 'ttlSeconds' => 300, 'version' => n }
    }, policy: lambda { |_instance, version, n|
      polled << version
      1 == n ? { 'version' => 2 } : nil
    })
    st = attach_station(proxy: fake.url)
    # The registering worker lingers after publishing its session, while the
    # poll that session started is answered.
    st.instance_variable_get(:@link).singleton_class.prepend(Module.new do
      def register(*args)
        sess = super
        sleep 0.3
        sess
      end
    end)
    bound_acme(st)
    wait_until('a poll from the version that moved', 3000) { 2 == polled.size }
    assert_equal [1, 2], [polled.pop, polled.pop]
    assert_equal ['approved'], states(st)
    assert_equal 2, fake.calls('/v1/register').length
    wait_until('the session the old policy bound is ended', 3000) { ended(fake, 's1') }
  end

  def test_a_poll_answered_at_the_same_version_is_held_again_and_one_that_fails_waits_for_the_heartbeat
    [['refused', { 'status' => 500 }], ['cut short', { 'cut' => true }]].each do |how, failed|
      with_token(ATTACH_TOKEN)
      polled = Queue.new
      policy = lambda do |_instance, version, n|
        polled << version
        next { 'version' => version } if n < 3

        3 == n ? failed : nil
      end
      fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300,
                                          'version' => 4 }), policy: policy)
      st = attach_station(proxy: fake.url)
      bound_acme(st)
      wait_until('three polls, ' + how, 3000) { 3 == polled.size }
      sleep(0.4)
      assert_equal [4, 4, 4], Array.new(polled.size) { polled.pop }, 'nothing polls again before the heartbeat, ' + how
      assert_equal 1, fake.calls('/v1/register').length, 'an unmoved version registers nothing, ' + how
      assert_equal 'attached', st.status['mode'], 'a failed poll is not a lost proxy, ' + how
      st.close
    end
  end

  # Each is JSON to some library, and to JSON.parse none.
  def test_a_registration_that_is_not_json_is_refused_and_a_polls_answer_waits_for_the_heartbeat
    { 'NaN' => ->(text) { text[0..-2] + ',"x":NaN}' }, 'a comment' => ->(text) { text + '/**/' },
      'a leading zero' => ->(text) { text[0..-2] + ',"x":01}' } }.each do |what, spoil|
      with_token(ATTACH_TOKEN)
      spoils = ->(at) { ->(path, text) { path.start_with?(at) ? spoil.call(text) : text } }
      st = attach_station(proxy: start_fake(raw: spoils.call('/v1/register')).url)
      attached(st)
      bound_acme(st)
      solo(st, 3000)
      assert_equal ['proxy absent (register refused: status 200); running solo'], warns(st), what
      st.close

      fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300,
                                          'version' => 4 }),
                        policy: ->(_instance, _version, _n) { { 'version' => 5 } },
                        raw: spoils.call('/v1/policy/'))
      st = attach_station(proxy: fake.url)
      bound_acme(st)
      wait_until('a poll, ' + what, 3000) { fake.calls('/v1/policy/acme').any? }
      sleep(0.3)
      assert_equal [1, 1], ['/v1/register', '/v1/policy/acme'].map { |path| fake.calls(path).length }, what
      assert_equal 'attached', st.status['mode'], what
      st.close
    end
  end

  def test_the_heartbeat_starts_a_refused_poll_again
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 0.6,
                                        'version' => 1 }),
                      policy: ->(_instance, _version, _n) { { 'status' => 500 } })
    st = attach_station(proxy: fake.url)
    bound_acme(st)
    wait_until('three polls', 2000) { fake.calls('/v1/policy/acme').length >= 3 }
  end

  def test_losing_the_proxy_ends_the_held_poll
    with_token(ATTACH_TOKEN)
    fake = start_fake(binding: always({ 'state' => 'approved', 'resolve' => 'library', 'ttlSeconds' => 300,
                                        'version' => 1 }),
                      forward: ->(_env, _req, _n) { [401, [], '{"error":{"code":"station_token_allow","message":"no"}}'] })
    st = attach_station(proxy: fake.url)
    h, = bound_acme(st)
    wait_until('a poll', 3000) { 1 == fake.calls('/v1/policy/acme').length }
    must(h, 'http://api.test/x')
    assert_equal 'solo', st.status['mode']
    wait_until('the poll is cut', 1000) { 1 == fake.cuts.length }
    assert_equal ['/v1/policy/acme'], fake.cuts
  end

  def states(st)
    st.status['proxy']['sessions'].map { |s| s['state'] }
  end

  def ended(fake, sid)
    fake.calls('/v1/session').any? { |c| 'DELETE' == c.method && sid == c.get('Station-Session') }
  end

  def test_close_ends_a_session_and_bounds_its_wait
    with_token(ATTACH_TOKEN)
    fake = start_fake(stall: ['/v1/session'])
    st = attach_station(proxy: fake.url)
    attached(st)
    bound_acme(st)
    a_session(st)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    st.close
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 1, fake.calls('/v1/session').length
    assert_operator took, :<, 2.0, 'close waits no longer than its bound'
    assert_equal 'closed', st.status['proxy']['state']
  end

  def test_close_sends_the_events_queued_behind_a_batch_in_flight
    with_token(ATTACH_TOKEN)
    fake = start_fake(delay: ->(path, body, _n) { '/v1/events' == path && body.include?('/one') ? 400 : 0 })
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)
    a_session(st)
    must(h, 'http://api.test/one')
    wait_until('the first batch', 3000) { fake.posted_paths.include?('/one') }
    must(h, 'http://api.test/two')
    st.close
    assert_equal %w[/one /two], fake.posted_paths
  end

  def test_a_session_that_registers_while_the_link_closes_is_ended
    with_token(ATTACH_TOKEN)
    fake = start_fake(delay: ->(path, _body, n) { '/v1/register' == path && 2 == n ? 200 : 0 })
    st = attach_station(proxy: fake.url)
    attached(st)
    bound_acme(st)
    a_session(st)
    bound_named(st, 'beta')
    wait_until('the second registration', 3000) { 2 == fake.calls('/v1/register').length }
    st.close
    assert_equal [%w[DELETE s1], %w[DELETE s2]],
                 fake.calls('/v1/session').map { |c| [c.method, c.get('Station-Session')] }.sort
  end

  def test_a_registration_that_settles_while_the_link_closes_posts_its_events_then_ends
    with_token(ATTACH_TOKEN)
    fake = start_fake(delay: ->(path, _body, n) { '/v1/register' == path && 2 == n ? 300 : 0 })
    st = attach_station(proxy: fake.url)
    attached(st)
    bound_acme(st)
    a_session(st)
    bound_named(st, 'beta')
    wait_until('the second registration', 3000) { 2 == fake.calls('/v1/register').length }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    st.close
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.0
    seen = fake.all
    under = seen.each_index.select { |i| 's2' == seen[i].get('Station-Session') }
    posted = under.find { |i| '/v1/events' == seen[i].path }
    ended = under.find { |i| '/v1/session' == seen[i].path }
    assert(!posted.nil? && !ended.nil? && posted < ended,
           seen.map { |c| [c.method, c.path, c.get('Station-Session')] }.inspect)
    assert_equal [%w[construct beta]],
                 seen[posted].body.split("\n").reject(&:empty?).map { |l| JSON.parse(l).values_at('kind', 'plugin') }
  end

  def test_an_event_queued_while_the_link_closes_starts_no_flush
    with_token(ATTACH_TOKEN)
    fake = start_fake(delay: ->(path, _body, _n) { '/v1/session' == path ? 600 : 0 })
    st = attach_station(proxy: fake.url)
    attached(st)
    h, = bound_acme(st)
    a_session(st)
    closing = Thread.new { st.close }
    wait_until("the close's end of the session", 3000) { !fake.calls('/v1/session').empty? }
    must(h, 'http://api.test/late')
    closing.join
    refute_includes fake.posted_paths, '/late'
  end
end

# app_name: the gemspec the canonical's package.json stands for.
class AppNameTest < Minitest::Test
  def test_app_name
    top = Dir.mktmpdir('station-app-')
    put = lambda do |rel, text|
      file = File.join(top, rel)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, text)
    end
    %w[repo/.git repo/a/b/c bare/.git bare/src].each { |folder| FileUtils.mkdir_p(File.join(top, folder)) }
    put.call('repo/outer.gemspec', "Gem::Specification.new do |s|\n  s.name = \"outer\"\n  s.version = \"1\"\nend\n")
    put.call('repo/a/commented.gemspec', "# s.name = \"commented\"\n")
    put.call('repo/a/b/tool.gemspec', "Gem::Specification.new do |s|\n  s.metadata['name'] = 'a-tool'\n" \
                                      "  s.name = \"app-\#{ENV['X']}\"\nend\n")
    put.call('repo/inner/inner.gemspec', "Gem::Specification.new do |spec|\n  spec.name    = \"inner\" # the app\nend\n")
    put.call('repo/quoted/quoted.gemspec', "Gem::Specification.new do |s|\n  s.name = 'single-quoted'\nend\n")
    put.call('beyond.gemspec', "Gem::Specification.new do |s|\n  s.name = \"beyond-the-repository\"\nend\n")

    [
      ['repo/inner', '/srv/main.rb', 'inner'],
      ['repo/quoted', '/srv/main.rb', 'single-quoted'],
      ['repo/a/b/c', '/srv/main.rb', 'outer'],
      ['bare/src', '/srv/main.rb', 'main.rb'],
      ['bare/src', '', ''],
    ].each do |root, main, want|
      assert_equal want, VoxgigStation::Attach.app_name(File.join(top, root), main), root + ' ' + main.inspect
    end
  ensure
    FileUtils.rm_rf(top) unless top.nil?
  end
end
