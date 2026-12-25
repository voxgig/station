# voxgig/station - PHP

PHP port of the canonical TypeScript implementation
(`typescript/src/`). Solo mode only in v1 (the proxy is a deferred
amplifier - design station.md 2.2, tier table): no wire client.

```sh
make test
make install-check   # install from the committed tree with Composer, use it with no checkout
```

## Install

Not on Packagist yet. Composer takes the port from this repository, at
a commit, and what it requires from theirs, each declared in the
application's `composer.json`:

```json
{
  "require": {
    "voxgig/station": "0.6.0"
  },
  "repositories": [
    {
      "type": "package",
      "package": {
        "name": "voxgig/station",
        "version": "0.6.0",
        "dist": {
          "type": "zip",
          "url": "https://github.com/voxgig/station/archive/<commit>.zip"
        },
        "require": {
          "php": ">=8.2",
          "voxgig/plugin": "*",
          "voxgig/sekreto": "*",
          "voxgig/struct": "*"
        },
        "autoload": {
          "files": ["php/src/Station.php"]
        }
      }
    },
    {
      "type": "package",
      "package": {
        "name": "voxgig/sekreto",
        "version": "0.0.0",
        "dist": {
          "type": "zip",
          "url": "https://github.com/voxgig/sekreto/archive/32b83acba90a8e4199be96f56d0cdd5f636c5dfb.zip"
        },
        "require": {
          "voxgig/plugin": "*"
        }
      }
    },
    {
      "type": "package",
      "package": {
        "name": "voxgig/plugin",
        "version": "0.2.0",
        "dist": {
          "type": "zip",
          "url": "https://github.com/voxgig/plugin/archive/8605cdc5e68a691130ae9b585baf8c0091a66351.zip"
        }
      }
    },
    {
      "type": "package",
      "package": {
        "name": "voxgig/struct",
        "version": "0.1.3",
        "dist": {
          "type": "zip",
          "url": "https://github.com/voxgig/struct/archive/358af9d51c90b589a295a70b2165dbe4629eaf8e.zip"
        }
      }
    }
  ]
}
```

