# frozen_string_literal: true

# RUN: ruby test/construct_test.rb
#
# A port of typescript/test/construct.test.ts, which is canonical.

require_relative 'isolate'

require 'base64'
require 'json'

require 'minitest/autorun'

require_relative 'helper'

module ConstructKit
  VALUE = 'sk-live 1'
  ENCODED = 'sk-live%201'

  Named = Struct.new(:name) do
    def get_name
      name
    end
  end

  Utility = Struct.new(:fetcher)
  Ctx = Struct.new(:client, :config, :options, :utility, :op, :entity, :result, keyword_init: true)

  def self.station_entry(feature)
    if feature.is_a?(Array)
      own = feature.find { |f| f.is_a?(Hash) && 'station' == f['name'] }
      return own.is_a?(Hash) ? own.except('name') : {}
    end
    own = feature.is_a?(Hash) ? feature['station'] : nil
    own.is_a?(Hash) ? own : {}
  end

  # An SDK that reads its options once, when it is constructed (design 3.6),
  # so a feature that writes them later reaches nothing. Its auth step places
  # what it read, as `auth` says.
  def self.table_sdk(slug, extra, auth)
    config = {
      'main' => { 'slug' => slug, 'name' => slug, 'version' => '1.0.0', 'target' => 'rb' },
      'options' => { 'auth' => { 'prefix' => 'Bearer' }, 'server' => {} },
      'entity' => {},
    }.merge(extra)
    wire = []

    sdk = Class.new do
      attr_reader :features, :mode, :ctx

      define_method(:initialize) do |options|
        options ||= {}
        feature = options['feature']
        rest = options.except('feature', 'extend')
        @features = [Named.new('station')]
        @mode = 'live'
        @table = JSON.parse(JSON.generate(rest))
        fetcher = lambda do |_f, url, fetchdef|
          wire << { 'url' => url, 'headers' => fetchdef['headers'] }
          [{ 'status' => 200 }, nil]
        end
        @ctx = Ctx.new(client: self, config: config, options: rest.merge('feature' => feature),
                       utility: Utility.new(fetcher))
        own = (options['extend'] || []).find { |f| 'station' == f.name }
        own&.init(@ctx, ConstructKit.station_entry(feature))
      end

      define_method(:table) { @table }

      define_method(:call) do |op = nil|
        placed = auth.call(@table)
        url = 'https://api.example.com/v1/notes' + (placed['query'].nil? ? '' : '?' + placed['query'])
        headers = { 'accept' => 'application/json' }.merge(placed['headers'] || {})
        @ctx.utility.fetcher.call(Ctx.new(client: self, op: op), url,
                                  { 'method' => 'GET', 'url' => url, 'headers' => headers })
      end
    end
    [sdk, config, wire]
  end

  BEARER = lambda do |table|
    table['apikey'].nil? ? {} : { 'headers' => { 'authorization' => 'Bearer ' + table['apikey'] } }
  end
end

