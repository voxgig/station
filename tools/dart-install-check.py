#!/usr/bin/env python3
"""Take the dart port as an application's pub does, and use it from a
directory with no checkout in reach.

The application names station by the two entries under "## Install" in
dart/README.md, with station's repository swapped for a fresh one that holds
the tree the commit HEAD names, or REV, so commit first: pub cannot clone this
checkout, which is shallow. One application takes the dependency entry alone.
A second sits beside a package standing in for a generated SDK, which names
station by the requirement the sdkgen-station feature model writes, as the
language pack's Package_dart writes it, and takes both entries: the override
is what replaces that requirement. Without it, pub must refuse. Each resolves
with a fresh PUB_CACHE and PUB_HOSTED_URL at a port nothing listens on, so no
package server can answer; struct, station's one dependency, comes from GitHub
at the commit dart/pubspec.yaml pins.
"""
import glob
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_GIT = 'url: https://github.com/voxgig/station.git\n'
GIT_LINES = (
    '  voxgig_station:\n',
    '    git:\n',
    '      ' + STATION_GIT,
    '      ref: <commit>\n',
    '      path: dart\n',
)
ENTRIES = ('dependencies:\n' + ''.join(GIT_LINES),
           'dependency_overrides:\n' + ''.join(GIT_LINES))

NOWHERE = 'http://127.0.0.1:9'

PUBSPEC = '''name: %s
version: 0.0.0
environment:
  sdk: ">=3.0.0 <4.0.0"
%s'''

SDK_LOCKED = {'dependency': 'direct main', 'description': {'path': 'sdk', 'relative': 'true'},
              'source': 'path', 'version': '0.0.0'}

# The slice of a generated SDK the station feature binds through.
SDK = '''class Utility {
  dynamic fetcher;
}

class Client {
  String mode = 'live';
  List<dynamic> features = [];
}

class Feature {
  String name;
  Feature(this.name);
}

class Ctx {
  dynamic client;
  dynamic utility;
  dynamic options;
  dynamic config;
  final Map<String, dynamic> out = {};
  Ctx(this.client, this.utility, this.options, this.config);
}
'''

CHECK = r'''import 'dart:io';
import 'dart:isolate';

import 'package:pad_sdk/pad_sdk.dart';
import 'package:voxgig_station/voxgig_station.dart';

Never fail(String why) {
  stderr.writeln(why);
  exit(1);
}

Future<void> main(List<String> args) async {
  final bad = args[0];
  final wants = {'voxgig_station': args[1], 'voxgig_struct': args[1], 'pad_sdk': args[2]};
  for (final name in wants.keys) {
    final lib = Uri.parse('package:' + name + '/' + name + '.dart');
    final where = (await Isolate.resolvePackageUri(lib))?.toFilePath() ?? '(nowhere)';
    if (!where.startsWith(wants[name]! + '/')) {
      fail(name + ' resolved to ' + where + ', not under ' + wants[name]!);
    }
  }

  try {
    Station({'folder': bad});
    fail('a station.json that is not JSON was not refused');
  } on StationError catch (err) {
    if ('station_config_invalid' != err.code || !err.message.contains('is not valid JSON')) {
      fail('refused for the wrong reason: ' + err.message);
    }
  }

  // struct's validate, as open() runs it.
  try {
    Station.open({
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'pad': {'bass': 1}
            }
          }
        }
      }
    });
    fail('a station.json outside the shape was not refused');
  } on StationError catch (err) {
    if ('station_config_invalid' != err.code ||
        !err.message.contains('Unexpected keys at field profiles.default.sdk.pad: bass')) {
      fail('refused for the wrong reason: ' + err.message);
    }
  }

  final st = Station.open({
    'config': {
      'station': 1,
      'profiles': {
        'default': {
          'sdk': {
            'pad': {'secret': 'pad.apikey'}
          }
        }
      }
    }
  });

  // The seam a generated SDK's station feature binds through, with no
  // station in its options: open() made st the ambient instance.
  final sent = <dynamic>[];
  final utility = Utility();
  utility.fetcher = (dynamic fctx, dynamic url, dynamic fetchdef) async {
    sent.add(fetchdef['headers']['authorization']);
    return <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}};
  };
  final client = Client();
  client.features.add(Feature('station'));
  final options = <String, dynamic>{
    'feature': {
      'station': {'active': true}
    }
  };
  final config = <String, dynamic>{
    'main': {'name': 'Pad', 'slug': 'pad', 'version': '1.0.0', 'target': 'dart'},
    'options': {
      'auth': {'prefix': 'Bearer'}
    },
  };
  final ctx = Ctx(client, utility, options, config);

  final binding = featureBinding(ctx, <String, dynamic>{});
  if (null == binding || 'pad' != binding.slug || !identical(st, Station.current())) {
    fail('the binding is not pad\'s on the open station');
  }

  final plugins = st.plugins().map((p) => '${p['slug']} ${p['rung']}').toList();
  if (1 != plugins.length || 'pad R1' != plugins[0]) {
    fail('pad is not registered at rung R1: $plugins');
  }

  // Binding writes nothing into the SDK's options (design station.md 3.6):
  // the transport puts the placeholder where the SDK put no credential.
  if (null != options['apikey']) {
    fail('the binding wrote the SDK\'s options');
  }
  final res = await utility.fetcher(ctx, 'https://pad.example/items', <String, dynamic>{
    'method': 'GET',
    'headers': <String, dynamic>{},
  });
  if (res is Error || res is Exception) {
    fail('the request failed: $res');
  }
  if (1 != sent.length || 'Bearer install-check-value' != sent[0]) {
    fail('the env secret was not placed: $sent');
  }

  if (st.redact('a install-check-value b').contains('install-check-value')) {
    fail('the resolved secret was not redacted');
  }

  final kinds = st.events().map((ev) => ev['kind']).toList();
  if (!kinds.contains('construct') || !kinds.contains('http')) {
    fail('the events are $kinds');
  }

  st.close();
}
'''

