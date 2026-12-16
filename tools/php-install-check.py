#!/usr/bin/env python3
"""Install the php port as an application's Composer does, and use it from a
directory with no checkout in reach.

It installs the tree the commit HEAD names, or REV, so commit first, two
ways: whole, from an archive of the repository, as the composer.json in
php/README.md takes it, and as php/ alone, by a path repository that copies
it. The tree comes out by `git archive`. It needs the network: Composer
fetches sekreto, plugin and struct from GitHub, at the commits the README
names. The application is the README's own, with packagist.org off and
station's archive swapped for this tree's.
"""
import copy
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_URL = 'https://github.com/voxgig/station/archive/<commit>.zip'

CHECK = r'''<?php
[, $autoload, $shapefile] = $argv;
require $autoload;

use Voxgig\Station\Station;
use Voxgig\Station\StationError;

function fail(string $why): never
{
    fwrite(STDERR, $why . "\n");
    exit(1);
}

if (json_decode((string) file_get_contents($shapefile), true) !== \Voxgig\Station\config_shape()) {
    fail('the installed config shape is not spec/config-shape.json');
}

try {
    new Station(['config' => ['station' => 1, 'profiles' => [
        'default' => ['sdk' => ['pad' => ['actve' => true]]]]]]);
    fail('a misspelled key was not refused');
} catch (StationError $e) {
    if ('station_config_invalid' !== $e->code() || !str_contains($e->getMessage(), 'actve')) {
        fail('refused for the wrong reason: ' . $e->getMessage());
    }
}

$station = new Station(['config' => ['station' => 1, 'profiles' => [
    'default' => ['sdk' => ['pad' => ['secret' => 'pad.apikey']]]]]]);
if (['warmed' => ['pad'], 'missed' => []] !== $station->warm(['pad'])) {
    fail('the env secret did not resolve');
}
if (str_contains($station->redact('a install-check-value b'), 'install-check-value')) {
    fail('the resolved secret was not redacted');
}
$station->close();

$vendor = dirname(realpath($autoload));
$from = [
    'voxgig/station' => [
        (new ReflectionClass(Station::class))->getFileName(),
        (new ReflectionFunction('Voxgig\Station\config_shape'))->getFileName(),
        \Voxgig\Station\config_shapefile(),
    ],
    'voxgig/sekreto' => [(new ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName()],
    'voxgig/plugin' => [
        (new ReflectionFunction('Voxgig\Plugin\make_host'))->getFileName(),
        (new ReflectionFunction('Voxgig\Plugin\resolve_options'))->getFileName(),
    ],
    'voxgig/struct' => [(new ReflectionClass(\Voxgig\Struct\Struct::class))->getFileName()],
];
foreach ($from as $name => $files) {
    foreach ($files as $file) {
        if (!str_starts_with((string) realpath($file), $vendor . '/' . $name . '/')) {
            fail(basename($file) . ' loaded from ' . realpath($file) . ', not ' . $vendor . '/' . $name);
        }
    }
}
foreach (get_included_files() as $file) {
    if (__FILE__ !== $file && !str_starts_with((string) realpath($file), $vendor . '/')) {
        fail(realpath($file) . ' was loaded from outside ' . $vendor);
    }
}
'''

