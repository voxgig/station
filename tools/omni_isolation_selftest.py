#!/usr/bin/env python3
"""Mutation test for tools/omni_isolation.py.

A guard that has never failed is not a guard.  This injects an omni
declaration into every port - once into the library manifest, once into a
shipped source file - and requires the checker to catch each one.  It also
injects into the block that is deliberately EXEMPT (npm `devDependencies`)
and requires the checker to stay quiet, because a check that fires on the
correct tree is as useless as one that never fires.

Not ceremony.  In the struct port of this tool three source globs described
a layout that repo does not have, and all three reported "clean" while
reading zero files; a whole port was missing from the tables while the output
said everything was fine; and the devDependencies exemption inserted a
duplicate JSON key, so the injected entry was discarded before the checker
saw it and the case passed without exercising anything.  Only mutation found
any of that.

Every mutation is applied to a working-tree copy and reverted in a `finally`,
so an interrupted run leaves the tree as it found it.

Exit status: 0 if every mutation produced the expected verdict, 1 otherwise.
"""

import importlib.util
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHECK = [sys.executable, 'tools/omni_isolation.py']

_spec = importlib.util.spec_from_file_location(
    'omni_isolation', ROOT / 'tools' / 'omni_isolation.py')
ISO = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ISO)

# NOT a comment: whole-line comments are skipped by the scanner on purpose,
# so a `//`-prefixed marker would be silently ignored and every source
# mutation would pass while testing nothing. Spells omni every way any
# port's pattern looks for, including a standalone `Omni`.
LEAK = 'LEAK voxgig_omni VoxgigOmni Omni voxgig.omni voxgig/omni omni\n'

