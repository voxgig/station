#!/usr/bin/env python3
"""Take the rust port as an application's Cargo does, and use it from a
directory with no checkout in reach.

The application's manifest is the block under "## Install" in
rust/README.md, with station's repository swapped for a fresh one that holds
the tree the commit HEAD names, or REV, so commit first. Cargo fetches
sekreto and plugin from GitHub at the commits the block and the port's
manifest name, and struct from crates.io, into a fresh CARGO_HOME. A second
crate stands in for a generated SDK and names station by the version the
sdkgen-station feature model writes.
"""
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import tomllib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_URL = 'https://github.com/voxgig/station'
STATION_LINE = 'voxgig_station = { git = "' + STATION_URL + '", rev = "<commit>" }\n'
CRATES_IO = 'registry+https://github.com/rust-lang/crates.io-index'

SDK = '''[package]
name = "pad_sdk"
version = "0.0.0"
edition = "2021"
publish = false

[dependencies]
voxgig_station = "%s"
'''

SDK_LIB = '''use std::rc::Rc;

pub fn ambient() -> Option<Rc<voxgig_station::Station>> {
    voxgig_station::Station::current()
}
'''

APP = '''[package]
name = "app"
version = "0.0.0"
edition = "2021"
publish = false

%s'''

CHECK = r'''use std::panic::{self, AssertUnwindSafe};
use std::rc::Rc;

use voxgig_station::{
    canonical_serialize, config_shape_json, parse_config, ConfigSource, Json, Station,
    StationOptions,
};

fn fail(why: &str) -> ! {
    eprintln!("{}", why);
    std::process::exit(1)
}

fn options(block: &str) -> StationOptions {
    let text = format!(
        r#"{{ "station": 1, "profiles": {{ "default": {{ "sdk": {{ "pad": {} }} }} }} }}"#,
        block
    );
    let config: Json = parse_config(&text, None).unwrap_or_else(|err| fail(&err.message()));
    StationOptions {
        config: ConfigSource::Value(config),
        ..Default::default()
    }
}

fn main() {
    let path = std::env::args().nth(1).unwrap_or_else(|| fail("no spec path"));
    let text = std::fs::read_to_string(&path).unwrap_or_else(|_| fail("cannot read the spec"));
    let spec = parse_config(&text, None).unwrap_or_else(|err| fail(&err.message()));
    if canonical_serialize(&spec) != canonical_serialize(&config_shape_json()) {
        fail("the built config shape is not spec/config-shape.json");
    }

    panic::set_hook(Box::new(|_| {}));
    let refused = panic::catch_unwind(AssertUnwindSafe(|| Station::new(options(r#"{ "actve": true }"#))));
    let _ = panic::take_hook();
    match refused {
        Ok(_) => fail("a misspelled key was not refused"),
        Err(payload) => {
            let why = payload
                .downcast_ref::<String>()
                .cloned()
                .unwrap_or_default();
            if !why.starts_with("station_config_invalid: ") || !why.contains("actve") {
                fail(&format!("refused for the wrong reason: {}", why));
            }
        }
    }

    let station = Station::open(options(r#"{ "secret": "pad.apikey" }"#));
    let warm = station.warm(Some(&["pad".to_string()]));
    if vec!["pad".to_string()] != warm.warmed || !warm.missed.is_empty() {
        fail(&format!("the env secret did not resolve: {:?} {:?}", warm.warmed, warm.missed));
    }
    if station.redact("a install-check-value b").contains("install-check-value") {
        fail("the resolved secret was not redacted");
    }
    match pad_sdk::ambient() {
        Some(seen) if Rc::ptr_eq(&seen, &station) => {}
        _ => fail("the SDK's crate does not see the station the application opened"),
    }
    station.close();
}
'''

SCRUB = ('STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'OMNI_HOME', 'PAD_APIKEY',
         'CARGO_TARGET_DIR', 'CARGO_HOME')


