#!/usr/bin/env python3
"""Take the elixir port as an application's Mix does, and use it from a
directory with no checkout in reach.

The application names station by the entry under "## Install" in
elixir/README.md, with station's repository swapped for a fresh one that
holds the tree the commit HEAD names, or REV, so commit first: Mix cannot
clone this checkout, which is shallow. A project beside it stands in for a
generated SDK. It names station by the requirement an sdkgen that does not
read the feature model's `optional` mark writes, which the entry's
`override: true` replaces, and carries struct's elixir port as a generated
SDK carries its own copy, fetched from GitHub at the commit
python/pyproject.toml pins, and the five modules of plugin's elixir port
station carries, under plugin's own module names, as an SDK generated with
`secrets` carries them, fetched at the commit rust/Cargo.toml pins. The
application is built as a release too, which Mix refuses when two
applications define one module. Mix reads that requirement through Hex, so
Hex goes into a fresh MIX_HOME; a second application, with the entry alone,
resolves station with no Hex at all.
"""
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_GIT = 'git: "https://github.com/voxgig/station.git",'
ENTRY_LINES = (
    '{:voxgig_station,\n',
    ' ' + STATION_GIT + '\n',
    ' ref: "<commit>",\n',
    ' sparse: "elixir",\n',
    ' override: true}\n',
)
STRUCT_FILE = 'https://raw.githubusercontent.com/voxgig/struct/%s/elixir/lib/voxgig_struct.ex'
PLUGIN_FILE = 'https://raw.githubusercontent.com/voxgig/plugin/%s/elixir/lib/voxgig_plugin/%s.ex'
PLUGIN_MODULES = ('types', 'error', 'ref', 'order', 'config')

PROJECT = '''defmodule %s.MixProject do
  use Mix.Project

  def project do
    [app: :%s, version: "0.0.0", elixir: "~> 1.14", deps: deps()]
  end

  def application, do: [extra_applications: []]

  defp deps do
    [
%s
    ]
  end
end
'''

CHECK = r'''alias Voxgig.Station
alias Voxgig.Station.Adapter
alias Voxgig.Struct, as: S

fail = fn why ->
  IO.puts(:stderr, why)
  System.halt(1)
end

[bad, station_ebin, sdk_ebin] = System.argv()

for {mod, ebin} <- [
      {Station, station_ebin},
      {Adapter, station_ebin},
      {Voxgig.Station.Plugin.Order, station_ebin},
      {S, sdk_ebin},
      {Voxgig.Plugin.Order, sdk_ebin}
    ] do
  where = to_string(:code.which(mod))

  if not String.starts_with?(where, ebin <> "/") do
    fail.(inspect(mod) <> " loaded from " <> where <> ", not " <> ebin)
  end
end

try do
  Station.new(%{"folder" => bad})
  fail.("a station.json that is not JSON was not refused")
rescue
  err in Voxgig.Station.Error ->
    if "station_config_invalid" != err.code or
         not String.contains?(Exception.message(err), "is not valid JSON") do
      fail.("refused for the wrong reason: " <> Exception.message(err))
    end
end

# open() validates with the struct the SDK carries.
try do
  Station.new(%{"config" => %{"station" => 1, "profiles" => %{"default" => %{"sdk" => %{"pad" => %{"secrets" => "x"}}}}}})
  fail.("a config that breaks the shape was not refused")
rescue
  err in Voxgig.Station.Error ->
    if "station_config_invalid" != err.code do
      fail.("refused for the wrong reason: " <> Exception.message(err))
    end
end

# The order is plugin's, from the copy station carries.
order =
  %{"cache" => %{"order" => %{"after" => "retry"}}, "retry" => %{"order" => %{"band" => 0.5}}}
  |> Voxgig.Station.Feature.resolve_order()
  |> Enum.map(& &1.name)

if ["retry", "cache"] != order do
  fail.("the features are ordered " <> inspect(order))
end

st =
  Station.open(%{
    "config" => %{
      "station" => 1,
      "profiles" => %{"default" => %{"sdk" => %{"pad" => %{"secret" => "pad.apikey"}}}}
    }
  })

# The seam a generated SDK's station feature binds through, with no station
# in its options: open/1 made st the ambient instance.
me = self()

inner = fn _fctx, _url, fetchdef ->
  send(me, {:sent, S.getprop(S.getprop(fetchdef, "headers"), "authorization")})
  {S.jm(["status", 200, "headers", S.jm([])]), nil}
end

# A generated client holds its features in a plain list.
client = S.jm(["mode", "live"])
S.setprop(client, "features", [S.jm(["name", "station"])])
utility = S.jm(["fetcher", inner])
options = S.jm(["feature", S.jm(["station", S.jm(["active", true])])])

config =
  S.jm([
    "main",
    S.jm(["name", "Pad", "slug", "pad", "version", "1.0.0", "target", "elixir"]),
    "options",
    S.jm(["auth", S.jm(["prefix", "Bearer"])])
  ])

ctx = S.jm(["client", client, "utility", utility, "options", options, "config", config])

case Adapter.feature_binding(ctx, S.jm([])) do
  %{station: ^st, slug: "pad"} -> :ok
  other -> fail.("the binding is not pad's on the open station: " <> inspect(other))
end

if [%{"slug" => "pad", "rung" => "R1"}] != Enum.map(Station.plugins(st), &Map.take(&1, ["slug", "rung"])) do
  fail.("pad is not registered at rung R1: " <> inspect(Station.plugins(st)))
end

# Binding writes nothing into the SDK's options (design station.md 3.6):
# the transport puts the placeholder where the SDK put no credential.
if nil != S.getprop(options, "apikey"), do: fail.("the binding wrote the SDK's options")
wrapped = S.getprop(utility, "fetcher")
fetchdef = S.jm(["method", "GET", "headers", S.jm([])])

case wrapped.(S.jm(["client", client]), "https://pad.example/items", fetchdef) do
  {_res, nil} -> :ok
  {_res, err} -> fail.("the request failed: " <> Exception.message(err))
end

receive do
  {:sent, "Bearer install-check-value"} -> :ok
  {:sent, other} -> fail.("the env secret was not placed: " <> inspect(other))
after
  0 -> fail.("the inner transport was never called")
end

if String.contains?(Station.redact(st, "a install-check-value b"), "install-check-value") do
  fail.("the resolved secret was not redacted")
end

kinds = for ev <- Station.events(st), do: ev["kind"]

if not Enum.member?(kinds, "construct") or not Enum.member?(kinds, "http") do
  fail.("the events are " <> inspect(kinds))
end

Station.close(st)
'''

