# station — Java

The Java port of [station](../README.md): one control surface for
outbound integrations. It attaches to the local proxy as the canonical
library does ([`station-attach.md`](../docs/design/station-attach.md)):
with the daemon running, a live operation goes through it, and without
one `auto` stays solo with one warning event and `require` fails
operations closed with `station_no_proxy`. The link speaks HTTP/1.1 over
the standard library's sockets, and keeps its heartbeats, event batches
and reprobes on daemon threads of its own, so attaching adds no
dependency.

```sh
make test                     # the conformance suite + focused unit cases
make sync-shape               # re-mirror spec/config-shape.json
```

## Dependencies

Three, all by design and all RUNTIME:
[voxgig/sekreto](https://github.com/voxgig/sekreto) resolves secrets (the
one dependency the modem principle allowed, design §10),
[voxgig/struct](https://github.com/voxgig/struct) validates
`station.json` against the shape (design §4, §9) — `validateConfig` runs
at `open()`, not only under test — and
[voxgig/plugin](https://github.com/voxgig/plugin) gives the ref grammar,
the feature order and the option ladder
([`station-plugin-adoption.md`](../docs/design/station-plugin-adoption.md)).
JSON parsing borrows sekreto's own
`Json.java`, which reads whatever it can, so `station.json` is first
checked against RFC 8259 by a small strict reader in this port: a file
that is not JSON is `station_config_invalid`, not a config. Nothing
else is added.

None is on Maven Central at a version this port can use, so `make`
finds them the way this port already found voxgig/omni:
`SEKRETO_HOME` / `STRUCT_HOME`, then `../../struct`, then two fixed
fallbacks. struct's own build is Maven; this port needs
one class and nothing else, so `make build` compiles
`$(STRUCT)/java/src/Struct.java` straight into `build/struct` with the
same `javac` — no network, no local repository. Only the test suite needs
voxgig/omni, and only on its classpath. sekreto's core needs plugin
too, and sekreto's own Makefile finds it (`PLUGIN_HOME`, then a
sibling) and compiles it beside sekreto's classes, so `make build`
takes plugin from there and both use the one copy. `make install` puts
all three in the local Maven repository with this port; see Install.

`spec/config-shape.json` is the shape artifact every port reads, and this
port carries a MIRROR of it (`src/com/voxgig/station/config-shape.json`,
copied onto the classpath at build time) because a jar ships compiled and
cannot see `spec/` at run time. `make sync-shape` rewrites the mirror;
the `shape: the mirror has not drifted` test deep-compares the two and
fails on drift — a mirror that can drift is a mirror that will.

## The declarative front door

`station.json` declares the instances; the application asks for them by
name (design §6):

```java
Station.provide("taskpad", new Factory(TaskpadSDK::new, TaskpadSDK.CONFIG));

var st = Station.open();
var pad   = st.sdk("taskpad$eu");        // constructed on first ask, then cached
var fresh = st.create("taskpad$eu");     // uncached, auto-tagged
var report = st.check();                 // stand every active instance up, in CI
var warm   = st.warm();                  // batch-resolve the fleet's secrets

var filter = new Station.FeatureFilter();
filter.feature = "debug";
var rows = st.features(filter);          // "is debug on anywhere, and with what"
```

A factory is a CONSTRUCTOR PLUS THE SDK'S STATIC CONFIG (design §6.2):
station composes the ordered feature array *for* the constructor, so it
needs the feature schemas and transport roles before construction, and
the generated package emits its config as a class-level constant that
exists as soon as the package is linked. The table is process-global,
because self-registration happens once per process and not once per
`Station`.

### `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has TWO.

**Self-registration**, and in Java that is a `ServiceLoader`, not an
import: a Java `import` is a compile-time name alias that loads nothing
and runs no static initializer, so saying "importing the package
registers it" would simply be false. A generated package ships a
`META-INF/services/com.voxgig.station.Factory$Registrar` file naming an
implementation of `Factory.Registrar`, and being on the classpath is then
enough — `Factory.factoryFor` sweeps the loader once per process.

**`Station.provide(api, factory)`**, one line per api, for an
application that would rather say it out loud.

The third, THE LOADER, does not exist here and cannot: `package` names a
module in some other language's registry, and there is no
import-by-name at run time to resolve it with.

So, per design §5.4: `package` and `export` stay IN THE GRAMMAR — they
are shape keys, the corpus validates configs carrying them, and one
`station.json` serves a polyglot fleet — and this port IGNORES them at
run time, emitting one warning event per api at `open()` rather than
failing. `station_no_factory` names only the remedies Java actually
offers. `load()` is present and inert, and `load: false` is accepted and
equally inert. `station_sdk_load` stays in the §14 catalog — it is
repo-wide — and nothing this port runs raises it. What does survive from
§6.3 is `Loader.checkPackage`, the pure rule for what may appear in that
key at all (a module name, never a path or a URL, and never a `..`
segment that walks out of the named dependency); it is exported so a
Java-side tool can hold a shared `station.json` to the same rule the
loading ports apply, and it is called from nowhere in this port.

## Binding

Java is an inverted-binding target (design §3.1): the app constructs the
SDK through its existing generated constructor and hands it
station-built options — the §11 quickstart:

```java
var st = Station.open();
var solar = new SolardemoSDK(st.options());
```

An SDK reads its options once, when it is constructed (design §3.6),
so what station gives it goes into those options and nowhere later.
`st.options(extra)` merges your own SDK options in;
`st.options(name, extra)` names the instance being built (design §6.1 —
the name is optional and leading, so every existing `options({...})` call
is unchanged). A named instance is constructed with the profile's
options and base, and, once its api is provided, with the placeholder at
each credential option of an API key or bearer instance. Either way the
credential options the caller passed are taken out, and the binding
holds what the instance uses.

The generated `station` feature (installed by
`@voxgig/sdkgen-station`) reads the handle from its feature options and
performs registration, hook bridging, and the transport wrap during
construction. It writes nothing into the SDK's options: the transport
puts the placeholder where the SDK put none, and swaps in the value on
the copy it sends. At `PrePoint` station refuses an entity operation its
allowlist does not admit, which the feature hands the SDK as the point's
error; the transport checks every request. A feature generated before
0.6.0, a kotlin SDK's included, names no operation, so where the policy
lists operations every request is refused, and the error says to
generate the SDK again. `station.plugins()`, `station.instances()`,
`station.events()`, `station.tap(fn)` and `station.status()` are the
observe surface; `station.close()` ends it.

The registry is keyed by INSTANCE (design §7.1): two clients of one api
is the normal case, two bindings of one instance is still
`station_bound_twice`, and the placeholder, the secret name, the
transport wrap and every event key on the instance while carrying its
`api` alongside.

There is no `connect(SDK)`/`adopt(SDK)` sugar here: a library-carried
adapter cannot implement a generated SDK's `Feature` interface without
depending on generated code, so the generated feature is the one binding
path and nothing rides `extend`. §3.1's retrofit path for a pre-station
Java SDK is regeneration with the feature installed. A key handed to
`st.options()` is hoisted into the broker for the instance that uses
it; a key the SDK's options hold that station did not put there stays
the SDK's to place, and station holds it only to scrub, with a warning
naming the fix.

## Install

Station is not on Maven Central, nor are the three libraries it takes
at the versions it needs. Maven installs all four into the local
repository from their repositories, each at a commit:

```sh
curl -fsSL https://github.com/voxgig/station/archive/<commit>.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/sekreto/archive/32b83acba90a8e4199be96f56d0cdd5f636c5dfb.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/plugin/archive/8605cdc5e68a691130ae9b585baf8c0091a66351.tar.gz | tar -xz
curl -fsSL https://github.com/voxgig/struct/archive/358af9d51c90b589a295a70b2165dbe4629eaf8e.tar.gz | tar -xz
SEKRETO_HOME=$PWD/sekreto-32b83acba90a8e4199be96f56d0cdd5f636c5dfb \
PLUGIN_HOME=$PWD/plugin-8605cdc5e68a691130ae9b585baf8c0091a66351 \
STRUCT_HOME=$PWD/struct-358af9d51c90b589a295a70b2165dbe4629eaf8e \
  make -C station-<commit>/java install
```

The application's pom then names it:

```xml
<dependency>
  <groupId>com.voxgig</groupId>
  <artifactId>station</artifactId>
  <version>0.5.0</version>
</dependency>
```

sekreto is at the commit station's CI checks out, plugin and struct at
the checkpoint the generated SDKs vendor. `make install` runs Maven four
times, and each build compiles for Java 17, as a generated SDK's pom
does:

| artifact | built by | from |
|---|---|---|
| `com.voxgig:struct-java` `0.1.1` | struct's own pom | `STRUCT_HOME` |
| `com.voxgig:plugin-java` `0.2.0` | `deps/plugin/pom.xml` | `PLUGIN_HOME` |
| `com.voxgig:sekreto-java` `0.0.0` | `deps/sekreto/pom.xml` | `SEKRETO_HOME` |
| `com.voxgig:station` `0.5.0` | `pom.xml` | this directory |

Maven Central has `struct-java` `0.1.0`, from before the `$NOF`
validator the config shape needs. sekreto and plugin have no build file
of their own, so `deps/` holds one for each. plugin's java tree at that
commit is its `java/v0.2.0` tag's, and its `java/v0.3.0` tag's too.
sekreto's java port declares no version, and its jar holds the core and
the plugin kinds, all of which station hands to sekreto. Station's pom
names sekreto, struct and plugin, and sekreto's names plugin at the
same version, so Maven resolves one plugin jar for both.

From a checkout, `make -C java install` finds the three the way
`make build` does: the `_HOME` variables, then sibling checkouts.

A generated java SDK with the station feature names `com.voxgig:station`
at this version, and Maven resolves it from the local repository. A
kotlin SDK names it too, but its Gradle build reads Maven Central alone,
so it resolves station only once the project adds `mavenLocal()` to its
repositories.

`make java-install-check`, from the repository's root, runs the block
above with the tree the commit `HEAD` names (or `REV`) in station's
place, into a fresh local repository. It then builds an application
whose pom holds the dependency above, and runs it from a directory with
no checkout in reach, on the classpath Maven resolved: the config shape
loads, a misspelled key is refused, an environment secret resolves and
is redacted, and a feature order comes out of plugin's resolver. It
fails if station's installed pom names anything but sekreto, plugin and
struct, if that classpath holds anything but the four jars, or if
station, sekreto, plugin or struct loads from anywhere but its own. It
needs the network, and so is not part of `make test`.

## Layout

| | |
|---|---|
| `pom.xml` | the Maven build: `com.voxgig:station`, for `make install` |
| `deps/plugin/pom.xml`, `deps/sekreto/pom.xml` | Maven builds for plugin's and sekreto's java ports, which have none |
| `src/com/voxgig/station/Station.java` | open/current/reset, `options()`, the binding seam (`featureBinding`), the transport middleware, the observe surface, the §6 declarative front door, each operation's route, directly or through the proxy, and the bytes an `http` event counts |
| `src/com/voxgig/station/Attach.java` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `src/com/voxgig/station/ProxyLink.java` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, and the body read as it goes |
| `src/com/voxgig/station/StrictJson.java` | JSON read as `JSON.parse` reads it: `station.json` is refused where it would be, and the proxy's answers are read with it |
| `src/com/voxgig/station/Shape.java` | `normalizeConfig` + `validateConfig`, over voxgig/struct (design §4.2–§4.4, §5.2) |
| `src/com/voxgig/station/config-shape.json` | the classpath mirror of `spec/config-shape.json` |
| `src/com/voxgig/station/Feature.java` | the three-level merge, the constraint-and-band order, which is plugin's, the §8.5 checker |
| `src/com/voxgig/station/Factory.java` | the process-global factory table + the `ServiceLoader` bootstrap (design §6.2) |
| `src/com/voxgig/station/Loader.java` | `checkPackage`, and why §6.3's loader is not here |
| `src/com/voxgig/station/Construct.java` | what an SDK is constructed with: the credential options taken out, and the placeholder where the instance is known (design §3.6) |
| `src/com/voxgig/station/Allow.java` | the allowlist station enforces itself, at `PrePoint` and in its transport (design §16) |
| `src/com/voxgig/station/Descriptor.java` | `envtoken`, `secretnameDefault`, the descriptor normalizer + legacy sentinels, the canonical serializer |
| `src/com/voxgig/station/SecretBroker.java` | sekreto chain, its `file` and `dotenv` stores failing where their folder cannot be reached, hoisting by credential position, the placeholder filled in where the SDK put none, miss-vs-error, the floor-less exact-value scrub |
| `src/com/voxgig/station/Profile.java` | `station.json` lookup, `configScope`, profile selection and merge, on plugin's option ladder (wholesale `secrets.providers` replacement) |
| `src/com/voxgig/station/EventBuffer.java` | the bounded ring, tap, drop counts |
| `src/com/voxgig/station/StationError.java` | the §14 error-code catalog |
| `test/StationTest.java` | the shared conformance suite, all twenty-two sections, + focused unit cases |
| `test/com/voxgig/station/AttachTest.java` | attaching, against a fake proxy that speaks the wire (`AttachKit.java`) |
| `test/com/voxgig/station/AttachDaemonTest.java` | attaching, against the real daemon from `proxy/`, the testkit among its modes; it skips, naming why, when the daemon is not built |
| `test/com/voxgig/station/BytesTest.java` | the bytes an `http` event counts |
| `test/resources/META-INF/services/` | the `Factory.Registrar` entry the self-registration test proves |

## Testing

The conformance suite runs [`spec/station.json`](../spec/station.json)
— the same file every port runs — through the Java
[voxgig/omni](https://github.com/voxgig/omni) runner: `secretname`,
`placeholder`, `substitute`, `construct`, `fill`, `allow`, `descriptor`,
`descriptorwarnings`, `canonical`, `config`, `instance`, `instanceref`,
`feature`, `errors`, `event`, `inject`, `order`, `scrub`, `solo`, and
the wire's three, `degrade`, `envelope` and `redact`. What needs live SDK machinery (the correlation `event`
leaves out) is covered by the focused unit cases here against the
library's own seam, and end-to-end by the generated-SDK consumer suites.
`make test` runs `StationTest` and `AttachTest` a second time in Turkish,
where the capital of `i` is not `I`.

**The completeness guard.** `DRIVERS` names every corpus section this
port runs and the per-section tests are REGISTERED FROM IT, never written
out by hand; `PENDING` names the sections it deliberately does not, each
with a written reason. The `sections-covered` case reads
`spec/station.json` as raw JSON — not through the omni runner, which
would hide a section it never resolved — and asserts that DRIVERS +
PENDING exactly equals the sections the corpus carries, so a section
added upstream fails loudly here instead of silently not running, and a
driver left behind by a rename fails the other way. All twenty-two
sections run, since this port attaches to the proxy, so `PENDING` is
empty.

`StationTest` gives the process a home of its own before anything else
runs: a Station opened with the default `proxy: "auto"` reads the token
file under `user.home`, so without it the suite would attach to a daemon
the developer runs. `AttachTest` holds attaching against a fake proxy
that speaks protocol 1 and records what it receives, and `BytesTest` the
bytes an `http` event counts. `AttachDaemonTest` runs the daemon
`make -C ../proxy build` builds, or the binary `STATION_PROXY_BIN`
names, with `user.home` in a folder of its own, so the token it reads is
the one that daemon wrote. It skips, naming why, without the binary. The
three sit in the library's package, for what it keeps package-private.

## Where Java differs from the canonical library

Each of these is a language or dependency limit, not a decision to
disagree.

- **No loader, and no import-time self-registration.** See
  "`package` is not honoured here" above: `ServiceLoader` is the
  executable bootstrap Java has, and the loader has no meaning here at
  all.
- **No carried adapter.** A hand-written library cannot implement each
  generated SDK's own `Feature` interface, so there is no
  `connect`/`adopt` and nothing rides `extend`; the generated feature is
  the one binding path.
- **A scrubbed transport error is a stand-in.** A Java exception's
  message is fixed at construction, so a transport error that quotes a
  query-placed credential comes back as an equivalent `RuntimeException`
  carrying the scrubbed message, with the original's cause and stack
  trace, rather than as the original object.
- **`warm()` resolves the deduplicated set serially.** The plan is
  grouped by SECRET NAME, which is where the saving is — the broker's
  resolution cache is keyed by secret name (design §5.3), so several
  instances sharing one api-level `secret` cost one round-trip. It is not
  then resolved concurrently: every public station operation is safe from
  any thread (design §10.2), so the broker is a monitor and the sekreto
  chain beneath it documents no thread safety; firing the names in
  parallel would serialize on that monitor anyway while claiming
  otherwise.
- **`$EXACT` and Java's numbers.** JSON has one number type and Java has
  six, and struct's `$EXACT` compares with `equals` — so the value handed
  to the validator is number-normalized to `double` first. A copy, and
  only the validator sees it.
- **struct's `$NOF` message spelling.** The canonical struct lowers every
  transform-command marker in an alternatives list by applying
  ``/`\$([A-Z]+)`/g`` GLOBALLY to the joined description, so a NESTED
  marker reads `[exact,library]`. struct's Java port applies that regex
  only when an alternative is itself a whole marker string, so a nested
  one comes back as ``[`$EXACT`,library]``. The config grammar is full of
  nested `$EXACT` and `$CHILD` alternatives and the corpus pins the
  canonical spelling, so `Shape` applies the same lowering to struct's
  collected messages. It rewrites nothing but a backticked `$NAME`
  marker, which is struct's own vocabulary; it goes when struct's Java
  port lands the global replace.
- **An `http` event's bytes.** A Java SDK's fetcher reads a body whole
  into text, except a raw success body, which it leaves unread as an
  `InputStream` for its bounded reader. So `http.bytes` is a declared
  `Content-Length`, else a text body's length in the bytes of the
  charset its `Content-Type` names (UTF-8 when it names none), else, for
  an `InputStream`, a count of what the SDK reads, through any of its
  read methods, settled at its end, an error, its close, the operation's
  next request or end, or `close()` (design §6). Through the proxy, a
  `raw` answer reaches the SDK as such a stream. Any other body counts
  none.
- **A connection per call, read by hand.** The JDK's HTTP clients keep
  connections for reuse, so the link opens a socket of its own for each
  call to the proxy, asks it to close, and closes it once the answer is
  read, a relayed `raw` answer once the SDK reads it to its end or
  closes it. The deadline holds that one socket from the moment it
  connects, and closing it ends a read already waiting on it. Reading
  HTTP/1.1 itself, the link refuses what Node's parser refuses: a
  repeated `Content-Length`, even one that agrees, and a
  `Content-Length` beside a `Transfer-Encoding`. A body whose final
  coding is not `chunked` runs to the connection's end.
- **A cancellation cuts a forward short.** The SDK's `signal` is a
  `Future`, done once the caller cancels. A forward watches it until the
  answer is whole, a relayed `raw` answer for as long as the SDK reads
  it, and ends the call once it is done. The operation fails as it would
  directly, and the link stays attached rather than reading the call as
  a lost proxy.
- **The `app` a registration names** is the `artifactId` of the nearest
  `pom.xml` up from the application root, the `folder` that `open()`
  searches for `station.json`, else the working directory, without
  leaving its repository; else the jar or main class the JVM was asked
  to run. A pom is read as XML, never built.
- **A warning can trail the state it explains.** One lock stands in for
  the canonical's single thread, and a warning is emitted once the link
  has released it, so a thread reading `status()` can see `solo` a
  moment before the warning event that says why.
