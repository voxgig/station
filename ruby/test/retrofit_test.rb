# frozen_string_literal: true

# RUN: ruby test/retrofit_test.rb
#
# A port of typescript/test/retrofit.test.ts, which is canonical: an SDK
# generated without the station feature, as connect() and adopt()
# retrofit it, against a server whose first answer is a 503.

require_relative 'isolate'

require 'minitest/autorun'
require 'open3'

require_relative 'helper'

SDK_ROOT = ENV.fetch('STATION_TEST_SDKS', '/home/user/voxgig-sdk')
SDK_DIR = File.join(SDK_ROOT, 'taskpad-plain-sdk', 'rb')
SERVER_JS = File.expand_path(File.join(HERE, '..', '..', 'test', 'api', 'taskpad', 'server.js'))

HAVE_SDK = File.exist?(File.join(SDK_DIR, 'Taskpad_sdk.rb'))

APIKEY = 'taskpad-key-101'
PORT = 8943
BASE = 'http://localhost:' + PORT.to_s

# Minitest runs tests in random order, so the test that needs no 503 has a
# server of its own rather than whatever the first test left.
CLEAN_PORT = 8953
CLEAN_BASE = 'http://localhost:' + CLEAN_PORT.to_s

if HAVE_SDK
  $LOAD_PATH.unshift(SDK_DIR)
  require File.join(SDK_DIR, 'Taskpad_sdk')

  SERVER_PIDS = [[PORT, '1'], [CLEAN_PORT, '0']].map do |port, fail|
    Process.spawn(
      { 'TASKPAD_APIKEY' => APIKEY, 'TASKPAD_PORT' => port.to_s, 'TASKPAD_FAIL' => fail },
      'node', SERVER_JS,
      out: File::NULL, err: File::NULL)
  end
  Minitest.after_run do
    SERVER_PIDS.each do |pid|
      begin
        Process.kill('TERM', pid)
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end
  end

  require 'net/http'
  [BASE, CLEAN_BASE].each do |base|
    40.times do
      begin
        Net::HTTP.get_response(URI(base + '/api/todo'))
        break
      rescue StandardError
        sleep(0.1)
      end
    end
  end
end

# An application that names the SDK by its `package` key alone: station
# requires it, and builds it from its exports since it registers nothing.
BY_NAME_APP = <<~RUBY
  require 'json'
  require 'voxgig_station'
  station = VoxgigStation::Station.open('config' => {
    'station' => 1, 'profiles' => { 'default' => { 'sdk' => {
      'taskpad' => { 'package' => 'Taskpad_sdk', 'base' => ARGV[0] }
    } } }
  })
  list = station.sdk('taskpad').Todo.list
  http = station.events.select { |e| 'http' == e['kind'] }
  puts JSON.generate('provided' => VoxgigStation.provided,
                     'slug' => VoxgigStation.factory_for('taskpad')[:descriptor]['slug'],
                     'count' => list.length, 'status' => http.map { |e| e['http']['status'] })
  station.close
RUBY

class RetrofitRb < Minitest::Test
  def setup
    unless HAVE_SDK
      flunk 'STATION_REQUIRE_SDKS is set but there is no generated rb SDK - run `make fixtures`' if ENV['STATION_REQUIRE_SDKS']
      skip 'no generated rb SDK without the station feature'
    end
    VoxgigStation::Station.reset
    ENV['TASKPAD_APIKEY'] = APIKEY
  end

  def teardown
    VoxgigStation::Station.reset
    ENV.delete('TASKPAD_APIKEY')
  end

  def test_live_with_retry_station_wraps_the_wire_and_sees_each_attempt
    station = VoxgigStation::Station.open('config' => nil)
    pad = station.connect(TaskpadSDK,
      'base' => BASE, 'feature' => { 'retry' => { 'active' => true } })

    names = pad.features.map(&:get_name).reject { |n| 'base' == n }
    assert_equal %w[station retry], names

    todos = pad.Todo.list
    assert todos.length.positive?

    events = station.events.select { |e| %w[http op].include?(e['kind']) }
    assert_equal [['http', 503], ['http', 200], %w[op ok]],
      events.map { |e| [e['kind'], 'http' == e['kind'] ? e['http']['status'] : e['op']['outcome']] }
    assert_equal 1, events.map { |e| e['corr'] }.uniq.length

    station.close
  end

  # sdkgen's ordered array form: position is init order, so station takes
  # its pinned place first rather than the caller's map spread.
  def test_the_array_form_of_options_feature_binds_with_retry_outside_station
    station = VoxgigStation::Station.open('config' => nil)
    pad = station.connect(TaskpadSDK,
      'base' => CLEAN_BASE, 'feature' => [{ 'name' => 'retry', 'active' => true }])

    names = pad.features.map(&:get_name).reject { |n| 'base' == n }
    assert_equal %w[station retry], names

    todos = pad.Todo.list
    assert todos.length.positive?

    events = station.events.select { |e| %w[http op].include?(e['kind']) }
    assert_equal [['http', 200], %w[op ok]],
      events.map { |e| [e['kind'], 'http' == e['kind'] ? e['http']['status'] : e['op']['outcome']] }

    station.close
  end

  # A fresh process, so nothing this one loaded can stand in for the SDK.
  def test_sdk_builds_an_sdk_that_registers_nothing_from_its_package_key
    libs = [
      File.join(sibling('plugin', 'ruby/lib/voxgig_plugin.rb'), 'ruby', 'lib'),
      File.join(sibling('sekreto', 'ruby/lib/voxgig_sekreto.rb'), 'ruby', 'lib'),
      File.expand_path(File.join(HERE, '..', 'lib')),
      SDK_DIR
    ]
    out, err, status = Open3.capture3({ 'TASKPAD_APIKEY' => APIKEY },
                                      RbConfig.ruby, *libs.flat_map { |l| ['-I', l] },
                                      '-e', BY_NAME_APP, CLEAN_BASE)
    assert status.success?, err
    got = JSON.parse(out)
    assert_equal ['taskpad'], got['provided']
    assert_equal 'taskpad', got['slug']
    assert got['count'].positive?
    assert_equal [200], got['status']
  end
end