SCRUB = ('OMNI_HOME', 'STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'FLUTTER_ROOT',
         'PAD_APIKEY')


def run(step, cmd, **kw):
    print('dart-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('dart-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('dart-install-check: ' + why)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(text)


def readme_entries(repo):
    with open(os.path.join(repo, 'dart', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    if not section:
        fail('dart/README.md has no "## Install" section')
    blocks = re.findall(r'^```yaml\n(.*?)^```', section.group(1), re.S | re.M)
    if list(ENTRIES) != blocks:
        fail('the README\'s entries are not\n' + '\n'.join(ENTRIES) + 'but\n' + '\n'.join(blocks))
    return blocks


def feature_requirement(repo):
    with open(os.path.join(repo, 'sdkgen-station', '.sdk', 'model', 'feature', 'station.aontu'),
              encoding='utf-8') as handle:
        found = re.search(r"deps: dart: \{\s*'voxgig_station': \{[^}]*version: '([^']+)'",
                          handle.read())
    if not found:
        fail('the feature model names no dart dependency on voxgig_station')
    return found.group(1)


def struct_pin(repo):
    """The url, ref and path dart/pubspec.yaml names for struct."""
    with open(os.path.join(repo, 'dart', 'pubspec.yaml'), encoding='utf-8') as handle:
        found = re.search(r'^  voxgig_struct:\n    git:\n      url: (\S+)\n      ref: (\S+)\n'
                          r'      path: (\S+)\n', handle.read(), re.M)
    if not found:
        fail('dart/pubspec.yaml names no git source for voxgig_struct')
    return found.groups()


def struct_locked(pubcache, url, ref, path):
    """struct as the lock records it, at the version its own pubspec declares
    in the commit pub checked out."""
    found = glob.glob(os.path.join(pubcache, 'git', '*-' + ref, path, 'pubspec.yaml'))
    if 1 != len(found):
        fail('pub holds %d checkouts of struct at %s' % (len(found), ref))
    with open(found[0], encoding='utf-8') as handle:
        declared = re.search(r'^version: (\S+)$', handle.read(), re.M)
    return {'dependency': 'transitive',
            'description': {'path': path, 'ref': ref, 'resolved-ref': ref, 'url': url},
            'source': 'git', 'version': declared.group(1) if declared else None}


def version(repo):
    with open(os.path.join(repo, 'VERSION'), encoding='utf-8') as handle:
        return handle.read().strip()


def pub_get(app, env, pubcache):
    return subprocess.run(['dart', 'pub', 'get'], cwd=app, stdin=subprocess.DEVNULL,
                          env=dict(env, PUB_CACHE=pubcache, PUB_HOSTED_URL=NOWHERE),
                          capture_output=True, text=True)


def lockfile(path):
    """The packages of a pubspec.lock: maps indented two spaces a level, and
    scalars plain or quoted as JSON, as pub writes it."""
    tree, opened = {}, []
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            if not line.strip() or line.startswith('#'):
                continue
            level = (len(line) - len(line.lstrip(' '))) // 2
            key, _, value = line.strip().partition(':')
            value = value.strip()
            del opened[level:]
            node = opened[level - 1] if level else tree
            if not value:
                node[key] = {}
                opened.append(node[key])
            else:
                node[key] = json.loads(value) if value.startswith('"') else value
    return tree.get('packages')


def resolve(step, app, env, pubcache, want, struct):
    print('dart-install-check: ' + step, flush=True)
    got = pub_get(app, env, pubcache)
    if 0 != got.returncode:
        fail('pub could not ' + step + ':\n' + got.stdout + got.stderr)
    want = dict(want, voxgig_struct=struct_locked(pubcache, *struct))
    packages = lockfile(os.path.join(app, 'pubspec.lock'))
    if want != packages:
        fail('pubspec.lock holds\n' + json.dumps(packages, indent=2, sort_keys=True)
             + '\nnot\n' + json.dumps(want, indent=2, sort_keys=True))


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items()
           if k not in SCRUB and not k.startswith(('PUB_', 'DART_'))}
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)

        print('dart-install-check: archive the tree at ' + rev[:12], flush=True)
        tree = subprocess.run(['git', '-C', ROOT, 'archive', '--format=tar', rev],
                              check=True, capture_output=True).stdout
        repo = os.path.join(work, 'station')
        os.mkdir(repo)
        safe = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
        with tarfile.open(fileobj=io.BytesIO(tree)) as archive:
            archive.extractall(repo, **safe)
        git = ['git', '-C', repo, '-c', 'user.name=install-check',
               '-c', 'user.email=install-check@example.invalid', '-c', 'commit.gpgsign=false']
        run('commit the tree to a repository of its own',
            ['bash', '-euc', '"$@" init -q --template= && "$@" add -A && "$@" commit -q -m tree',
             'commit'] + git)
        local = subprocess.run(git + ['rev-parse', 'HEAD'],
                               check=True, capture_output=True, text=True).stdout.strip()

        entry, override = (block.replace(STATION_GIT, 'url: ' + repo + '\n')
                           .replace('<commit>', local) for block in readme_entries(repo))
        requirement = feature_requirement(repo)
        struct = struct_pin(repo)
        locked = {'dependency': 'direct main',
                  'description': {'path': 'dart', 'ref': local, 'resolved-ref': local, 'url': repo},
                  'source': 'git', 'version': version(repo)}

        alone = os.path.join(work, 'alone')
        write(os.path.join(alone, 'pubspec.yaml'), PUBSPEC % ('alone', entry))
        resolve('resolve station from the README\'s dependency entry alone', alone, env,
                os.path.join(work, 'pub-alone'), {'voxgig_station': locked}, struct)

        app = os.path.join(work, 'app')
        sdk = os.path.join(app, 'sdk')
        write(os.path.join(sdk, 'pubspec.yaml'), PUBSPEC % (
            'pad_sdk', "dependencies:\n  voxgig_station: '" + requirement + "'\n"))
        write(os.path.join(sdk, 'lib', 'pad_sdk.dart'), SDK)
        deps = entry.replace('dependencies:\n', 'dependencies:\n  pad_sdk:\n    path: sdk\n')
        write(os.path.join(app, 'pubspec.yaml'), PUBSPEC % ('app', deps))
        print('dart-install-check: refuse station beside an SDK that names voxgig_station '
              + requirement + ', with no override', flush=True)
        refused = pub_get(app, env, os.path.join(work, 'pub-refused'))
        if 0 == refused.returncode or 'version solving failed' not in refused.stdout + refused.stderr:
            fail('pub did not refuse the git entry beside the SDK\'s requirement:\n'
                 + refused.stdout + refused.stderr)
        write(os.path.join(app, 'pubspec.yaml'), PUBSPEC % ('app', deps + override))
        pubcache = os.path.join(work, 'pub')
        resolve('resolve station beside that SDK, with the override', app, env, pubcache,
                {'pad_sdk': SDK_LOCKED, 'voxgig_station': locked}, struct)

        away = os.path.join(work, 'away')
        bad = os.path.join(work, 'bad')
        os.mkdir(away)
        write(os.path.join(bad, 'station.json'), '{"station": 1,')
        check = os.path.join(work, 'scripts', 'check.dart')
        write(check, CHECK)
        packages = os.path.join(app, '.dart_tool', 'package_config.json')
        run('use station from ' + away,
            ['dart', '--packages=' + packages, check, bad, os.path.join(pubcache, 'git'), sdk],
            cwd=away, env=dict(env, HOME=away, PAD_APIKEY='install-check-value'))
    print('dart-install-check: ' + rev[:12] + ' resolves from git with a fresh PUB_CACHE'
          ' and no package server, and runs outside a checkout')


if __name__ == '__main__':
    main()
