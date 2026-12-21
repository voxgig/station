#!/usr/bin/env python3
"""Install the csharp port as an application's NuGet takes it, and use it from
a directory with no checkout in reach.

It runs the install block in csharp/README.md with station's archive swapped
for the tree the commit HEAD names, or REV, so commit first. The block
fetches sekreto, plugin and struct from GitHub at the commits it names, and
`make pack` writes one package into a feed, a fresh one here. The application
is a project with the README's nuget.config and package reference, restored
into a global packages folder of its own and run from its build output.
"""
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_LINE = ('curl -fsSL https://github.com/voxgig/station/archive/<commit>.tar.gz'
                ' | tar -xz\n')
FETCHED = re.compile(r'https://github\.com/voxgig/(sekreto|plugin|struct)/archive/([0-9a-f]{40})\.tar\.gz')
FEED_ARG = 'pack FEED=$PWD/feed\n'

# The package's whole payload: what lib/ carries to run, and what ref/ shows
# a compiler.
LIB = ('VoxgigPlugin', 'VoxgigSekreto', 'VoxgigSekretoPlugins', 'VoxgigStation',
       'VoxgigStruct')
REF = ('VoxgigStation',)

APP = '''<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>disable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
  </PropertyGroup>
  <ItemGroup>
    %s
  </ItemGroup>
</Project>
'''

CHECK = r'''using System.Reflection;
using Voxgig.Station;

static void Fail(string why)
{
    Console.Error.WriteLine(why);
    Environment.Exit(1);
}

static Dictionary<string, object> Map(params object[] kv)
{
    var m = new Dictionary<string, object>();
    for (int i = 0; i < kv.Length; i += 2)
    {
        m[(string)kv[i]] = kv[i + 1];
    }
    return m;
}

static Dictionary<string, object> Config(string key) =>
    Map("config", Map("station", 1, "profiles",
        Map("default", Map("sdk", Map(key, Map("secret", "pad.apikey"))))));

try
{
    new Station(Config("pad$"));
    Fail("an sdk key with an empty tag was not refused");
}
catch (StationError err)
{
    if ("station_instance_api" != err.Code || !err.Message.Contains("\"pad$\""))
    {
        Fail("refused for the wrong reason: " + err.Message);
    }
}

// struct's validate, as Open() runs it.
try
{
    Station.Open(Map("config", Map("station", 1, "profiles",
        Map("default", Map("sdk", Map("pad", Map("bass", 1)))))));
    Fail("a station.json outside the shape was not refused");
}
catch (StationError err)
{
    if ("station_config_invalid" != err.Code
        || !err.Message.Contains("Unexpected keys at field profiles.default.sdk.pad: bass"))
    {
        Fail("refused for the wrong reason: " + err.Message);
    }
}

// plugin's order, as station takes it from the package's own assembly.
var order = string.Join(",", Feature.ResolveOrder(Map(
    "retry", Map("order", Map("after", "cache$eu")), "cache$eu", Map("order", Map("band", 0.5)),
    "log", Map())).Select(row => row.Name));
if ("log,cache$eu,retry" != order)
{
    Fail("the feature order is " + order);
}

// The seam a generated SDK's station feature binds through.
var station = new Station(Config("pad"));
var sdkconfig = Map(
    "main", Map("name", "Pad", "slug", "pad", "version", "1.0.0", "target", "csharp"),
    "options", Map("auth", Map("prefix", "Bearer")));
var binding = station.FeatureBinding(new object(), new List<string> { "station" }, null,
    sdkconfig, Map(), Map());
if (!"R1".Equals(binding["rung"]))
{
    Fail("the binding is not at rung R1: " + binding["rung"]);
}
string sent = null;
station.Transport("pad", "https://pad.example/items",
    Map("headers", Map("authorization", "Bearer " + binding["placeholder"])), true, null,
    (url, def) =>
    {
        sent = ((Dictionary<string, object>)def["headers"])["authorization"] as string;
        return Map("status", 200, "headers", Map());
    });
if ("Bearer install-check-value" != sent)
{
    Fail("the env secret was not placed: " + sent);
}
if (station.Redact("a install-check-value b").Contains("install-check-value"))
{
    Fail("the resolved secret was not redacted");
}
station.Close();

string output = Path.GetFullPath(args[0]);
var loaded = new Dictionary<string, Assembly>();
foreach (Assembly asm in AppDomain.CurrentDomain.GetAssemblies())
{
    loaded[asm.GetName().Name] = asm;
}
for (int i = 1; i < args.Length; i++)
{
    if (!loaded.TryGetValue(args[i], out Assembly asm))
    {
        Fail(args[i] + " was never loaded");
    }
    string from = Path.GetDirectoryName(asm.Location);
    if (output.TrimEnd(Path.DirectorySeparatorChar) != from)
    {
        Fail(args[i] + " loaded from " + asm.Location + ", not " + output);
    }
}
'''

SCRUB = ('STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'OMNI_HOME', 'PAD_APIKEY',
         'NUGET_PACKAGES', 'SekretoPath', 'SekretoPluginsPath', 'PluginPath', 'OmniPath',
         'StructPath')


