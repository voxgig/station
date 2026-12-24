# frozen_string_literal: true

# RUN: ruby test/station_test.rb
# RUN-SOME: ruby test/station_test.rb -n test_inject_copy_on_inject
#
# Focused unit tests for the parts the corpus cannot express without an
# SDK: the binding (wrap position, placeholder planting, hoist), the
# transport middleware (copy-on-inject, mock skip, status-0 mapping,
# hosts policy, require-proxy fail-closed, secret miss), and the event
# surface. A miniature duck-typed SDK stands in for a generated one,
# mirroring the generated rb feature-test harness idiom.

require_relative 'isolate'

require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

require 'minitest/autorun'

require_relative 'helper'

# --- a miniature generated-SDK stand-in ---

class FakeUtility
  attr_accessor :fetcher
end

class FakeClient
  attr_accessor :mode, :features, :options

  def initialize
    @mode = 'live'
    @features = []
    @options = nil
  end
end

class FakeOp
  attr_reader :entity, :name

  def initialize(entity, name)
    @entity = entity
    @name = name
  end
end

class FakeResult
  attr_accessor :ok, :err

  def initialize(ok, err = nil)
    @ok = ok
    @err = err
  end
end

class FakeCtx
  attr_accessor :client, :utility, :options, :config, :op, :result, :entity

  def initialize(client, utility, options, config)
    @client = client
    @utility = utility
    @options = options
    @config = config
  end
end

class FakeFeature
  attr_reader :name

  def initialize(name)
    @name = name
  end

  def get_name
    @name
  end
end

# The generated rb SDK's error shape: `message` reads a writable `msg`.
class FakeSdkError < StandardError
  attr_accessor :msg

  def initialize(msg)
    super(msg)
    @msg = msg
  end

  def to_s
    @msg
  end
end

CONFIG = {
  'main' => { 'name' => 'GnarlyPets', 'slug' => 'gnarly-pets',
              'version' => '0.0.1', 'target' => 'rb' },
  'feature' => { 'test' => {} },
  'options' => {
    'base' => 'http://localhost:8903',
    'auth' => { 'prefix' => 'Bearer' },
    'entity' => { 'pet' => {} },
  },
  'entity' => {},
}.freeze

PLACEHOLDER = '[station:gnarly-pets]'

# Build a bound miniature client: station feature first (bare SDK), a
# stub inner transport, and the station wrap installed by
# feature_binding.
def bind(station, inner, opts = {})
  client = FakeClient.new
  utility = FakeUtility.new
  utility.fetcher = inner

  options = {
    'apikey' => opts['apikey'] || '',
    'base' => 'http://localhost:8903',
    'feature' => { 'station' => { 'active' => true } },
  }
  client.options = options

  ctx = FakeCtx.new(client, utility, options, opts['config'] || CONFIG.dup)

  feature = VoxgigStation.adapter_feature(station, opts['calleropts'] || {})
  (opts['pre_features'] || []).each { |f| client.features << f }
  client.features << feature
  (opts['post_features'] || []).each { |f| client.features << f }

  fopts = options['feature']['station']
    .merge('station' => station, 'calleropts' => opts['calleropts'] || {})
  feature.init(ctx, fopts)

  { client: client, utility: utility, ctx: ctx, feature: feature, options: options }
end

def okres(status = 200, headers = {})
  { 'status' => status, 'statusText' => 'OK',
    'headers' => headers, 'json' => -> { nil }, 'body' => '' }
end


# --- a miniature FACTORY-registered SDK, for the declarative front door ---
#
# The generated package emits its config as a module-level constant
# (design station.md 6.2), so a factory is a constructor PLUS that
# constant. This stand-in carries both, and its constructor consumes
# `extend` the way a generated one does.

SOLAR_CONFIG = {
  'main' => { 'name' => 'Solar', 'slug' => 'solar',
              'version' => '1.2.3', 'target' => 'rb' },
  'feature' => {
    'debug' => { 'options' => { 'level' => 0 } },
    'ratelimit' => { 'options' => { 'rate' => 1, 'burst' => 1 } },
    'retry' => { 'options' => { 'max' => 1, 'wait' => 100 }, 'strict' => true },
    'test' => { 'transport' => 'base' },
  },
  'options' => {
    'base' => 'http://solar.test',
    'auth' => { 'prefix' => 'Bearer' },
  },
  'entity' => {},
}.freeze

# What a generated SDK reads from sdkgen's list form: the entries by name.
def byname(feature)
  return feature || {} unless feature.is_a?(Array)

  feature.to_h { |f| [f['name'], f.reject { |k, _| 'name' == k }] }
end

class SolarSDK
  attr_reader :options, :client, :utility, :ctx

  def initialize(options)
    @options = options
    @client = FakeClient.new
    @utility = FakeUtility.new
    @utility.fetcher = ->(_c, _u, _d) { [okres, nil] }
    @client.options = options
    @ctx = FakeCtx.new(@client, @utility, options, config)

    fopts = byname(options['feature'])['station'] || {}
    (options['extend'] || []).each do |f|
      @client.features << f
      f.init(@ctx, fopts)
    end
  end

  def config
    SOLAR_CONFIG
  end
end

class BillingSDK < SolarSDK
  def config
    SOLAR_CONFIG.merge('main' => SOLAR_CONFIG['main'].merge('name' => 'Billing', 'slug' => 'billing'))
  end
end

# A generated SDK is its own client, so the registry holds what
# connect returns.
class SelfSolarSDK < FakeClient
  def initialize(options)
    super()
    @options = options
    utility = FakeUtility.new
    utility.fetcher = ->(_c, _u, _d) { [{ 'status' => 200 }, nil] }
    ctx = FakeCtx.new(self, utility, options, SOLAR_CONFIG)
    fopts = byname(options['feature'])['station'] || {}
    (options['extend'] || []).each do |f|
      @features << f
      f.init(ctx, fopts)
    end
  end
end

# ONE pair, so `provide` twice is the documented no-op rather than a
# conflict.
SOLAR_CONSTRUCT = ->(o) { SolarSDK.new(o) }
SOLAR_FACTORY = { 'construct' => SOLAR_CONSTRUCT, 'config' => SOLAR_CONFIG }.freeze

# The retrofit path (design station.md 6.3): a package that
# self-registers nothing, whose constructor and `config` singleton are
# read off the namespace. In rb the "module" is a NAMESPACE and `export`
# names a constant in it.
module RetroPackage
  CONFIG = SOLAR_CONFIG

  class SDK
    attr_reader :options

    def initialize(options)
      @options = options
    end
  end
end

module CtorlessPackage
  CONFIG = SOLAR_CONFIG
end

# The shape sdkgen generates: the config in a `<Name>Config` module beside
# the `<Name>SDK` class, behind `shared_config`.
module GenPackage
  class SolarSDK
    attr_reader :options

    def initialize(options)
      @options = options
    end
  end

  module SolarConfig
    def self.shared_config
      SOLAR_CONFIG
    end
  end

  class BrokenSDK < SolarSDK
  end

  module BrokenConfig
    def self.shared_config
      raise 'no config for you'
    end
  end
end

module ConfiglessPackage
  class SDK
    def initialize(options); end
  end
end

