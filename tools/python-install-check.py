#!/usr/bin/env python3
"""Install the python port as a consumer does, into a fresh venv, and use
it from a directory with no checkout in reach.

It installs python/ as the commit HEAD names it, or REV, so commit first.
The tree comes out by `git archive`: pip cannot clone this checkout, which
is shallow, without a lazy fetch that recurses. It needs the network: pip
fetches sekreto and struct from GitHub at the revisions
python/pyproject.toml pins, and voxgig/plugin as sekreto names it.
"""
import io
import os
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

CHECK = r'''
import importlib.metadata
import json
import os
import sys

import voxgig_station
from voxgig_station import Station, StationError, config_shape

# Station finds struct for itself, and falls back to a checkout.
shape = config_shape()

import voxgig_plugin
import voxgig_sekreto
import voxgig_struct

prefix = os.path.realpath(sys.prefix) + os.sep
for mod in (voxgig_station, voxgig_struct, voxgig_sekreto, voxgig_plugin):
    where = os.path.realpath(mod.__file__)
    if not where.startswith(prefix):
        sys.exit(mod.__name__ + ' loaded from ' + where + ', not the venv')

with open(sys.argv[1], encoding='utf-8') as handle:
    spec = json.load(handle)
if json.dumps(spec, sort_keys=True) != json.dumps(shape, sort_keys=True):
    sys.exit('the installed config shape is not spec/config-shape.json')

try:
    Station({'config': {'station': 1, 'profiles': {'default': {
        'sdk': {'pad': {'actve': True}}}}}})
    sys.exit('a misspelled key was not refused')
except StationError as e:
    if 'station_config_invalid' != e.code or 'actve' not in str(e):
        sys.exit('refused for the wrong reason: ' + str(e))

config = {'config': {'station': 1, 'profiles': {'default': {
    'sdk': {'pad': {'secret': 'pad.apikey'}}}}}}
os.environ['PAD_APIKEY'] = 'install-check-value'
station = Station(dict(config))
if {'warmed': ['pad'], 'missed': []} != station.warm(['pad']):
    sys.exit('the env secret did not resolve')
if 'install-check-value' in station.redact('a install-check-value b'):
    sys.exit('the resolved secret was not redacted')
station.close()

pins = {}
for dist in ('voxgig-station', 'voxgig-sekreto', 'voxgig-struct', 'voxgig-plugin'):
    url = importlib.metadata.distribution(dist).read_text('direct_url.json')
    vcs = json.loads(url).get('vcs_info', {}) if url else {}
    pins[dist] = importlib.metadata.version(dist) + ' ' + \
        vcs.get('commit_id', 'not from git')[:12]
print(json.dumps(pins))
'''

SCRUB = ('PYTHONPATH', 'STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME',
         'OMNI_HOME', 'PAD_APIKEY')


def run(step, cmd, **kw):
    print('python-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('python-install-check: FAILED to ' + step)


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items() if k not in SCRUB}
    with tempfile.TemporaryDirectory() as work:
        tree = subprocess.run(['git', '-C', ROOT, 'archive', '--format=tar', rev, 'python'],
                              check=True, capture_output=True).stdout
        src = os.path.join(work, 'src')
        safe = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
        with tarfile.open(fileobj=io.BytesIO(tree)) as archive:
            archive.extractall(src, **safe)
        venv = os.path.join(work, 'venv')
        bindir = os.path.join(venv, 'Scripts' if 'nt' == os.name else 'bin')
        python = os.path.join(bindir, 'python')
        run('make a fresh venv', [sys.executable, '-m', 'venv', venv], env=env)
        run('pip install python/ at ' + rev[:12],
            [python, '-m', 'pip', 'install', '--quiet', '--disable-pip-version-check',
             os.path.join(src, 'python')], env=env)
        away = os.path.join(work, 'away')
        os.mkdir(away)
        run('use it from ' + away,
            [python, '-I', '-c', CHECK, os.path.join(ROOT, 'spec', 'config-shape.json')],
            env=env, cwd=away)
    print('python-install-check: ' + rev[:12] + ' installs and runs outside a checkout')


if __name__ == '__main__':
    main()
