# frozen_string_literal: true

# RUN: ruby test/conform_test.rb
# RUN-SOME: ruby test/conform_test.rb -n test_secretname
#
# The station conformance suite: the pure-contract half of the design's
# (station.md 13) corpus, from spec/station.json, through voxgig/omni -
# the same file every port runs. Sections that need live SDK machinery
# (event correlation) live in the integration suites against
# real generated SDKs; the corpus carries what a port can prove with no
# SDK present, and what a fake SDK's binding records and sends.

require_relative 'isolate'

require 'json'

require 'minitest/autorun'

require_relative 'helper'

R = VoxgigOmni.make_runner(specfile('station.json')).call('station')
SPEC = R[:spec]
RUNSET = R[:runset]

# Spec nulls arrive as omni's NULLMARK sentinel; restore them so a
# subject sees what the spec means.
def denull(val)
  return nil if VoxgigOmni::NULLMARK == val
  return val.map { |v| denull(v) } if val.is_a?(Array)

  if val.is_a?(Hash)
    out = {}
    val.each { |k, v| out[k] = denull(v) }
    return out
  end

  val
end

# The `after` entry is its own outcome: `lost` or `refused` beside the rest.
def degrade(d)
  a = VoxgigStation::Attach
  if d.key?('open')
    o = d['open']
    return a.opening(o['proxy'], o['env'], o['token'])
  end
  return a.probe_request(d['probe']['token'], d['probe']['nonce']) if d.key?('probe')
  if d.key?('handshake')
    h = d['handshake']
    return a.verdict(h['token'], h['nonce'], h['health'])
  end
  if d.key?('route')
    r = d['route']
    return a.route(r['proxy'], r['link'], r['rung'], r['live'])
  end
  return a.aside(d['aside']['proxy'], d['aside']['rung']) if d.key?('aside')
  return a.after(d['after']['proxy'], d['after']['rung'], d['after']['attempt'], d['after']) if d.key?('after')
  return a.reprobes(d['reprobe']['proxy'], d['reprobe']['ever']) if d.key?('reprobe')

  waits = []
  wait = a::BACKOFF_MIN
  while waits.length < d['backoff']
    waits << wait
    wait = a.next_backoff(wait)
  end
  waits
end

def envelope(d)
  a = VoxgigStation::Attach
  if d.key?('answer')
    ans = d['answer']
    return a.answer_of(ans['headers'].flatten, ans['body'])
  end
  r = d['request']
  body = r['body']
  body = [body['hex']].pack('H*') if body.is_a?(Hash)
  sent = a.envelope_of(r['url'], r['method'], r['headers'], body, r['carries'])
  return { 'gap' => 'body' } if sent.nil?

  forward = a.forward_headers(r['session'], r['instance'], r['corr'], r['grant'],
                              r['redact'], r['credential'])
  { 'headers' => a.wire_headers(r['token'], '/v1/forward', forward), 'envelope' => sent }
end

EventClient = Struct.new(:mode, :features, :options)
EventUtility = Struct.new(:fetcher)
EventCtx = Struct.new(:client, :utility, :options, :config, :op, :result, :entity)
EventOp = Struct.new(:entity, :name)
SoloOp = Struct.new(:entity, :name, :input, keyword_init: true)
EventResult = Struct.new(:ok, :err)