MANIFEST = [
    ('go', 'go/go.mod', 'module github.com/voxgig/station/go',
     'module github.com/voxgig/station/go\n\nrequire github.com/voxgig/omni/go v0.0.0-20260825220049-74ae081d405a'),
    ('proxy', 'proxy/go.mod', 'module github.com/voxgig/station/proxy',
     'module github.com/voxgig/station/proxy\n\nrequire github.com/voxgig/omni/go v0.0.0-20260825220049-74ae081d405a'),
    ('rust', 'rust/Cargo.toml', '[lib]',
     '[dev-dependencies]\nvoxgig_omni = { path = "../vendor/omni/rust" }\n\n[lib]'),
    # A renamed crate: the key says `runner`, and code imports the alias too.
    ('rust', 'rust/Cargo.toml', '[lib]',
     '[dependencies]\nrunner = { package = "voxgig_omni", version = "0.1" }\n\n[lib]'),
    # Into the EXISTING `dependencies` object. Both files already have one, so
    # injecting a second top-level key is silently discarded by json.loads
    # (last wins) and the mutation would test nothing while reporting clean.
    ('typescript', 'typescript/package.json', '"dependencies": {',
     '"dependencies": {\n    "@voxgig/omni": "^0.1.1",'),
    # An npm alias: the key says nothing, the value resolves omni.
    ('javascript', 'javascript/package.json', '"dependencies": {',
     '"dependencies": {\n    "runner": "npm:@voxgig/omni@1.0.0",'),
    ('python', 'python/pyproject.toml', '[project]',
     '[project]\ndependencies = ["voxgig-omni>=0.1"]'),
    # Dependencies declared dynamic with no resolvable source must FAIL.
    ('python', 'python/pyproject.toml', '[project]',
     '[project]\ndynamic = ["dependencies"]'),
    ('php', 'php/composer.json', '"require": {',
     '"require": { "voxgig/omni": "^0.1",'),
    ('ruby', 'ruby/voxgig_station.gemspec', "  spec.add_dependency 'voxgig_struct'\n",
     "  spec.add_dependency 'voxgig_struct'\n  spec.add_dependency 'voxgig_omni'\n"),
    # The form `gem spec --ruby` writes.
    ('ruby', 'ruby/voxgig_station.gemspec', "  spec.add_dependency 'voxgig_struct'\n",
     "  spec.add_dependency 'voxgig_struct'\n"
     "  spec.add_runtime_dependency(%q<voxgig_omni>.freeze, [\">= 0\"])\n"),
    ('csharp', 'csharp/src/Station.csproj', '</Project>',
     '<ItemGroup><PackageReference Include="Voxgig.Omni" Version="0.1.0" /></ItemGroup></Project>'),
    # A reference by property: the Include says `$(StructPath)`, and only
    # the default the file gives the property names omni. Then the same
    # through a second property, which the first one's value refers to.
    ('csharp', 'csharp/src/Station.csproj',
     '../../../struct/csharp/VoxgigStruct.csproj</StructPath>',
     '../../../omni/csharp/src/Runner.csproj</StructPath>'),
    ('csharp', 'csharp/src/Station.csproj', '</Project>',
     '<PropertyGroup><RunnerHome>../../../omni</RunnerHome>'
     '<RunnerPath>$(RunnerHome)/csharp/src/Runner.csproj</RunnerPath></PropertyGroup>'
     '<ItemGroup><ProjectReference Include="$(RunnerPath)" /></ItemGroup></Project>'),
    ('java', 'java/pom.xml', '<dependencies>',
     '<dependencies>\n    <dependency>\n      <groupId>com.voxgig</groupId>\n'
     '      <artifactId>omni-java</artifactId>\n      <version>0.1.0</version>\n    </dependency>'),
    # A system-scoped jar: the coordinates say nothing, the path is omni's.
    ('java', 'java/pom.xml', '<dependencies>',
     '<dependencies>\n    <dependency><groupId>x</groupId><artifactId>runner</artifactId>'
     '<version>1</version><scope>system</scope>'
     '<systemPath>${basedir}/../../omni/java/build/runner.jar</systemPath></dependency>'),
    ('java', 'java/deps/sekreto/pom.xml', '<dependencies>',
     '<dependencies>\n    <dependency><groupId>com.voxgig</groupId>'
     '<artifactId>omni-java</artifactId><version>0.1.0</version></dependency>'),
    ('java', 'java/deps/plugin/pom.xml', '<build>',
     '<dependencies><dependency><groupId>com.voxgig</groupId>'
     '<artifactId>omni-java</artifactId><version>0.1.0</version></dependency></dependencies>\n  <build>'),
    # After struct, so the reader is shown to read past the first entry of
    # the region.
    ('dart', 'dart/pubspec.yaml', '      path: dart\n',
     '      path: dart\n  voxgig_omni:\n    path: ../vendor/omni/dart\n'),
    # A path OVERRIDE, which is how omni would be wired in without touching
    # `dependencies` at all.
    ('dart', 'dart/pubspec.yaml', 'environment:',
     'dependency_overrides:\n  voxgig_omni:\n    path: ../vendor/omni/dart\n\nenvironment:'),
    ('elixir', 'elixir/mix.exs', 'deps: [],',
     'deps: [{:voxgig_omni, path: "../vendor/omni/elixir"}],'),
    # swift with the gate deleted: unconditional, and unevaluatable for a
    # consumer with no symlink.
    # The WHOLE ternary. Replacing only its head left `? [] :` behind, and the
    # gate regex - whose \\s spans newlines - matched across the leftover,
    # so the mutation reported clean against a correct check.
    ('swift', 'swift/Package.swift',
     '(nil == omniPath\n    ? []\n    : [.package(name: "VoxgigOmni", path: omniPath!)]),',
     '[.package(name: "VoxgigOmni", path: "../omni/swift")],'),
    # struct is the one package allowed outside the gate, so its declaration
    # is where omni would be slipped in next: under struct's name, by a
    # literal path, by another variable, by struct's own variable
    # repointed, and by a registry URL. The last two name no omni at all,
    # which is what proves the allowlist rather than the word.
    ('swift', 'swift/Package.swift', 'path: structLink)',
     'path: "../../omni/swift")'),
    ('swift', 'swift/Package.swift', 'path: structLink)', 'path: omniLink)'),
    ('swift', 'swift/Package.swift', 'appendingPathComponent("vendor/struct")',
     'appendingPathComponent("vendor/omni")'),
    ('swift', 'swift/Package.swift',
     '.package(name: "VoxgigStruct", path: structLink)',
     '.package(name: "VoxgigStruct", url: "https://github.com/voxgig/struct", from: "0.1.0")'),
    ('swift', 'swift/Package.swift', 'path: structLink)',
     'path: "../../struct/swift")'),
    ('swift', 'swift/Package.swift',
     'let structLink = here.appendingPathComponent("vendor/struct").path',
     'let structLink = runnerLink'),

    # THE FIVE EVASIONS Codex found on the sekreto copy of this tool. Each
    # declared omni in a way that read clean, and each is here so it cannot
    # read clean again.
    ('go', 'go/go.mod', 'module github.com/voxgig/station/go',
     'module github.com/voxgig/station/go\n\nrequire innocent/pkg v1.0.0\n\nreplace (\n\tinnocent/pkg => github.com/voxgig/omni/go v0.0.0\n)'),
    ('csharp', 'csharp/src/Station.csproj', '</Project>',
     "<ItemGroup><PackageReference Include='Voxgig.Omni' Version='0.1.0' /></ItemGroup></Project>"),
    ('rust', 'rust/Cargo.toml', '[lib]',
     '[dependencies]\nrunner = { workspace = true }\n\n[workspace.dependencies]\nrunner = { package = "voxgig_omni", version = "0.1" }\n\n[lib]'),

    # SIX MORE, from the second Codex pass. Two of them are regressions this
    # tool's own earlier fixes introduced, which is why they are pinned here.
    # An ungated `.package(` CONCATENATED with the gated array: the gate is
    # still present, so "a gate exists somewhere" passed it.
    ('swift', 'swift/Package.swift', '] + (nil == omniPath',
     '] + [.package(name: "Evil", path: "../omni/swift")] + (nil == omniPath'),
    # A nested `.product(...)` inside a library target - the normal way a
    # target names a dependency, and unmatchable after a `[^(]` guard was
    # added to stop one `.target(` running into the next.
    ('swift', 'swift/Package.swift',
     '.product(name: "VoxgigStruct", package: "VoxgigStruct"),\n        "VoxgigStationPlugin",',
     '.product(name: "VoxgigStruct", package: "VoxgigStruct"), .product(name: "Omni", package: "VoxgigOmni"),\n        "VoxgigStationPlugin",'),
    # plugin's sources are a target of the package itself, at a vendor
    # link, so a target built from omni's sources is the same slip.
    ('swift', 'swift/Package.swift', 'path: "vendor/plugin/src")',
     'path: "vendor/omni/Sources/Omni")'),
    # The standard Mix idiom: `deps: deps()` with the list in a function.
    ('elixir', 'elixir/mix.exs', 'deps: [],',
     'deps: deps(),\n      x: 1\n    ]\n  end\n\n  defp deps do\n    [{:voxgig_omni, path: "../vendor/omni/elixir"}]'),
]

