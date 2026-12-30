# station — C#

The C# port of [station](../README.md): one control surface for
outbound integrations. Solo mode: plugin registry, profiles,
`station.json` validated against the config shape at `Open()`, the
secret broker over sekreto with placeholder injection, the descriptor
normalizer and canonical serializer, the three-level feature merge and
its order, the declarative front door, the bounded event ring and tap,
and the transport middleware the generated station feature delegates
to.

It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link speaks HTTP through the BCL's
`HttpClient`, and keeps its heartbeats, event batches and reprobes on
background threads of its own, so attaching adds no dependency.

```sh
make test                     # the conformance suite, the front door, attaching, and focused unit cases
make pack                     # Voxgig.Station into a local feed, csharp/feed
make install-check            # an application takes the package from the feed, with no checkout
```

## Dependencies

The library takes the BCL and three Voxgig libraries, all at run time:

- [voxgig/sekreto](https://github.com/voxgig/sekreto) resolves secrets
  (design §10), and its own `Json.cs` parses JSON here.
- [voxgig/struct](https://github.com/voxgig/struct): its `Validate`
  checks `station.json` against the config shape at `Open()` (design
  §4, §9).
- [voxgig/plugin](https://github.com/voxgig/plugin): its `Refs` is the
  ref grammar (design §6.1), its `Order` the feature order (§8.4) and
  its `Config` the option ladder a profile's blocks merge on (§3.3),
  as in the canonical (`docs/design/station-plugin-adoption.md`).
  sekreto's core is built on plugin too, from the same checkout, so a
  build holds one copy for both.

None of the three is on NuGet in a form this port can take: sekreto and
plugin have no package, and NuGet's `Voxgig.Struct`, 0.1.0, predates the
`$NOF` validator the config shape uses. So `src/Station.csproj` takes
each by a private project reference, `$(SekretoPath)`,
`$(SekretoPluginsPath)`, `$(StructPath)` and `$(PluginPath)`, and `make`
points those at checkouts it finds: `SEKRETO_HOME`, `PLUGIN_HOME` and
`STRUCT_HOME`, then a sibling directory, then two fixed fallbacks.

omni drives only the conformance suite, by a project reference the test
project alone carries; set `OMNI_HOME` if its checkout is not a sibling.
`make omni-isolation`, at the repository root, checks that
`src/Station.csproj` never names it, through the defaults its properties
give as well as its references.

### The config shape is a mirror

`spec/config-shape.json` is the config grammar, as data, and the copy
every port reads. A package cannot read `spec/`, and the shape is
checked at `Open()`, so `src/config-shape.json` is a byte copy of it,
built into the assembly as an embedded resource. `make sync-shape`, at
the repository root, rewrites the copy, and the case `shape: the
embedded mirror is spec/config-shape.json, byte for byte` fails on
drift. Never hand-edit the copy: change `spec/config-shape.json` and
re-run `make sync-shape`.

## Use (inside a generated C# SDK)

C# is an inverted-binding target (design §3.1): the app constructs the
SDK through its existing generated constructor and hands it
station-built options — the §11 quickstart:

```csharp
var st = Station.Open();
var solar = new SolardemoSDK(st.Options());
```

An SDK reads its options once, when it is constructed (design §3.6),
so what station gives it goes into those options and nowhere later.
`st.Options(extra)` merges your own SDK options in.
`st.Options("solardemo$eu", extra)` names the instance first: the SDK
is constructed with that instance's block `options` and `base` under
your own, one top-level key at a time, and, once its api is provided,
with the placeholder at each credential option of an API key or bearer
instance; the binding registers under `solardemo$eu`. A top-level
`instance`, or an `as` that is a full ref, names it the same way.
Either way the credential options the caller passed are taken out, and
the binding holds what the instance uses.

The generated `station` feature (installed by
`@voxgig/sdkgen-station`) reads the handle from its feature options and
performs registration, hook bridging, and the transport wrap during
construction. It writes nothing into the SDK's options: the transport
puts the placeholder where the SDK put none, and swaps in the value on
the copy it sends. At `PrePoint` station refuses an entity operation its
allowlist does not admit, which the feature hands the SDK as the point's
error; the transport checks every request. A feature generated before
0.6.0 names no operation, so where the policy lists operations every
request is refused, and the error says to generate the SDK again.
`st.Plugins()`, `st.Events()`, `st.Tap(fn)` and `st.Status()` are the
observe surface; `st.Close()` ends it.

There is no `Connect(SDK)`/`Adopt(SDK)` sugar here: a library-carried
adapter cannot derive from a generated SDK's `BaseFeature` without
depending on generated code, so the generated feature is the one
binding path. A key handed to `st.Options()` is hoisted into the broker
for the instance that uses it; a key the SDK's options hold that
station did not put there stays the SDK's to place, and station holds
it only to scrub, with a warning naming the fix.

## The declarative front door (design §6)

`station.json` declares the instances; the application asks for one by
name and station constructs it, wraps it and registers it:

```csharp
using Voxgig.Station;

// ONE LINE PER API - see "`package` is not honoured here" below.
Station.Provide("taskpad", new Factory(SdkConfig.SharedConfig(), options => new TaskpadSDK(options)));

var st = Station.Open();
var pad = (TaskpadSDK)st.Sdk("taskpad");   // constructed once, then cached
```

A factory is the **SDK's own embedded config plus a constructor**, not
a bare constructor: station composes the ordered feature list *for* the
constructor, so it needs the feature option schemas and transport roles
before construction, and the config is the only thing that carries them
that early. The descriptor is normalized at `Provide` time, which is
what lets `Check()` validate every instance's feature config with
nothing constructed.

The same factory again is a no-op; any other for the same api is
`station_factory_conflict`. The same means a delegate that is `Equals`,
one method on one target, and the same config **object**. A generated
SDK's `SdkConfig.SharedConfig()` returns one object for the process,
where `SdkConfig.MakeConfig()` parses a fresh one on each call, so pass
the shared one wherever `Provide` may run twice.

| | |
|---|---|
| `st.Sdk(name)` | construct on first ask, then CACHED by name |
| `st.Create(name, overrides)` | an UNCACHED client under an auto-assigned integer tag |
| `st.Instances()` | every DECLARED instance, sorted, with `active`, `live` and `rung` |
| `st.Plugins()` | every LIVE instance, auto-tagged entries included |
| `st.Features(filter)` | the fleet feature view: instance × feature, with provenance |
| `st.FeaturesOf(name)` | one instance's merged features, order, and which level set each value |
| `st.Check()` | construct every active declared instance now, and report every failure |
| `st.Warm(names)` | resolve secrets, once per distinct secret name |
| `st.Options(name, extra)` | the inverted binding, with the instance name |

`Features("taskpad")` takes the text as an instance name or an api. A
dictionary filter names the `instance` (a name or an api) or the `api`,
and its `feature` narrows the view to the instances that set that
feature, and each row to it.

An auto-tagged instance reads the block of the instance it was created
from: its options, base, policy and secret name. `Plugins()` and
`Status()` name each row by its instance, `taskpad$1`, and give its api
beside it, as `api` and `slug`.

The front door is synchronous. `Sdk()` and `Create()` hold the
station's lock while they construct, so two threads asking for one
instance get one client. Instances that share one secret name cost one
lookup between them in `Warm()`; a credential hoisted from an SDK's own
options answers for its own instance alone.

A config's feature maps keep the order they were written in: sekreto's
parser keeps a document's order, and a `Dictionary` that is only ever
added to enumerates in insertion order. .NET does not promise that, but
it holds, so §8.4's last tie-break, the declared order, holds here as it
does in the canonical port, and a unit case pins it.

## `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has **one**:
`Station.Provide`, called by the application. NuGet links a dependency
at build time, and this port loads no assembly by name at run time, so
the loader (`api.<slug>.package`) does not exist here, and neither does
self-registration.

So `package` and `export` **stay in the grammar** — they are shape keys,
the corpus validates configs carrying them, and one `station.json`
serves a polyglot fleet — and are **ignored here, with one warning
event per api at `Open()`**, never an error. `station_no_factory` names
the one remedy this port offers, and says plainly that `package` is not
honoured. `station_sdk_load` stays in the §14 catalog (the `errors`
section pins every code for every port) and is never raised.

## Install

Station is not on NuGet, and neither are sekreto and plugin, which it
takes; struct is, but its 0.1.0 predates `$NOF`. `make pack` builds one
package, `Voxgig.Station`, that carries all four, into a folder that
serves as a local feed:

```sh
curl -fsSL https://github.com/voxgig/station/archive/<commit>.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/sekreto/archive/32b83acba90a8e4199be96f56d0cdd5f636c5dfb.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/plugin/archive/8605cdc5e68a691130ae9b585baf8c0091a66351.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/struct/archive/358af9d51c90b589a295a70b2165dbe4629eaf8e.tar.gz | tar -xz
SEKRETO_HOME=$PWD/sekreto-32b83acba90a8e4199be96f56d0cdd5f636c5dfb \
PLUGIN_HOME=$PWD/plugin-8605cdc5e68a691130ae9b585baf8c0091a66351 \
STRUCT_HOME=$PWD/struct-358af9d51c90b589a295a70b2165dbe4629eaf8e \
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
<PackageReference Include="Voxgig.Station" Version="0.6.0" />
```

NuGet reads a relative source from the folder that holds the
`nuget.config`, so `../feed` is the feed above for an application in a
folder beside it. The mapping takes `Voxgig.Station` from that feed
alone, so no other source can supply a package by that name.

sekreto is at the commit station's CI checks out, plugin at the
checkpoint the generated SDKs vendor, and struct at the commit
`python/pyproject.toml` pins. The package names no dependency. Its
`lib/net8.0` holds five assemblies, `VoxgigStation`, `VoxgigSekreto`,
`VoxgigSekretoPlugins`, `VoxgigPlugin` and `VoxgigStruct`, and its
`ref/net8.0` holds `VoxgigStation` alone. So an application runs with
all five and compiles against station only. A generated SDK carries
struct's source, in the namespace of struct's assembly, and with the
secrets feature sekreto's and plugin's too, so compiling against
station alone leaves it one copy of each.

NuGet keeps every package it restores in its global packages folder,
`~/.nuget/packages` unless `NUGET_PACKAGES` says otherwise, and never
fetches that version again. To take a package packed from another
commit at the same version, remove that version's folder under
`voxgig.station/` there first.

From a checkout, `make -C csharp pack` finds sekreto, plugin and struct
the way `make build` does, and writes the feed to `csharp/feed`.

A generated csharp SDK with the station feature names `Voxgig.Station`
at this version, and its own build resolves it once a `nuget.config`
like the one above sits in the SDK's repository. sdkgen does not write
one.

`make install-check` runs the block above with the tree the commit
`HEAD` names (or `REV`) in station's place. It checks the package: five
assemblies in `lib`, station alone in `ref`, no dependency. It then
builds an application with the `nuget.config` and the reference above,
and a global packages folder of its own, and runs it from a directory
with no checkout in reach: a station.json key that no SDK could bind
under is refused, and so is a station.json outside the config shape, by
struct's validate; a feature order comes from plugin's resolver; an
environment secret resolves through sekreto's chain and is redacted,
and each of the five assemblies loads from the application's own
output. It fails if the application resolves any
package but `Voxgig.Station`. It needs the network, and so is not part
of `make test`.

## Layout

| | |
|---|---|
| `src/Station.cs` | Open/Current/Reset, `Options()`, the binding seam (`FeatureBinding`), the transport middleware, the observe surface, and each operation's route, directly or through the proxy |
| `src/Attach.cs` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `src/ProxyLink.cs` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, over the BCL's `HttpClient` |
| `src/Declarative.cs` | the front door: `Sdk`, `Create`, `Instances`, `Features`, `FeaturesOf`, `Check`, `Warm` (ports `station.ts`'s half of it) |
| `src/Factory.cs` | `Factory`, and the process-wide factory table behind `Provide` (ports `factory.ts`) |
| `src/Feature.cs` | the three-level feature merge, the constraint-and-band order, which is plugin's, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `src/Shape.cs` | `NormalizeConfig` and `ValidateConfig`, over struct's validate (ports `shape.ts`) |
| `src/config-shape.json` | the embedded copy of `spec/config-shape.json` (`make sync-shape`) |
| `src/Construct.cs` | what an SDK is constructed with: the credential options taken out, and the placeholder where the instance is known (design §3.6) |
| `src/Allow.cs` | the allowlist station enforces itself, at `PrePoint` and in its transport (design §16) |
| `src/Descriptor.cs` | `EnvToken`, `SecretnameDefault`, the descriptor normalizer + legacy sentinels, the canonical serializer |
| `src/SecretBroker.cs` | sekreto chain, hoisting by credential position, the placeholder filled in where the SDK put none, miss-vs-error, the floor-less exact-value scrub |
| `src/Profile.cs` | `station.json` lookup, profile selection, and the merge on plugin's option ladder (wholesale `secrets.providers` replacement) |
| `src/EventBuffer.cs` | the bounded ring, tap, drop counts |
| `src/StationError.cs` | the §14 error-code catalog |
| `test/Program.cs` | the shared conformance suite, its completeness guard, and focused unit cases |
| `test/Declarative.cs` | the front door against a stand-in SDK, the order, and the shape copy |
| `test/PluginTest.cs` | the three pieces plugin supplies: the grammar, the order and the ladder |
| `test/AttachTest.cs` | attaching, against the in-process fake proxy in `test/AttachKit.cs` |
| `test/BytesTest.cs` | an `http` event's bytes, as the SDK reads a body |
| `test/AttachDaemon.cs` | the daemon in `proxy/`, run plainly and as the testkit, when it is built |

## Testing

The conformance suite runs [`spec/station.json`](../spec/station.json)
— the same file every port runs — through the C#
[voxgig/omni](https://github.com/voxgig/omni) runner. The front door's
cases run against a stand-in SDK constructor, so they need no generated
SDK; the generated-SDK consumer suites cover the end to end.

### Corpus completeness

`test/Program.cs` carries two named tables: `DRIVERS`, the sections
this port runs, and `PENDING`, the sections it deliberately does not,
each with its reason. The section runs are derived from `DRIVERS`, so a
section named there cannot silently fail to run, and the case
`sections-covered` reads `spec/station.json` and asserts that the two
tables together cover **exactly** the sections the corpus carries. A
section added to the corpus and not picked up here fails loudly; a
stale driver or a stale pending pin fails too.

All twenty-two sections run. `PENDING` is empty: the wire's three
sections, `degrade`, `envelope` and `redact`, run with the rest, since
this port attaches to the proxy.

`test/Program.cs` gives the library a home of its own before any case
runs, and puts it back after each one: a Station opened with the
default `proxy: "auto"` reads the token file under `HOME`, so without
it the suite would attach to a daemon the developer runs. The daemon
cases run the binary `make -C ../proxy build` builds, or the one
`STATION_PROXY_BIN` names, with `HOME` in a folder of their own, so the
token they read is the one that daemon wrote. They skip, naming why,
without the binary, and the IPv6 case skips where `::1` cannot bind.
The summary counts a skipped case apart from the ones that pass.

## Notes

- **What plugin reads, and what it hands back.** plugin's C# port reads
  a map only as its own `SortedDictionary<string, object>`. An older one
  reads a band only as a `double` with no fraction. Station's maps are the
  `Dictionary<string, object>` sekreto's `Json.cs` parses. So a feature
  goes to plugin as its position and a band as its rank among the bands
  in use, and each keeps its own name and band. A block goes laid in
  one of plugin's maps, with its values as they are: plugin replaces a
  block key whole and hands each value back as given, so an SDK
  receives the map, list, number or object its block held, itself. A
  config built in code may hold a `SortedDictionary` as a block's
  value. That one plugin does read into: the block shape still replaces
  it whole, and the SDK receives plugin's copy.
- **Inert feature slots.** The generated `SdkConfig.MakeFeature`
  absorbs an unknown activation name as an inert `BaseFeature` (name
  `"base"`) instead of throwing, so `FeatureBinding`'s §3.3 position
  guard computes the expected position from the feature list with those
  inert slots skipped, not from raw adjacency — pinned by the
  `binding: inert base entries` unit case.
- **An `http` event's bytes.** A C# SDK's fetcher reads a body whole
  into text, except a raw success body, which it leaves unread as a
  `Stream`. So `http.bytes` is a declared `Content-Length`, else, for
  an answer through the proxy, the bytes the link read, else a text
  body's length in the bytes of the charset its `Content-Type` names
  (UTF-8 when it names none), else, for a `Stream`, a count of what the
  SDK reads, settled at its end, an error, its disposal, the
  operation's next request or end, or `Close()` (design §6). Through
  the proxy, a `raw` success reaches the SDK as such a stream. Any
  other body counts none. A declared length is read whole, so `7x`
  counts none, where the canonical's `parseInt` reads 7.
- **A connection per call.** Each call to the proxy has a connection of
  its own, which ends with the call: the request asks the proxy to
  close it, and the handler's pool keeps none, as it would otherwise
  reuse one even after a request asked to close it. Disposing an answer
  closes its connection at once, where the handler would otherwise read
  up to two seconds more of it first, carrying a stalled answer past
  its deadline. The deadline covers the connection as well as the
  answer, except the body of an answer the proxy relays, which may run
  past it, as the canonical's may. The SDK's signal still ends that
  body, and the daemon bounds a stalled upstream with its own timeout.
  The client takes no proxy from the environment, keeps no
  cookies, follows no redirect and asks for no compression. `HttpClient`
  speaks TLS, so the link takes an `https` proxy URL.
- **A cancellation cuts a forward short.** A C# SDK passes its
  `CancellationToken` as `signal`. A forward watches it until the
  answer is whole, a relayed `raw` answer for as long as the SDK reads
  it, and ends the call once it fires. The operation fails with
  `fetch: request aborted`, its cause an `OperationCanceledException`,
  and the link stays attached rather than reading the call as a lost
  proxy.
- **A forwarded body gets the type the SDK's own send gives it.** A C#
  SDK's fetcher sends text as `StringContent`, typed
  `application/json; charset=utf-8`, and bytes with no type, so the
  envelope carries that type where a text request names none. Empty
  text, like a request with no body, carries no type.
- **Only a raw success is streamed.** An answer through the proxy to a
  point whose response is `raw`, with a 2xx status, reaches the SDK as
  a stream it reads as the bytes arrive. Any other answer is read whole
  and shaped as the SDK's fetcher shapes the answer it reads, its text
  decoded as `HttpContent` decodes it: by the charset the type names,
  else a byte order mark, else UTF-8.
- **The `app` a registration names** is the `AssemblyName` of the one
  project file in the nearest folder up from the application root, the
  `folder` that `Open()` searches for `station.json`, else the working
  directory, that holds one, without leaving its repository; else that
  project file's name; else the entry assembly's name. A folder that
  holds more than one project file ends the search. A project file is
  read as XML, never built, so an `AssemblyName` set under a condition,
  or built from properties, is not seen.
- **The token file.** It is found under the home folder as
  `Environment.GetFolderPath` gives it without verifying it: `HOME` on
  Unix, even when it names no folder, where a verified lookup reads
  such a `HOME` as empty and so looks under the working folder. A token
  file that is not UTF-8 reads as no token, as a missing or blank one
  does: the library goes solo at once, naming `not found`. The token is
  trimmed as the canonical's JavaScript `trim()` trims, which differs
  from .NET's `Trim()` on two characters: it removes a byte order mark,
  and keeps U+0085.
- **`Close()` waits up to a second** for the link to send what is
  queued and end each session. A program that ends without calling it
  does neither, as with the canonical: the link's threads and timers
  are background ones, which do not hold the process open.
- **A warning can trail the state it explains.** One lock stands in for
  the canonical's single thread, and a warning is emitted once the link
  has released it, so a thread reading `Status()` can see `solo` a
  moment before the warning event that says why.