SCRUB = ('STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'OMNI_HOME', 'PAD_APIKEY')


def run(step, cmd, **kw):
    print('php-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('php-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('php-install-check: ' + why)


def readme_app(repo):
    with open(os.path.join(repo, 'php', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    block = section and re.search(r'^```json\n(.*?)^```', section.group(1), re.S | re.M)
    if not block:
        fail('php/README.md has no composer.json under "## Install"')
    return json.loads(block.group(1))


def package_of(app, name):
    found = [r['package'] for r in app['repositories']
             if 'package' == r.get('type') and name == r['package']['name']]
    if 1 != len(found):
        fail('the README declares %s %d times' % (name, len(found)))
    return found[0]


# The README's station package says what php/composer.json says, from the
# repository's root, since the archive holds the whole repository.
def agree(app, manifest, version):
    station = package_of(app, 'voxgig/station')
    want = {
        'version': version,
        'dist': {'type': 'zip', 'url': STATION_URL},
        'require': manifest['require'],
        'autoload': {'files': ['php/' + f for f in manifest['autoload']['files']]},
    }
    for key, value in want.items():
        if station.get(key) != value:
            fail('the README\'s voxgig/station has %s %s, not %s'
                 % (key, json.dumps(station.get(key)), json.dumps(value)))
    if {'voxgig/station': version} != app.get('require'):
        fail('the README\'s application requires ' + json.dumps(app.get('require')))


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items()
           if k not in SCRUB and not k.startswith('COMPOSER')}
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)
        env['COMPOSER_HOME'] = os.path.join(work, 'composer')
        print('php-install-check: archive the tree at ' + rev[:12], flush=True)
        tree = subprocess.run(['git', '-C', ROOT, 'archive', '--format=tar', rev],
                              check=True, capture_output=True).stdout
        repo = os.path.join(work, 'repo')
        safe = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
        with tarfile.open(fileobj=io.BytesIO(tree)) as archive:
            archive.extractall(repo, **safe)
        zipped = os.path.join(work, 'station.zip')
        subprocess.run(['git', '-C', ROOT, 'archive', '--format=zip',
                        '--prefix=station-' + rev + '/', '-o', zipped, rev], check=True)

        with open(os.path.join(repo, 'VERSION'), encoding='utf-8') as handle:
            version = handle.read().strip()
        with open(os.path.join(repo, 'php', 'composer.json'), encoding='utf-8') as handle:
            manifest = json.load(handle)
        app = readme_app(repo)
        agree(app, manifest, version)
        app['repositories'].append({'packagist.org': False})

        archived = copy.deepcopy(app)
        package_of(archived, 'voxgig/station')['dist'] = {'type': 'zip', 'url': zipped}
        copied = copy.deepcopy(app)
        copied['repositories'] = [
            {'type': 'path', 'url': os.path.join(repo, 'php'),
             'options': {'symlink': False, 'versions': {'voxgig/station': version}}},
        ] + [r for r in copied['repositories'] if r.get('package', {}).get('name') != 'voxgig/station']

        check = os.path.join(work, 'check.php')
        with open(check, 'w', encoding='utf-8') as handle:
            handle.write(CHECK)
        away = os.path.join(work, 'away')
        os.mkdir(away)
        shape = os.path.join(repo, 'spec', 'config-shape.json')
        for route, composer in (('the archive', archived), ('php/', copied)):
            appdir = os.path.join(work, 'app-' + ('archive' if 'php/' != route else 'php'))
            os.mkdir(appdir)
            with open(os.path.join(appdir, 'composer.json'), 'w', encoding='utf-8') as handle:
                json.dump(composer, handle, indent=2)
            run('composer install station from ' + route,
                ['composer', 'install', '--no-interaction', '--no-progress'],
                cwd=appdir, env=env)

            with open(os.path.join(appdir, 'vendor', 'composer', 'installed.json'),
                      encoding='utf-8') as handle:
                installed = {p['name']: p for p in json.load(handle)['packages']}
            got = sorted(installed['voxgig/station'].get('require', {}))
            if sorted(manifest['require']) != got:
                fail('station from ' + route + ' requires ' + json.dumps(got))
            run('use station from ' + route + ', from ' + away,
                ['php', check, os.path.join(appdir, 'vendor', 'autoload.php'), shape],
                cwd=away, env=dict(env, PAD_APIKEY='install-check-value'))
            print(json.dumps({n: p['version'] + ' ' + p['dist']['type']
                              for n, p in sorted(installed.items())}), flush=True)
    print('php-install-check: ' + rev[:12] + ' installs and runs outside a checkout,'
          ' whole from an archive and as php/ alone')


if __name__ == '__main__':
    main()