Composer reads repositories only from the application's own
`composer.json`, and reads a package's `composer.json` only at the root
of its repository, where none of the four keeps one. So the application
declares each as a package whose files are its repository at a commit:
sekreto at the one station's CI checks out, plugin and struct at the
checkpoint the generated SDKs vendor. `php/composer.json` says what
station requires, [voxgig/sekreto](https://github.com/voxgig/sekreto),
[voxgig/plugin](https://github.com/voxgig/plugin), whose ref grammar,
feature order and option ladder station uses, and
[voxgig/struct](https://github.com/voxgig/struct); sekreto requires
plugin too. PHP 8.2 or later.

Station is the only one of the four Composer loads. A generated SDK
carries its own copy of struct, and of sekreto and plugin when it has
the `secrets` feature, and loads it by path, while PHP holds one
definition of a class per process. So the other three declare no
autoload: station loads each on first use, taking a copy the
application already has before the one Composer installed. sekreto
finds plugin beside it under `vendor/`, and station uses the copy
sekreto loaded. Beside an SDK with the `secrets` feature, station takes
the copy of sekreto that SDK carries, and the copy of plugin it brings.
That sekreto holds the plugins of only the groups its model turned on. A
profile there can name those kinds and the four built in: any other
fails at `open()` with sekreto's `unknown provider kind`, which lists
the kinds available.

From a checkout, a `path` repository naming `php/` stands in for
station's archive: `make fixtures` installs the generated SDKs into
applications that way.

`make install-check` installs the tree the commit `HEAD` names (or
`REV`) twice: whole, from an archive of the repository, as above, and
as `php/` alone, by a path repository. Each time it uses the port from
a directory with no checkout in reach: the config shape loads, a
misspelled key is refused, and an environment secret resolves and is
redacted. It fails if any file loads from outside the application's
`vendor/`, or station, sekreto, plugin or struct from anywhere but its
own package there. It needs the network, and so is not part of
`make test`.

## Use

```php
require 'vendor/autoload.php';   // or, from a checkout, station/php/src/Station.php

use Voxgig\Station\Station;

$station = Station::open();                          // profile/env all defaulted
$pad = $station->connect(TaskpadSDK::class, ['base' => $base]);

$result = $pad->Todo()->list();
$station->tap(fn($ev) => print(json_encode($ev) . "\n"));
```

Inverted binding (design station.md 3.1) works on the constructor the
SDK already generates:

```php
$pad = new TaskpadSDK($station->options('taskpad', ['base' => $base]));
```

An SDK reads its options once, when it is constructed (design 3.6), so
what station gives it goes into those options and nowhere later. Naming
the instance, here or with `['instance' => 'taskpad']` on `connect()`,
lets the profile's options and base reach the constructor, and so does
the placeholder at each credential option of an API key or bearer
instance whose SDK has registered. Unnamed, the SDK is constructed with
no credential, and the transport puts the placeholder where the SDK put
none. Either way the credential options the caller passed are taken
out, and the binding holds what the instance uses. Nothing writes into
the SDK's options after it is constructed, which sdkgen 5.0.0 makes a
readonly property.

## The declarative front door (design station.md 6)

`station.json` declares the instances; the application asks for one by
name and gets a constructed, bound, credentialled client.

```php
Station::provide('taskpad', [
    'construct' => fn(array $options) => new TaskpadSDK($options),
    'config' => TASKPAD_CONFIG,       // the SDK's own static config
]);

$station = Station::open();
$pad = $station->sdk('taskpad');          // constructed once, then cached
$scoped = $station->create('taskpad');    // uncached, auto-tagged `taskpad$1`

$station->instances();   // every DECLARED instance, sorted
$station->features();    // instance x feature, with per-value provenance
$station->check();       // construct every active instance - for CI
$station->warm();        // batch-resolve the fleet's secrets
```

An instance ref is `<api>` or `<api>$<tag>` (design 6.1). `as` is a
TAG, never a free name: `connect(SDK, ['as' => 'test'])` on api
`stripe` is the instance `stripe$test`.

## Dependencies

Three, and no third-party code beyond them.

[voxgig/sekreto](https://github.com/voxgig/sekreto)'s PHP port (design
station.md 5): station names a secret, sekreto resolves it, on
[voxgig/plugin](https://github.com/voxgig/plugin)'s PHP host. Station's
ref grammar, feature order and option ladder are plugin's too:
`check_name` and `check_tag`, `resolve_order` and `resolve_options`.
[voxgig/struct](https://github.com/voxgig/struct)'s PHP port backs
`validate_config` (design 4) - a RUNTIME dependency, since validation
runs at `open()` and not only under test.

None ships as a Composer package yet, so this port locates sekreto and
struct the same way (`src/Sekreto.php`, `src/Structhome.php`): a class already
loaded or autoloadable wins, then where the application's Composer
installed it (`src/Installed.php`), then `SEKRETO_HOME` /
`STRUCT_HOME`, then the usual sibling-checkout locations. sekreto
locates plugin for itself, by `PLUGIN_HOME` and then beside its own
checkout, and station takes the copy sekreto loaded (`src/Plugin.php`),
so one serves both. `src/config-shape.json` is `spec/config-shape.json`, byte for
byte, since an installed station has no `spec/` above it:
`make sync-shape` writes it, and `test/run.php` fails on drift.

## Layout

| File | Contents |
|---|---|
| `src/Station.php` | the core: ambient instance, instance-keyed registry, transport middleware, binding forms, the declarative front door |
| `src/Adapter.php` | `feature_binding` (the ONE binding path), the carried adapter, the wrap marker, the `PrePoint` refusal |
| `src/Construct.php` | what an SDK is constructed with: the credential options taken out, and the placeholder where the instance is known (design 3.6) |
| `src/Allow.php` | the allowlist station enforces itself, at `PrePoint` and in its transport (design 16) |
| `src/Descriptor.php` | descriptor normalizer + canonical serializer, envtoken/secretname rules |
| `src/Secrets.php` | the secret broker over sekreto: placeholder, where the transport puts it when the SDK put none, miss-vs-error, exact-value scrub |
| `src/Profile.php` | station.json lookup, config scope, profile selection + wholesale-providers resolution, and the option ladder, which is plugin's |
| `src/Shape.php` | `normalize_config` / `validate_config`: the defaults tables, the struct run, the 4.4 and 5.2 scans, and each `api` and `sdk` key held to what its map is keyed by |
| `src/Ref.php` | the ref grammar, which is plugin's, and the wording of its two rules |
| `src/Feature.php` | the 8.3 merge, the 8.4 constraint-and-band order, which is plugin's, + station pin, the 8.5 descriptor-derived checker |
| `src/Factory.php` | the process-global factory table: `provide`, `factory_for`, `provided` |
| `src/Loader.php` | `check_package`, `factory_from_module`, `load_sync` - the 6.3 loader |
| `src/Kind.php` | the one place php's map/list ambiguity is decided |
| `src/Sekreto.php` | locate and load voxgig/sekreto, and ask its `file` and `dotenv` stores so that one that cannot be read fails, whatever error handler the application sets |
| `src/Plugin.php` | take voxgig/plugin as sekreto loaded it |
| `src/Structhome.php` | locate and load voxgig/struct |
| `src/Installed.php` | where the application's Composer installed a dependency |
| `src/config-shape.json` | `spec/config-shape.json`, carried with the library |
| `composer.json` | what the port requires, and the one file Composer loads |
| `src/Events.php` | bounded ring buffer + tap |
| `src/Error.php` | the station.md 14 error-code catalog |

## Test

```sh
make test          # conformance corpus (spec/station.json via voxgig/omni) + unit tests,
                   # then the live quickstart against a generated PHP SDK (skips without one)
php test/run.php secretname   # one corpus/unit group
```

The conformance suite finds the sibling `voxgig/omni` checkout via
`OMNI_HOME` (same convention as sekreto/php). The quickstart suite runs
against a generated taskpad PHP SDK (`STATION_TEST_SDKS`, default
`/home/user/voxgig-sdk`) and the taskpad test server
(`test/api/taskpad/server.js`), and skips rather than fails when either
is absent. `make fixtures` at the root generates the SDK.

**Section completeness is a test, not a habit.** `test/run.php`
declares two named tables - `$DRIVERS`, one subject per corpus section
this port runs, and `$PENDING`, sections deliberately not run with the
reason written down. The per-section tests are registered by iterating
`$DRIVERS`, so a listed section cannot silently fail to run, and the
`sections-covered` test reads `spec/station.json` directly and asserts
that the two tables' keys exactly cover the corpus's own. A section
added upstream and not picked up here fails loudly; so does a stale
driver or a stale pin. Nineteen of the corpus's twenty-two sections run.
`$PENDING` holds the wire's three, `degrade`, `envelope` and `redact`,
which pin what a library decides when it attaches to the proxy, until
W5.8 gives this port its wire client.

## Notes

- PHP (NTS) is single-threaded per request, so the library carries no
  locks; the observable contract (serialized taps, bounded buffers -
  design station.md 10.2) is unchanged. The factory table is
  process-global by design and is a static property, with
  `reset_factories()` as the test seam.
- **PHP arrays are value types, and an empty array is at once `{}` and
  `[]`.** That is this port's one representational gap (the omni and
  struct php ports document the same one), and `src/Kind.php` is the
  only place it is decided. Normalization reads `{}` as a map, so
  `sdk: {"solar": {}}` still gains its block defaults; validation reads
  `[]` as a list, so the shape still rejects a list where a map belongs.
  The two collide only on a container the normalizer SYNTHESIZES, so
  `normalize_config` writes those as `(object)[]` - php's only
  unambiguous empty map - and `validate_config` returns the plain-array
  form. **The one behaviour this port cannot match: a station.json
  written with an explicitly empty `"profiles": {}` (or an empty
  profile-level `feature`/`api`/`sdk` map) is indistinguishable from an
  empty list and is rejected by the shape.** Omit the key instead -
  `{"station": 1}` is the documented spelling and validates clean.
  `canonical_serialize` carries the same variance: an empty map that
  arrived as a PHP array emits `[]`, while a deliberate `(object)[]`
  keeps `{}`.
- **A `station.json` with a name that starts with `\u0000` is refused.**
  `JSON.parse` takes it, but PHP refuses an object a property of such a
  name, and struct's validation makes an object of each map. `open()`
  answers `station_config_invalid` instead of PHP's own `Error`. Such a
  character anywhere else in a name, or in a value, is taken.
- Value semantics also make copy-on-inject (design station.md 5.3) hold
  by construction - the middleware still swaps only its own copy.
- **A refused operation is the SDK's own error.** A generated php SDK
  ends an operation at `PrePoint` only when `$ctx->out['point']` holds
  an error of its own class, and reads anything else as the point, so
  the binding hands it `$ctx->make_error()` with station's code and
  message, and the error event carries station's error.
- **The loader (design 6.3) resolves through CLASS AUTOLOADING**, which
  is php's "ordinary resolution from the application root": there is no
  runtime module import, so `api.<slug>.package` names the SDK
  package's root NAMESPACE (a composer package name is camelized into
  one, `acme/stripe-sdk` -> `Acme\StripeSdk`), and the loader asks the
  registered autoloaders for `<package>\SDK`, then the derived
  `<Camel>SDK`, then whatever `export` names. The config is a constant
  in that namespace, then on the class, and then the static
  `shared_config()` of the `<Name>Config` class a generated SDK keeps
  beside its `<Name>SDK`. For a class in the global namespace a global
  constant is read last, since it is as often the application's own.
  Self-registration (6.2
  path 1) is Composer's `autoload.files`: a generated package whose
  entry file calls `Voxgig\Station\provide()` has registered itself
  before station runs. `check_package`'s rules are enforced either way -
  module names only, never a path, a URL or a traversal segment.
- **`load()` is synchronous.** php has one module system and no async,
  so there is no ESM split to accommodate: `load()` preloads every
  declared active instance's package and `sdk()` was synchronous all
  along. `Station::open(['load' => false])` makes it inert.
- **`warm()` resolves serially** over the DEDUPLICATED secret names -
  php has no async idiom, so concurrency is not available. The
  deduplication is the half that matters: the broker's resolution cache
  is keyed by secret name, so several instances sharing one api-level
  `secret` cost one round-trip either way.
- **An absent `file` or `dotenv` store is a miss in any language** the
  application sets with `setlocale()`: PHP's posix extension gives the
  system's words for it. Without that extension such a store fails the
  lookup in any language but English, since nothing else tells it from
  one that cannot be read.
- `options()` takes an OPTIONAL LEADING instance name -
  `options($extra)` and `options($name, $extra)` are the same method, so
  every existing call is unchanged.
- Process-per-request runtimes run solo by default (design station.md
  3.4); the attached-mode rejoin handshake arrives with the proxy.
