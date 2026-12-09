# frozen_string_literal: true

# Every suite runs in a home of its own, so no proxy, token or user-level
# station.json on this machine takes part (station-attach.md 1). Required
# before minitest/autorun, so the home outlives the run.

require 'fileutils'
require 'tmpdir'

STATION_TEST_HOME = Dir.mktmpdir('station-home-')
ENV['HOME'] = STATION_TEST_HOME
ENV.delete('VOXGIG_STATION_URL')
at_exit { FileUtils.rm_rf(STATION_TEST_HOME) }
