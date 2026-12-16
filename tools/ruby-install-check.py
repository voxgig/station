#!/usr/bin/env python3
"""Install the ruby port as an application's Bundler does, and use it from a
directory with no checkout in reach.

It installs ruby/ as the commit HEAD names it, or REV, so commit first, two
ways: as the gem `gem build` makes, which holds only the files the gemspec
lists, and from git by the `glob:` README.md's Gemfile names. The tree comes
out by `git archive`, into a fresh repository: Bundler cannot clone this
checkout, which is shallow, without a lazy fetch that recurses. It needs the
network: Bundler fetches struct from GitHub at the commit
python/pyproject.toml pins. sekreto and plugin have no gemspec, so the
Gemfile takes a copy of each one's ruby/ by path, at a version, for which
Bundler writes a gemspec of its own.
"""
import glob
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

CHECK = r'''
require 'json'
require 'voxgig_station'

# Station finds struct for itself, and falls back to a checkout.
shape = VoxgigStation.config_shape

require 'voxgig_plugin'
require 'voxgig_sekreto'
require 'voxgig_struct'

JSON.parse(ARGV[1]).each do |feature, root|
  file = $LOADED_FEATURES.find { |f| f.end_with?('/' + feature + '.rb') }
  abort feature + ' was not loaded' if file.nil?
  where = File.realpath(file)
  abort feature + ' loaded from ' + where + ', not ' + root unless where.start_with?(root + '/')
end

if JSON.parse(File.read(ARGV[0])) != shape
  abort 'the installed config shape is not spec/config-shape.json'
end

station_spec = Bundler.load.specs.find { |s| 'voxgig_station' == s.name }
deps = station_spec.dependencies.select(&:runtime?).map(&:name).sort
abort 'station declares ' + deps.inspect if %w[voxgig_plugin voxgig_sekreto voxgig_struct] != deps

begin
  VoxgigStation::Station.new('config' => { 'station' => 1, 'profiles' => {
    'default' => { 'sdk' => { 'pad' => { 'actve' => true } } } } })
  abort 'a misspelled key was not refused'
rescue VoxgigStation::StationError => e
  unless 'station_config_invalid' == e.code && e.message.include?('actve')
    abort 'refused for the wrong reason: ' + e.message
  end
end

ENV['PAD_APIKEY'] = 'install-check-value'
station = VoxgigStation::Station.new('config' => { 'station' => 1, 'profiles' => {
  'default' => { 'sdk' => { 'pad' => { 'secret' => 'pad.apikey' } } } } })
if { 'warmed' => ['pad'], 'missed' => [] } != station.warm(['pad'])
  abort 'the env secret did not resolve'
end
if station.redact('a install-check-value b').include?('install-check-value')
  abort 'the resolved secret was not redacted'
end
station.close

puts JSON.generate(Bundler.load.specs.reject { |s| 'bundler' == s.name }
  .sort_by(&:name).to_h { |s| [s.name, s.version.to_s + ' ' + s.source.to_s] })
'''

SCRUB = ('RUBYLIB', 'RUBYOPT', 'STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME',
         'OMNI_HOME', 'PAD_APIKEY')