# One instance of a fake SDK, solo: one request through its transport, or one
# operation through its hooks. The events of that kind, less clock and corr.
def events_of(vin)
  station = VoxgigStation::Station.new('config' => nil)
  options = { 'apikey' => '', 'feature' => { 'station' => { 'active' => true } } }
  client = EventClient.new('test', [], options)
  utility = EventUtility.new(lambda { |_c, _u, _d|
    [{ 'status' => 200, 'headers' => { 'content-length' => '0' } }, nil]
  })
  config = { 'main' => { 'name' => vin['plugin'], 'slug' => vin['plugin'],
                         'version' => '1.0.0', 'target' => 'rb' },
             'feature' => {}, 'options' => {}, 'entity' => {} }
  ctx = EventCtx.new(client, utility, options, config)
  feature = VoxgigStation.adapter_feature(station, {})
  client.features << feature
  feature.init(ctx, { 'active' => true, 'station' => station, 'calleropts' => {} })

  kind = vin['http'].nil? ? 'op' : 'http'
  if 'http' == kind
    utility.fetcher.call(ctx, vin['http']['url'], 'method' => vin['http']['method'], 'headers' => {})
  else
    opctx = EventCtx.new(client, utility, options, config, EventOp.new(vin['op']['entity'], vin['op']['name']))
    vin['op']['stages'].each do |stage|
      hook, outcome = stage.split(':')
      opctx.result = EventResult.new('ok' == outcome) unless outcome.nil?
      feature.public_send(hook, opctx)
    end
  end

  shown = station.events.select { |e| kind == e['kind'] }.map do |e|
    body = if 'http' == kind
             { 'http' => e['http'].slice('method', 'host', 'path', 'status') }
           else
             { 'op' => e['op'].slice('entity', 'op', 'outcome') }
           end
    { 'kind' => e['kind'], 'plugin' => e['plugin'], 'api' => e['api'] }.merge(body)
  end
  station.close
  shown
end

# One request through a fake SDK's transport, its credentials hoisted by
# position: what the inner transport is handed, and what the SDK's own
# fetchdef and options hold after the request.
def inject_of(vin)
  station = VoxgigStation::Station.new('config' => nil)
  options = JSON.parse(JSON.generate(vin['options']))
  client = EventClient.new(vin['mode'], [], options)
  sent = nil
  utility = EventUtility.new(lambda { |_c, url, fetchdef|
    sent = JSON.parse(JSON.generate('url' => url, 'defurl' => fetchdef['url'],
                                    'headers' => fetchdef['headers']))
    [{ 'status' => 200, 'headers' => { 'content-length' => '0' } }, nil]
  })
  config = vin['config'].merge('main' => { 'name' => vin['plugin'], 'slug' => vin['plugin'],
                                           'version' => '1.0.0', 'target' => 'rb' },
                               'feature' => {}, 'entity' => {})
  ctx = EventCtx.new(client, utility, options, config)
  vin['held'].each_with_index { |value, i| station._hoist(vin['plugin'], value, i) }
  feature = VoxgigStation.adapter_feature(station)
  client.features << feature
  feature.init(ctx, { 'active' => true })

  fetchdef = vin['fetchdef'].merge('headers' => vin['fetchdef']['headers'].dup)
  utility.fetcher.call(EventCtx.new(client), vin['url'], fetchdef)
  station.close
  { 'sent' => sent,
    'kept' => { 'headers' => fetchdef['headers'], 'options' => options, 'url' => fetchdef['url'] } }
end

OrderFeature = Struct.new(:name)

