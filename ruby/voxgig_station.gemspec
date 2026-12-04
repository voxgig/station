# frozen_string_literal: true

# An application's Gemfile takes this port from git, naming this file with
# `glob:`. sekreto and struct are the two dependencies it declares (design
# 9, 10); voxgig/plugin arrives through sekreto.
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

  spec.add_dependency 'voxgig_sekreto'
  spec.add_dependency 'voxgig_struct'
end