def run(step, cmd, **kw):
    print('csharp-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('csharp-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('csharp-install-check: ' + why)


def readme_install(repo):
    with open(os.path.join(repo, 'csharp', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    if not section:
        fail('csharp/README.md has no "## Install" section')
    block = re.search(r'^```sh\n(.*?)^```', section.group(1), re.S | re.M)
    xml = re.findall(r'^```xml\n(.*?)^```', section.group(1), re.S | re.M)
    config = [x for x in xml if '<configuration>' in x]
    ref = [x for x in xml if '<PackageReference' in x]
    if not block or 1 != len(config) or 1 != len(ref):
        fail('csharp/README.md needs an sh block, a nuget.config and a package reference'
             ' under "## Install"')
    return block.group(1), config[0], ref[0]


def check_package(feed, version):
    name = 'Voxgig.Station.' + version + '.nupkg'
    found = sorted(os.listdir(feed)) if os.path.isdir(feed) else []
    if [name] != found:
        fail('the feed holds ' + str(found) + ', not ' + name)
    with zipfile.ZipFile(os.path.join(feed, name)) as pkg:
        names = pkg.namelist()
        nuspec = pkg.read('Voxgig.Station.nuspec').decode('utf-8-sig')
    assets = sorted(n for n in names if n.startswith(('lib/', 'ref/')))
    want = sorted(['lib/net8.0/' + a + '.dll' for a in LIB]
                  + ['ref/net8.0/' + a + '.dll' for a in REF])
    if want != assets:
        fail('the package carries ' + ' '.join(assets))
    if '<dependency ' in nuspec or '<version>' + version + '</version>' not in nuspec:
        fail('the package names a dependency, or another version:\n' + nuspec)


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items() if k not in SCRUB}
    env.update(DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1',
               DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)
        packages = os.path.join(work, 'nuget')

        print('csharp-install-check: archive the tree at ' + rev[:12], flush=True)
        tree = subprocess.run(['git', '-C', ROOT, 'archive', '--format=tar',
                               '--prefix=station-' + rev + '/', rev],
                              check=True, capture_output=True).stdout
        fetch = os.path.join(work, 'fetch')
        os.mkdir(fetch)
        safe = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
        with tarfile.open(fileobj=io.BytesIO(tree)) as archive:
            archive.extractall(fetch, **safe)
        repo = os.path.join(fetch, 'station-' + rev)
        with open(os.path.join(repo, 'VERSION'), encoding='utf-8') as handle:
            version = handle.read().strip()

        block, config, ref = readme_install(repo)
        if STATION_LINE not in block:
            fail('the README\'s install block does not fetch station as ' + STATION_LINE.strip())
        # csharp/Makefile falls back to checkouts at fixed paths, which would
        # hide a block that fetches a tree and never hands it to make.
        fetched = dict(FETCHED.findall(block))
        for name in ('sekreto', 'plugin', 'struct'):
            home = name.upper() + '_HOME=$PWD/' + name + '-' + fetched.get(name, '')
            if name not in fetched or home not in block:
                fail('the README\'s install block does not hand make the ' + name + ' it fetches')
        if not block.endswith(FEED_ARG):
            fail('the README\'s install block does not end with ' + FEED_ARG.strip())
        want = '<PackageReference Include="Voxgig.Station" Version="' + version + '" />\n'
        if want != ref:
            fail('the README\'s reference is not station at ' + version + ':\n' + ref)
        script = block.replace(STATION_LINE, '').replace('<commit>', rev)
        run('run the README\'s install block, fetching sekreto, plugin and struct',
            ['bash', '-euo', 'pipefail', '-c', script], cwd=fetch, env=env)
        feed = os.path.join(fetch, 'feed')
        check_package(feed, version)

        app = os.path.join(fetch, 'app')
        out = os.path.join(app, 'out')
        os.mkdir(app)
        with open(os.path.join(app, 'nuget.config'), 'w', encoding='utf-8') as handle:
            handle.write(config)
        with open(os.path.join(app, 'app.csproj'), 'w', encoding='utf-8') as handle:
            handle.write(APP % ref.strip())
        with open(os.path.join(app, 'Program.cs'), 'w', encoding='utf-8') as handle:
            handle.write(CHECK)
        run('build an application whose nuget.config names the feed and whose project'
            ' names Voxgig.Station ' + version,
            ['dotnet', 'build', '--nologo', '-v', 'q', '-o', out], cwd=app,
            env=dict(env, NUGET_PACKAGES=packages))

        with open(os.path.join(app, 'obj', 'project.assets.json'), encoding='utf-8') as handle:
            assets = json.load(handle)
        key = 'Voxgig.Station/' + version
        if [key] != sorted(assets['libraries']):
            fail('the application resolved ' + ' '.join(sorted(assets['libraries'])))
        target = assets['targets']['net8.0'][key]
        if (sorted(target.get('compile', {})) != ['ref/net8.0/' + a + '.dll' for a in REF]
                or sorted(target.get('runtime', {})) != ['lib/net8.0/' + a + '.dll' for a in LIB]):
            fail('the application compiles against ' + ' '.join(sorted(target.get('compile', {})))
                 + ' and runs with ' + ' '.join(sorted(target.get('runtime', {}))))
        meta = os.path.join(packages, 'voxgig.station', version, '.nupkg.metadata')
        with open(meta, encoding='utf-8') as handle:
            source = json.load(handle).get('source', '')
        if os.path.realpath(source) != feed:
            fail('NuGet took Voxgig.Station from ' + source + ', not ' + feed)

        away = os.path.join(work, 'away')
        os.mkdir(away)
        run('use station from ' + away,
            ['dotnet', os.path.join(out, 'app.dll'), out] + list(LIB),
            cwd=away, env=dict(env, PAD_APIKEY='install-check-value'))
    print('csharp-install-check: ' + rev[:12] + ' packs into a local feed, restores from it'
          ' alone, and runs outside a checkout')


if __name__ == '__main__':
    main()