def run(step, cmd, **kw):
    print('rust-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('rust-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('rust-install-check: ' + why)


def readme_install(repo):
    with open(os.path.join(repo, 'rust', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    if not section:
        fail('rust/README.md has no "## Install" section')
    block = re.search(r'^```toml\n(.*?)^```', section.group(1), re.S | re.M)
    if not block:
        fail('rust/README.md has no toml block under "## Install"')
    return block.group(1)


def manifest(repo, *path):
    with open(os.path.join(repo, 'rust', *path), 'rb') as handle:
        return tomllib.load(handle)


def feature_requirement(repo):
    with open(os.path.join(repo, 'sdkgen-station', '.sdk', 'model', 'feature', 'station.aontu'),
              encoding='utf-8') as handle:
        found = re.search(r"deps: rust: \{\s*'voxgig_station': \{[^}]*version: '([^']+)'",
                          handle.read())
    if not found:
        fail('the feature model names no rust dependency on voxgig_station')
    return found.group(1)


def sekreto_source(port):
    deps = port.get('dependencies', {})
    sources = {(deps.get(name) or {}).get('git'): (deps.get(name) or {}).get('rev')
               for name in ('voxgig_sekreto', 'voxgig_sekreto_plugins')}
    if 1 != len(sources) or None in sources:
        fail('rust/Cargo.toml does not take sekreto and its plugins from one git commit')
    return next(iter(sources.items()))


def packages(app, env):
    out = subprocess.run(['cargo', 'metadata', '--format-version', '1', '--locked',
                          '--manifest-path', os.path.join(app, 'Cargo.toml')],
                         check=True, capture_output=True, text=True, env=env).stdout
    found = {}
    for pkg in json.loads(out)['packages']:
        found.setdefault(pkg['name'], []).append((pkg['version'], pkg['source']))
    return found


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items() if k not in SCRUB}
    # The git CLI follows the environment's proxy and certificate settings.
    env.setdefault('CARGO_NET_GIT_FETCH_WITH_CLI', 'true')
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)
        env['CARGO_HOME'] = os.path.join(work, 'cargo')

        print('rust-install-check: archive the tree at ' + rev[:12], flush=True)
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
        with open(os.path.join(repo, 'VERSION'), encoding='utf-8') as handle:
            version = handle.read().strip()

        block = readme_install(repo)
        want = '[dependencies]\nvoxgig_station = "' + version + '"\n'
        if not block.startswith(want):
            fail('the README\'s block does not open with station at ' + version + ':\n' + block)
        if '[patch.crates-io]\n' + STATION_LINE not in block:
            fail('the README\'s block does not send voxgig_station to ' + STATION_LINE.strip())
        try:
            readme = tomllib.loads(block)
        except tomllib.TOMLDecodeError as err:
            fail('the README\'s block is not TOML: ' + str(err))
        port = manifest(repo, 'Cargo.toml')
        corpus = manifest(repo, 'corpus', 'Cargo.toml')
        sekreto_url, sekreto_rev = sekreto_source(port)
        patches = {'README': readme.get('patch', {}).get(sekreto_url),
                   'rust/Cargo.toml': port.get('patch', {}).get(sekreto_url),
                   'rust/corpus/Cargo.toml': corpus.get('patch', {}).get(sekreto_url)}
        if None in patches.values() or 1 != len({json.dumps(p, sort_keys=True)
                                                 for p in patches.values()}):
            fail('the [patch] for ' + sekreto_url + ' differs: ' + json.dumps(patches))
        plugin = patches['README'].get('voxgig_plugin') or {}
        if not plugin.get('git') or not plugin.get('rev'):
            fail('the [patch] names no plugin commit')
        direct = port.get('dependencies', {}).get('voxgig_plugin')
        if direct != {'git': plugin['git'], 'rev': plugin['rev']}:
            fail('rust/Cargo.toml takes another plugin than its [patch] gives sekreto: '
                 + json.dumps(direct))
        if corpus.get('dependencies', {}).get('voxgig_sekreto') != {
                'git': sekreto_url, 'rev': sekreto_rev}:
            fail('rust/corpus/Cargo.toml takes another sekreto than the port')

        app = os.path.join(work, 'app')
        os.makedirs(os.path.join(app, 'src'))
        os.makedirs(os.path.join(app, 'sdk', 'src'))
        requirement = feature_requirement(repo)
        with open(os.path.join(app, 'sdk', 'Cargo.toml'), 'w', encoding='utf-8') as handle:
            handle.write(SDK % requirement)
        with open(os.path.join(app, 'sdk', 'src', 'lib.rs'), 'w', encoding='utf-8') as handle:
            handle.write(SDK_LIB)
        body = block.replace('[dependencies]\n', '[dependencies]\npad_sdk = { path = "sdk" }\n', 1)
        body = body.replace(STATION_LINE, 'voxgig_station = { git = "file://' + repo
                            + '", rev = "' + local + '" }\n')
        with open(os.path.join(app, 'Cargo.toml'), 'w', encoding='utf-8') as handle:
            handle.write(APP % body)
        with open(os.path.join(app, 'src', 'main.rs'), 'w', encoding='utf-8') as handle:
            handle.write(CHECK)
        run('build an application, and an SDK that names voxgig_station ' + requirement,
            ['cargo', 'build', '--quiet', '--manifest-path', os.path.join(app, 'Cargo.toml')],
            env=env)

        found = packages(app, env)
        expect = {
            'voxgig_station': 'git+file://' + repo + '?rev=' + local + '#' + local,
            'voxgig_sekreto': 'git+' + sekreto_url + '?rev=' + sekreto_rev + '#' + sekreto_rev,
            'voxgig_sekreto_plugins': 'git+' + sekreto_url + '?rev=' + sekreto_rev + '#'
                                      + sekreto_rev,
            'voxgig_plugin': 'git+' + plugin['git'] + '?rev=' + plugin['rev'] + '#'
                             + plugin['rev'],
            'voxgig-struct': CRATES_IO,
        }
        for name, source in expect.items():
            got = found.get(name, [])
            if 1 != len(got) or got[0][1] != source:
                fail(name + ' resolved to ' + json.dumps(got) + ', not ' + source)
        local_crates = sorted(name for name, got in found.items()
                              if any(None is src for _, src in got))
        if ['app', 'pad_sdk'] != local_crates:
            fail('crates taken by path: ' + ', '.join(local_crates))

        away = os.path.join(work, 'away')
        os.mkdir(away)
        run('use station from ' + away,
            [os.path.join(app, 'target', 'debug', 'app'),
             os.path.join(repo, 'spec', 'config-shape.json')],
            cwd=away, env=dict(env, PAD_APIKEY='install-check-value'))
        print(' '.join(name + ' ' + found[name][0][0] for name in sorted(expect)), flush=True)
    print('rust-install-check: ' + rev[:12] + ' builds with a fresh CARGO_HOME'
          ' and runs outside a checkout')


if __name__ == '__main__':
    main()