class TestStation < Minitest::Test
  ENVKEYS = %w[
    GNARLY_PETS_APIKEY VOXGIG_STATION_PROFILE
    SOLAR_APIKEY SOLAR_EU_APIKEY SHARED_APIKEY CUSTOM_TOKEN
  ].freeze

  def setup
    VoxgigStation::Station.reset
    # The factory table is PROCESS-GLOBAL by design (6.2), so a suite
    # that registers factories has to be able to put the process back.
    VoxgigStation.reset_factories
    ENVKEYS.each { |k| ENV.delete(k) }
  end

  def teardown
    VoxgigStation::Station.reset
    VoxgigStation.reset_factories
    ENVKEYS.each { |k| ENV.delete(k) }
  end

  # A station over one in-code default profile - repo-scoped by
  # construction, because the application wrote it (6.3).
  def solar_station(profile)
    VoxgigStation::Station.new(
      'config' => { 'station' => 1, 'profiles' => { 'default' => profile } })
  end

  # --- ambient instance (design station.md 10.2) ---

  def test_open_is_idempotent_and_conflicts_error
    a = VoxgigStation::Station.open('config' => nil)
    b = VoxgigStation::Station.open('config' => nil)
    assert_same a, b
    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation::Station.open('config' => nil, 'profile' => 'prod')
    end
    assert_equal 'station_open_conflict', err.code
    assert_same a, VoxgigStation::Station.current
    VoxgigStation::Station.reset
    assert_nil VoxgigStation::Station.current
  end

  def test_close_resets_ambient_and_warns_of_what_no_instance_used
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = VoxgigStation::Station.open('config' => {
      'station' => 1,
      'profiles' => { 'default' => {
        'api' => {
          'solar' => { 'base' => 'http://s' }, 'slaor' => { 'base' => 'http://t' },
          'pets' => {}, 'billing' => {},
        },
        'sdk' => {
          'solar$eu' => {}, 'solar$us' => {}, 'solar$ca' => {},
          'pets$off' => { 'active' => false },
        },
      } },
    })
    st.sdk('solar$eu')
    st.create('solar$ca')
    st.connect(BillingSDK)
    before = st.events.length
    st.close
    warns = st.events[before..].select { |e| 'station' == e['kind'] }
              .map { |e| e.dig('meta', 'warn') }.compact
    assert_equal ['declared instance "solar$us" was never built',
                  'api block "slaor" is referenced by no instance'], warns
    assert_nil VoxgigStation::Station.current
  end

  # --- binding (design station.md 3) ---

  def test_binding_registers_and_writes_nothing_into_options
    ENV['GNARLY_PETS_APIKEY'] = 'k-123'
    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, ->(_c, _u, _d) { [okres, nil] })

    assert_equal({ 'apikey' => '', 'base' => 'http://localhost:8903',
                   'feature' => { 'station' => { 'active' => true } } }, b[:options])
    assert_equal 1, st.plugins.length
    assert_equal 'gnarly-pets', st.plugins[0]['slug']
    assert_equal 'R1', st.plugins[0]['rung']
    construct = st.events.select { |e| 'construct' == e['kind'] }
    assert_equal 1, construct.length
    assert_equal 'rb', st.descriptor_of('gnarly-pets')['target']
  end

  def test_a_credential_the_binding_finds_is_the_sdks_and_scrubbed
    st = VoxgigStation::Station.new('config' => nil)
    seen = nil
    b = bind(st, lambda { |_c, _u, d|
      seen = d['headers']['authorization']
      [okres, nil]
    }, 'apikey' => 'resident-1')

    assert_equal 'resident-1', b[:options]['apikey']
    warns = st.events.select { |e| 'station' == e['kind'] && 'gnarly-pets' == e['plugin'] }
              .map { |e| e.dig('meta', 'warn') }.compact
    assert_equal 1, warns.length
    assert_includes warns[0], '[apikey]'
    assert_includes warns[0], 'through station'

    # The SDK places what it holds; station places nothing over it.
    res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => { 'authorization' => 'Bearer resident-1' })
    assert_nil err
    assert_equal 200, res['status']
    assert_equal 'Bearer resident-1', seen
    # ...and the scrub covers it, whatever its length (no 4-char floor).
    assert_equal '[redacted]', st.redact('resident-1')
  end

  def test_wrap_order_guard_ignores_inert_base_strays
    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, ->(_c, _u, _d) { [okres, nil] },
      'pre_features' => [FakeFeature.new('base')])
    assert_equal 1, st.plugins.length
    assert b[:utility].fetcher.instance_variable_get(:@__station__)
  end

  def test_second_bind_of_same_client_is_inert
    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, ->(_c, _u, _d) { [okres, nil] })

    # Same client, second arrival (generated feature + carried adapter):
    # must no-op, not raise, and not double-wrap.
    second = VoxgigStation.adapter_feature(st, {})
    b[:client].features << second
    fopts = b[:options]['feature']['station'].merge('station' => st, 'calleropts' => {})
    second.init(b[:ctx], fopts)

    assert_equal 1, st.plugins.length
    outer = b[:utility].fetcher
    assert outer.instance_variable_get(:@__station__)
  end

  def test_binding_a_second_client_of_same_slug_errors
    st = VoxgigStation::Station.new('config' => nil)
    bind(st, ->(_c, _u, _d) { [okres, nil] })
    err = assert_raises(VoxgigStation::StationError) do
      bind(st, ->(_c, _u, _d) { [okres, nil] })
    end
    assert_equal 'station_bound_twice', err.code
  end

  def test_profile_base_reaches_the_constructor_unless_the_callers_wins
    config = {
      'station' => 1,
      'profiles' => { 'default' => {
        'sdk' => { 'gnarly-pets' => { 'base' => 'http://profile:9' } },
      } },
    }
    st = VoxgigStation::Station.new('config' => config)
    assert_equal 'http://profile:9', st.options('gnarly-pets', {})['base']
    assert_equal 'http://caller:7',
                 st.options('gnarly-pets', { 'base' => 'http://caller:7' })['base']

    # The binding writes nothing: the base the SDK was built with stays.
    b = bind(st, ->(_c, _u, _d) { [okres, nil] }, 'calleropts' => {})
    assert_equal 'http://localhost:8903', b[:options]['base']
  end

  # --- the transport middleware (design station.md 3.3, 5.3) ---

  def test_inject_copy_on_inject
    ENV['GNARLY_PETS_APIKEY'] = 'wire-key-9'
    st = VoxgigStation::Station.new('config' => nil)
    seen = nil
    b = bind(st, lambda { |_c, _u, d|
      seen = d
      [okres(200, 'content-length' => '12'), nil]
    })

    fetchdef = { 'method' => 'GET',
                 'headers' => { 'authorization' => 'Bearer ' + PLACEHOLDER } }
    b[:feature].PrePoint(b[:ctx])
    res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/api/pet', fetchdef)

    assert_nil err
    assert_equal 200, res['status']
    # The wire got the real value...
    assert_equal 'Bearer wire-key-9', seen['headers']['authorization']
    # ...and the caller-visible fetchdef still holds the placeholder
    # (copy-on-inject: ctrl.explain / ctx.spec share this hash).
    assert_equal 'Bearer ' + PLACEHOLDER, fetchdef['headers']['authorization']
    refute_same fetchdef['headers'], seen['headers']

    # The http event is wire truth, correlated with the op.
    b[:ctx].op = FakeOp.new('pet', 'list')
    b[:ctx].result = FakeResult.new(true)
    b[:feature].PreDone(b[:ctx])

    http = st.events.select { |e| 'http' == e['kind'] }
    op = st.events.select { |e| 'op' == e['kind'] }
    assert_equal 1, http.length
    assert_equal 1, op.length
    assert_equal http[0]['corr'], op[0]['corr']
    assert_equal 200, http[0]['http']['status']
    assert_equal 12, http[0]['http']['bytes']
    assert_equal 'localhost:8903', http[0]['http']['host']
    assert_equal '/api/pet', http[0]['http']['path']
    assert_equal({ 'entity' => 'pet', 'op' => 'list', 'outcome' => 'ok' },
      op[0]['op'].slice('entity', 'op', 'outcome'))
    # No credential anywhere in the event stream.
    refute_includes JSON.generate(st.events), 'wire-key-9'
  end

  def test_a_query_placed_credential_reaches_the_wire_encoded
    ENV['GNARLY_PETS_APIKEY'] = 'tok!en 1'
    st = VoxgigStation::Station.new('config' => nil)
    seen = nil
    b = bind(st, lambda { |_c, u, d|
      seen = [u, d]
      [okres, nil]
    })

    url = 'http://localhost:8903/api/pet?fields=id%2Cname&apikey=%5Bstation%3Agnarly-pets%5D'
    fetchdef = { 'url' => url, 'method' => 'GET', 'headers' => {} }
    _res, err = b[:utility].fetcher.call(b[:ctx], url, fetchdef)
    assert_nil err

    sent = 'http://localhost:8903/api/pet?fields=id%2Cname&apikey=tok%21en%201'
    assert_equal sent, seen[0]
    assert_equal sent, seen[1]['url']
    assert_equal url, fetchdef['url']
    refute_includes JSON.generate(st.events), 'tok%21en%201'
    refute_includes JSON.generate(st.events), 'tok!en 1'
  end

  def test_a_transport_error_quoting_the_url_is_scrubbed
    ENV['GNARLY_PETS_APIKEY'] = 'tok!en 1'
    url = 'http://localhost:8903/api/pet?apikey=%5Bstation%3Agnarly-pets%5D'
    inners = {
      'string' => ->(_c, u, _d) { [nil, 'SocketError: GET ' + u] },
      'sdk error' => ->(_c, u, _d) { [nil, FakeSdkError.new('failed: GET ' + u)] },
      'raised' => ->(_c, u, _d) { raise IOError, 'failed: GET ' + u },
    }
    inners.each do |shape, inner|
      st = VoxgigStation::Station.new('config' => nil)
      b = bind(st, inner)
      err = begin
        b[:utility].fetcher.call(b[:ctx], url,
          'url' => url, 'method' => 'GET', 'headers' => {})[1]
      rescue IOError => e
        assert_nil e.cause, 'the unscrubbed original rides no cause'
        e
      end
      message = err.is_a?(String) ? err : err.message
      refute_includes message, 'tok%21en%201', shape
      assert_includes message, '[redacted]', shape
      refute_includes JSON.generate(st.events), 'tok%21en%201', shape
    end
  end

  # A message cannot be rewritten in Ruby, nor a cause removed: a chain that
  # quotes the URL comes back without its cause.
  def test_a_transport_error_cause_chain_is_scrubbed
    ENV['GNARLY_PETS_APIKEY'] = 'tok!en 1'
    url = 'http://localhost:8903/api/pet?apikey=%5Bstation%3Agnarly-pets%5D'
    url_error = Class.new(StandardError) do
      attr_reader :url

      def initialize(url)
        @url = url
        super('refused')
      end
    end
    inners = {
      'ivar' => ->(_c, u, _d) { raise url_error.new(u) },
      'cause' => lambda { |_c, u, _d|
        begin
          raise IOError, 'GET ' + u
        rescue IOError
          raise SocketError, 'fetch failed'
        end
      },
    }
    inners.each do |shape, inner|
      st = VoxgigStation::Station.new('config' => nil)
      b = bind(st, inner)
      err = begin
        b[:utility].fetcher.call(b[:ctx], url, 'url' => url, 'method' => 'GET', 'headers' => {})
        flunk shape
      rescue StandardError => e
        e
      end
      shown = err.full_message(highlight: false) + err.instance_variables
        .map { |iv| err.instance_variable_get(iv).to_s }.join
      refute_includes shown, 'tok%21en%201', shape
      refute_includes shown, 'tok!en 1', shape
      assert_includes err.url, '[redacted]' if 'ivar' == shape
      if 'cause' == shape
        assert_instance_of SocketError, err
        assert_nil err.cause
      end
    end
  end

  def test_no_injection_into_mock_transports
    ENV['GNARLY_PETS_APIKEY'] = 'never-on-mock'
    st = VoxgigStation::Station.new('config' => nil)
    seen = nil
    b = bind(st, lambda { |_c, _u, d|
      seen = d['headers']['authorization']
      [okres, nil]
    })

    b[:client].mode = 'test'
    _res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => { 'authorization' => 'Bearer ' + PLACEHOLDER })
    assert_nil err
    # Placeholder rides through untouched; the http event still records
    # the mock attempt.
    assert_equal 'Bearer ' + PLACEHOLDER, seen
    assert_equal 1, st.events.count { |e| 'http' == e['kind'] }
  end

  def test_http_event_keeps_no_userinfo_of_a_url_reported_whole
    assert_equal 'https://h x/y', VoxgigStation.without_userinfo('https://u:s3cret@h x/y')
    assert_equal 'https://h:99999/x', VoxgigStation.without_userinfo('https://u:p@h:99999/x')
    assert_equal 'https://h x/y@z', VoxgigStation.without_userinfo('https://h x/y@z')
    assert_equal '/a@b', VoxgigStation.without_userinfo('/a@b')

    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, ->(_c, _u, _d) { [okres, nil] })
    b[:client].mode = 'test'
    ['https://u:s3cret@h x/y', 'https://u:p@h:99999/x', 'https://u:p@ss@h/x'].each do |url|
      b[:utility].fetcher.call(b[:ctx], url, 'method' => 'GET', 'headers' => {})
    end
    shown = JSON.generate(st.events.select { |e| 'http' == e['kind'] }.map { |e| e['http'] })
    refute_includes shown, 's3cret'
    refute_includes shown, '@'
  end

  def test_status_0_is_a_transport_failure
    ENV['GNARLY_PETS_APIKEY'] = 'status-zero-key'
    st = VoxgigStation::Station.new('config' => nil)
    synthesized = { 'status' => 0, 'statusText' => 'SocketError: boom',
                    'headers' => {}, 'json' => -> { nil }, 'body' => nil }
    b = bind(st, ->(_c, _u, _d) { [synthesized, nil] })

    res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => {})
    assert_nil err
    assert_equal 0, res['status']
    # Nothing was placed in the URL, so the response comes back untouched.
    assert_same synthesized, res

    http = st.events.select { |e| 'http' == e['kind'] }
    errs = st.events.select { |e| 'error' == e['kind'] }
    assert_equal 1, http.length
    assert_equal 0, http[0]['http']['status']
    assert_equal 1, errs.length
    assert_includes errs[0]['err']['message'], 'SocketError'
  end

  def test_a_status_0_response_after_a_url_placement_is_scrubbed
    ENV['GNARLY_PETS_APIKEY'] = 'tok!en 1'
    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, lambda { |_c, u, _d|
      [{ 'status' => 0, 'statusText' => 'SocketError: GET ' + u,
         'headers' => {}, 'json' => -> { nil }, 'body' => 'GET ' + u,
         'err' => FakeSdkError.new('failed: GET ' + u) }, nil]
    })

    url = 'http://localhost:8903/api/pet?apikey=%5Bstation%3Agnarly-pets%5D'
    res, err = b[:utility].fetcher.call(b[:ctx], url,
      'url' => url, 'method' => 'GET', 'headers' => {})
    assert_nil err
    assert_equal 0, res['status']
    [res['statusText'], res['body'], res['err'].message].each do |text|
      refute_includes text, 'tok%21en%201'
      assert_includes text, '[redacted]'
    end
    refute_includes JSON.generate(st.events), 'tok%21en%201'
  end

  def test_an_error_quoting_only_the_fetchdef_url_is_scrubbed
    ENV['GNARLY_PETS_APIKEY'] = 'tok!en 1'
    url = 'http://localhost:8903/api/pet'
    defurl = url + '?apikey=%5Bstation%3Agnarly-pets%5D'
    inners = {
      'string' => ->(_c, _u, d) { [nil, 'SocketError: GET ' + d['url']] },
      'raised' => ->(_c, _u, d) { raise IOError, 'failed: GET ' + d['url'] },
    }
    inners.each do |shape, inner|
      st = VoxgigStation::Station.new('config' => nil)
      b = bind(st, inner)
      err = begin
        b[:utility].fetcher.call(b[:ctx], url,
          'url' => defurl, 'method' => 'GET', 'headers' => {})[1]
      rescue IOError => e
        e
      end
      message = err.is_a?(String) ? err : err.message
      refute_includes message, 'tok%21en%201', shape
      assert_includes message, '[redacted]', shape
    end
  end

  def test_hosts_policy_denies_off_list_egress
    ENV['GNARLY_PETS_APIKEY'] = 'k'
    st = VoxgigStation::Station.new('config' => {
      'station' => 1,
      'profiles' => { 'default' => { 'sdk' => {
        'gnarly-pets' => { 'policy' => { 'hosts' => ['api.other.example'] } },
      } } },
    })
    called = false
    b = bind(st, ->(_c, _u, _d) { called = true; [okres, nil] })

    _res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => {})
    refute called
    assert_equal 'station_host_allow', err.code
    errs = st.events.select { |e| 'error' == e['kind'] }
    assert_equal 'station_host_allow', errs[0]['err']['code']
  end

  def mode_request(policy, mode = 'live')
    ENV['GNARLY_PETS_APIKEY'] = 'k'
    st = VoxgigStation::Station.new('config' => {
      'station' => 1,
      'profiles' => { 'default' => { 'sdk' => { 'gnarly-pets' => { 'policy' => policy } } } },
    })
    called = false
    b = bind(st, ->(_c, _u, _d) { called = true; [okres, nil] })
    b[:client].mode = mode
    _res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => {})
    [st, err, called]
  end

  def test_policy_mode_block_refuses_with_its_own_code
    st, err, called = mode_request('mode' => 'block')
    refute called
    assert_equal 'station_blocked', err&.code
    assert_includes err.message, 'mode "block"'
    errs = st.events.select { |e| 'error' == e['kind'] }
    assert_equal ['station_blocked'], errs.map { |e| e['err']['code'] }
  end

  def test_policy_mode_block_wins_over_hosts_that_admit_the_host
    _st, err, called = mode_request('mode' => 'block', 'hosts' => ['localhost'])
    refute called
    assert_equal 'station_blocked', err&.code
  end

  def test_policy_modes_that_need_a_proxy_fail_station_no_proxy
    %w[record replay mock].each do |mode|
      _st, err, called = mode_request('mode' => mode)
      refute called, mode
      assert_equal 'station_no_proxy', err&.code, mode
    end
  end

  def test_policy_mode_live_or_absent_passes_and_only_live_is_gated
    [[{ 'mode' => 'live' }, 'live'], [{}, 'live'], [{ 'mode' => 'block' }, 'test']].each do |policy, mode|
      _st, err, called = mode_request(policy, mode)
      assert_nil err, policy.inspect
      assert called, policy.inspect
    end
  end

  # An IPv6 host keeps its brackets, and neither a port nor the userinfo,
  # a raw `@` in its password among it, reaches the host.
  def test_hosts_policy_compares_the_hostname_url_hostname_reads
    ENV['GNARLY_PETS_APIKEY'] = 'k'
    [
      ['[::1]', 'http://[::1]:8080/x', true],
      ['[::1]', 'http://[::2]:8080/x', false],
      ['api.test', 'https://api.test:443/x', true],
      ['api.test', 'https://evil.test:443/x', false],
      ['api.test', 'https://u:p@ss@api.test/x', true],
      ['api.test', 'https://api.test:x@evil.test/x', false],
      ['api.test', 'https://API.TEST/x', true],
      ['api.test', 'https://EVIL.TEST/x', false],
    ].each do |host, url, allowed|
      st = VoxgigStation::Station.new('config' => {
        'station' => 1,
        'profiles' => { 'default' => { 'sdk' => {
          'gnarly-pets' => { 'policy' => { 'hosts' => [host] } },
        } } },
      })
      b = bind(st, ->(_c, _u, _d) { [okres, nil] })
      _res, err = b[:utility].fetcher.call(b[:ctx], url, 'method' => 'GET', 'headers' => {})
      if allowed
        assert_nil err, host + ' against ' + url
      else
        assert_equal 'station_host_allow', err&.code, host + ' against ' + url
      end
    end
  end

  # The rb SDK follows a GET's redirect itself unless told otherwise.
  def test_hosts_policy_sends_manual_redirects
    ENV['GNARLY_PETS_APIKEY'] = 'k'
    st = VoxgigStation::Station.new('config' => {
      'station' => 1,
      'profiles' => { 'default' => { 'sdk' => {
        'gnarly-pets' => { 'policy' => { 'hosts' => ['localhost'] } },
      } } },
    })
    log = []
    b = bind(st, ->(_c, _u, d) { log << d; [okres, nil] })
    fetchdef = { 'method' => 'GET', 'headers' => {} }
    b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/api/pet', fetchdef)
    assert_equal 'manual', log[0]['redirect']
    refute fetchdef.key?('redirect'), "the SDK's own fetchdef is left as it was"
    st.close
  end

  def test_require_proxy_fails_on_the_operation_path
    ENV['GNARLY_PETS_APIKEY'] = 'k'
    st = VoxgigStation::Station.new('config' => nil, 'proxy' => 'require')
    # Construction succeeds (non-blocking open, design station.md 2.1)...
    b = bind(st, ->(_c, _u, _d) { [okres, nil] })
    # ...and every operation fails closed.
    _res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => {})
    assert_equal 'station_no_proxy', err.code
  end

  def test_missing_secret_is_no_value_on_the_op_path
    st = VoxgigStation::Station.new('config' => nil)
    b = bind(st, ->(_c, _u, _d) { [okres, nil] })

    _res, err = b[:utility].fetcher.call(b[:ctx], 'http://localhost:8903/x',
      'method' => 'GET', 'headers' => { 'authorization' => PLACEHOLDER })
    assert_equal 'station_secret_no_value', err.code
    errs = st.events.select { |e| 'error' == e['kind'] }
    assert_equal 1, errs.length
    assert_equal 'station_secret_no_value', errs[0]['err']['code']
  end

  def test_secret_option_overrides_the_default_name
    ENV['CUSTOM_TOKEN'] = 'custom-9'
    begin
      st = VoxgigStation::Station.new('config' => nil)
      client = FakeClient.new
      utility = FakeUtility.new
      seen = nil
      utility.fetcher = ->(_c, _u, d) { seen = d['headers']['authorization']; [okres, nil] }
      options = { 'apikey' => '', 'base' => 'http://localhost:8903',
                  'feature' => { 'station' => { 'active' => true, 'secret' => 'custom.token' } } }
      client.options = options
      ctx = FakeCtx.new(client, utility, options, CONFIG.dup)
      feature = VoxgigStation.adapter_feature(st, {})
      client.features << feature
      feature.init(ctx, options['feature']['station']
        .merge('station' => st, 'calleropts' => {}))

      _res, err = utility.fetcher.call(ctx, 'http://localhost:8903/x',
        'method' => 'GET', 'headers' => { 'authorization' => PLACEHOLDER })
      assert_nil err
      assert_equal 'custom-9', seen
    ensure
      ENV.delete('CUSTOM_TOKEN')
    end
  end

  # --- events (design station.md 6) ---

  def test_ring_overflow_drops_oldest_and_counts
    buffer = VoxgigStation::EventBuffer.new(3)
    5.times { |i| buffer.emit('t' => i, 'kind' => 'station') }
    assert_equal [2, 3, 4], buffer.events.map { |e| e['t'] }
    assert_equal({ 'buffered' => 3, 'dropped' => 2 }, buffer.status)
  end

  def test_tap_serializes_and_unsubscribes
    buffer = VoxgigStation::EventBuffer.new
    seen = []
    unsub = buffer.tap(->(ev) { seen << ev['t'] })
    raising = buffer.tap(->(_ev) { raise 'tap failure never fails the op' })
    buffer.emit('t' => 1, 'kind' => 'station')
    unsub.call
    raising.call
    buffer.emit('t' => 2, 'kind' => 'station')
    assert_equal [1], seen
  end

  # --- profile selection (design station.md 3.5) ---

  def test_env_profile_selected_unless_opt_wins
    ENV['VOXGIG_STATION_PROFILE'] = 'prod'
    assert_equal 'prod', VoxgigStation.select_profile(nil)
    assert_equal 'stage', VoxgigStation.select_profile('stage')
    ENV.delete('VOXGIG_STATION_PROFILE')
    assert_equal 'default', VoxgigStation.select_profile(nil)
  end

  # --- the config shape, as data (design station.md 4) ---

  # The two block specs are ONE grammar written twice; a drift between
  # them is how `api` and `sdk` stop accepting the same keys.
  def test_shape_block_specs_are_identical
    child = VoxgigStation.config_shape['profiles']['`$CHILD`']
    assert_equal child['api']['`$CHILD`'], child['sdk']['`$CHILD`']
  end

  # `$OPEN` re-opens a map where a foreign grammar must pass through, and
  # the only foreign grammar in this shape is a feature's own options.
  # Anywhere else it would be a hole in the unexpected-key check that 4.2
  # exists to keep live.
  def test_shape_open_nodes_are_only_the_three_feature_entries
    found = []
    walk = lambda do |node, path|
      if node.is_a?(Hash)
        found << path if node.key?('`$OPEN`')
        node.each { |k, v| walk.call(v, path + '.' + k.to_s) }
      elsif node.is_a?(Array)
        node.each_with_index { |v, i| walk.call(v, path + '.' + i.to_s) }
      end
    end
    walk.call(VoxgigStation.config_shape, '')

    assert_equal [
      '.profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`',
      '.profiles.`$CHILD`.feature.`$CHILD`',
      '.profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`',
    ], found.sort
  end

  # struct's validate CONSUMES the spec it walks, so a shared constant
  # would validate the second config against a spec the first had eaten.
  def test_config_shape_is_a_fresh_copy_every_call
    a = VoxgigStation.config_shape
    b = VoxgigStation.config_shape
    refute_same a, b
    assert_equal a, b
    a['profiles'] = 'eaten'
    refute_equal a, VoxgigStation.config_shape
  end

  # An installed station has no spec/ above it, so it carries the shape
  # as data. `make sync-shape` writes the copy.
  def test_the_library_carries_the_spec_file_byte_for_byte
    carried = File.join(HERE, '..', 'lib', 'voxgig_station', 'config-shape.json')
    assert_equal File.binread(specfile('config-shape.json')), File.binread(carried),
                 'run make sync-shape'
  end

  def test_the_shape_loads_with_no_checkout_beside_the_library
    Dir.mktmpdir do |tmp|
      FileUtils.cp_r(File.join(HERE, '..', 'lib'), tmp)
      libs = [File.join(tmp, 'lib'),
              File.join(sibling('sekreto', 'ruby/lib/voxgig_sekreto.rb'), 'ruby', 'lib'),
              File.join(sibling('plugin', 'ruby/lib/voxgig_plugin.rb'), 'ruby', 'lib'),
              File.join(VoxgigStation.structhome, 'ruby')]
      env = { 'RUBYLIB' => nil, 'STRUCT_HOME' => nil, 'SEKRETO_HOME' => nil, 'PLUGIN_HOME' => nil }
      code = <<~'RUBY'
        require 'voxgig_station'
        begin
          VoxgigStation::Station.new('config' => { 'station' => 1, 'profiles' => {
            'default' => { 'sdk' => { 'pad' => { 'actve' => true } } } } })
          puts 'accepted'
        rescue VoxgigStation::StationError => e
          puts $LOADED_FEATURES.grep(%r{/voxgig_station/shape[.]rb\z}).first
          puts e.code
        end
      RUBY
      out, err, status = Open3.capture3(env, RbConfig.ruby, *libs.flat_map { |l| ['-I', l] },
                                        '-e', code, chdir: tmp)
      assert status.success?, err
      where, code = out.split("\n")
      assert_equal File.realpath(File.join(tmp, 'lib', 'voxgig_station', 'shape.rb')),
                   File.realpath(where)
      assert_equal 'station_config_invalid', code
    end
  end

  # The timing rule, asserted rather than inferred (4.2): `active` is the
  # one block default that must NOT be synthesized before the merge, and
  # it is exactly the one that is not a container.
  def test_block_defaults_and_merge_sensitive_agree
    assert_equal ['active'], VoxgigStation::MERGE_SENSITIVE

    VoxgigStation::MERGE_SENSITIVE.each do |k|
      assert VoxgigStation::BLOCK_DEFAULTS.key?(k),
        'merge-sensitive key with no default: ' + k
    end

    VoxgigStation::BLOCK_DEFAULTS.each do |k, mk|
      v = mk.call
      next if v.is_a?(Hash) || v.is_a?(Array)

      assert_includes VoxgigStation::MERGE_SENSITIVE, k
    end
  end

  def test_normalize_config_never_mutates_the_input
    raw = { 'station' => 1,
            'profiles' => { 'default' => { 'sdk' => { 'solar' => {} } } } }
    before = JSON.generate(raw)

    out = VoxgigStation.normalize_config(raw)

    assert_equal before, JSON.generate(raw)
    refute_same raw, out
    assert_equal true, out['profiles']['default']['sdk']['solar']['active']
    assert_equal({ 'providers' => [{ 'kind' => 'env' }] },
      out['profiles']['default']['secrets'])
  end

  # A node that is not the kind it expects is LEFT ALONE for validate to
  # reject with a message that names the path.
  def test_normalize_config_returns_non_map_input_untouched
    assert_equal 7, VoxgigStation.normalize_config(7)
    assert_nil VoxgigStation.normalize_config(nil)
    assert_equal [], VoxgigStation.normalize_config([])
  end

  def test_open_fails_on_a_malformed_config_with_every_error_at_once
    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation::Station.new('config' => {
        'station' => 1,
        'profiles' => { 'default' => { 'sdk' => {
          'a' => { 'bass' => 1 }, 'b' => { 'tuba' => 2 },
        } } },
      })
    end
    assert_equal 'station_config_invalid', err.code
    assert_includes err.message, 'sdk.a: bass'
    assert_includes err.message, 'sdk.b: tuba'
  end

  def test_load_config_wraps_a_json_parse_failure
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'station.json'), '{ not json')
      err = assert_raises(VoxgigStation::StationError) do
        VoxgigStation.load_config(dir)
      end
      assert_equal 'station_config_invalid', err.code
      assert_includes err.message, 'is not valid JSON'
    end
  end

  def test_load_config_refuses_an_unpaired_surrogate_escape
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'station.json')
      File.write(file, '{ "station": 1, "profiles": { "x\\ud800": {} } }')
      err = assert_raises(VoxgigStation::StationError) do
        VoxgigStation.load_config(dir)
      end
      assert_equal 'station_config_invalid', err.code
      assert_equal 'station_config_invalid: station.json at ' + file +
                   ' has an unpaired surrogate escape in "x\\ud800"', err.message
    end
  end

  # The corpus is JSON text, so it cannot carry these bytes.
  def test_load_config_reads_utf8_and_refuses_text_that_is_not
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'station.json')
      doc = lambda do |note|
        '{ "station": 1, "profiles": { "default": { "sdk": { "joplin": { "options": { "note": "'.b +
          note.b + '" } } } } } }'.b
      end

      File.binwrite(file, doc.call("\u00e9\u{1F600}"))
      note = VoxgigStation.load_config(dir).dig('profiles', 'default', 'sdk', 'joplin', 'options', 'note')
      assert_equal ["\u00e9", "\u{1F600}"], note.chars

      {
        stray: "\xE9", overlong: "\xC0\xAF", surrogate: "\xED\xA0\x80",
        outofrange: "\xF4\x90\x80\x80", truncated: "\xF0\x9F\x98"
      }.each do |shape, bytes|
        File.binwrite(file, doc.call(bytes.b))
        err = assert_raises(VoxgigStation::StationError, shape.to_s) { VoxgigStation.load_config(dir) }
        assert_equal "station_config_invalid: station.json at #{file} is not UTF-8", err.message, shape.to_s
      end

      File.binwrite(file, "\xEF\xBB\xBF".b + doc.call('ok'))
      err = assert_raises(VoxgigStation::StationError) { VoxgigStation.load_config(dir) }
      assert_includes err.message, ' is not valid JSON: '
    end
  end

  # --- the factory table (design station.md 6.2) ---

  def test_provide_is_idempotent_for_one_pair_and_conflicts_on_another
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)

    assert_equal ['solar'], VoxgigStation.provided
    # NORMALIZED AT PROVIDE TIME, so check() can validate without
    # constructing anything.
    assert_equal 'solar', VoxgigStation.factory_for('solar')[:descriptor]['slug']

    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation::Station.provide('solar',
        'construct' => ->(o) { SolarSDK.new(o) }, 'config' => SOLAR_CONFIG)
    end
    assert_equal 'station_factory_conflict', err.code
  end

  def test_descriptor_carries_feature_options_and_transport
    d = VoxgigStation.normalize_descriptor(SOLAR_CONFIG, nil)[:descriptor]

    retryrow = d['features'].find { |f| 'retry' == f['name'] }
    assert_equal({ 'max' => 1, 'wait' => 100 }, retryrow['options'])

    testrow = d['features'].find { |f| 'test' == f['name'] }
    assert_equal 'base', testrow['transport']
    refute testrow.key?('options')

    assert_equal true, retryrow['strict']
    refute testrow.key?('strict')
  end

  def test_an_undeclared_key_is_refused_only_when_strict
    d = VoxgigStation.normalize_descriptor(SOLAR_CONFIG, nil)[:descriptor]
    faults = VoxgigStation.check_features({ 'retry' => { 'retires' => 5 } }, d)
    assert_equal ['retires'], faults.map { |f| f['key'] }

    # ratelimit carries no `strict`, which sdkgen reads as false.
    assert_equal [], VoxgigStation.check_features({ 'ratelimit' => { 'rat' => 5 } }, d)
  end

  def test_a_native_callable_is_a_function_option
    d = { 'features' => [{
      'name' => 'retry', 'active' => false, 'options' => { 'active' => false },
      'optspec' => { 'sleep' => '`$FUNCTION`', 'label' => '`$STRING`' }, 'strict' => false,
    }] }
    [proc { |ms| ms }, ->(ms) { ms }, 1.method(:+)].each do |sleep|
      assert_equal [], VoxgigStation.check_features({ 'retry' => { 'sleep' => sleep } }, d),
                   sleep.class.name
    end
    assert_equal 1, VoxgigStation.check_features({ 'retry' => { 'sleep' => 'fast' } }, d).length
    assert_equal 1, VoxgigStation.check_features({ 'retry' => { 'label' => -> {} } }, d).length
  end

  def test_an_optspec_key_is_declared_and_type_checked
    d = { 'features' => [{
      'name' => 'test', 'active' => false, 'options' => { 'active' => false },
      'optspec' => { 'entity' => '`$MAP`', 'net' => '`$MAP`' }, 'strict' => false,
    }] }
    assert_equal [], VoxgigStation.check_features(
      { 'test' => { 'active' => true, 'entity' => { 'note' => {} },
                    'net' => { 'offline' => true } } }, d)

    faults = VoxgigStation.check_features({ 'test' => { 'net' => 'offline' } }, d)
    assert_includes faults[0]['message'], 'expects map, but found string'
    faults = VoxgigStation.check_features({ 'test' => { 'net' => [{ 'b' => 1.0, 'a' => 2 }] } }, d)
    assert_includes faults[0]['message'], 'found list: [{"b":1,"a":2}]'
  end

  # --- the ref grammar (design station.md 6.1) ---

  def test_instance_name_and_tag_grammars
    assert VoxgigStation.check_instance_name('@acme/solar')
    refute VoxgigStation.check_instance_name('9solar')
    refute VoxgigStation.check_instance_name('')

    # The empty tag is an ordinary tag; a tag MAY start with a digit
    # (auto-tagging assigns integers) and admits neither `@` nor `/`.
    assert VoxgigStation.check_instance_tag('')
    assert VoxgigStation.check_instance_tag('1')
    refute VoxgigStation.check_instance_tag('a/b')
    refute VoxgigStation.check_instance_tag('a@b')
  end

  # --- the loader (design station.md 6.3) ---

  def test_check_package_rejects_anything_that_is_not_a_module_name
    ['', '.', './x', '/abs/x', '~/x', 'pkg/../../escape',
     'http://x/y', 'a\\b'].each do |bad|
      err = assert_raises(VoxgigStation::StationError) do
        VoxgigStation.check_package('solar', bad)
      end
      assert_equal 'station_sdk_load', err.code, 'accepted: ' + bad.inspect
    end

    assert_equal '@acme/solar-sdk',
      VoxgigStation.check_package('solar', '@acme/solar-sdk')
    assert_equal 'solar_sdk', VoxgigStation.check_package('solar', 'solar_sdk')
  end

  def test_camelify_is_the_second_attempt_export_name
    assert_equal 'StripeEu', VoxgigStation.camelify('stripe-eu')
    assert_equal 'VoxgigSolardemo', VoxgigStation.camelify('voxgig_solardemo')
  end

  def test_factory_from_module_reads_the_constructor_and_the_config
    factory = VoxgigStation.factory_from_module('solar', RetroPackage)
    assert_same SOLAR_CONFIG, factory[:config]
    client = factory[:construct].call('base' => 'http://x')
    assert_instance_of RetroPackage::SDK, client
    assert_equal 'http://x', client.options['base']
  end

  def test_factory_from_module_names_what_it_tried
    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation.factory_from_module('solar', CtorlessPackage)
    end
    assert_equal 'station_sdk_load', err.code
    assert_includes err.message, 'tried [SDK, SolarSDK]'

    err2 = assert_raises(VoxgigStation::StationError) do
      VoxgigStation.factory_from_module('solar', ConfiglessPackage)
    end
    assert_equal 'station_sdk_load', err2.code
    assert_includes err2.message, '`config` singleton'
  end

  def test_factory_from_module_reads_a_generated_config_module
    factory = VoxgigStation.factory_from_module('solar', GenPackage)
    assert_same SOLAR_CONFIG, factory[:config]
    assert_instance_of GenPackage::SolarSDK, factory[:construct].call({})

    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation.factory_from_module('broken', GenPackage)
    end
    assert_equal 'station_sdk_load', err.code
    assert_includes err.message, 'config could not be read: no config for you'
  end

  def test_the_loader_requires_a_generated_package_that_registers_nothing
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'fake_genpad_sdk.rb'), <<~RB)
        class GenpadSDK
          attr_reader :options

          def initialize(options)
            @options = options
          end
        end

        module GenpadConfig
          def self.shared_config
            { 'main' => { 'name' => 'Genpad', 'slug' => 'genpad',
                          'version' => '0.2.0', 'target' => 'rb' } }
          end
        end
      RB

      # This file's top-level CONFIG stands in for an application's own,
      # which must not be taken for the SDK's.
      assert Object.const_defined?(:CONFIG, false)

      $LOAD_PATH.unshift(dir)
      begin
        st = solar_station(
          'api' => { 'genpad' => { 'package' => 'fake_genpad_sdk' } },
          'sdk' => { 'genpad' => {} })

        client = st.sdk('genpad')
        assert_equal 'GenpadSDK', client.class.name
        assert_equal '0.2.0', VoxgigStation.factory_for('genpad')[:descriptor]['version']
      ensure
        $LOAD_PATH.delete(dir)
      end
    end
  end

  # The whole loop: a config names a package, station requires it, the
  # package self-registers, and sdk() gets a client.
  def test_the_loader_requires_a_package_that_self_registers
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'fake_loadme_sdk.rb'), <<~RB)
        require 'voxgig_station'

        class LoadmeSDK
          attr_reader :options

          def initialize(options)
            @options = options
          end
        end

        VoxgigStation.provide('loadme',
          'construct' => ->(o) { LoadmeSDK.new(o) },
          'config' => { 'main' => { 'name' => 'Loadme', 'slug' => 'loadme',
                                    'version' => '0.1.0', 'target' => 'rb' } })
      RB

      $LOAD_PATH.unshift(dir)
      begin
        st = solar_station(
          'api' => { 'loadme' => { 'package' => 'fake_loadme_sdk' } },
          'sdk' => { 'loadme' => {} })

        client = st.sdk('loadme')
        assert_equal 'LoadmeSDK', client.class.name
        assert_includes VoxgigStation.provided, 'loadme'
      ensure
        $LOAD_PATH.delete(dir)
      end
    end
  end

  # `package` names CODE TO LOAD, and a user-level file sits outside the
  # repo's review boundary - so that one key is ignored with a warning
  # while everything else in the config still applies.
  def test_loader_package_is_ignored_outside_the_repo_boundary
    st = VoxgigStation::Station.new(
      'config' => { 'station' => 1,
                    'profiles' => { 'default' => { 'sdk' => { 'solar' => {} } } } },
      'repo_scoped' => false)

    assert_nil st.loader_package('solar', 'package' => 'solar_sdk')
    warns = st.events.select do |e|
      e.dig('meta', 'warn').to_s.include?('ignoring `package`')
    end
    assert_equal 1, warns.length
    assert_equal 'solar', warns[0]['api']
  end

  def test_load_false_disables_the_loader
    st = VoxgigStation::Station.new(
      'config' => { 'station' => 1,
                    'profiles' => { 'default' => { 'sdk' => { 'solar' => {} } } } },
      'load' => false)

    assert_nil st.loader_package('solar', 'package' => 'solar_sdk')
    assert_nil st.load
  end

  def test_config_scope_and_repo_scoped_precedence
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'station.json'), JSON.generate('station' => 1))
      assert_equal 'repo', VoxgigStation.config_scope(dir)
    end

    # An in-code config is repo-scoped by construction - the application
    # wrote it. EXPLICIT STILL WINS, which is the precedence bug this
    # pins: inferring first makes `repo_scoped: false` unsettable for any
    # caller passing a config in code.
    assert_equal true,
      VoxgigStation::Station.new('config' => { 'station' => 1 }).repo_scoped
    assert_equal false,
      VoxgigStation::Station.new('config' => { 'station' => 1 },
        'repo_scoped' => false).repo_scoped
  end

  # --- the declarative front door (design station.md 6) ---

  def test_sdk_constructs_once_and_caches
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => {} })

    a = st.sdk('solar')
    b = st.sdk('solar')

    assert_same a, b
    assert_equal '[station:solar]', a.options['apikey']
    assert_equal 1, st.plugins.length
    assert_equal 'solar', st.plugins[0]['name']
    assert_equal 'solar', st.plugins[0]['api']
    assert_equal 'solar.apikey', st.plugins[0]['secretname']
  end

  # create() is UNCACHED and registers under an auto-assigned integer
  # tag; the SECRET NAME follows the DECLARED instance the tag stands
  # for, so every per-request client shares one broker cache entry.
  def test_create_auto_tags_and_keeps_the_declared_secret_name
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => {} })

    one = st.create('solar')
    two = st.create('solar')

    refute_same one, two
    assert_equal ['solar$1', 'solar$2'], st.plugins.map { |p| p['name'] }.sort
    assert_equal '[station:solar$1]', one.options['apikey']
    st.plugins.each { |p| assert_equal 'solar.apikey', p['secretname'] }
    assert_equal 'solar', st.declared_ref('solar$1')
  end

  # THE REGISTRY ALONE IS NOT ENOUGH: declaration reserves a name
  # whether or not it has been built.
  def test_auto_tag_skips_a_declared_instance
    st = solar_station('sdk' => { 'solar' => {}, 'solar$1' => {} })
    assert_equal 'solar$2', st.auto_tag('solar')
  end

  def test_build_errors_name_the_remedies
    st = solar_station('sdk' => { 'solar' => {}, 'dark' => { 'active' => false } })

    e1 = assert_raises(VoxgigStation::StationError) { st.sdk('nope') }
    assert_equal 'station_no_instance', e1.code
    assert_includes e1.message, 'declared: [dark, solar]'

    e2 = assert_raises(VoxgigStation::StationError) { st.sdk('dark') }
    assert_equal 'station_instance_inactive', e2.code

    e3 = assert_raises(VoxgigStation::StationError) { st.sdk('solar') }
    assert_equal 'station_no_factory', e3.code
    assert_includes e3.message, 'Station.provide("solar", ...)'
    assert_includes e3.message, 'api.solar.package'
  end

  # 8.5 runs on EVERY path to a constructor, not only in check(): an
  # unknown option like `retry.retires` is accepted and silently ignored
  # by the SDK's own `$OPEN` feature spec, so nothing else looks.
  def test_a_feature_typo_fails_the_build
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station(
      'sdk' => { 'solar' => { 'feature' => { 'retry' => { 'retires' => 5 } } } })

    err = assert_raises(VoxgigStation::StationError) { st.sdk('solar') }
    assert_equal 'station_feature_option', err.code
    assert_includes err.message, 'declares no option "retires"'
    assert_includes err.message, '[max, wait]'
  end

  def test_an_unknown_feature_fails_the_build
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => { 'feature' => { 'bogus' => {} } } })

    err = assert_raises(VoxgigStation::StationError) { st.sdk('solar') }
    assert_equal 'station_feature_unknown', err.code
    assert_includes err.message, 'the SDK has no feature "bogus"'
  end

  def test_a_feature_option_of_the_wrong_kind_fails_the_build
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station(
      'sdk' => { 'solar' => { 'feature' => { 'retry' => { 'max' => 'lots' } } } })

    err = assert_raises(VoxgigStation::StationError) { st.sdk('solar') }
    assert_equal 'station_feature_option', err.code
    assert_includes err.message, 'expects number, but found string: "lots"'
  end

  # The composed feature map reaches the constructor in ORDER, with the
  # reserved keys stripped and station's own entry dropped (it is
  # composed after the user merge by options(), and always wins).
  def test_the_composed_feature_map_reaches_the_constructor
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => { 'feature' => {
      'debug' => { 'level' => 2 },
      'retry' => { 'max' => 3, 'order' => { 'before' => 'debug' } },
    } } })

    client = st.sdk('solar')
    listed = client.options['feature']
    fmap = byname(listed)

    # Init order, innermost first: debug inside retry, station placed.
    assert_equal ['station', 'debug', 'retry'], listed.map { |f| f['name'] }
    assert_equal({ 'active' => true, 'max' => 3 }, fmap['retry'])
    assert_equal true, fmap['station']['active']
  end

  # A hash would have been sorted by name by the generated make_options.
  def test_a_constraint_the_alphabet_disagrees_with_decides_the_order
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => { 'feature' => {
      'retry' => {}, 'debug' => { 'order' => { 'after' => 'retry' } },
    } } })

    assert_equal ['station', 'debug', 'retry'],
      st.sdk('solar').options['feature'].map { |f| f['name'] }
  end

  def test_create_feature_overrides_are_the_last_source_of_the_merge
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => { 'feature' => {
      'retry' => { 'max' => 2 },
    } } })

    tuned = st.create('solar', 'feature' => {
      'retry' => { 'max' => 5 }, 'debug' => { 'order' => { 'before' => 'retry' } },
    })
    assert_equal({ 'active' => true, 'max' => 5 }, byname(tuned.options['feature'])['retry'])
    assert_equal ['station', 'retry', 'debug'], tuned.options['feature'].map { |f| f['name'] }

    listed = st.create('solar', 'feature' => [{ 'name' => 'retry', 'max' => 7 }])
    assert_equal 7, byname(listed.options['feature'])['retry']['max']
  end

  def test_create_holds_the_calls_own_order_against_stations_pin
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar$t' => {} })

    [{ 'retry' => { 'order' => { 'after' => 'station' } } },
     [{ 'name' => 'debug', 'order' => { 'band' => 150 } }]].each do |feature|
      err = assert_raises(VoxgigStation::StationError) do
        st.create('solar$t', 'feature' => feature)
      end
      assert_equal 'station_feature_order', err.code
    end

    kept = st.create('solar$t', 'feature' => [
      { 'name' => 'retry', 'active' => true },
      { 'name' => 'debug', 'order' => { 'before' => 'station' } },
    ])
    assert_equal ['station', 'debug', 'retry'], kept.options['feature'].map { |f| f['name'] }
  end

  def test_create_checks_the_calls_own_features_before_constructing
    built = []
    VoxgigStation::Station.provide('solar', 'config' => SOLAR_CONFIG,
      'construct' => ->(options) { built << options; SolarSDK.new(options) })
    st = solar_station('sdk' => { 'solar$t' => {} })

    err = assert_raises(VoxgigStation::StationError) do
      st.create('solar$t', 'feature' => { 'ratelimt' => { 'active' => true } })
    end
    assert_equal 'station_feature_unknown', err.code
    err = assert_raises(VoxgigStation::StationError) do
      st.create('solar$t', 'feature' => [{ 'name' => 'retry', 'retires' => 5 }])
    end
    assert_equal 'station_feature_option', err.code
    assert_empty built

    # station's own entry is the adapter's to read, and SOLAR_CONFIG does
    # not declare it.
    st.create('solar$t', 'feature' => {
      'retry' => { 'max' => 3 }, 'station' => { 'active' => true },
    })
    assert_equal 1, built.length
  end

  def test_features_of_answers_an_auto_tagged_client_from_its_declaration
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station(
      'api' => { 'solar' => { 'feature' => { 'retry' => { 'active' => true, 'max' => 1 } } } },
      'sdk' => { 'solar$eu' => { 'feature' => { 'retry' => { 'max' => 4 } } } })

    client = st.create('solar$eu')
    assert_equal 4, byname(client.options['feature'])['retry']['max']

    view = st.features_of('solar$1')
    assert_equal 4, view['merged']['retry']['max']
    assert_equal 'default.sdk', view['from']['retry']['max']
    assert_equal 'default.api', view['from']['retry']['active']
  end

  # --- features_of and the fleet view (design station.md 8.7) ---

  def test_features_of_reports_the_merge_with_provenance
    st = solar_station(
      'feature' => { 'retry' => { 'max' => 1, 'wait' => 100 } },
      'api' => { 'solar' => { 'feature' => { 'retry' => { 'max' => 2 } } } },
      'sdk' => { 'solar$eu' => { 'feature' => {
        'retry' => { 'max' => 3 }, 'debug' => { 'level' => 2 },
      } } })

    view = st.features_of('solar$eu')

    assert_equal({ 'max' => 3, 'wait' => 100 }, view['merged']['retry'])
    assert_equal 'default.sdk', view['from']['retry']['max']
    assert_equal 'default.feature', view['from']['retry']['wait']
    # OUTERMOST FIRST, and the implicit station row is innermost.
    assert_equal ['retry', 'debug', 'station'], view['ordered']
  end

  # The overlay profile outranks the block level, one level down from
  # 3.3's rule.
  def test_features_of_lets_the_profile_outrank_the_block
    st = VoxgigStation::Station.new(
      'profile' => 'prod',
      'config' => { 'station' => 1, 'profiles' => {
        'default' => { 'sdk' => { 'solar' => {
          'feature' => { 'debug' => { 'level' => 3 } },
        } } },
        'prod' => { 'feature' => { 'debug' => { 'level' => 1 } } },
      } })

    view = st.features_of('solar')
    assert_equal({ 'level' => 1 }, view['merged']['debug'])
    assert_equal 'prod.feature', view['from']['debug']['level']
  end

  # Policy is ENFORCEMENT, not a default: it wins on exactly the keys it
  # sets, and other tuning keys survive beside it.
  def test_policy_budget_composes_the_ratelimit_feature
    st = solar_station('sdk' => { 'solar' => {
      'feature' => { 'ratelimit' => { 'rate' => 99 } },
      'policy' => { 'budget' => { 'rps' => 5, 'concurrency' => 2 } },
    } })

    view = st.features_of('solar')

    assert_equal({ 'rate' => 5, 'active' => true, 'burst' => 2 },
      view['merged']['ratelimit'])
    assert_equal 'policy.budget', view['from']['ratelimit']['rate']
    assert_equal 'policy.budget', view['from']['ratelimit']['burst']
    assert_includes view['ordered'], 'ratelimit'
  end

  def test_features_view_narrows_rows_and_contents_to_one_feature
    st = solar_station('sdk' => {
      'solar' => {},
      'solar$eu' => { 'feature' => { 'debug' => { 'level' => 2 } } },
    })

    rows = st.features('feature' => 'debug')

    assert_equal ['solar$eu'], rows.map { |r| r['instance'] }
    assert_equal({ 'debug' => { 'level' => 2 } }, rows[0]['merged'])
    assert_equal ['debug'], rows[0]['ordered']

    # The string form is the loose "this instance or this api" shorthand.
    assert_equal ['solar', 'solar$eu'],
      st.features('solar').map { |r| r['instance'] }
  end

  # --- instances, check, warm ---

  def test_instances_lists_every_declared_ref
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => {}, 'solar$off' => { 'active' => false } })

    rows = st.instances
    assert_equal ['solar', 'solar$off'], rows.map { |r| r['name'] }
    assert_equal [true, false], rows.map { |r| r['active'] }
    assert_equal [false, false], rows.map { |r| r['live'] }

    st.sdk('solar')
    assert_equal [true, false], st.instances.map { |r| r['live'] }
    assert_equal ['R1', 'none'], st.instances.map { |r| r['rung'] }
  end

  def test_check_turns_deferred_availability_errors_into_one_report
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => {
      'solar' => {}, 'ghost' => {}, 'solar$off' => { 'active' => false },
    })

    res = st.check

    assert_equal ['solar'], res['ok']
    assert_equal ['ghost'], res['failed'].map { |f| f['name'] }
    assert_equal 'station_no_factory', res['failed'][0]['code']
  end

  # check() validates the feature config WITHOUT constructing: the schema
  # arrives with the factory, not with a live client.
  def test_check_reports_a_feature_fault_without_constructing
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station(
      'sdk' => { 'solar' => { 'feature' => { 'retry' => { 'retires' => 5 } } } })

    res = st.check

    assert_equal [], res['ok']
    assert_equal 'station_feature_option', res['failed'][0]['code']
    assert_equal 0, st.plugins.length
  end

  def test_warm_resolves_declared_instances_and_misses_unknown_names
    ENV['SHARED_APIKEY'] = 'w-1'
    st = solar_station(
      'api' => { 'solar' => { 'secret' => 'shared.apikey' } },
      'sdk' => { 'solar' => {}, 'solar$eu' => {} })

    assert_equal({ 'warmed' => ['solar', 'solar$eu'], 'missed' => [] }, st.warm)

    # A NAME NOBODY DECLARED OR REGISTERED IS A MISS, never a lookup - a
    # wider fallback would derive a secret name from a typo and report a
    # nonexistent instance warmed off a shared credential.
    assert_equal({ 'warmed' => [], 'missed' => ['solar$typo'] },
      st.warm(['solar$typo']))
  end

  def test_warm_answers_a_hoisted_credential_for_its_own_instance_alone
    warm = lambda do |values, names|
      st = solar_station(
        'secrets' => { 'providers' => [{ 'kind' => 'memory', 'values' => values }] },
        'api' => { 'solar' => { 'secret' => 'shared.key' } },
        'sdk' => { 'solar$a' => {}, 'solar$b' => {} })
      st.adopt(SolarSDK, 'as' => 'a', 'apikey' => 'sk-resident-a')
      out = st.warm(names)
      st.close
      out
    end

    assert_equal({ 'warmed' => ['solar$a'], 'missed' => ['solar$b'] },
      warm.call({}, ['solar$a', 'solar$b']))
    assert_equal({ 'warmed' => ['solar$a'], 'missed' => ['solar$b'] },
      warm.call({}, ['solar$b', 'solar$a']))
    assert_equal({ 'warmed' => ['solar$a', 'solar$b'], 'missed' => [] },
      warm.call({ 'SHARED_KEY' => 'sk-shared' }, ['solar$a', 'solar$b']))
  end

  def test_warm_asks_for_the_first_name_a_list_of_secret_names_writes
    warm = lambda do |values|
      st = solar_station(
        'secrets' => { 'providers' => [{ 'kind' => 'memory', 'values' => values }] },
        'api' => { 'solar' => { 'secret' => %w[shared.key shared.pass] } },
        'sdk' => { 'solar$a' => {}, 'solar$b' => { 'secret' => [] } })
      out = st.warm
      st.close
      out
    end

    assert_equal({ 'warmed' => ['solar$a', 'solar$b'], 'missed' => [] },
      warm.call('SHARED_KEY' => 'k', 'SOLAR_B_APIKEY' => 'b'))
    assert_equal({ 'warmed' => ['solar$b'], 'missed' => ['solar$a'] },
      warm.call('SHARED_PASS' => 'p', 'SOLAR_B_APIKEY' => 'b'))
    assert_equal({ 'warmed' => ['solar$a'], 'missed' => ['solar$b'] },
      warm.call('SHARED_KEY' => 'k'))
  end

  def test_a_memory_stores_number_is_its_text_and_a_nil_falls_through
    st = solar_station('secrets' => { 'providers' => [
      { 'kind' => 'memory', 'values' => { 'SOLAR_APIKEY' => 1e-7, 'ODD_APIKEY' => nil } },
      { 'kind' => 'memory', 'values' => { 'SOLAR_APIKEY' => 'weaker', 'ODD_APIKEY' => 'odd-key' } },
    ] })
    broker = st.instance_variable_get(:@broker)
    assert_equal '1e-7', broker.value('solar', 'solar.apikey')
    assert_equal 'odd-key', broker.value('odd', 'odd.apikey')
    assert_equal 'k=[redacted]', broker.scrub('k=1e-7')
  end

  def test_an_empty_chain_asks_no_store
    ENV['SOLAR_APIKEY'] = 'from-env'
    st = solar_station('secrets' => { 'providers' => [] })
    err = assert_raises(VoxgigStation::StationError) do
      st.instance_variable_get(:@broker).value('solar', 'solar.apikey')
    end
    assert_equal 'station_secret_no_value', err.code
  end

  def test_a_store_that_cannot_be_read_fails_the_lookup_and_an_absent_one_is_a_miss
    Dir.mktmpdir do |tmp|
      FileUtils.mkdir_p(%w[folder/PAD_APIKEY folder/.env locked/deep].map { |at| "#{tmp}/#{at}" })
      File.symlink("#{tmp}/loop", "#{tmp}/loop")
      File.write("#{tmp}/plain", '')
      File.chmod(0, "#{tmp}/locked")
      # Root enters any folder.
      locked = File.exist?("#{tmp}/locked/deep") ? [] : %w[locked locked/deep]
      unread = %w[loop loop/deep folder] + locked
      (unread + %w[absent/deep plain plain/deep]).each do |at|
        [{ 'kind' => 'file', 'dir' => "#{tmp}/#{at}" },
         { 'kind' => 'dotenv', 'file' => "#{tmp}/#{at}/.env" },
         { 'kind' => 'dotenv', 'file' => "#{tmp}/#{at}" }].each do |store|
          broker = VoxgigStation::SecretBroker.new(
            [store, { 'kind' => 'memory', 'values' => { 'PAD_APIKEY' => 'weaker' } }])
          got = begin
            broker.value('pad', 'pad.apikey')
          rescue VoxgigStation::StationError => e
            assert_includes e.message, 'provider cannot read'
            e.code
          end
          assert_equal unread.include?(at) ? 'station_secret_error' : 'weaker', got, store.inspect
        end
      end
    ensure
      File.chmod(0o700, "#{tmp}/locked")
    end
  end

  def test_a_memory_store_reads_a_map_the_application_fills_in_after_open
    values = { 'SOLAR_APIKEY' => nil }
    st = solar_station('secrets' => { 'providers' => [{ 'kind' => 'memory', 'values' => values }] })
    values['SOLAR_APIKEY'] = 'filled'
    assert_equal 'filled', st.instance_variable_get(:@broker).value('solar', 'solar.apikey')
  end

  def test_warm_skips_inactive_instances_unless_named
    ENV['SOLAR_APIKEY'] = 'w-2'
    st = solar_station('sdk' => { 'solar' => {}, 'solar$off' => { 'active' => false } })

    assert_equal ['solar'], st.warm['warmed']
    # An explicit name is an explicit request.
    assert_equal ['solar$off'], st.warm(['solar$off'])['missed']
  end

  # The broker's resolution cache is keyed by SECRET NAME, so several
  # instances sharing one api-level `secret` cost one round-trip.
  def test_broker_cache_is_keyed_by_secret_name
    ENV['SHARED_APIKEY'] = 'v-1'
    broker = VoxgigStation::SecretBroker.new([{ 'kind' => 'env' }])
    assert_equal 'v-1', broker.value('solar', 'shared.apikey')

    ENV.delete('SHARED_APIKEY')
    assert_equal 'v-1', broker.value('solar$eu', 'shared.apikey')
  end

  # sekreto keeps every kind but its built-ins behind a plugin definition,
  # so this pins that the broker passes the full set. minivault reads no
  # file until a lookup, so the vault need not exist.
  def test_a_profile_naming_a_plugin_kind_opens
    st = VoxgigStation::Station.new('config' => {
      'station' => 1,
      'profiles' => { 'default' => { 'secrets' => { 'providers' => [
        { 'kind' => 'minivault', 'passphrase' => 'p',
          'file' => File.join(Dir.tmpdir, 'station-absent.skmv') },
      ] } } },
    })
    assert_equal 'default', st.status['profile']
  end

  def test_a_held_value_inside_another_held_values_encoded_form
    [['%', 'secret!'], ['secret!', '%']].each do |held|
      broker = VoxgigStation::SecretBroker.new([])
      held.each_with_index { |value, i| broker.hoist("k#{i}", value) }
      assert_equal 'token=[redacted]', broker.scrub('token=secret%21'), held.join(' ')
    end
  end

  def test_forms_that_overlap_in_the_text_are_redacted_as_one_span
    broker = VoxgigStation::SecretBroker.new([])
    broker.hoist('a', 'ab!')
    broker.hoist('b', '!c')
    assert_equal 'x=[redacted]&y=[redacted]', broker.scrub('x=ab%21c&y=!c')
  end

  def test_sekretos_own_redact_cannot_hide_an_encoded_form
    ENV['SCRUB_APIKEY'] = 'abcd'
    broker = VoxgigStation::SecretBroker.new([{ 'kind' => 'env' }])
    assert_equal 'abcd', broker.value('scrub', 'scrub.apikey')
    broker.hoist('other', 'abcd!x')
    assert_equal 'k=[redacted]', broker.scrub('k=abcd%21x')
  ensure
    ENV.delete('SCRUB_APIKEY')
  end

  # A store whose first answer waits for release; later ones come at once.
  def heldstore(answers)
    entered = Queue.new
    released = Queue.new
    calls = []
    store = Object.new
    store.define_singleton_method(:describe) { 'held' }
    store.define_singleton_method(:lookup) do |_name|
      calls << 1
      answer = answers[[calls.size, answers.size].min - 1]
      if 1 == calls.size
        entered << true
        released.pop(timeout: 5)
      end
      answer
    end
    [store, entered, released, calls]
  end

  def test_a_refresh_drops_what_the_broker_cached
    store, _, released, calls = heldstore(%w[one two])
    released << true
    broker = VoxgigStation::SecretBroker.new([store])
    assert_equal 'one', broker.value('p', 'held.apikey')
    assert_equal 'one', broker.value('p', 'held.apikey')
    assert_equal 1, calls.size
    broker.refresh
    assert_equal 'two', broker.value('p', 'held.apikey')
    assert_equal 2, calls.size
  end

  def test_a_lookup_a_refresh_overtook_answers_and_caches_nothing
    store, entered, released, calls = heldstore(%w[old new])
    broker = VoxgigStation::SecretBroker.new([store])
    worker = Thread.new { broker.value('p', 'held.apikey') }
    assert entered.pop(timeout: 5)
    broker.refresh
    released << true
    assert worker.join(5)
    assert_equal 'old', worker.value
    assert_equal 'new', broker.value('p', 'held.apikey')
    assert_equal 'new', broker.value('p', 'held.apikey')
    assert_equal 2, calls.size, 'the broker caches what it read after the refresh'
    assert_equal '[redacted] [redacted]', broker.scrub('old new')
  end

  # --- block_for, policy, options ---

  # An IMPERATIVE instance is named but never written into config, so
  # `profile.sdk` has no block for it - and without this rule the
  # api-level `secret`, `base` and `policy.hosts` never reach it.
  def test_block_for_gives_an_imperative_instance_its_api_block
    st = solar_station('api' => { 'solar' => {
      'policy' => { 'hosts' => ['api.solar.test'] },
    } })

    client = st.connect(SolarSDK, 'as' => 'test')
    refute_nil client

    assert_equal ['solar$test'], st.plugins.map { |p| p['name'] }
    assert_equal ['api.solar.test'], st.block_for('solar$test')['policy']['hosts']
  end

  def test_connect_keeps_as_and_instance_out_of_the_sdk_options
    st = VoxgigStation::Station.new('config' => nil)
    sdk = st.connect(RetroPackage::SDK, 'as' => 'spare', 'base' => 'http://x')
    assert_equal %w[base extend feature], sdk.options.keys.sort
    assert_equal 'spare', sdk.options['feature']['station']['as']

    sdk = st.connect(RetroPackage::SDK, 'instance' => 'solar$spare')
    assert_equal %w[extend feature], sdk.options.keys.sort
    assert_equal 'solar$spare', sdk.options['feature']['station']['instance']
  end

  def test_options_hands_a_named_instance_its_declared_options
    st = solar_station('sdk' => { 'notes' => {
      'base' => 'http://127.0.0.1:9',
      'options' => { 'headers' => { 'x-api-version' => '2022-06-28' }, 'prefix' => '/v1' },
    } })
    assert_equal({ 'base' => 'http://127.0.0.1:9',
                   'headers' => { 'x-api-version' => '2022-06-28' }, 'prefix' => '/v1',
                   'suffix' => '.json' },
                 st.options('notes', 'suffix' => '.json').except('feature'))
    assert_equal({ 'suffix' => '.json' }, st.options('suffix' => '.json').except('feature'))
  end

  def test_options_keeps_the_array_form_with_station_in_its_pinned_place
    st = solar_station('sdk' => {
      'solar' => {}, 'solar$eu' => { 'options' => { 'prefix' => '/eu' } },
    })
    names = ->(feature) { feature.map { |f| f['name'] } }

    bare = st.options('feature' => [{ 'name' => 'retry', 'active' => true }])['feature']
    assert_equal %w[station retry], names.call(bare)
    assert_equal true, bare[0]['active']

    tested = st.options('feature' => [{ 'name' => 'test', 'active' => true },
                                      { 'name' => 'retry', 'active' => true }])['feature']
    assert_equal %w[test station retry], names.call(tested)

    moved = st.options('feature' => [{ 'name' => 'retry', 'active' => true },
                                     { 'name' => 'station', 'instance' => 'solar$eu' },
                                     { 'name' => 'test', 'active' => true }])
    assert_equal %w[retry test station], names.call(moved['feature'])
    assert_equal 'solar$eu', moved['feature'][2]['instance']
    assert_equal '/eu', moved['prefix'], 'the instance is read from the array'
  end

  def test_options_names_the_instance_from_a_top_level_instance_or_as
    [{ 'instance' => 'solar$eu' }, { 'as' => 'solar$eu' }].each do |named|
      st = solar_station('sdk' => {
        'solar' => { 'options' => { 'headers' => { 'x-api-version' => '1' } } },
        'solar$eu' => { 'options' => { 'prefix' => '/eu' } },
      })
      built = st.options(named.merge('suffix' => '.json'))
      assert_equal({ 'prefix' => '/eu', 'suffix' => '.json' }, built.except('feature'))

      client = FakeClient.new
      client.features << VoxgigStation.adapter_feature(st, {})
      ctx = FakeCtx.new(client, FakeUtility.new, built.dup, SOLAR_CONFIG)
      VoxgigStation.feature_binding(ctx, built['feature']['station'])
      assert_equal ['solar$eu'], st.plugins.map { |p| p['name'] }
    end
  end

  def test_connect_and_adopt_hand_a_named_instance_its_options
    st = solar_station('sdk' => { 'notes' => {
      'base' => 'http://127.0.0.1:9',
      'options' => { 'headers' => { 'x-api-version' => '2022-06-28' }, 'prefix' => '/v1' },
    } })
    want = { 'base' => 'http://127.0.0.1:9',
             'headers' => { 'x-api-version' => '2022-06-28' }, 'prefix' => '/v1' }

    [st.connect(RetroPackage::SDK, 'instance' => 'notes'),
     st.adopt(RetroPackage::SDK, 'instance' => 'notes'),
     st.connect(RetroPackage::SDK, 'feature' => { 'station' => { 'instance' => 'notes' } })]
      .each { |sdk| assert_equal want, sdk.options.except('feature', 'extend') }

    # The caller wins per top-level key, as in build().
    sdk = st.connect(RetroPackage::SDK, 'as' => 'notes$',
                     'headers' => { 'x-caller' => 'yes' }, 'suffix' => '.json')
    assert_equal({ 'base' => 'http://127.0.0.1:9', 'headers' => { 'x-caller' => 'yes' },
                   'prefix' => '/v1', 'suffix' => '.json' },
                 sdk.options.except('feature', 'extend'))
  end

  def test_an_unnamed_connect_warns_that_options_cannot_reach
    st = solar_station('sdk' => { 'solar' => {
      'options' => { 'headers' => { 'x-api-version' => '1' } },
    } })
    client = st.connect(SelfSolarSDK, 'prefix' => '/mine')
    refute client.options.key?('headers')

    warns = st.events.select { |e| 'solar' == e['plugin'] && (e['meta'] || {})['warn'] }
                     .map { |e| e['meta']['warn'] }
    assert_equal 1, warns.length
    assert_includes warns[0], '[headers]'
    assert_includes warns[0], '{ instance: "solar" }'
  end

  def test_sdk_takes_the_test_feature_options_its_optspec_declares
    config = SOLAR_CONFIG.merge(
      'main' => SOLAR_CONFIG['main'].merge('slug' => 'joplin', 'name' => 'Joplin'),
      'feature' => { 'test' => {
        'options' => { 'active' => false },
        'optspec' => { 'entity' => '`$MAP`', 'net' => '`$MAP`' },
        'strict' => false, 'transport' => 'base',
      } })
    VoxgigStation::Station.provide('joplin',
      'construct' => ->(o) { RetroPackage::SDK.new(o) }, 'config' => config)

    [{ 'active' => true, 'entity' => { 'note' => {} } },
     { 'active' => true, 'net' => { 'offline' => true } }].each do |test|
      solar_station('sdk' => { 'joplin' => { 'feature' => { 'test' => test } } }).sdk('joplin')
    end

    st = solar_station('sdk' => { 'joplin' => { 'feature' => { 'test' => { 'entity' => 'note' } } } })
    err = assert_raises(VoxgigStation::StationError) { st.sdk('joplin') }
    assert_includes err.message, 'expects map, but found string'
  end

  def test_the_sdks_own_options_allow_are_left_as_they_were
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station(
      'api' => { 'solar' => { 'policy' => {
        'allow' => { 'op' => %w[load list], 'method' => ['GET'] },
      } } },
      'sdk' => { 'solar' => { 'options' => {
        'allow' => { 'op' => 'create,load,list', 'method' => 'GET,POST' },
      } } })

    client = st.sdk('solar')
    assert_equal({ 'op' => 'create,load,list', 'method' => 'GET,POST' }, client.options['allow'])
  end

  PolicyOp = Struct.new(:entity, :name, :input, keyword_init: true)
  PolicyCtx = Struct.new(:client, :op, :reqmatch, :reqdata, :out, keyword_init: true)

  # The SDK's own error class, which its point short-circuit alone accepts.
  class PolicySdkError < StandardError
    attr_reader :code

    def initialize(msg, code:)
      super(msg)
      @code = code
    end
  end

  class PolicyErrCtx < PolicyCtx
    def make_error(code, msg)
      PolicySdkError.new(msg, code: code)
    end
  end

  def policy_binding(allow, api_level: false, tag: nil)
    where = api_level ? 'api' : 'sdk'
    st = VoxgigStation::Station.new('config' => {
      'station' => 1,
      'profiles' => { 'default' => { where => { 'gnarly-pets' => { 'policy' => { 'allow' => allow } } } } },
    })
    log = []
    client = FakeClient.new
    client.features = [FakeFeature.new('station')]
    utility = FakeUtility.new
    utility.fetcher = lambda { |_c, url, d|
      log << { 'url' => url, 'fetchdef' => d }
      [okres, nil]
    }
    ctx = FakeCtx.new(client, utility, { 'apikey' => '' }, CONFIG.dup)
    fopts = { 'active' => true, 'station' => st }
    fopts['as'] = tag unless tag.nil?
    [st, VoxgigStation.feature_binding(ctx, fopts), ctx, log]
  end

  def test_an_entity_op_the_policy_does_not_admit_is_refused_at_prepoint
    st, binding, = policy_binding({ 'op' => %w[load pet.list] })
    opctx = lambda do |entity, name, reqmatch = {}|
      PolicyErrCtx.new(op: PolicyOp.new(entity: entity, name: name, input: 'match'),
                       reqmatch: reqmatch, reqdata: {}, out: {})
    end

    refused = opctx.call('pet', 'create')
    binding.PrePoint(refused)
    assert_instance_of PolicySdkError, refused.out['point']
    assert_equal 'station_op_allow', refused.out['point'].code
    assert_equal 'station_op_allow: operation "pet.create" denied by the allow.op policy ' \
                 'of plugin "gnarly-pets"', refused.out['point'].message

    [%w[pet load], %w[pet list]].each do |entity, name|
      admitted = opctx.call(entity, name)
      binding.PrePoint(admitted)
      refute admitted.out.key?('point'), entity + '.' + name
    end

    acted = opctx.call('pet', 'create', { '$action' => 'adopt' })
    binding.PrePoint(acted)
    assert_equal 'station_op_allow: operation "pet.create:adopt" denied by the allow.op ' \
                 'policy of plugin "gnarly-pets"', acted.out['point'].message

    # A context with no error of the SDK's own takes station's.
    bare = PolicyCtx.new(op: PolicyOp.new(entity: 'pet', name: 'remove', input: 'match'),
                         reqmatch: {}, reqdata: {}, out: {})
    binding.PrePoint(bare)
    assert_equal 'station_op_allow', bare.out['point'].code

    assert_equal %w[station_op_allow station_op_allow station_op_allow],
                 st.events.select { |e| 'error' == e['kind'] }.map { |e| e['err']['code'] }
    st.close
  end

  def test_each_request_meets_the_policy_in_the_transport_in_test_mode_too
    st, _binding, ctx, log = policy_binding({ 'op' => %w[pet.load direct], 'method' => ['get'] })
    ctx.client.mode = 'test'
    send = lambda do |op, method|
      fctx = PolicyCtx.new(client: ctx.client, op: op.nil? ? nil : PolicyOp.new(**op))
      ctx.utility.fetcher.call(fctx, 'https://api.x.com/v1', { 'method' => method, 'headers' => {} })
    end

    assert_equal 200, send.call({ entity: 'pet', name: 'load' }, 'GET')[0]['status']
    assert_equal 200, send.call({ entity: '_', name: 'direct' }, 'GET')[0]['status']
    assert_equal 'station_op_allow', send.call({ entity: 'pet', name: 'remove' }, 'GET')[1].code
    assert_equal 'station_method_allow', send.call({ entity: '_', name: 'direct' }, 'POST')[1].code
    assert_equal 'station_method_allow', send.call(nil, 'DELETE')[1].code
    assert_equal 2, log.length
    st.close
  end

  def test_an_api_level_allow_reaches_a_tagged_instance
    st, _binding, ctx, = policy_binding({ 'method' => ['GET'] }, api_level: true, tag: 'eu')
    _res, err = ctx.utility.fetcher.call(PolicyCtx.new(client: ctx.client), 'https://api.x.com/v1',
                                         { 'method' => 'POST', 'headers' => {} })
    assert_equal 'station_method_allow: method "POST" denied by the allow.method policy of ' \
                 'plugin "gnarly-pets$eu"', err.message
    st.close
  end

  def test_options_takes_an_optional_leading_instance_name
    st = VoxgigStation::Station.new('config' => nil)

    plain = st.options('base' => 'http://x')
    assert_equal 'http://x', plain['base']
    assert_nil plain['feature']['station']['instance']

    named = st.options('solar$eu', 'base' => 'http://x')
    assert_equal 'solar$eu', named['feature']['station']['instance']
    assert_equal true, named['feature']['station']['active']
  end


  # THE IMPLICIT STATION ROW IS WHAT MAKES THE PIN REAL: `station` is
  # never in `merged` (feature.station is reserved at validation), so
  # without it check_pin finds no station row and is a permanent no-op -
  # `after: 'station'` would be treated as vacuous rather than rejected.
  def test_an_order_against_station_is_rejected_not_shrugged_at
    st = solar_station('sdk' => { 'solar' => {
      'feature' => { 'retry' => { 'order' => { 'after' => 'station' } } },
    } })

    err = assert_raises(VoxgigStation::StationError) { st.features_of('solar') }
    assert_equal 'station_feature_order', err.code
    assert_includes err.message, 'pinned innermost'
  end

  # 7.4/7.2: the descriptor describes the API rather than any use of it,
  # so every instance of one api shares ONE normalization - while the
  # placeholder and the derived secret name are per INSTANCE, or the
  # injection seam cannot tell which credential a header wants.
  def test_two_instances_of_one_api_share_a_descriptor_and_not_a_placeholder
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    st = solar_station('sdk' => { 'solar' => {}, 'solar$eu' => {} })

    a = st.sdk('solar')
    b = st.sdk('solar$eu')

    assert_same st.descriptor_of('solar'), st.descriptor_of('solar$eu')
    assert_equal '[station:solar]', a.options['apikey']
    assert_equal '[station:solar$eu]', b.options['apikey']
    assert_equal ['solar.apikey', 'solar_eu.apikey'],
      st.plugins.map { |p| p['secretname'] }
    # status() projects the instance AND the api: a page that showed only
    # `slug` would show two indistinguishable rows.
    assert_equal [%w[solar solar], ['solar$eu', 'solar']],
      st.status['plugins'].map { |p| [p['name'], p['api']] }
  end