# A fake SDK whose features init in the order given, each wrapping the
# transport the one before it left, then each request as one operation: what
# reached the wire, and the http and op events station saw.
def order_of(vin)
  station = VoxgigStation::Station.new('config' => nil)
  names = vin['features']
  statuses = vin['statuses']
  sent = 0
  answer = ->(status) { [{ 'status' => status, 'headers' => { 'content-length' => '0' } }, nil] }
  options = { 'apikey' => '', 'feature' => { 'station' => { 'active' => true } } }
  client = EventClient.new(names.include?('test') ? 'test' : 'live', [], options)
  utility = EventUtility.new(lambda { |_c, _u, _d|
    status = statuses[sent] || 200
    sent += 1
    answer.call(status)
  })
  config = { 'main' => { 'name' => vin['plugin'], 'slug' => vin['plugin'],
                         'version' => '1.0.0', 'target' => 'rb' },
             'feature' => {}, 'options' => {}, 'entity' => {} }
  ctx = EventCtx.new(client, utility, options, config)
  feature = VoxgigStation.adapter_feature(station, {})
  names.each { |name| client.features << ('station' == name ? feature : OrderFeature.new(name)) }
  names.each do |name|
    inner = utility.fetcher
    case name
    when 'station'
      begin
        feature.init(ctx, { 'active' => true, 'station' => station, 'calleropts' => {} })
      rescue StandardError
        station.close
        raise
      end
    when 'test'
      utility.fetcher = ->(_c, _u, _d) { answer.call(200) }
    when 'retry'
      utility.fetcher = lambda { |c, u, d|
        res, err = inner.call(c, u, d)
        2.times do
          break unless err.nil? && 503 == res['status']

          res, err = inner.call(c, u, d)
        end
        [res, err]
      }
    when 'cache'
      memo = {}
      utility.fetcher = ->(c, u, d) { memo[u] ||= inner.call(c, u, d) }
    end
  end

  vin['requests'].times do
    opctx = EventCtx.new(client, utility, options, config, EventOp.new('note', 'list'))
    feature.PrePoint(opctx)
    res, = utility.fetcher.call(opctx, 'https://api.example.com/v1/notes',
                                'method' => 'GET', 'headers' => {})
    opctx.result = EventResult.new(res['status'] < 400)
    feature.PreDone(opctx)
  end

  events = station.events.select { |e| %w[http op].include?(e['kind']) }.map do |e|
    if 'http' == e['kind']
      { 'kind' => 'http', 'status' => e['http']['status'] }
    else
      { 'kind' => 'op', 'outcome' => e['op']['outcome'] }
    end
  end
  station.close
  { 'sent' => sent, 'events' => events }
end

# A text through the scrub, the held values hoisted; or one request through a
# fake SDK's transport, its credential hoisted before it binds, that fails
# quoting the URLs it was handed, and a header where one is named, or answers:
# the error the SDK sees, the http and error events, and whether every event
# reads clean.
def scrub_of(vin)
  station = VoxgigStation::Station.new('config' => nil)
  if vin.key?('text')
    vin['held'].each_with_index { |value, i| station._hoist("held#{i}", value) }
    out = station.redact(vin['text'])
    station.close
    return out
  end
  answer = vin['answer']
  options = vin.key?('options') ? JSON.parse(JSON.generate(vin['options'])) : { 'feature' => {} }
  client = EventClient.new('live', [], options)
  utility = EventUtility.new(lambda { |_c, url, fetchdef|
    if answer['fail']
      quote = answer['quote']
      quoted = quote.nil? ? '' : " #{quote}: #{fetchdef['headers'][quote]}"
      next [nil, RuntimeError.new("failed: GET #{url} (#{fetchdef['url']})#{quoted}")]
    end

    [{ 'status' => answer['status'], 'body' => answer['body'],
       'headers' => { 'content-length' => answer['body'].bytesize.to_s } }, nil]
  })
  config = { 'feature' => {}, 'options' => { 'server' => {}, 'auth' => { 'prefix' => 'Bearer' } } }
           .merge(vin['config'] || {})
           .merge('main' => { 'name' => vin['plugin'], 'slug' => vin['plugin'],
                              'version' => '1.0.0', 'target' => 'rb' },
                  'entity' => {})
  ctx = EventCtx.new(client, utility, options, config)
  station._hoist(vin['plugin'], vin['apikey']) if vin.key?('apikey')
  feature = VoxgigStation.adapter_feature(station, {})
  client.features << feature
  feature.init(ctx, { 'active' => true, 'station' => station, 'calleropts' => {} })

  err = nil
  begin
    _res, failure = utility.fetcher.call(EventCtx.new(client), vin['url'], vin['fetchdef'])
    err = failure.message unless failure.nil?
  rescue StandardError => e
    err = e.message
  end
  every = JSON.generate(station.events)
  events = station.events.select { |e| %w[http error].include?(e['kind']) }.map do |e|
    if 'http' == e['kind']
      { 'kind' => 'http', 'status' => e['http']['status'] }
    else
      { 'kind' => 'error', 'message' => e['err']['message'] }
    end
  end
  out = { 'events' => events, 'clean' => every == station.redact(every) }
  out['err'] = err unless err.nil?
  station.close
  out
end

