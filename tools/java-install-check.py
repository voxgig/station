#!/usr/bin/env python3
"""Install the java port as an application's Maven takes it, and use it from
a directory with no checkout in reach.

It runs the install block in java/README.md with station's archive swapped
for the tree the commit HEAD names, or REV, so commit first. The block
fetches sekreto, plugin and struct from GitHub at the commits it names, and
`make install` puts the four in the local Maven repository, a fresh one
here. The application is a pom with the README's dependency on station,
built by Maven and run with the classpath Maven resolved. Station's
installed pom must name sekreto, plugin and struct, and nothing else.
"""
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STATION_LINE = ('curl -fsSL https://github.com/voxgig/station/archive/<commit>.tar.gz'
                ' | tar -xz\n')
FETCHED = re.compile(r'https://github\.com/voxgig/(sekreto|plugin|struct)/archive/([0-9a-f]{40})\.tar\.gz')

# What the application's classpath must hold, each from its own jar in the
# repository: (groupId path, artifactId, version, a class the jar carries).
JARS = (
    ('com/voxgig', 'station', None, 'com.voxgig.station.Station'),
    ('com/voxgig', 'sekreto-java', '0.0.0', 'com.voxgig.sekreto.plugins.Plugins'),
    ('com/voxgig', 'plugin-java', '0.2.0', 'voxgig.plugin.Plugin'),
    ('com/voxgig', 'struct-java', '0.1.1', 'voxgig.struct.Struct'),
)

POM = '{http://maven.apache.org/POM/4.0.0}'

APP = '''<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>example</groupId>
  <artifactId>app</artifactId>
  <version>1.0.0</version>
  <properties>
    <maven.compiler.release>17</maven.compiler.release>
    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>
  </properties>
  <dependencies>
%s
  </dependencies>
  <build>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-compiler-plugin</artifactId>
        <version>3.14.0</version>
      </plugin>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-dependency-plugin</artifactId>
        <version>3.8.1</version>
      </plugin>
    </plugins>
  </build>
</project>
'''

CHECK = r'''
import com.voxgig.station.Feature;
import com.voxgig.station.Station;
import com.voxgig.station.StationError;

import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public class Check {

  static void fail(String why) {
    System.err.println(why);
    System.exit(1);
  }

  static Map<String, Object> map(Object... kv) {
    Map<String, Object> out = new LinkedHashMap<>();
    for (int i = 0; i < kv.length; i += 2) {
      out.put((String) kv[i], kv[i + 1]);
    }
    return out;
  }

  static Map<String, Object> config(Map<String, Object> block) {
    return map("config", map("station", 1, "profiles",
        map("default", map("sdk", map("pad", block)))));
  }

  public static void main(String[] args) throws Exception {
    byte[] shape;
    try (InputStream in = Station.class.getResourceAsStream("config-shape.json")) {
      if (null == in) {
        fail("the installed jar carries no config shape");
      }
      shape = in.readAllBytes();
    }
    if (!Arrays.equals(Files.readAllBytes(Path.of(args[0])), shape)) {
      fail("the installed config shape is not spec/config-shape.json");
    }

    try {
      new Station(config(map("actve", true)));
      fail("a misspelled key was not refused");
    } catch (StationError e) {
      if (!"station_config_invalid".equals(e.code) || !e.getMessage().contains("actve")) {
        fail("refused for the wrong reason: " + e.getMessage());
      }
    }

    Station station = new Station(config(map("secret", "pad.apikey")));
    Map<String, Object> warm = station.warm(List.of("pad"));
    if (!List.of("pad").equals(warm.get("warmed")) || !List.of().equals(warm.get("missed"))) {
      fail("the env secret did not resolve: " + warm);
    }
    if (station.redact("a install-check-value b").contains("install-check-value")) {
      fail("the resolved secret was not redacted");
    }
    station.close();

    List<String> order = Feature.featureNames(Feature.resolveorder(map(
        "cache", map(),
        "log", map("order", map("before", List.of("cache"))))));
    if (!List.of("log", "cache").equals(order)) {
      fail("a constraint did not order the features: " + order);
    }

    for (int i = 1; i < args.length; i += 2) {
      Path from = Path.of(Class.forName(args[i]).getProtectionDomain()
          .getCodeSource().getLocation().toURI()).toRealPath();
      if (!from.equals(Path.of(args[i + 1]).toRealPath())) {
        fail(args[i] + " loaded from " + from + ", not " + args[i + 1]);
      }
    }
  }
}
'''

SCRUB = ('STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME', 'OMNI_HOME', 'PAD_APIKEY')


def run(step, cmd, **kw):
    print('java-install-check: ' + step, flush=True)
    if 0 != subprocess.run(cmd, **kw).returncode:
        sys.exit('java-install-check: FAILED to ' + step)


def fail(why):
    sys.exit('java-install-check: ' + why)