end

# The three pieces station takes from voxgig/plugin: the ref grammar, the
# feature order and the option ladder.
class TestPlugin < Minitest::Test
  Greeter = Struct.new(:name) do
    def hello
      'hi ' + name
    end
  end

  def setup
    VoxgigStation::Station.reset
    VoxgigStation.reset_factories
  end

  def teardown
    VoxgigStation::Station.reset
    VoxgigStation.reset_factories
  end

  def test_a_name_outside_the_ref_grammar_orders_like_any_other
    rows = VoxgigStation.resolve_order(
      'two words' => { 'order' => { 'after' => 'Cache!' } },
      'Cache!' => {},
      'retry' => { 'order' => { 'before' => 'two words' } }
    )
    assert_equal ['Cache!', 'retry', 'two words'], rows.map { |r| r['name'] }

    # A constraint names a feature, and plugin would match a ref's name
    # part too.
    rows = VoxgigStation.resolve_order(
      'cache$eu' => {},
      'log' => { 'order' => { 'before' => 'cache' } },
      'cache' => {}
    )
    assert_equal ['cache$eu', 'log', 'cache'], rows.map { |r| r['name'] }

    err = assert_raises(VoxgigStation::StationError) do
      VoxgigStation.resolve_order(
        'x y' => { 'order' => { 'after' => 'z!' } },
        'z!' => { 'order' => { 'after' => 'x y' } }
      )
    end
    assert_equal 'station_feature_order: feature ordering constraints ' \
      'form a cycle among [x y, z!]', err.message
  end

  # A float band equal to an integer one ties with it, as their values do,
  # though a hash tells 0 from 0.0.
  def test_a_band_orders_by_its_value_and_keeps_it
    rows = VoxgigStation.resolve_order(
      'far' => { 'order' => { 'band' => 1e12 } },
      'test' => {},
      'station' => {},
      'retry' => { 'order' => { 'band' => 0.5 } },
      'cache' => { 'order' => { 'band' => -3 } },
      'log' => {},
      'flat' => { 'order' => { 'band' => 0.0 } },
      'trace' => {}
    )
    assert_equal [['cache', -3], ['log', 0], ['flat', 0.0], ['trace', 0], ['retry', 0.5],
                  ['station', 100], ['test', 200], ['far', 1e12]],
      rows.map { |r| [r['name'], r['band']] }
    assert_kind_of Float, rows[2]['band']
  end

  def test_a_code_supplied_block_hands_the_sdk_its_values_as_given
    VoxgigStation::Station.provide('solar', SOLAR_FACTORY)
    agent = Greeter.new('live')
    calls = []
    st = VoxgigStation::Station.new('profile' => 'live', 'config' => {
      'station' => 1, 'profiles' => {
        'default' => { 'api' => { 'solar' => { 'options' => { 'agent' => Greeter.new('base') } } } },
        'live' => { 'sdk' => { 'solar' => { 'options' => {
          'agent' => agent, 'count' => -> { calls << 1 }, 'nested' => { 'agent' => agent },
        } } } },
      }
    })
    options = st.sdk('solar').options
    assert_same agent, options['agent']
    assert_same agent, options['nested']['agent']
    options['count'].call
    assert_equal [1], calls
    assert_equal 'hi live', options['agent'].hello
    st.close
  end

  def test_a_profile_resolved_without_validation_refuses_a_key_no_ref_can_be
    [['sdk', 'bad key'], ['api', 'a b']].each do |kind, key|
      err = assert_raises(VoxgigStation::StationError) do
        VoxgigStation.resolve_profile(
          { 'station' => 1, 'profiles' => { 'default' => { kind => { key => {} } } } }, 'default')
      end
      assert err.message.start_with?(
        'station_instance_api: profile "default" ' + kind + ' "' + key + '"'), err.message
    end
  end

  def test_every_map_valued_block_key_replaces_and_only_those
    block = VoxgigStation.config_shape['profiles']['`$CHILD`']['sdk']['`$CHILD`']
    mapish = lambda do |v|
      return '`$MAP`' == v if v.is_a?(String)
      return true if v.is_a?(Hash)

      v.is_a?(Array) && 2 < v.length && '`$NOF`' == v[0] && v[2..].any? { |alt| mapish.call(alt) }
    end
    maps = block.keys.select { |k| mapish.call(block[k]) }.sort
    # Plugin merges a map deeply unless the shape says otherwise, so a
    # map-valued key missing here would widen an overlay silently.
    assert_equal maps, VoxgigStation::BLOCK_SHAPE.keys.sort
    maps.each { |k| assert_equal({ '$MERGE' => 'replace' }, VoxgigStation::BLOCK_SHAPE[k], k) }
  end