def run(step, cmd, **kw):
    print('ruby-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('ruby-install-check: FAILED to ' + step)


def home(name, marker):
    env = name.upper() + '_HOME'
    for cand in [os.environ.get(env),
                 os.path.join(ROOT, '..', name),
                 os.path.join(ROOT, '..', '..', name),
                 '/workspace/' + name, '/home/user/' + name]:
        if cand and os.path.isfile(os.path.join(cand, marker)):
            return os.path.abspath(cand)
    sys.exit('ruby-install-check: voxgig/' + name + ' not found - set ' + env)


# A copy of a checkout's ruby/, at the version its VERSION file gives, or
# none, since Bundler writes a gemspec for a path only at an exact one.
def stand_in(name, work):
    src = home(name, os.path.join('ruby', 'lib', 'voxgig_' + name + '.rb'))
    dst = os.path.join(work, name)
    shutil.copytree(os.path.join(src, 'ruby'), dst)
    version = os.path.join(src, 'VERSION')
    if os.path.isfile(version):
        with open(version, encoding='utf-8') as handle:
            return dst, handle.read().strip()
    return dst, '0.0.0'


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items()
           if k not in SCRUB and not k.startswith('BUNDLE_')}
    env['BUNDLE_SILENCE_ROOT_WARNING'] = '1'
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)
        tree = subprocess.run(['git', '-C', ROOT, 'archive', '--format=tar', rev],
                              check=True, capture_output=True).stdout
        repo = os.path.join(work, 'repo')
        safe = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
        with tarfile.open(fileobj=io.BytesIO(tree)) as archive:
            archive.extractall(repo, **safe)
        git = ['git', '-C', repo, '-c', 'user.name=install-check',
               '-c', 'user.email=install-check@invalid', '-c', 'commit.gpgsign=false']
        print('ruby-install-check: commit the tree at ' + rev[:12] + ' to a fresh repository',
              flush=True)
        for args in (['init', '-q'], ['add', '-A'], ['commit', '-q', '-m', 'tree']):
            subprocess.run(git + args, check=True, env=env)
        fresh = subprocess.run(git + ['rev-parse', 'HEAD'], check=True,
                               capture_output=True, text=True).stdout.strip()

        with open(os.path.join(repo, 'python', 'pyproject.toml'), encoding='utf-8') as handle:
            pin = re.search(r'github\.com/voxgig/struct\.git@([0-9a-f]{40})', handle.read())
        if pin is None:
            sys.exit('ruby-install-check: python/pyproject.toml pins no struct commit')
        sekreto, sekreto_version = stand_in('sekreto', work)
        plugin, plugin_version = stand_in('plugin', work)
        deps = (
            "gem 'voxgig_struct', git: 'https://github.com/voxgig/struct', ref: '%s',"
            " glob: 'ruby/voxgig_struct.gemspec'\n"
            "gem 'voxgig_sekreto', '%s', path: '%s'\n"
            "gem 'voxgig_plugin', '%s', path: '%s'\n"
            % (pin.group(1), sekreto_version, sekreto, plugin_version, plugin))

        run('build the gem from ruby/', ['gem', 'build', '--quiet', 'voxgig_station.gemspec'],
            cwd=os.path.join(repo, 'ruby'), env=env)
        built = glob.glob(os.path.join(repo, 'ruby', 'voxgig_station-*.gem'))
        if 1 != len(built):
            sys.exit('ruby-install-check: gem build made ' + str(built))
        gem = os.path.join(work, os.path.basename(built[0]))
        shutil.move(built[0], gem)
        run('unpack it', ['gem', 'unpack', '--quiet', gem, '--target', os.path.join(work, 'gem')],
            env=env)
        unpacked = os.path.join(work, 'gem', os.path.basename(gem)[:-len('.gem')])
        with open(os.path.join(unpacked, 'voxgig_station.gemspec'), 'w') as handle:
            subprocess.run(['gem', 'spec', gem, '--ruby'], check=True, stdout=handle, env=env)

        bundle = os.path.join(work, 'bundle')
        away = os.path.join(work, 'away')
        os.mkdir(away)
        shape = os.path.join(repo, 'spec', 'config-shape.json')
        routes = (
            ('the gem', "gem 'voxgig_station', path: '%s'\n" % unpacked, unpacked),
            ('git', "gem 'voxgig_station', git: '%s', ref: '%s',"
             " glob: 'ruby/voxgig_station.gemspec'\n" % (repo, fresh), bundle),
        )
        for route, line, station in routes:
            app = os.path.join(work, 'app-' + route.split()[-1])
            os.mkdir(app)
            with open(os.path.join(app, 'Gemfile'), 'w') as handle:
                handle.write("source 'https://rubygems.org'\n" + line + deps)
            appenv = dict(env, BUNDLE_GEMFILE=os.path.join(app, 'Gemfile'),
                          BUNDLE_APP_CONFIG=os.path.join(app, '.bundle'),
                          BUNDLE_PATH=bundle)
            run('bundle install station from ' + route, ['bundle', 'install', '--quiet'],
                cwd=app, env=appenv)
            roots = {'voxgig_station': station, 'voxgig_station/shape': station,
                     'voxgig_struct': bundle, 'voxgig_sekreto': sekreto,
                     'voxgig_plugin': plugin}
            run('use station from ' + route + ', from ' + away,
                ['bundle', 'exec', 'ruby', '-e', CHECK, shape, json.dumps(roots)],
                cwd=away, env=appenv)
    print('ruby-install-check: ' + rev[:12] + ' installs and runs outside a checkout,'
          ' as a gem and from git')


if __name__ == '__main__':
    main()