# One request through a fake SDK's transport with no proxy anywhere, the
# instance's block in the station's profile, as the operation `op` where it is
# given: how many requests reached the wire, the error the SDK gets back, and
# the http and error events.
def solo_of(vin)
  station = VoxgigStation::Station.new(
    'proxy' => vin['proxy'],
    'config' => { 'station' => 1,
                  'profiles' => { 'default' => { 'sdk' => { vin['plugin'] => vin['block'] || {} } } } }
  )
  options = { 'feature' => { 'station' => { 'active' => true } } }
  client = EventClient.new(vin['mode'], [], options)
  sent = 0
  utility = EventUtility.new(lambda { |_c, _url, _fetchdef|
    sent += 1
    [{ 'status' => 200 }, nil]
  })
  auth = vin['auth'] ? { 'server' => {}, 'auth' => { 'prefix' => 'Bearer' } } : { 'server' => {} }
  config = { 'main' => { 'name' => vin['plugin'], 'slug' => vin['plugin'],
                         'version' => '1.0.0', 'target' => 'rb' },
             'feature' => {}, 'options' => auth, 'entity' => {} }
  ctx = EventCtx.new(client, utility, options, config)
  feature = VoxgigStation.adapter_feature(station, {})
  client.features << feature
  feature.init(ctx, { 'active' => true, 'station' => station, 'calleropts' => {} })

  op = vin['op'].nil? ? nil : SoloOp.new(**vin['op'].transform_keys(&:to_sym))
  err = nil
  begin
    _res, failure = utility.fetcher.call(EventCtx.new(client, nil, nil, nil, op), vin['url'],
                                         { 'method' => 'GET', 'headers' => {} })
    err = failure.message unless failure.nil?
  rescue StandardError => e
    err = e.message
  end
  events = station.events.select { |e| %w[http error].include?(e['kind']) }.map do |e|
    if 'http' == e['kind']
      { 'kind' => 'http', 'status' => e['http']['status'] }
    else
      { 'kind' => 'error', 'code' => e['err']['code'], 'message' => e['err']['message'] }
    end
  end
  out = { 'sent' => sent, 'events' => events }
  out['err'] = err unless err.nil?
  station.close
  out
end