end

# JSON.parse's answers, each text it takes beside JSON.stringify's text of
# what it read.
class TestJsonText < Minitest::Test
  def test_a_text_is_json_if_json_parse_takes_it
    [
      ['0', '0'], ['-0', '0'], ['-1.50', '-1.5'], ['1E5', '100000'], ['1e+05', '100000'],
      ['0.5e-0', '0.5'], ['0e0', '0'], ['1e400', 'null'], ['-1.5e-400', '0'],
      ['9007199254740993.0', '9007199254740992'], ['0.1', '0.1'], ['1234.5678e-2', '12.345678'],
      ['1.5e99999999999999999999', 'null'], ['1.25e-99999999999999999999', '0'],
      ['0.0e99999999999999999999', '0'], ["\t\r\n null \n", 'null'], ['[ ]', '[]'],
      ["{\r\n}", '{}'], ['"/* 1 // 2"', '"/* 1 // 2"'],
      ['"\"\\\\\/\b\f\n\r\t\u00E9"', '"\"\\\\/\b\f\n\r\té"'],
      ["\"\x7f\u2028\uffff\"", "\"\x7f\u2028\uffff\""], ['"a\u0000b"', '"a\u0000b"'],
      ['{"a":1,"b":2,"a":3}', '{"a":3,"b":2}'],
    ].each do |text, out|
      assert_equal out, VoxgigStation.canonical_serialize(VoxgigStation.parse_config(text)), text.inspect
    end

    [
      '+1', '01', '-01', '00', '1.', '.5', '-.5', '1.e5', '1e', '1e+', '1e+-5', '1e5.5', '-', '--1',
      '1-2', '1.2.3', '0x10', '1_000', '1,5', 'NaN', 'Infinity', '-Infinity', 'nul', 'nulls',
      'True', "\"a\tb\"", "\"a\nb\"", "\"a\r\nb\"", "\"\0\"", "\"\x1f\"", '"\v"', '"\x41"',
      '"\\\'"', '"\0"', '"\u12"', '"\u12G4"', '"\u+123"', '"\u 123"', '"a', '"\"', "'a'", '[1,]',
      '[,1]', '[1 2]', '[1', '[1}', '{"a":1,}', '{,}', '{"a":}', '{"a"}', '{"a" 1}', '{a:1}',
      '{1:2}', '1 // c', '/* c */1', '1 1', "\u00a01", "\x0b1", "\ufeff1", "1\0", '', ' ',
    ].each do |text|
      err = assert_raises(VoxgigStation::StationError, text.inspect) { VoxgigStation.parse_config(text) }
      assert_equal 'station_config_invalid', err.code
    end
  end