SCRUB = ('ERL_LIBS', 'ERL_FLAGS', 'ERL_AFLAGS', 'ERL_ZFLAGS', 'ELIXIR_ERL_OPTIONS',
         'STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'OMNI_HOME', 'PAD_APIKEY')


def run(step, cmd, **kw):
    print('elixir-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('elixir-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('elixir-install-check: ' + why)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(text)


def readme_entry(repo):
    with open(os.path.join(repo, 'elixir', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    if not section:
        fail('elixir/README.md has no "## Install" section')
    blocks = re.findall(r'^```elixir\n(.*?)^```', section.group(1), re.S | re.M)
    if 1 != len(blocks):
        fail('elixir/README.md needs one elixir block under "## Install"')
    if ''.join(ENTRY_LINES) != blocks[0]:
        fail('the README\'s entry is not\n' + ''.join(ENTRY_LINES) + 'but\n' + blocks[0])
    return blocks[0]


def feature_requirement(repo):
    with open(os.path.join(repo, 'sdkgen-station', '.sdk', 'model', 'feature', 'station.aontu'),
              encoding='utf-8') as handle:
        found = re.search(r"deps: elixir: \{\s*'voxgig_station': \{[^}]*version: '([^']+)'",
                          handle.read())
    if not found:
        fail('the feature model names no elixir dependency on voxgig_station')
    # sdkgen's Package_elixir writes it so.
    op = re.match(r'^(>=|<=|~>|==|!=|>|<)\s*(.+)$', found.group(1))
    return op.group(1) + ' ' + op.group(2) if op else '~> ' + found.group(1)


def plugin_pin(repo):
    with open(os.path.join(repo, 'rust', 'Cargo.toml'), encoding='utf-8') as handle:
        pins = set(re.findall(r'voxgig_plugin = \{ git = "https://github\.com/voxgig/plugin",'
                              r' rev = "([0-9a-f]{40})" \}', handle.read()))
    if 1 != len(pins):
        fail('rust/Cargo.toml pins plugin at %d commits, not one' % len(pins))
    return pins.pop()


def struct_pin(repo):
    with open(os.path.join(repo, 'python', 'pyproject.toml'), encoding='utf-8') as handle:
        pin = re.search(r'github\.com/voxgig/struct\.git@([0-9a-f]{40})', handle.read())
    if not pin:
        fail('python/pyproject.toml pins no struct commit')
    return pin.group(1)


def resolve(step, app, env, repo, local):
    run(step, ['mix', 'deps.get'], cwd=app, env=env, stdin=subprocess.DEVNULL)
    run('compile it', ['mix', 'compile'], cwd=app, env=env, stdin=subprocess.DEVNULL)
    with open(os.path.join(app, 'mix.lock'), encoding='utf-8') as handle:
        lock = handle.read()
    want = ('"voxgig_station": {:git, "%s", "%s", [ref: "%s", sparse: "elixir"]},'
            % (repo, local, local))
    entries = re.findall(r'^  "[^"]+": .*$', lock, re.M)
    if ['  ' + want] != entries:
        fail('mix.lock holds\n' + '\n'.join(entries) + '\nnot\n  ' + want)


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items()
           if k not in SCRUB and not k.startswith(('MIX_', 'HEX_'))}
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)

        print('elixir-install-check: archive the tree at ' + rev[:12], flush=True)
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

        entry = readme_entry(repo)
        entry = entry.replace(STATION_GIT, 'git: "' + repo + '",').replace('<commit>', local)
        entry = ''.join('      ' + line for line in entry.splitlines(True)).rstrip('\n')
        requirement = feature_requirement(repo)
        pin = struct_pin(repo)
        ppin = plugin_pin(repo)

        alone = os.path.join(work, 'alone')
        write(os.path.join(alone, 'mix.exs'), PROJECT % ('Alone', 'alone', entry))
        resolve('resolve station from the README\'s entry alone, with no Hex', alone,
                dict(env, MIX_HOME=os.path.join(work, 'mix-alone'),
                     HEX_HOME=os.path.join(work, 'hex-alone')), repo, local)

        app = os.path.join(work, 'app')
        sdk = os.path.join(app, 'sdk')
        write(os.path.join(sdk, 'mix.exs'), PROJECT % (
            'PadSdk', 'pad_sdk', '      {:voxgig_station, "' + requirement + '"}'))
        os.makedirs(os.path.join(sdk, 'lib'))
        run('fetch struct\'s elixir port at ' + pin[:12],
            ['curl', '-fsSL', '-o', os.path.join(sdk, 'lib', 'voxgig_struct.ex'),
             STRUCT_FILE % pin], env=env)
        os.makedirs(os.path.join(sdk, 'lib', 'plugin'))
        for stem in PLUGIN_MODULES:
            run('fetch plugin\'s ' + stem + '.ex at ' + ppin[:12],
                ['curl', '-fsSL', '-o', os.path.join(sdk, 'lib', 'plugin', stem + '.ex'),
                 PLUGIN_FILE % (ppin, stem)], env=env)
        write(os.path.join(app, 'mix.exs'), PROJECT % (
            'App', 'app', '      {:pad_sdk, path: "sdk"},\n' + entry))
        appenv = dict(env, MIX_HOME=os.path.join(work, 'mix'), HEX_HOME=os.path.join(work, 'hex'))
        run('install Hex into a fresh MIX_HOME', ['mix', 'local.hex', '--force'],
            env=appenv, stdin=subprocess.DEVNULL)
        resolve('resolve station beside an SDK that names voxgig_station ' + requirement,
                app, appenv, repo, local)

        away = os.path.join(work, 'away')
        bad = os.path.join(work, 'bad')
        os.mkdir(away)
        write(os.path.join(bad, 'station.json'), '{"station": 1,')
        check = os.path.join(work, 'scripts', 'check.exs')
        write(check, CHECK)
        lib = os.path.join(app, '_build', 'dev', 'lib')
        ebins = [os.path.join(lib, name, 'ebin') for name in ('voxgig_station', 'pad_sdk')]
        run('use station from ' + away,
            ['elixir', '-pa', ebins[0], '-pa', ebins[1], check, bad] + ebins,
            cwd=away, env=dict(env, HOME=away, PAD_APIKEY='install-check-value'))
        run('build the application as a release',
            ['mix', 'release', '--overwrite', '--quiet'], cwd=app,
            env=dict(appenv, MIX_ENV='prod'), stdin=subprocess.DEVNULL)
    print('elixir-install-check: ' + rev[:12] + ' resolves from git with a fresh MIX_HOME,'
          ' runs outside a checkout and builds as a release beside an SDK that carries plugin')


if __name__ == '__main__':
    main()