# `#include "voxgig/omni.h"` is CODE. The comment skip classified every `#`
# line as prose, which made it invisible in c and cpp - ports with no manifest,
# so the source scan is the only check they get.
PREPROCESSOR = '#include "voxgig/omni.h"\n'

# The module spelling that actually appears in code. `\bomni\b` could not
# match `voxgig_omni` - `_` is a word character, so there is no boundary - and
# that is exactly what Python and Rust import.
SOURCE_SPELLINGS = 'import voxgig_omni\nuse voxgig_omni::Runner;\n'

EXEMPT = [
    ('typescript', 'typescript/package.json', '"devDependencies": {',
     '"devDependencies": {\n    "@voxgig/omni": "^0.1.1",',
     'npm devDependencies are never installed transitively'),
    ('php', 'php/composer.json', '"require": {',
     '"require-dev": { "voxgig/omni": "^0.1" },\n  "require": {',
     "Composer never installs a dependency's require-dev"),
    ('java', 'java/pom.xml', '<dependencies>',
     '<dependencies>\n    <dependency><groupId>com.voxgig</groupId>'
     '<artifactId>omni-java</artifactId><version>0.1.0</version>'
     '<scope>test</scope></dependency>',
     "Maven never resolves a dependency's test-scoped dependencies"),
    ('java', 'java/pom.xml', '<dependencies>',
     '<!-- <dependency><artifactId>omni-java</artifactId></dependency> -->\n  <dependencies>',
     'an XML comment declares nothing'),
]


def check():
    return subprocess.run(CHECK, cwd=ROOT, capture_output=True, text=True)


def mutate(relpath, anchor, replacement, needle, expect, tag):
    path = ROOT / relpath
    original = path.read_text(encoding='utf-8', errors='surrogateescape')
    if anchor and anchor not in original:
        return ('FAIL', tag, f'anchor vanished from {relpath} - mutation tests nothing')
    try:
        body = (original.replace(anchor, replacement, 1) if anchor
                else replacement + original)
        path.write_text(body, encoding='utf-8', errors='surrogateescape')
        result = check()
        hit = 0 != result.returncode and needle in (result.stderr or '')
    finally:
        path.write_text(original, encoding='utf-8', errors='surrogateescape')
    return ('PASS' if hit == expect else 'FAIL', tag,
            'caught' if hit else 'clean')


def first_source(port):
    spec = ISO.SOURCES[port]
    for glob in spec['globs']:
        for path in sorted(ROOT.glob(glob)):
            rel = path.relative_to(ROOT).as_posix()
            if not any(rel.startswith(s) for s in spec['skip']):
                return rel
    return None


def main():
    results = []

    for n, (port, rel, anchor, repl) in enumerate(MANIFEST):
        results.append(mutate(rel, anchor, repl, f'{port}: ', True,
                              f'{port}:manifest[{n}]'))

    for port, rel, anchor, repl, why in EXEMPT:
        results.append(mutate(rel, anchor, repl, f'{port}: ', False,
                              f'{port}:exempt ({why})'))

    for port in sorted(ISO.SOURCES):
        rel = first_source(port)
        if rel is None:
            results.append(('FAIL', f'{port}:source',
                            'no shipped source file matched - the glob is dead'))
            continue
        results.append(mutate(rel, '', LEAK,
                              f'{port}: shipped source names omni', True,
                              f'{port}:source'))
        # And again with ONLY the ecosystem module spelling.
        results.append(mutate(rel, '', SOURCE_SPELLINGS,
                              f'{port}: shipped source names omni', True,
                              f'{port}:source-spelling'))
        # And a preprocessor directive, for the ports where that is the only
        # way a dependency appears at all.
        if port in ('c', 'cpp'):
            results.append(mutate(rel, '', PREPROCESSOR,
                                  f'{port}: shipped source names omni', True,
                                  f'{port}:source-include'))

    for status, tag, note in results:
        print(f'{status}  {tag:56} {note}')

    bad = [r for r in results if 'PASS' != r[0]]
    print(f'\n{len(results) - len(bad)}/{len(results)} mutations produced the '
          'expected verdict')
    if bad:
        print('\nthe 4.13 guard did not catch what it must:', file=sys.stderr)
        for status, tag, note in bad:
            print(f'  {tag}: {note}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