end

# Each text is node's JSON.stringify of the number, or its String().
class TestCanonicalNumber < Minitest::Test
  NAN = Float::NAN
  INF = Float::INFINITY

  def test_a_number_is_written_as_the_canonical_writes_it
    [
      [9_223_372_036_854_775_807.0, '9223372036854776000'],
      [-9_223_372_036_854_775_808.0, '-9223372036854776000'],
      [9_007_199_254_740_991.0, '9007199254740991'],
      [4_611_686_018_427_387_904.0, '4611686018427388000'],
      [18_446_744_073_709_551_615.0, '18446744073709552000'],
      [1e19, '10000000000000000000'],
      [1e20, '100000000000000000000'],
      [1e21, '1e+21'],
      [9.5e21, '9.5e+21'],
      [1.5e300, '1.5e+300'],
      [1.7976931348623157e308, '1.7976931348623157e+308'],
      [5e-324, '5e-324'],
      [2.0**-44, '5.684341886080802e-14'],
      [1e-7, '1e-7'],
      [-2.5e-10, '-2.5e-10'],
      [0.000001, '0.000001'],
      [0.1 + 0.2, '0.30000000000000004'],
      [123_456.789, '123456.789'],
      [-123.456, '-123.456'],
      [1.5, '1.5'],
      [100.0, '100'],
      [0.0, '0'],
      [-0.0, '0'],
      [INF, 'null'],
      [-INF, 'null'],
      [NAN, 'null'],
      [2**63 - 1, '9223372036854776000'],
      [-2**63, '-9223372036854776000'],
      [2**64 - 1, '18446744073709552000'],
      [2**53 + 1, '9007199254740992'],
      [10**400, 'null'],
      [100, '100'],
    ].each { |num, text| assert_equal text, VoxgigStation.canonical_serialize(num), text }

    doc = VoxgigStation.parse_config('{ "least": 5e-324, "limit": 9223372036854775807, "over": 1e400, ' \
                                     '"past": 18446744073709551615, "huge": 99999999999999999999999 }')
    assert_equal '{"huge":1e+23,"least":5e-324,"limit":9223372036854776000,' \
                 '"over":null,"past":18446744073709552000}', VoxgigStation.canonical_serialize(doc)

    link = VoxgigStation::ProxyLink.allocate
    [
      [INF, 'Infinity'], [-INF, '-Infinity'], [NAN, 'NaN'],
      [2**63, '9223372036854776000'], [0.1 + 0.2, '0.30000000000000004'],
      [1_234_567.5, '1234567.5'], [1e21, '1e+21'], [100.0, '100'], [-10**400, '-Infinity'],
    ].each do |num, text|
      assert_equal text, VoxgigStation.number_text(num), text
      assert_equal text, VoxgigStation.string_text(num), 'string ' + text
      assert_equal text, link.send(:version_text, num), 'version ' + text
    end

    # The link writes JSON.stringify's text, in the order it was given, and
    # bytes no encoding reads as U+FFFD.
    [
      [{ 't' => 1e21, 'big' => 2**63, 'list' => [1e-6] }, '{"t":1e+21,"big":9223372036854776000,"list":[0.000001]}'],
      [{ 'none' => NAN, 'list' => [-INF] }, '{"none":null,"list":[null]}'],
      [{ 'raw' => "a\xFFb".b, 'big' => 2**63 }, "{\"raw\":\"a\u{FFFD}b\",\"big\":9223372036854776000}"],
    ].each { |event, text| assert_equal text, link.send(:event_line, event) }

    d = VoxgigStation.normalize_descriptor({
                                             'main' => { 'name' => 'Pad', 'slug' => 'pad', 'version' => 100.0,
                                                         'target' => 1e21 },
                                             'options' => { 'server' => { 'port' => 2**63 } },
                                           }, nil)[:descriptor]
    assert_equal ['100', '1e+21', '9223372036854776000'], [d['version'], d['target'], d['server'][0]['value']]
  end

  # JavaScript holds no such byte: it reads one as U+FFFD.
  def test_a_byte_of_no_character_is_written_as_the_replacement_character
    %i[canonical_serialize json_text].each do |write|
      [["a\xFFb", "a\u{FFFD}b"], ["a\xFFb".b, "a\u{FFFD}b"], ["\xE2\x82".b, "\u{FFFD}"],
       ["\u2028".b, "\u2028"], ['é'.encode('ISO-8859-1'), 'é']].each do |held, text|
        assert_equal %({"#{text}":"#{text}"}), VoxgigStation.send(write, { held => held }), write.to_s
      end
    end
  end

  # An answer is JSON if JSON.parse takes it.
  def test_an_escaped_surrogate_with_no_partner_reads_as_the_replacement_character
    [['\ud83d', "\u{FFFD}"], ['\uDE00x\ud83d\ud83d', "\u{FFFD}x\u{FFFD}\u{FFFD}"], ['\ud83d\ude00', "\u{1F600}"],
     ['\\\\ud83d', '\ud83d']].each do |escaped, text|
      body = %({"error":{"code":"c","message":"#{escaped}"}})
      assert_equal({ 'code' => 'c', 'message' => text }, VoxgigStation::Attach.wire_error(body), body)
    end
  end
end