# One driver per section this port RUNS, keyed by the corpus section
# name - the tests below are REGISTERED from this table, so a section
# listed here cannot silently not run, and `sections-covered` closes the
# other direction.
DRIVERS = {
  'secretname' => lambda { |vin|
    secretname = VoxgigStation.secretname_of(vin['slug'], vin['index'] || 0,
                                             denull(vin['secret']), denull(vin['option']))
    {
      'envtoken' => VoxgigStation.envtoken(vin['slug']),
      'secretname' => secretname,
      'envkey' => VoxgigSekreto.envkey(secretname),
    }
  },

  'placeholder' => ->(slug) { VoxgigStation.placeholder_for(slug) },

  'substitute' => lambda { |vin|
    VoxgigStation.substitute(vin['url'], vin['headers'], vin['placeholder'], vin['value'])
  },

  'construct' => lambda { |vin|
    spec = denull(vin)
    VoxgigStation.construct(spec, VoxgigStation.placeholder_for(spec['plugin']))
  },

  'fill' => lambda { |vin|
    VoxgigStation.fill(vin['place'], vin['placeholder'], vin['url'], vin['defurl'], vin['headers'])
  },

  'allow' => ->(vin) { VoxgigStation.allow_check(denull(vin['allow']), vin['op'], vin['method']) },

  'descriptor' => lambda { |vin|
    VoxgigStation.normalize_descriptor(denull(vin['config']), vin['feature'])[:descriptor]
  },

  'descriptorwarnings' => lambda { |vin|
    VoxgigStation.normalize_descriptor(denull(vin['config']), vin['feature'])[:warnings].length
  },

  'canonical' => ->(vin) { VoxgigStation.canonical_serialize(denull(vin)) },

  # Normalize, then validate (design station.md 4.2). The entry is a RAW
  # config in, and either the normalized output or the expected error
  # out - the two steps are ONE PIPELINE, and a port that splits them is
  # free to validate the wrong form.
  'config' => lambda { |vin|
    raw = vin.is_a?(String) ? VoxgigStation.parse_config(vin) : denull(vin)
    VoxgigStation.validate_config(VoxgigStation.normalize_config(raw))
  },

  # The 3.3 merge, and the whole of this port's profile contract. A
  # `ref` asks for the options that named instance is constructed with.
  'instance' => lambda { |vin|
    profile = VoxgigStation.resolve_profile(denull(vin['config']), vin['profile'])
    next profile if vin['ref'].nil?

    VoxgigStation.instance_options(
      VoxgigStation.block_of(profile, vin['ref']), denull(vin['opts']))
  },

  # design station.md 8's pure half (10.1): the three-level merge with
  # its depth boundary, the 8.4 order resolution, and the 8.5 option
  # checker. ONE DRIVER, THREE ENTRY SHAPES - `check` selects the
  # checker, `merged` the resolver, anything else the merge - because a
  # port that guessed from looser cues would run the wrong subject on a
  # mistyped entry.
  'feature' => lambda { |vin|
    unless vin['check'].nil?
      keys = %w[code feature key] + (vin['message'] ? ['message'] : [])
      next VoxgigStation.check_features(denull(vin['check']),
                                        { 'features' => denull(vin['features']) })
                        .map { |f| f.slice(*keys) }
    end

    if vin['merged'].nil?
      VoxgigStation.merge_features(VoxgigStation.feature_sources(
        denull(vin['base']), denull(vin['overlay']), vin['api'], vin['ref']))
    else
      ordered = VoxgigStation.resolve_order(denull(vin['merged']))
      VoxgigStation.check_pin(ordered)
      ordered.map { |o| o['name'] }
    end
  },

  # 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped rather
  # than driver-shaped even though it decides a registry key.
  'instanceref' => ->(vin) { VoxgigStation.instance_ref(vin['api'], vin['opts']) },

  'errors' => ->(code) { VoxgigStation.known_code?(code) },

  'event' => ->(vin) { events_of(denull(vin)) },

  'inject' => ->(vin) { inject_of(denull(vin)) },
  'order' => ->(vin) { order_of(denull(vin)) },
  'scrub' => ->(vin) { scrub_of(denull(vin)) },
  'solo' => ->(vin) { solo_of(denull(vin)) },

  'degrade' => ->(vin) { degrade(denull(vin)) },

  'envelope' => ->(vin) { envelope(denull(vin)) },

  'redact' => lambda { |vin|
    d = denull(vin)
    value = d['value']
    VoxgigStation::Attach.placed(d['rung'], d['url'], d['headers'], d['placeholder'],
                                 value.nil? ? '' : value, d['carries'])
  },
}.freeze

# The sections this port deliberately does NOT run, with the reason - an
# entry here is a recorded decision, not an omission.
PENDING = {}.freeze

class TestStationConform < Minitest::Test
  # Section completeness: the sections run plus the explicit PENDING list
  # must EXACTLY cover what spec/station.json carries. A section added to
  # the corpus and not picked up here fails loudly instead of silently
  # not running; a section renamed or removed while this port still lists
  # it fails too, so a stale driver or a stale pin is caught rather than
  # rotting.
  #
  # The corpus is read as RAW JSON, not through the omni runner: the
  # runner resolves and normalizes a NAMED section, so it would hide a
  # section it never resolved.
  def test_sections_covered
    spec = JSON.parse(File.read(specfile('station.json')))
    present = spec['primary']['station'].keys.sort
    covered = (DRIVERS.keys + PENDING.keys).sort
    assert_equal present, covered
  end

  # REGISTERED FROM THE TABLE, never written out by hand: a section
  # listed in DRIVERS cannot silently fail to execute.
  DRIVERS.each_key do |section|
    define_method('test_' + section) do
      refute_nil SPEC[section], 'corpus section missing: ' + section
      RUNSET.call(SPEC[section], DRIVERS[section])
    end
  end
end
