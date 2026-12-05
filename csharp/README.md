# station — C#

The C# port of [station](../README.md): one control surface for
outbound integrations. Solo mode only — the proxy is deferred, so there
is no wire client (design §2.1); everything runs in-process.

```sh
make test                     # the conformance suite + focused unit cases
make pack                     # Voxgig.Station into a local feed, csharp/feed
make install-check            # an application takes the package from the feed, with no checkout
```

The library depends on nothing but the BCL and
[voxgig/sekreto](https://github.com/voxgig/sekreto)'s C# port (the one
dependency the modem principle allows, design §10) — secrets resolve
through sekreto, JSON parsing borrows sekreto's own `Json.cs`. Only the
test suite needs voxgig/omni, and only as a project reference. sekreto
sits on [voxgig/plugin](https://github.com/voxgig/plugin), so a build
needs its checkout too. Set `SEKRETO_HOME`, `PLUGIN_HOME` and
`OMNI_HOME` if those checkouts are not siblings of this repository.

## Use

C# is an inverted-binding target (design §3.1): the app constructs the
SDK through its existing generated constructor and hands it
station-built options — the §11 quickstart:

```csharp
var st = Station.Open();
var solar = new SolardemoSDK(st.Options());
```

The generated `station` feature (installed by
`@voxgig/sdkgen-station`) reads the handle from its feature options and
performs registration, hook bridging, and the transport wrap during
construction. `st.Options(extra)` merges your own SDK options in.
`st.Options("solardemo$eu", extra)` names the instance first: the SDK
is constructed with that instance's block `options` and `base` under
your own, one top-level key at a time, and the binding registers under
`solardemo$eu`. A top-level `instance`, or an `as` that is a full ref,
names it the same way. `st.Plugins()`, `st.Events()`, `st.Tap(fn)` and
`st.Status()` are the observe surface; `st.Close()` ends it.

There is no `Connect(SDK)`/`Adopt(SDK)` sugar here: a library-carried
adapter cannot derive from a generated SDK's `BaseFeature` without
depending on generated code, so the generated feature is the one
binding path. Its hoist behaviour is identical — a resident
`options["apikey"]` handed to `st.Options()` is hoisted into the broker
and replaced by the placeholder at construction.

## Install

Station is not on NuGet, and neither are sekreto and plugin, which it
takes. `make pack` builds one package, `Voxgig.Station`, that carries
all three, into a folder that serves as a local feed:

```sh
curl -fsSL https://github.com/voxgig/station/archive/<commit>.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/sekreto/archive/32b83acba90a8e4199be96f56d0cdd5f636c5dfb.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/plugin/archive/8605cdc5e68a691130ae9b585baf8c0091a66351.tar.gz | tar -xz
SEKRETO_HOME=$PWD/sekreto-32b83acba90a8e4199be96f56d0cdd5f636c5dfb \
PLUGIN_HOME=$PWD/plugin-8605cdc5e68a691130ae9b585baf8c0091a66351 \
  make -C station-<commit>/csharp pack FEED=$PWD/feed
```

The application's `nuget.config` adds the feed for that one package,
and keeps nuget.org for every other:

```xml
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
    <add key="station" value="../feed" />
  </packageSources>
  <packageSourceMapping>
    <packageSource key="nuget.org">
      <package pattern="*" />
    </packageSource>
    <packageSource key="station">
      <package pattern="Voxgig.Station" />
    </packageSource>
  </packageSourceMapping>
</configuration>
```

and its project names the package:

```xml
<PackageReference Include="Voxgig.Station" Version="0.5.0" />
```

NuGet reads a relative source from the folder that holds the
`nuget.config`, so `../feed` is the feed above for an application in a
folder beside it. The mapping takes `Voxgig.Station` from that feed
alone, so no other source can supply a package by that name.

sekreto is at the commit station's CI checks out, and plugin at the
checkpoint the generated SDKs vendor. The package names no dependency.
Its `lib/net8.0` holds four assemblies, `VoxgigStation`,
`VoxgigSekreto`, `VoxgigSekretoPlugins` and `VoxgigPlugin`, and its
`ref/net8.0` holds `VoxgigStation` alone. So an application runs with
all four and compiles against station only. An SDK generated with the
secrets feature carries sekreto's and plugin's source, in the same
namespaces as those assemblies, and compiling against station alone
leaves it one copy of each.

NuGet keeps every package it restores in its global packages folder,
`~/.nuget/packages` unless `NUGET_PACKAGES` says otherwise, and never
fetches that version again. To take a package packed from another
commit at the same version, remove that version's folder under
`voxgig.station/` there first.

From a checkout, `make -C csharp pack` finds sekreto and plugin the way
`make build` does, and writes the feed to `csharp/feed`.

A generated csharp SDK with the station feature names `Voxgig.Station`
at this version, and its own build resolves it once a `nuget.config`
like the one above sits in the SDK's repository. sdkgen does not write
one.

`make install-check` runs the block above with the tree the commit
`HEAD` names (or `REV`) in station's place. It checks the package: four
assemblies in `lib`, station alone in `ref`, no dependency. It then
builds an application with the `nuget.config` and the reference above,
and a global packages folder of its own, and runs it from a directory
with no checkout in reach: a station.json key that no SDK could bind
under is refused, an environment secret resolves through sekreto's
chain and is redacted, and each of the four assemblies loads from the
application's own output. It fails if the application resolves any
package but `Voxgig.Station`. It needs the network, and so is not part
of `make test`.

## Layout

| | |
|---|---|
| `src/Station.cs` | Open/Current/Reset, `Options()`, the binding seam (`FeatureBinding`), the transport middleware, the observe surface |
| `src/Descriptor.cs` | `EnvToken`, `SecretnameDefault`, the descriptor normalizer + legacy sentinels, the canonical serializer |
| `src/SecretBroker.cs` | sekreto chain, hoisting, miss-vs-error, the floor-less exact-value scrub |
| `src/Profile.cs` | `station.json` lookup, profile selection and merge (wholesale `secrets.providers` replacement) |
| `src/EventBuffer.cs` | the bounded ring, tap, drop counts |
| `src/StationError.cs` | the §14 error-code catalog |
| `test/Program.cs` | the shared conformance suite + focused unit cases |

## Testing

The conformance suite runs [`spec/station.json`](../spec/station.json)
— the same file every port runs — through the C#
[voxgig/omni](https://github.com/voxgig/omni) runner: `secretname`,
`placeholder`, `descriptor`, `descriptorwarnings`, `canonical`,
`instance`, and `errors`. The sections that need live SDK machinery
(inject, order, event correlation) are covered by the focused unit
cases here against the library's own seam, and end-to-end by the
generated-SDK consumer suites.

One C#-specific seam note: the generated `SdkConfig.MakeFeature`
absorbs an unknown activation name as an inert `BaseFeature` (name
`"base"`) instead of throwing, so `FeatureBinding`'s §3.3 position
guard computes the expected position from the feature list with those
inert slots skipped, not from raw adjacency — pinned by the
`binding: inert base entries` unit case.
