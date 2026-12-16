# frozen_string_literal: true

# An application's Gemfile takes this port from git, naming this file with
# `glob:`. It declares three dependencies: sekreto resolves secrets,
# struct validates the config grammar (design 9, 10), and voxgig/plugin
# orders features and merges blocks.
Gem::Specification.new do |spec|
  spec.name = 'voxgig_station'
  spec.version = '0.5.0'
  spec.summary = 'station: one control surface for outbound integrations'
  spec.license = 'MIT'
  spec.authors = ['Voxgig']
  spec.homepage = 'https://github.com/voxgig/station'

  spec.files = Dir.chdir(__dir__) { Dir['lib/**/*.{rb,json}'] + ['README.md'] }
  spec.require_paths = ['lib']
  spec.required_ruby_version = '>= 3.1'

  spec.add_dependency 'voxgig_plugin'
  spec.add_dependency 'voxgig_sekreto'
  spec.add_dependency 'voxgig_struct'
end