class ConstructTest < Minitest::Test
  include ConstructKit

  def setup
    VoxgigStation::Station.reset
    VoxgigStation.reset_factories
  end

  def teardown
    VoxgigStation::Station.reset
    VoxgigStation.reset_factories
    ENV.delete('NOTES_APIKEY')
  end

  def warns(st, plugin)
    st.events.select { |e| 'station' == e['kind'] && plugin == e['plugin'] }
      .map { |e| e.dig('meta', 'warn') }.compact
  end

  def provide(slug, sdk, config)
    VoxgigStation::Station.provide(slug, 'construct' => ->(o) { sdk.new(o) }, 'config' => config)
  end

  def test_a_known_instance_gets_the_placeholder_and_its_key_is_hoisted
    sdk, config, wire = ConstructKit.table_sdk('notes', {}, BEARER)
    provide('notes', sdk, config)
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'instance' => 'notes', 'apikey' => VALUE)
    assert_equal '[station:notes]', client.table['apikey']
    before = client.ctx.options.inspect
    client.call
    assert_equal before, client.ctx.options.inspect, 'nothing is written into the options'

    assert_equal ['Bearer ' + VALUE], wire.map { |w| w['headers']['authorization'] }
    assert(warns(st, 'notes').any? { |w| w.include?('[apikey]') && w.include?('hoisted') })
    refute_includes JSON.generate(st.events), VALUE
    st.close
  end

  def test_an_unnamed_connect_takes_the_key_out_and_the_transport_places_it
    sdk, _config, wire = ConstructKit.table_sdk('notes', {}, BEARER)
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'apikey' => VALUE)
    refute client.table.key?('apikey'), 'the SDK never holds the key'
    client.call
    assert_equal ['Bearer ' + VALUE], wire.map { |w| w['headers']['authorization'] }
    st.close
  end

  def test_sdk_and_options_hand_the_constructor_no_credential_of_the_callers
    ENV['NOTES_APIKEY'] = VALUE
    sdk, config, wire = ConstructKit.table_sdk('notes', {}, BEARER)
    provide('notes', sdk, config)
    st = VoxgigStation::Station.new('config' => { 'station' => 1, 'profiles' => { 'default' => {
      'sdk' => { 'notes' => { 'base' => 'https://eu.example.com' } },
    } } })

    built = st.sdk('notes')
    assert_equal '[station:notes]', built.table['apikey']
    assert_equal 'https://eu.example.com', built.table['base'], 'the profile base reaches the constructor'
    built.call

    options = st.options('notes$spare', 'token' => 'stray', 'apikey' => 'resident')
    assert_equal '[station:notes$spare]', options['apikey']
    refute options.key?('token')
    refute options['feature']['station']['calleropts'].key?('apikey')

    assert_equal ['Bearer ' + VALUE], wire.map { |w| w['headers']['authorization'] }
    st.close
  end

  def test_sdkgen_5_a_query_scheme_is_filled_where_the_sdk_placed_nothing
    sdk, _config, wire = ConstructKit.table_sdk('orbit', {
      'needs' => ['apikey'],
      'options' => { 'auth' => { 'name' => 'key', 'prefix' => '' }, 'server' => {} },
      'schemes' => [{ 'kind' => 'apikey', 'name' => 'KeyQuery', 'needs' => ['apikey'],
                      'auth' => { 'in' => 'query', 'name' => 'key', 'prefix' => '' } }],
    }, ->(_t) { {} })
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'apikey' => VALUE)
    client.call
    assert_equal 'https://api.example.com/v1/notes?key=' + ENCODED, wire[0]['url']
    refute wire[0]['headers'].key?('authorization')
    st.close
  end

  def test_sdkgen_5_basic_both_values_hoisted_placed_as_one_composite
    basic = lambda do |table|
      next {} if table['username'].nil?

      { 'headers' => { 'authorization' => 'Basic ' +
        Base64.strict_encode64(table['username'] + ':' + table['password']) } }
    end
    sdk, config, wire = ConstructKit.table_sdk('lob', {
      'needs' => %w[username password],
      'options' => { 'auth' => { 'prefix' => 'Basic' }, 'server' => {} },
      'schemes' => [{ 'kind' => 'basic', 'name' => 'BasicAuth', 'needs' => %w[username password],
                      'auth' => { 'prefix' => 'Basic' } }],
    }, basic)
    provide('lob', sdk, config)
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'instance' => 'lob', 'username' => 'alice', 'password' => 'open sesame')
    assert_equal [nil, nil], [client.table['username'], client.table['password']]
    client.call
    assert_equal 'Basic ' + Base64.strict_encode64('alice:open sesame'), wire[0]['headers']['authorization']
    assert_equal 'lob.apikey', st.plugins[0]['secretname']
    st.close
  end

  LOB = {
    'needs' => %w[username password],
    'options' => { 'auth' => { 'prefix' => 'Basic' }, 'server' => {} },
    'schemes' => [{ 'kind' => 'basic', 'name' => 'BasicAuth', 'needs' => %w[username password],
                    'auth' => { 'prefix' => 'Basic' } }],
  }.freeze

  def test_basic_the_profile_names_both_credentials_by_position_and_the_option_replaces_them_whole
    sent = lambda do |secret, opts = nil|
      VoxgigStation.reset_factories
      sdk, config, wire = ConstructKit.table_sdk('lob', LOB, ->(_t) { {} })
      provide('lob', sdk, config)
      st = VoxgigStation::Station.new('config' => {
        'station' => 1, 'profiles' => { 'default' => {
          'secrets' => { 'providers' => [{ 'kind' => 'memory', 'values' => {
            'LOB_USER' => 'alice', 'LOB_PASS' => 'open sesame', 'LOB_ADMIN' => 'root', 'LOB_SECRET' => 'derived',
          } }] },
          'sdk' => { 'lob' => { 'secret' => secret } },
        } },
      })
      client = opts.nil? ? st.sdk('lob') : st.connect(sdk, opts)
      client.call
      first = st.plugins[0]['secretname']
      st.close
      [first, Base64.strict_decode64(wire[0]['headers']['authorization'][6..])]
    end
    assert_equal ['lob.user', 'alice:open sesame'], sent.call(%w[lob.user lob.pass])
    assert_equal ['lob.user', 'alice:derived'], sent.call(%w[lob.user])
    assert_equal ['lob.user', 'alice:derived'], sent.call('lob.user')
    assert_equal ['lob.admin', 'root:derived'], sent.call(%w[lob.user lob.pass],
      'instance' => 'lob', 'feature' => { 'station' => { 'secret' => 'lob.admin' } })
    assert_equal ['lob.user', 'alice:open sesame'], sent.call(%w[lob.user lob.pass],
      'instance' => 'lob', 'feature' => { 'station' => { 'secret' => '' } })
    assert_equal ['lob.admin', 'root:open sesame'], sent.call('lob.user',
      'instance' => 'lob', 'feature' => { 'station' => { 'secret' => %w[lob.admin lob.pass] } })
  end

  def test_a_station_secret_option_that_is_not_a_name_or_a_list_of_names_fails_construction
    sdk, config, _wire = ConstructKit.table_sdk('lob', LOB, ->(_t) { {} })
    provide('lob', sdk, config)
    st = VoxgigStation::Station.new('config' => nil)
    where = 'instance "lob" feature "station" option "secret": '
    [
      [3, 'station_secret_name: ' + where + 'secret name rejected by sekreto: 3'],
      [['lob.user', 7], 'station_secret_name: ' + where + 'second secret name rejected by sekreto: 7'],
      [%w[a.b c.d e.f], 'station_config_invalid: ' + where + 'secret lists 3 secret names'],
    ].each do |secret, message|
      err = assert_raises(VoxgigStation::StationError) do
        st.connect(sdk, 'instance' => 'lob', 'feature' => { 'station' => { 'secret' => secret } })
      end
      assert err.message.start_with?(message), err.message
    end
    st.close
  end

  def test_hmac_is_the_sdks_its_key_stays_and_station_places_nothing
    sdk, config, wire = ConstructKit.table_sdk('vault', {
      'needs' => ['key.id', 'key.secret'],
      'options' => { 'auth' => { 'prefix' => '' }, 'server' => {} },
      'schemes' => [{ 'kind' => 'hmac', 'name' => 'Signed', 'needs' => ['key.id', 'key.secret'] }],
    }, ->(t) { { 'headers' => { 'x-signature' => 'signed:' + (t['key'] || {})['id'].to_s } } })
    provide('vault', sdk, config)
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'instance' => 'vault', 'key' => { 'id' => 'kid', 'secret' => 'ks' })
    assert_equal({ 'id' => 'kid', 'secret' => 'ks' }, client.table['key'])
    client.call
    assert_equal({ 'accept' => 'application/json', 'x-signature' => 'signed:kid' }, wire[0]['headers'])
    assert_equal 'none', st.plugins[0]['rung']
    assert(warns(st, 'vault').any? { |w| w.include?('[key.id, key.secret]') && w.include?('hmac') })
    assert_equal '[redacted]:[redacted]', st.redact('kid:ks'), 'the scrub holds a kept key'
    st.close
  end

  def test_an_unnamed_connect_keeps_a_name_sdkgen_derives_and_says_how_to_fix_it
    sdk, _config, wire = ConstructKit.table_sdk('partner', {
      'needs' => ['partnerkey'],
      'options' => { 'auth' => { 'name' => 'X-Partner-Key', 'prefix' => '' }, 'server' => {} },
      'schemes' => [{ 'kind' => 'apikey', 'name' => 'Partner', 'needs' => ['partnerkey'],
                      'auth' => { 'name' => 'X-Partner-Key', 'prefix' => '' } }],
    }, ->(t) { { 'headers' => { 'x-partner-key' => t['partnerkey'] } } })
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'partnerkey' => VALUE, 'username' => 'u')
    assert_equal VALUE, client.table['partnerkey']
    client.call
    assert_equal VALUE, wire[0]['headers']['x-partner-key'], 'the SDK places what it holds'
    said = warns(st, 'partner').join(' | ')
    assert_includes said, '[partnerkey]'
    assert_includes said, '[username]'
    assert_includes said, 'pass { instance: "partner" }'
    st.close
  end

  def test_auth_switched_off_places_nothing
    sdk, _config, wire = ConstructKit.table_sdk('notes', {}, BEARER)
    st = VoxgigStation::Station.new('config' => nil)

    client = st.connect(sdk, 'auth' => { 'active' => false })
    client.call
    assert_equal({ 'accept' => 'application/json' }, wire[0]['headers'])
    assert_equal 'none', st.plugins[0]['rung']
    st.close
  end

  def test_a_frozen_options_map_binds_registration_writes_nothing
    _sdk, config, _wire = ConstructKit.table_sdk('notes', {}, BEARER)
    st = VoxgigStation::Station.new('config' => nil)
    client = Struct.new(:features, :mode).new([Named.new('station')], 'live')
    utility = Utility.new(->(*_a) { [{ 'status' => 200 }, nil] })
    options = { 'apikey' => 'resident', 'feature' => {}.freeze }.freeze
    VoxgigStation.feature_binding(Ctx.new(client: client, utility: utility, options: options, config: config),
                                  { 'station' => st })
    assert_equal 'notes', st.plugins[0]['name']
    assert(warns(st, 'notes').any? { |w| w.include?('[apikey]') && w.include?('through station') })
    st.close
  end
end