def readme_install(repo):
    with open(os.path.join(repo, 'java', 'README.md'), encoding='utf-8') as handle:
        text = handle.read()
    section = re.search(r'^## Install\n(.*?)^## ', text, re.S | re.M)
    if not section:
        fail('java/README.md has no "## Install" section')
    block = re.search(r'^```sh\n(.*?)^```', section.group(1), re.S | re.M)
    dep = re.search(r'^```xml\n(.*?)^```', section.group(1), re.S | re.M)
    if not block or not dep:
        fail('java/README.md has no sh and xml blocks under "## Install"')
    return block.group(1), dep.group(1)


def declared(pom):
    out = []
    for dep in ET.parse(pom).getroot().iterfind(POM + 'dependencies/' + POM + 'dependency'):
        parts = (dep.findtext(POM + part) for part in
                 ('groupId', 'artifactId', 'version', 'scope'))
        out.append(':'.join(part for part in parts if part))
    return sorted(out)


def main():
    rev = os.environ.get('REV') or subprocess.run(
        ['git', '-C', ROOT, 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True).stdout.strip()
    env = {k: v for k, v in os.environ.items() if k not in SCRUB}
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.realpath(tmp)
        m2 = os.path.join(work, 'm2')
        env['MAVEN_OPTS'] = (env.get('MAVEN_OPTS', '') + ' -Dmaven.repo.local=' + m2).strip()

        print('java-install-check: archive the tree at ' + rev[:12], flush=True)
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

        block, dep = readme_install(repo)
        if STATION_LINE not in block:
            fail('the README\'s install block does not fetch station as ' + STATION_LINE.strip())
        # java/Makefile falls back to checkouts at fixed paths, which would
        # hide a block that fetches a tree and never hands it to make.
        fetched = dict(FETCHED.findall(block))
        for name in ('sekreto', 'plugin', 'struct'):
            home = name.upper() + '_HOME=$PWD/' + name + '-' + fetched.get(name, '')
            if name not in fetched or home not in block:
                fail('the README\'s install block does not hand make the ' + name + ' it fetches')
        want = ('<dependency>\n  <groupId>com.voxgig</groupId>\n'
                '  <artifactId>station</artifactId>\n'
                '  <version>' + version + '</version>\n</dependency>\n')
        if want != dep:
            fail('the README\'s dependency is not station at ' + version + ':\n' + dep)
        script = block.replace(STATION_LINE, '').replace('<commit>', rev)
        run('run the README\'s install block, fetching sekreto, plugin and struct',
            ['bash', '-euo', 'pipefail', '-c', script], cwd=fetch, env=env)

        expect = []
        for group, artifact, pinned, cls in JARS:
            v = pinned or version
            jar = os.path.join(m2, group, artifact, v, artifact + '-' + v + '.jar')
            if not os.path.isfile(jar):
                fail('nothing installed at ' + jar)
            expect += [cls, jar]

        pom = os.path.join(m2, 'com/voxgig/station', version, 'station-' + version + '.pom')
        names = sorted(group.replace('/', '.') + ':' + artifact + ':' + pinned
                       for group, artifact, pinned, _ in JARS if pinned)
        if names != declared(pom):
            fail('station\'s installed pom declares ' + ' '.join(declared(pom)))

        app = os.path.join(work, 'app')
        src = os.path.join(app, 'src', 'main', 'java')
        os.makedirs(src)
        with open(os.path.join(app, 'pom.xml'), 'w', encoding='utf-8') as handle:
            handle.write(APP % '\n'.join('    ' + line for line in dep.splitlines()))
        with open(os.path.join(src, 'Check.java'), 'w', encoding='utf-8') as handle:
            handle.write(CHECK)
        cpfile = os.path.join(app, 'classpath.txt')
        run('build an application whose pom names com.voxgig:station:' + version,
            ['mvn', '-B', '-ntp', '-q', '-f', os.path.join(app, 'pom.xml'), 'package',
             'dependency:build-classpath', '-Dmdep.outputFile=' + cpfile], env=env)
        with open(cpfile, encoding='utf-8') as handle:
            classpath = handle.read().strip().split(os.pathsep)
        if sorted(classpath) != sorted(expect[1::2]):
            fail('the application resolved ' + ' '.join(classpath))

        away = os.path.join(work, 'away')
        os.mkdir(away)
        run('use station from ' + away,
            ['java', '-cp', os.pathsep.join([os.path.join(app, 'target', 'classes')] + classpath),
             'Check', os.path.join(repo, 'spec', 'config-shape.json')] + expect,
            cwd=away, env=dict(env, PAD_APIKEY='install-check-value'))
        print(' '.join(os.path.relpath(p, m2) for p in expect[1::2]), flush=True)
    print('java-install-check: ' + rev[:12] + ' installs into a fresh Maven repository'
          ' and runs outside a checkout')


if __name__ == '__main__':
    main()
