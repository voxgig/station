<?php

/**
 * The station library core, solo mode (design D1): fully functional
 * in-process with no other component running. The proxy (D2) is a
 * deferred amplifier - `require` therefore fails on the operation path
 * (design station.md 2.1/14), and `auto` degrades to solo with one
 * warning event.
 *
 * A port of typescript/src/Station.ts, which is canonical. SDK-facing
 * seams follow the generated PHP SDKs' conventions: the transport slot
 * is a callable returning a [response, err] tuple; client mode is the
 * public `mode` property; per-op state rides ctx->meta['station']. Two
 * php-specific mappings, pinned by the target notes: (1) the base
 * transport's non-curl branch synthesizes a status-0 response with NO
 * err for network-level failures, so a status-0 response is treated as
 * a transport failure (http event at status 0 plus an error event) -
 * the same observable outcome the ts library produces when its fetch
 * throws; (2) PHP arrays are value types, so copy-on-inject (5.3) holds
 * by construction - the middleware still swaps only its own copy.
 *
 * The declarative front door (design 6) is here too: sdk()/create(),
 * the instance-keyed registry, instances()/features()/check()/warm().
 * php is synchronous throughout, so sdk() is a plain call and warm()
 * resolves serially over the deduplicated secret names.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Error.php';
require_once __DIR__ . '/Kind.php';
require_once __DIR__ . '/Ref.php';
require_once __DIR__ . '/Descriptor.php';
require_once __DIR__ . '/Events.php';
require_once __DIR__ . '/Shape.php';
require_once __DIR__ . '/Profile.php';
require_once __DIR__ . '/Secrets.php';
require_once __DIR__ . '/Construct.php';
require_once __DIR__ . '/Allow.php';
require_once __DIR__ . '/Feature.php';
require_once __DIR__ . '/Factory.php';
require_once __DIR__ . '/Loader.php';
require_once __DIR__ . '/Adapter.php';

const VERSION = '0.6.0';

/**
 * Validate a ref against the joint grammar and return its CANONICAL
 * spelling: a trailing `$` (empty tag) is never kept, so `stripe$` and
 * `stripe` are ONE registry key rather than two.
 */
function checkref(string $ref): string
{
    $cut = strpos($ref, '$');
    $name = false === $cut ? $ref : substr($ref, 0, $cut);
    $tag = false === $cut ? '' : substr($ref, $cut + 1);
    if (!check_instance_name($name)) {
        throw new StationError('station_instance_api',
            'invalid instance name "' . $name . '" in ref "' . $ref . '": ' .
            NAME_RULE . ' (§6.1)');
    }
    if (!check_instance_tag($tag)) {
        throw new StationError('station_instance_api',
            'invalid instance tag "' . $tag . '" in ref "' . $ref . '": ' .
            TAG_RULE . ' (§6.1)');
    }
    return '' === $tag ? $name : $ref;
}

function checkapi(string $api, string $ref): string
{
    if (refapi($ref) !== $api) {
        throw new StationError('station_instance_api',
            'instance "' . $ref . '" names api "' . refapi($ref) . '", but ' .
            'the SDK passed is api "' . $api . '"; `as` is a tag, not a free ' .
            'name (§6.1)');
    }
    return $ref;
}

/**
 * Design 6.1: `as` IS A TAG, NOT A FREE NAME.
 *
 * The api comes from the SDK being passed, so the resulting ref is
 * `<api>$<tag>` and multi-instance works imperatively too. A full ref is
 * also accepted and is VALIDATED: its name must equal the SDK's api
 * slug, or it is station_instance_api.
 *
 * A bare connect(SDK) with no name falls back to the descriptor slug,
 * which is today's behaviour and why the single-instance case is
 * unchanged to the byte.
 *
 * A `$`-LESS STRING IS ALWAYS A TAG: `as: 'stripe'` on api `stripe`
 * yields `stripe$stripe`, not `stripe`. 6.1 says twice and emphatically
 * that `as` is a tag rather than a free name, and a rule with no
 * exceptions is the one that ports the same way twenty times; collapsing
 * when the tag happens to equal the api would make `as` mean different
 * things at different values. Someone who wants the untagged instance
 * passes no `as` at all.
 */
function instance_ref(string $api, mixed $fopts): string
{
    $fopts = is_array($fopts) ? $fopts : [];

    $explicit = first_non_empty($fopts['instance'] ?? null);
    if (null !== $explicit) {
        return checkref(checkapi($api, $explicit));
    }

    $as = first_non_empty($fopts['as'] ?? null);
    // The bare fallback is the SLUG - a name, never a ref: a `$` in it
    // is an invalid name, not an implicit tag.
    if (null === $as) {
        if (!check_instance_name($api)) {
            throw new StationError('station_instance_api',
                'invalid instance name "' . $api . '": ' . NAME_RULE . ' (§6.1)');
        }
        return $api;
    }

    return checkref(!str_contains($as, '$') ? $api . '$' . $as : checkapi($api, $as));
}

/**
 * The ref a caller names before construction: an explicit instance, or
 * an `as` that is a full ref. A bare tag needs the SDK's api, so not.
 */
function named_ref(mixed $fopts): ?string
{
    $fopts = is_array($fopts) ? $fopts : [];

    $explicit = first_non_empty($fopts['instance'] ?? null);
    if (null !== $explicit) {
        return checkref($explicit);
    }

    $as = first_non_empty($fopts['as'] ?? null);
    return null !== $as && str_contains($as, '$') ? checkref($as) : null;
}

/** The first non-empty value, as a string, or null. */
function first_non_empty(mixed ...$vals): ?string
{
    foreach ($vals as $v) {
        if (null !== $v && '' !== $v) {
            return (string) $v;
        }
    }
    return null;
}

class Station
{
    private static ?Station $ambient = null;
    private static ?string $ambient_opts = null;

    /** @var array<string, mixed> */
    private array $opts;
    /** The RAW config, kept for 8.7's provenance: the resolved profile
     * has already collapsed the levels provenance has to name. */
    public mixed $raw = null;
    /** Design 6.3: which side of the repo review boundary the config
     * came from - `package` is honoured only from inside it. */
    public bool $repo_scoped = true;
    /** @var array{name: string, providers: array<int, mixed>, api: array<string, array<string, mixed>>, sdk: array<string, array<string, mixed>>} */
    private array $profile;
    private SecretBroker $broker;
    private EventBuffer $buffer;
    /** Keyed by INSTANCE NAME (design 7.1). @var array<string, array<string, mixed>> */
    private array $registry = [];
    /** The sdk() cache: same name -> same client. @var array<string, object> */
    private array $clients = [];
    /** An auto-assigned tag -> the DECLARED instance it stands for
     * (5.3). @var array<string, string> */
    private array $alias_of = [];
    /** The shared per-api descriptor cache (7.4). @var array<string, array<string, mixed>> */
    private array $descriptor_cache = [];
    private bool $require_proxy;
    private bool $closed = false;
    /**
     * What each construction took out of the options it built, by the
     * closure its activation entry carries, until registration (3.6).
     *
     * @var \WeakMap<\Closure, Taken>
     */
    private \WeakMap $pending;

    /**
     * Design 6.2's second path, and the front door the docs name.
     * Delegates to the same process-global table the free function
     * fills; there is one registry, not two.
     *
     * @param array<string, mixed> $factory ['construct' => callable, 'config' => mixed]
     */
    public static function provide(mixed $api, array $factory): void
    {
        provide($api, $factory);
    }

    /**
     * Ambient instance (design station.md 10.2): open() is the
     * idempotent process-wide singleton; a second open() with
     * conflicting options is an error; `new Station($opts)` stays
     * isolated for tests and multi-tenant hosts. open() is non-blocking
     * - solo involves no network, and the deferred proxy probe must
     * never change that.
     *
     * @param array<string, mixed>|null $opts
     */
    public static function open(?array $opts = null): Station
    {
        $key = self::opts_key($opts);
        if (null !== self::$ambient) {
            if ($key !== self::$ambient_opts) {
                throw new StationError('station_open_conflict',
                    'Station::open() was already called with different options');
            }
            return self::$ambient;
        }
        self::$ambient = new Station($opts);
        self::$ambient_opts = $key;
        return self::$ambient;
    }

    /**
     * The ambient instance, or null - never creates one. The generated
     * station feature binds through this when no explicit handle rides
     * its options (design station.md 3.1: binding is never implicit;
     * only open() creates the ambient instance).
     */
    /**
     * The activation entry rides in the SDK's options, which an app may
     * dump, and a closure bound to $this dumps it. A static closure over a
     * StationHolder dumps as nothing, and keeps a Station that was built
     * only for its options alive until the SDK binds.
     */
    private function handle(): \Closure
    {
        $holder = new StationHolder($this);
        return static fn() => $holder->station;
    }

    public static function current(): ?Station
    {
        return self::$ambient;
    }

    /** Test seam: drop the ambient instance. */
    public static function reset(): void
    {
        self::$ambient = null;
        self::$ambient_opts = null;
    }

    public static function _reset_if(Station $station): void
    {
        if (self::$ambient === $station) {
            self::reset();
        }
    }

    /** @param array<string, mixed>|null $opts */
    private static function opts_key(?array $opts): string
    {
        $key = json_encode($opts ?? []);
        if (false === $key) {
            $key = print_r($opts ?? [], true);
        }
        return $key;
    }

    /** @param array<string, mixed>|null $opts */
    public function __construct(?array $opts = null)
    {
        $this->opts = $opts ?? [];

        $config = array_key_exists('config', $this->opts)
            ? $this->opts['config']
            : load_config(is_string($this->opts['folder'] ?? null)
                ? $this->opts['folder'] : null);

        // Design 6.3. EXPLICIT WINS, then an in-code config (the
        // application wrote it, so it is repo-scoped by construction),
        // then where the file was found. Inferring BEFORE reading the
        // explicit option is a real precedence bug: it makes
        // `repo_scoped: false` unsettable for any caller passing a
        // config in code, which is every test of the rule.
        $explicit = $this->opts['repo_scoped'] ?? ($this->opts['repoScoped'] ?? null);
        if (is_bool($explicit)) {
            $this->repo_scoped = $explicit;
        } elseif (array_key_exists('config', $this->opts)) {
            $this->repo_scoped = true;
        } else {
            $this->repo_scoped = 'user' !== config_scope(
                is_string($this->opts['folder'] ?? null) ? $this->opts['folder'] : null);
        }

        // Normalize, then validate (design 4.2). A malformed
        // station.json fails open() with EVERY error at once - an
        // eighteen-instance config must not die because the eighteenth
        // has a typo'd package name.
        //
        // resolve_profile then reads the RAW config, NOT the normalized
        // one. The normalized form is an input to validation and to
        // nothing else: block defaults synthesized before the profile
        // merge would let a one-key overlay overwrite the base's
        // `active: false` and silently re-enable a barred integration
        // (3.3, 4.2).
        if (null !== $config) {
            validate_config(normalize_config($config));
        }

        $this->raw = $config;
        $this->profile = resolve_profile(
            $config,
            select_profile(is_string($this->opts['profile'] ?? null)
                ? $this->opts['profile'] : null));
        $this->broker = new SecretBroker($this->profile['providers']);
        $this->buffer = new EventBuffer();
        $this->pending = new \WeakMap();

        $proxy = $this->opts['proxy'] ?? 'auto';
        $this->require_proxy = 'require' === $proxy;

        if ('auto' === $proxy) {
            // The probe is deferred with the proxy itself; absence
            // degrades to solo with a single warning event naming the
            // cause (14).
            $this->emit([
                't' => now_ms(), 'kind' => 'station',
                'meta' => ['warn' => 'proxy absent (not found); running solo'],
            ]);
        }
    }

    // --- binding forms (design station.md 3.1) ---

    /**
     * connect(SDK::class, opts): station constructs the SDK itself,
     * activating the adapter with 3.3 ordering (the generated
     * make_options hoists a map-form station entry to just after test).
     *
     * @param class-string $sdk_class
     * @param array<string, mixed>|null $opts
     */
    public function connect(string $sdk_class, ?array $opts = null): object
    {
        return $this->construct($sdk_class, $opts);
    }

    /**
     * adopt(SDK::class, opts): the retrofit path - construction-time
     * sugar, not post-hoc attachment (3.1). In php it is the same
     * construction as connect; a resident options apikey is hoisted by
     * the adapter.
     *
     * @param class-string $sdk_class
     * @param array<string, mixed>|null $opts
     */
    public function adopt(string $sdk_class, ?array $opts = null): object
    {
        return $this->construct($sdk_class, $opts);
    }

    /**
     * Inverted binding (design station.md 3.1): build the plain options
     * array a generated constructor already accepts - the handle and the
     * activation entry, with the credential options taken out (3.6).
     *
     * Design 6.1: `options(instanceName?, extra?)`. THE NAME IS OPTIONAL
     * AND LEADING, so every existing `options([...])` call is unchanged
     * - the inverted binding is the static languages' path and they need
     * to say which instance they are building without a second method.
     *
     * @return array<string, mixed>
     */
    public function options(mixed $a = null, mixed $b = null): array
    {
        $named = is_string($a);
        $given = $named ? $b : $a;
        $given = is_array($given) ? $given : [];
        $names = [];
        foreach (['as', 'instance'] as $k) {
            if (null !== ($given[$k] ?? null)) {
                $names[$k] = $given[$k];
            }
        }
        if ($named) {
            $names['instance'] = $a;
        }
        $ref = named_ref(array_merge(station_entry_of($given['feature'] ?? null), $names));
        return $this->assemble($ref, $names, $given, false);
    }

    /**
     * Design 3.6: what a construction path hands the SDK's constructor.
     * The values it takes out wait for the registration that names them.
     *
     * @param array<string, mixed> $names
     * @param array<string, mixed> $given
     * @return array<string, mixed>
     */
    private function assemble(?string $ref, array $names, array $given, bool $carry): array
    {
        $merged = null === $ref ? $given : instance_options($this->block_for($ref), $given);
        unset($merged['as'], $merged['instance']);
        $auth = null === $ref ? null : (factory_for(refapi($ref))['descriptor']['auth'] ?? null);
        $stripped = strip(is_array($auth) ? $auth : null, is_array($auth), $merged,
            null === $ref ? '' : placeholder_for($ref));
        $options = $stripped['options'];
        $calleropts = $stripped['calleropts'];

        $handle = $this->handle();
        $this->pending[$handle] = new Taken($stripped['taken'], null !== $ref);

        // Design 6.1: `as` is a TAG, resolved against the api in _register.
        $options['feature'] = with_station($options['feature'] ?? null, array_merge(
            ['active' => true, 'station' => $handle, 'calleropts' => $calleropts], $names));

        // The carried adapter rides extend for SDKs generated WITHOUT the
        // station feature; when the generated class exists the constructor
        // uses it, and the extend copy's bind is made inert by _bound_entry.
        if ($carry) {
            $extend = is_array($options['extend'] ?? null) ? $options['extend'] : [];
            $extend[] = adapter_feature($handle, $calleropts);
            $options['extend'] = $extend;
        }
        return $options;
    }

    // --- registration (design station.md 3 item 1, called by the adapter) ---

    /**
     * The registry entry whose client IS this object, or null. Used by
     * feature_binding for idempotency: connect/adopt activate the
     * station entry AND ride the carried adapter on extend, so on an SDK
     * whose generated features carry a real station feature class the
     * same construction reaches feature_binding twice - the second
     * arrival must no-op, while a genuinely second client of the same
     * instance still fails _register's key check (10.2).
     *
     * @return array<string, mixed>|null
     */
    public function _bound_entry(mixed $client): ?array
    {
        foreach ($this->registry as $entry) {
            if ($entry['client'] === $client) {
                return $entry;
            }
        }
        return null;
    }

    /**
     * The profile block that governs an instance - its own if the
     * profile declares it, otherwise its API'S.
     *
     * resolve_profile builds `profile.sdk` from the declared refs alone
     * ("an api block declares no instance, so the ref set comes from the
     * two `sdk` maps"), shallow-merging `profile.api[a]` into each. That
     * is right for a declared instance and leaves an IMPERATIVE one -
     * connect(SDK, ['as' => 'test']), named but never written into
     * config - with no block at all. The api-level `secret`, `base` and
     * most seriously `policy.hosts` then did not reach it, so a profile
     * that denies egress everywhere denied nothing for a tagged client.
     *
     * ONE RULE, ONE PLACE: registration and the transport seam both ask
     * here, because them disagreeing is how the credential and the
     * allowlist came apart in the first place.
     *
     * @return array<string, mixed>|null
     */
    public function block_for(string $name): ?array
    {
        return block_of($this->profile, $this->declared_ref($name));
    }

    /**
     * The DECLARED instance an assigned tag stands for, or the name
     * itself. create('stripe$prod') registers under `stripe$1`, and
     * every question about that client's configuration - its secret, its
     * base, its egress policy - is a question about `stripe$prod`.
     */
    public function declared_ref(string $name): string
    {
        return $this->alias_of[$name] ?? $name;
    }

    /**
     * @return array{binding: array<string, mixed>, profile_plugin: array<string, mixed>|null}
     */
    public function _register(mixed $client, mixed $config, mixed $options,
        mixed $_calleropts, mixed $fopts = null): array
    {
        $normalized = $this->describe($config);
        $descriptor = $normalized['descriptor'];
        $warnings = $normalized['warnings'];
        $api = (string) $descriptor['slug'];

        $fopts = is_array($fopts) ? $fopts : [];

        // Design 7.5: station knows the instance name before
        // construction begins and passes it through the feature options.
        // A bare connect(SDK) with no name falls back to the descriptor
        // slug, which is today's behaviour.
        $name = instance_ref($api, $fopts);

        // Design 7.1: the check moves to the INSTANCE key. Two clients
        // of one api is the NORMAL case now; two bindings of one
        // instance is still the error it was.
        if (isset($this->registry[$name])) {
            throw new StationError('station_bound_twice',
                'instance "' . $name . '" is already registered; binding one ' .
                'client twice is an error (§10.2)');
        }

        $profile_plugin = $this->block_for($name);
        $auth = $descriptor['auth'];

        // Secret name precedence: the feature option (in-code, design
        // station.md 9 config.options.secret) replaces the profile's
        // names whole, and a position neither names takes the
        // INSTANCE-derived default - which takes the DECLARED ref, not
        // the assigned tag, so every per-request client of one instance
        // shares one broker cache entry (5.3). The SDK passes the option
        // through untyped, so it is checked here, whatever the rung.
        //
        // The descriptor's own `auth.secretname` stays the API-level
        // default and is NOT used here (7.4): one descriptor is shared
        // by every instance of an api and cannot hold two
        // instance-derived names.
        $declared = $this->declared_ref($name);
        $option = secret_option($declared, $fopts['secret'] ?? null);
        $rung = rung_of($auth, switched_off($options),
            is_array($profile_plugin) ? ($profile_plugin['resolve'] ?? null) : null);
        $secretnames = [];
        if ('none' !== $rung) {
            foreach (array_keys($auth['credential']) as $i) {
                $secretnames[] = secretname_of($declared, $i,
                    is_array($profile_plugin) ? ($profile_plugin['secret'] ?? null) : null,
                    $option);
            }
        }

        $binding = [
            'plugin' => $name,
            'api' => $api,
            // Design 7.2: two live instances of one api MUST have
            // distinct placeholders or the injection seam cannot tell
            // which credential a header wants.
            'placeholder' => 'none' === $rung ? null : placeholder_for($name),
            'secretname' => $secretnames[0] ?? null,
            'rung' => $rung,
        ];

        $this->registry[$name] = [
            'name' => $name, 'api' => $api, 'descriptor' => $descriptor,
            'rung' => $rung, 'client' => $client, 'warnings' => $warnings,
            'secretname' => $secretnames[0] ?? null, 'secretnames' => $secretnames,
            'place' => place_of($auth, $options, $rung),
        ];

        foreach ($warnings as $w) {
            $this->emit(['t' => now_ms(), 'kind' => 'station',
                'plugin' => $name, 'api' => $api, 'meta' => ['warn' => $w]]);
        }
        $this->settle_credentials($name, $api, $auth, $options, $rung, $fopts);
        $this->emit([
            't' => now_ms(), 'kind' => 'construct', 'plugin' => $name, 'api' => $api,
            'meta' => [
                'name' => $descriptor['name'],
                'version' => $descriptor['version'],
                'rung' => $rung,
            ],
        ]);

        return ['binding' => $binding, 'profile_plugin' => $profile_plugin];
    }

    /**
     * Design 7.4: THE DESCRIPTOR IS SHARED, because it describes the api
     * rather than any use of it. normalize_descriptor runs once per api
     * and every instance of that api holds the same value - at 26
     * instances over 20 apis that is 20 normalizations, not 26, and the
     * canonical serialization the proxy dedupes registrations by is
     * computed once per api too.
     *
     * Normalized with NO per-instance features, so the shared value
     * holds only API-stable metadata - which is what the factory table
     * already does at provide time. Per-instance activation is
     * features_of(name)'s answer; a cache keyed by slug but built from
     * the first instance's feature map would make descriptor_of()
     * construction-order-dependent.
     *
     * @return array{descriptor: array<string, mixed>, warnings: string[]}
     */
    public function describe(mixed $config): array
    {
        $slug = is_array($config) && is_array($config['main'] ?? null)
            ? string_text($config['main']['slug'] ?? '') : '';
        if ('' !== $slug && isset($this->descriptor_cache[$slug])) {
            return $this->descriptor_cache[$slug];
        }
        $out = normalize_descriptor($config, null);
        $this->descriptor_cache[$out['descriptor']['slug']] = $out;
        return $out;
    }

    public function _hoist(string $name, string $value, int $index = 0): void
    {
        $this->broker->hoist($name, $value, $index);
    }

    /**
     * What construction took out, now that the instance is known, and what
     * the SDK's options still hold: one warning for each (3.6).
     *
     * @param array<string, mixed> $auth
     * @param array<string, mixed> $fopts
     */
    private function settle_credentials(string $name, string $api, array $auth, mixed $options,
        string $rung, array $fopts): void
    {
        $handle = $fopts['station'] ?? null;
        $pending = $handle instanceof \Closure ? ($this->pending[$handle] ?? null) : null;
        $sorted = classify($auth, $pending?->values ?? [], $options, placeholder_for($name), $rung);
        $ids = credential_options($auth);
        $warn = fn(string $text) => $this->emit(['t' => now_ms(), 'kind' => 'station',
            'plugin' => $name, 'api' => $api, 'meta' => ['warn' => $text]]);

        $took = array_map('strval', array_keys($sorted['hoisted']));
        foreach ($sorted['hoisted'] as $option => $value) {
            $this->broker->hoist($name, $value, (int) array_search((string) $option, $ids, true));
        }
        if ([] !== $took) {
            $warn('a resident credential [' . implode(', ', $took) . '] was hoisted out of ' .
                'the SDK\'s options into the broker, for instance "' . $name . '", which places ' .
                'it on each request; prefer configuring the secret name and letting sekreto resolve it');
        }

        foreach ($sorted['kept'] as $option) {
            $this->broker->hold(option_value($options, $option));
        }
        // The SDK sends a Basic pair it keeps as one value, which neither half matches.
        if ('basic' === ($auth['kind'] ?? null) && isset($ids[0])
            && in_array($ids[0], $sorted['kept'], true)) {
            $second = isset($ids[1]) && in_array($ids[1], $sorted['kept'], true)
                ? (string) option_value($options, $ids[1]) : '';
            $this->broker->hold(basic_composite((string) option_value($options, $ids[0]), $second));
        }
        $found = [];
        if ([] !== $sorted['kept']) {
            $found[] = 'the SDK\'s options [' . implode(', ', $sorted['kept']) . '] hold a ' .
                'credential station did not put there, which the SDK places itself and station ' .
                'holds only to scrub' .
                ('hmac' === ($auth['kind'] ?? null) ? ', since station does not hold an hmac key' : '');
        }
        if ([] !== $sorted['dropped']) {
            $found[] = 'construction took [' . implode(', ', $sorted['dropped']) . '] out of the ' .
                'SDK\'s options, and instance "' . $name . '" does not use them';
        }
        if ([] === $found) {
            return;
        }
        $fix = null === $pending
            ? '; construct the SDK through station to have it hold the credential'
            : ($pending->named ? ''
                : '; pass { instance: "' . $name . '" } to name the instance before construction');
        $warn(implode('; ', $found) . $fix);
    }

    /** 16: an entity operation the allowlist does not admit, refused before its request. */
    public function _refused(string $name, mixed $opctx): ?StationError
    {
        $block = $this->block_for($name);
        $policy = is_array($block) && is_array($block['policy'] ?? null)
            ? ($block['policy']['allow'] ?? null) : null;
        $op = op_of($opctx);
        if (null === $policy || null === ($op['entity'] ?? null)) {
            return null;
        }
        $code = allow_check($policy, $op, null);
        if ('ok' === $code) {
            return null;
        }
        $err = allow_refusal($code, $name, $op, null);
        $this->emit_err($name, $opctx, $err);
        return $err;
    }

    /**
     * A Basic credential is placed as one value, its second empty where no
     * store has it (5.3).
     *
     * @param array<string, mixed> $entry
     */
    private function credential_of(string $name, array $entry): string
    {
        $first = $this->broker->value($name, (string) $entry['secretnames'][0], 0);
        if ('basic' !== ($entry['descriptor']['auth']['kind'] ?? null)) {
            return $first;
        }
        $second = '';
        if (isset($entry['secretnames'][1])) {
            try {
                $second = $this->broker->value($name, (string) $entry['secretnames'][1], 1);
            } catch (StationError $e) {
                if ('station_secret_no_value' !== $e->code()) {
                    throw $e;
                }
            }
        }
        $composite = basic_composite($first, $second);
        $this->broker->hold($composite);
        return $composite;
    }

    /** A request whose SDK placed its own credential needs no value (3.6). */
    private function carries(string $placeholder, string $url, array $def): bool
    {
        return holds($url, is_array($def['headers'] ?? null) ? $def['headers'] : null, $placeholder) ||
            (is_string($def['url'] ?? null) && holds($def['url'], null, $placeholder));
    }

    /**
     * 5.3: the placeholder where the SDK placed no credential, in the copy.
     *
     * @param array<string, mixed>|null $entry
     * @param array<string, mixed> $def
     * @return array{0: string, 1: array<string, mixed>}
     */
    private function filled(string $name, ?array $entry, string $url, array $def): array
    {
        if (null === $entry || 'none' === $entry['rung'] || false === $entry['place']) {
            return [$url, $def];
        }
        $defurl = is_string($def['url'] ?? null) ? $def['url'] : null;
        $out = fill($entry['place'], placeholder_for($name), $url, $defurl,
            is_array($def['headers'] ?? null) ? $def['headers'] : null);
        $def['headers'] = $out['headers'];
        if (null !== $defurl) {
            $def['url'] = $out['defurl'];
        }
        return [$out['url'], $def];
    }

    // --- the transport middleware (design station.md 3.3, 5.3) ---

    /**
     * Called by the adapter's TransportWrap; `inner` is the transport
     * that was current at init time. `name` is the INSTANCE. Returns the
     * SDK's [response, err] tuple.
     *
     * @return array{0: mixed, 1: mixed}
     */
    public function _transport(string $name, mixed $inner, mixed $fctx,
        string $fullurl, array $fetchdef): array
    {
        $entry = $this->registry[$name] ?? null;
        $placeholder = placeholder_for($name);
        $live = 'live' === ($fctx->client->mode ?? null);
        $profile_plugin = $this->block_for($name);
        $policy = is_array($profile_plugin) && is_array($profile_plugin['policy'] ?? null)
            ? $profile_plugin['policy'] : [];

        // 16: the allowlist, in every mode, before every other check.
        if (null !== ($policy['allow'] ?? null)) {
            $op = op_of($fctx);
            $method = is_string($fetchdef['method'] ?? null) && '' !== $fetchdef['method']
                ? $fetchdef['method'] : 'GET';
            $code = allow_check($policy['allow'], $op, $method);
            if ('ok' !== $code) {
                $err = allow_refusal($code, $name, $op, $method);
                $this->emit_err($name, $fctx, $err);
                return [null, $err];
            }
        }

        // Fail-closed means traffic (2.1): with the proxy deferred,
        // `require` can never attach, so every operation fails here -
        // the operation path, never the constructor.
        if ($this->require_proxy) {
            $err = new StationError('station_no_proxy',
                'proxy: "require" is set and no proxy is attached');
            $this->emit_err($name, $fctx, $err);
            return [null, $err];
        }

        // Policy mode (design station.md 16): `block` is the kill switch,
        // and record, replay and mock need the proxy solo mode lacks, so
        // each fails closed here as `require` does.
        $mode = $policy['mode'] ?? 'live';
        if ('live' !== $mode && $live) {
            $err = 'block' === $mode
                ? new StationError('station_blocked',
                    'egress denied: plugin "' . $name . '" is policy mode "block", ' .
                    'the kill switch (§16)')
                : new StationError('station_no_proxy',
                    'policy mode "' . (is_scalar($mode) ? (string) $mode : gettype($mode)) .
                    '" for plugin "' . $name . '" needs an attached proxy, and none is attached');
            $this->emit_err($name, $fctx, $err);
            return [null, $err];
        }

        // Egress policy (design station.md 16), solo half: the hosts
        // allowlist is enforced at the seam every request crosses. When
        // a policy is present, redirects come back manual - a 3xx is a
        // response like any other, so a Location off the allowlist
        // cannot pull an automatic credentialed follow-up to an
        // unapproved host (8.2's rule, applied at the library seam; the
        // generated fetcher's curl branch never follows, and its stream
        // branch honours the annotation).
        $hosts = $policy['hosts'] ?? null;
        if (is_array($hosts) && $live) {
            $hostname = parse_url($fullurl, PHP_URL_HOST);
            $hostname = is_string($hostname) ? strtolower($hostname) : '';
            if (!in_array($hostname, $hosts, true)) {
                $err = new StationError('station_host_allow',
                    'egress to "' . $hostname . '" denied by the hosts policy ' .
                    'of plugin "' . $name . '"');
                $this->emit_err($name, $fctx, $err);
                return [null, $err];
            }
        }

        // Design 14: a `resolve: proxy` instance never runs the chain in
        // process, and with no proxy to resolve it nothing may.
        if ($live && null !== $entry && 'R2' === $entry['rung']) {
            $err = new StationError('station_no_proxy',
                'instance "' . $name . '" resolves its secret through the proxy ' .
                '(resolve: proxy), and no proxy is attached');
            $this->emit_err($name, $fctx, $err);
            return [null, $err];
        }

        $senddef = $fetchdef;
        if (is_array($hosts) && $live) {
            $senddef['redirect'] = 'manual';
        }
        [$sendurl, $senddef] = $this->filled($name, $entry, $fullurl, $senddef);
        $placed = false;

        // Injection: at the last boundary, below every recording
        // feature, and never into mock transports (3.3) - in test/mock
        // modes the placeholder rides through untouched, so real
        // credentials never enter in-memory mock stores. Copy-on-inject
        // (5.3): $senddef is this function's own copy (value semantics),
        // so the fetchdef reachable from ctx/spec/ctrl keeps what the
        // SDK put there.
        if ($live && null !== $entry && 'R1' === $entry['rung'] &&
            $this->carries($placeholder, $sendurl, $senddef)) {
            try {
                $value = $this->credential_of($name, $entry);
            } catch (\Throwable $e) {
                $this->emit_err($name, $fctx, $e);
                return [null, $e];
            }

            $sent = substitute($sendurl,
                is_array($senddef['headers'] ?? null) ? $senddef['headers'] : [],
                $placeholder, $value);
            $senddef['headers'] = $sent['headers'];
            $placed = $sent['url'] !== $sendurl;
            $sendurl = $sent['url'];
            $defurl = $senddef['url'] ?? null;
            if (is_string($defurl)) {
                $senddef['url'] = substitute($defurl, null, $placeholder, $value)['url'];
                $placed = $placed || $senddef['url'] !== $defurl;
            }
        }

        $st = is_array($fctx->meta ?? null) ? ($fctx->meta['station'] ?? null) : null;
        $corr = is_array($st) ? ($st['corr'] ?? null) : null;
        $started = now_ms();

        try {
            [$res, $err] = ($inner)($fctx, $sendurl, $senddef);
        } catch (\Throwable $e) {
            $this->emit_http($name, $corr, $fullurl, $senddef, 0, $started, 0);
            $this->emit_err($name, $fctx, $e);
            throw $this->scrubbed($e, $placed);
        }

        if (null !== $err) {
            $this->emit_http($name, $corr, $fullurl, $senddef, 0, $started, 0);
            $this->emit_err($name, $fctx, $err);
            return [$res, $this->scrubbed($err, $placed)];
        }

        $status = is_array($res) && is_numeric($res['status'] ?? null)
            ? (int) $res['status'] : 0;

        if (0 === $status) {
            // The php base transport's stream branch synthesizes a
            // status-0 response (no err) for network-level failures; map
            // it to the same events the ts library emits when its
            // transport throws.
            $this->emit_http($name, $corr, $fullurl, $senddef, 0, $started, 0);
            if (is_array($res)) {
                $message = (string) ($res['statusText'] ?? '');
                $message = '' === $message ? 'transport failure' : $message;
                $this->emit(['t' => now_ms(), 'kind' => 'error',
                    'plugin' => $name, 'api' => refapi($name), 'corr' => $corr,
                    'err' => ['message' => $this->redact($message)]]);
            }
            return [$this->scrubbed_response($res, $placed), $err];
        }

        $bytes = 0;
        $rheaders = is_array($res) && is_array($res['headers'] ?? null)
            ? $res['headers'] : [];
        $cl = $rheaders['content-length'] ?? null;
        if (null !== $cl) {
            $bytes = (int) $cl;
        }
        $this->emit_http($name, $corr, $fullurl, $senddef, $status, $started, $bytes);

        return [$res, $err];
    }

    /**
     * A transport error may quote its URL, which carries a query-placed
     * value, and so may any previous error behind it, or its trace's
     * arguments. Every property is rewritten through reflection, strings
     * nested in arrays included; a link where that fails is cut off its
     * parent, and a head where it fails comes back as an equivalent.
     */
    private function scrubbed(mixed $err, bool $placed): mixed
    {
        if (!$placed) {
            return $err;
        }
        if (is_string($err)) {
            return $this->redact($err);
        }
        if (!is_object($err) || $this->scrub_chain($err)) {
            return $err;
        }
        $message = $err instanceof \Throwable ? $err->getMessage() : '';
        return new \RuntimeException($this->redact($message));
    }

    private function scrub_chain(object $err): bool
    {
        $seen = [];
        $parent = null;
        for ($link = $err; is_object($link) && !isset($seen[spl_object_id($link)]);
            $link = $link instanceof \Throwable ? $link->getPrevious() : null) {
            $seen[spl_object_id($link)] = true;
            if (!$this->scrub_props($link)) {
                if (null === $parent) {
                    return false;
                }
                $owner = $parent instanceof \Exception ? \Exception::class : \Error::class;
                (new \ReflectionProperty($owner, 'previous'))->setValue($parent, null);
                return true;
            }
            $parent = $link;
        }
        return true;
    }

    /** Every class in its line is read, for a parent's private properties. */
    private function scrub_props(object $link): bool
    {
        try {
            for ($class = new \ReflectionObject($link); false !== $class;
                $class = $class->getParentClass()) {
                foreach ($class->getProperties() as $prop) {
                    if ($prop->isStatic() || !$prop->isInitialized($link)) {
                        continue;
                    }
                    $val = $prop->getValue($link);
                    $clean = $this->scrub_value($val);
                    if ($clean !== $val) {
                        $prop->setValue($link, $clean);
                    }
                }
            }
        } catch (\Error $e) {
            return false;
        }
        return true;
    }

    private function scrub_value(mixed $val): mixed
    {
        if (is_string($val)) {
            return $this->redact($val);
        }
        return is_array($val) ? array_map(fn($v) => $this->scrub_value($v), $val) : $val;
    }

    /**
     * A synthesized status-0 response is a transport failure, so each
     * field the SDK surfaces from it gets the same scrub.
     */
    private function scrubbed_response(mixed $res, bool $placed): mixed
    {
        if (!$placed || !is_array($res)) {
            return $res;
        }
        return array_map(fn($v) => $this->scrubbed($v, true), $res);
    }

    /** Op events from the hook bridge (design station.md 3 item 3). */
    /** PrePoint opens the operation; its first terminal stage alone emits. */
    public function _op_event(string $name, mixed $ctx, string $outcome): void
    {
        $st = is_array($ctx->meta ?? null) ? ($ctx->meta['station'] ?? null) : null;
        if (!is_array($st) || !empty($st['closed'])) {
            return;
        }
        $ctx->meta['station']['closed'] = true;

        // ctx->op is the SDK's resolved Operation: name + entity, with
        // '_' as the generated PHP SDKs' absence sentinel.
        $op = $ctx->op ?? null;
        $entity = is_object($op) ? (string) ($op->entity ?? '') : '';
        $entity = '_' === $entity ? '' : $entity;
        if ('' === $entity && is_object($ctx->entity ?? null) &&
            method_exists($ctx->entity, 'get_name')) {
            $entity = (string) $ctx->entity->get_name();
        }
        $opname = is_object($op) ? (string) ($op->name ?? '') : '';
        $opname = '_' === $opname ? '' : $opname;

        $this->emit([
            't' => now_ms(), 'kind' => 'op', 'plugin' => $name,
            'api' => refapi($name),
            'corr' => $st['corr'] ?? null,
            'op' => [
                'entity' => $entity,
                'op' => $opname,
                'outcome' => $outcome,
                'durationMs' => isset($st['start']) ? now_ms() - $st['start'] : 0,
            ],
        ]);
    }

    // --- the declarative front door (design station.md 6) ---

    /**
     * The instance, constructed on first call and CACHED: same name ->
     * same object. That caching is what makes "get it where you need it"
     * a real instruction - call it in a request handler, in a worker, in
     * a test, and the first call pays construction while the rest are a
     * map lookup.
     */
    public function sdk(string $name): object
    {
        if (isset($this->clients[$name])) {
            return $this->clients[$name];
        }
        $client = $this->build($name, null);
        $this->clients[$name] = $client;
        return $client;
    }

    /**
     * An UNCACHED client from the same resolved config plus overrides,
     * for the case that genuinely wants a distinct one - a per-request
     * credential scope, a test double. Deliberately the longer name.
     *
     * It registers under an AUTO-ASSIGNED TAG, because 7.5 registers
     * every constructed adapter under its instance name and
     * station_bound_twice fires on a second binding of one name: a
     * second create('stripe') would otherwise throw, which is exactly
     * the per-request case this exists for.
     *
     * @param array<string, mixed>|null $overrides
     */
    public function create(string $name, ?array $overrides = null): object
    {
        return $this->build($name, $this->autotag($name), $overrides);
    }

    /**
     * The lowest positive integer tag not already taken, by a LIVE
     * instance or a DECLARED one.
     *
     * THE REGISTRY ALONE IS NOT ENOUGH: a profile may declare `stripe$1`,
     * and until something constructs it the registry says false - so
     * create('stripe$prod') would take that identity, instances() would
     * report the declared `stripe$1` as live with the wrong client, and
     * a later sdk('stripe$1') would fail station_bound_twice against a
     * binding that was never its own. Declaration reserves the name
     * whether or not it has been built.
     */
    public function autotag(string $name): string
    {
        $api = refapi($name);
        for ($n = 1; ; $n++) {
            $ref = $api . '$' . $n;
            if (!isset($this->registry[$ref]) &&
                !isset($this->profile['sdk'][$ref])) {
                return $ref;
            }
        }
    }

    /**
     * The shared construction path behind sdk() and create().
     *
     * @param array<string, mixed>|null $overrides
     */
    public function build(string $name, ?string $as = null, ?array $overrides = null): object
    {
        if ($this->closed) {
            throw new StationError('station_no_plugin', 'station is closed');
        }

        $block = $this->profile['sdk'][$name] ?? null;
        if (null === $block) {
            $declared = array_keys($this->profile['sdk']);
            sort($declared, SORT_STRING);
            throw new StationError('station_no_instance',
                'no declared instance "' . $name . '"; declared: [' .
                implode(', ', $declared) . ']');
        }
        if (false === ($block['active'] ?? null)) {
            throw new StationError('station_instance_inactive',
                'instance "' . $name . '" is declared with `active: false`, ' .
                'which bars it from running while keeping it visible in ' .
                'instances()');
        }

        $api = refapi($name);
        $entry = $this->resolve_factory($api, $block);

        // Design 8.5 VALIDATES HERE, not only in check(). The schema
        // arrives with the factory, so the moment a factory is resolved
        // is the first moment validation is possible - and running it in
        // check() alone left two gaps: production sdk() silently ignored
        // an unknown option like `retry.retires`, and check() itself
        // missed the case where the factory is discovered by the LOADER
        // (its pre-check sees no registered factory, then sdk() loads
        // and constructs unvalidated). One call here closes both,
        // because EVERY path to a constructor comes through this line.
        // It checks the call's own features too, as they reach the
        // constructor beside the rest.
        $extra = feature_map(($overrides ?? [])['feature'] ?? null);
        $own = $extra['station'] ?? null;
        unset($extra['station']);
        $merged = merge_features([$this->features_of($name)['merged'], $extra]);
        $faults = check_features($merged, $entry['descriptor']);
        if (0 < count($faults)) {
            throw new StationError((string) $faults[0]['code'],
                implode('; ', array_map(fn($f) => (string) $f['message'], $faults)));
        }

        // Design 8.4: compose the merged features into the ORDERED ARRAY
        // FORM and hand it to the constructor. A map would not carry the
        // order: the generated make_options sorts one by name. Per-call
        // features are the last source of the 8.3 merge (3.3 step 9), so
        // the resolver orders them with the rest.
        //
        // Station's own entry is composed AFTER the user merge and
        // always wins (8.4), which is why `station` is dropped here and
        // added by assemble(): a config file that can switch off the
        // component reading it is not a surface, it is a trap.
        // `feature.station` is already station_feature_reserved at
        // validation, so this is the second half of one rule. A caller's
        // own per-call entry rides through to assemble(), as on connect().
        $fororder = $merged;
        $fororder['station'] = ['active' => true];
        $ordered = resolve_order($fororder);
        check_pin($ordered);
        $rows = [];
        foreach ($ordered as $row) {
            if ('station' !== $row['name']) {
                $rows[] = $row;
            }
        }
        $feature = compose_features($rows);
        if (is_map($own)) {
            $feature[] = array_merge(map_entries($own), ['name' => 'station']);
        }

        $opts = instance_options($block, $overrides);
        $opts['feature'] = $feature;

        // RECORD THE ALIAS, NOT THE FIELDS. Carrying the declared
        // `secret` through the feature options and stopping there leaves
        // `policy`, `base` and everything else behind, so an auto-tagged
        // client silently loses its declared instance's HOSTS ALLOWLIST
        // and falls back to the wider api-level one. Recording what the
        // tag STANDS FOR is one rule every lookup already goes through.
        //
        // Only when the tag was ASSIGNED - a caller naming its own is
        // naming an instance, not aliasing one.
        if (null !== $as && $as !== $name) {
            $this->alias_of[$as] = $name;
        }

        // The instance name reaches the adapter the same way it does on
        // the imperative path, so registration has one spelling (7.5). The
        // carried adapter rides extend, exactly as on connect: an SDK
        // generated before the station feature has no generated feature to
        // consume the activation, and on a regenerated SDK the second
        // arrival at feature_binding is inert.
        if (!is_callable($entry['construct'] ?? null)) {
            throw new StationError('station_no_factory',
                'the factory registered for api "' . $api . '" has no ' .
                '`construct`; a factory is a constructor PLUS the SDK\'s ' .
                'static config (§6.2)');
        }
        $names = ['instance' => $as ?? $name];
        $ref = named_ref(array_merge(station_entry_of($feature), $names));
        $client = ($entry['construct'])($this->assemble($ref, $names, $opts, true));
        if (!is_object($client)) {
            throw new StationError('station_no_factory',
                'the factory for api "' . $api . '" returned no client');
        }
        return $client;
    }

    /**
     * Design 6.2's paths, in order of preference: self-registration or
     * an explicit provide(), then the loader.
     *
     * @param array<string, mixed> $block
     * @return array<string, mixed>
     */
    public function resolve_factory(string $api, array $block): array
    {
        $direct = factory_for($api);
        if (null !== $direct) {
            return $direct;
        }

        $pkg = $this->loader_package($api, $block);
        if (null !== $pkg) {
            load_sync($api, $pkg,
                is_string($block['export'] ?? null) ? $block['export'] : null);
            $loaded = factory_for($api);
            if (null !== $loaded) {
                return $loaded;
            }
        }

        throw new StationError('station_no_factory',
            'no factory for api "' . $api . '"; either link a generated ' .
            'package that self-registers, call Station::provide("' . $api .
            '", ...), or set `api.' . $api . '.package` so the loader can ' .
            'import it');
    }

    /**
     * `package` is honoured only from repo-scoped config (design 6.3),
     * and a user-level one is IGNORED WITH A WARNING rather than
     * imported - it names code to load and sits outside the repo's
     * review boundary.
     *
     * @param array<string, mixed> $block
     */
    public function loader_package(string $api, array $block): ?string
    {
        $pkg = $block['package'] ?? null;
        if (null === $pkg || '' === $pkg) {
            return null;
        }
        if (false === ($this->opts['load'] ?? null)) {
            return null;
        }

        if (!$this->repo_scoped) {
            $this->emit([
                't' => now_ms(), 'kind' => 'station', 'plugin' => $api, 'api' => $api,
                'meta' => [
                    'warn' => 'ignoring `package` for api "' . $api . '": it ' .
                        'came from a user-level station.json, which is outside ' .
                        'the repo\'s review boundary; everything else in that ' .
                        'config still applies',
                ],
            ]);
            return null;
        }
        return (string) $pkg;
    }

    /**
     * Preload every declared active instance's package into the factory
     * table (design 6.3). php has ONE module system and no async, so
     * this is a plain synchronous call rather than ts/js's `await` - and
     * sdk() was synchronous all along, so nothing depends on it.
     * Station::open(['load' => false]) makes it inert.
     */
    public function load(): void
    {
        if (false === ($this->opts['load'] ?? null)) {
            return;
        }
        $names = array_keys($this->profile['sdk']);
        sort($names, SORT_STRING);
        foreach ($names as $name) {
            $block = $this->profile['sdk'][$name];
            if (false === ($block['active'] ?? null)) {
                continue;
            }
            $api = refapi((string) $name);
            if (null !== factory_for($api)) {
                continue;
            }
            $pkg = $this->loader_package($api, $block);
            if (null === $pkg) {
                continue;
            }
            load_sync($api, $pkg,
                is_string($block['export'] ?? null) ? $block['export'] : null);
        }
    }

    /**
     * The merged, ordered feature set for one instance, WITH PROVENANCE
     * (design 8.7): which config level set each value.
     *
     * Provenance is the half that makes a fleet view usable rather than
     * merely correct - at 26 instances "why is retry off here" is the
     * question, and a merged map alone cannot answer it.
     *
     * @return array{ordered: array<int, string>, merged: array<string, mixed>, from: array<string, array<string, string>>}
     */
    public function features_of(string $name): array
    {
        $ref = $this->declared_ref($name);
        $api = refapi($ref);
        $profiles = is_array($this->raw) && is_array($this->raw['profiles'] ?? null)
            ? $this->raw['profiles'] : [];
        $base = is_array($profiles['default'] ?? null) ? $profiles['default'] : [];
        $pname = $this->profile['name'];
        $overlay = 'default' === $pname
            ? [] : (is_array($profiles[$pname] ?? null) ? $profiles[$pname] : []);

        $levels = [
            'default.feature', 'default.api', 'default.sdk',
            $pname . '.feature', $pname . '.api', $pname . '.sdk',
        ];
        $sources = feature_sources($base, $overlay, $api, $ref);

        // Last writer per (feature, key) wins, and the level that wrote
        // it is what `from` records.
        $from = [];
        foreach ($sources as $i => $src) {
            if (!is_map($src)) {
                continue;
            }
            foreach (map_entries($src) as $fname => $entry) {
                if (!is_map($entry)) {
                    continue;
                }
                $fname = (string) $fname;
                if (!isset($from[$fname])) {
                    $from[$fname] = [];
                }
                foreach (array_keys(map_entries($entry)) as $k) {
                    $from[$fname][(string) $k] = $levels[$i];
                }
            }
        }

        $merged = merge_features($sources);

        // Policy budget (design 16): rps/concurrency ceilings ride "the
        // SDK `ratelimit` feature, configured by station". Composed
        // HERE, into the merged map every consumer reads, rather than
        // patched in at construction alone - so build() orders it with
        // the ordinary constraint-and-band rules, check()'s 8.5 pass
        // catches a budget on an SDK with no ratelimit feature as
        // station_feature_unknown rather than a setting that quietly did
        // nothing, and the fleet view answers "is ratelimit on?"
        // truthfully.
        //
        // `rps` maps to the token bucket's refill `rate` (per second -
        // the same unit); `concurrency` to its capacity `burst`, the
        // number of requests that can be in flight from a full bucket.
        // POLICY WINS over a `feature.ratelimit` config entry on exactly
        // the keys it sets - it is enforcement, not a default - and
        // other tuning keys survive beside it.
        $block = $this->block_for($name);
        $budget = mval(mval($block, 'policy'), 'budget');
        if (is_map($budget)) {
            $prior = $merged['ratelimit'] ?? null;
            $entry = is_map($prior) ? map_entries($prior) : [];
            $entry['active'] = true;
            if (!isset($from['ratelimit'])) {
                $from['ratelimit'] = [];
            }
            $from['ratelimit']['active'] = 'policy.budget';
            $rps = mval($budget, 'rps');
            if (null !== $rps) {
                $entry['rate'] = $rps;
                $from['ratelimit']['rate'] = 'policy.budget';
            }
            $conc = mval($budget, 'concurrency');
            if (null !== $conc) {
                $entry['burst'] = $conc;
                $from['ratelimit']['burst'] = 'policy.budget';
            }
            $merged['ratelimit'] = $entry;
        }

        // THE IMPLICIT STATION ENTRY, added for ORDERING ONLY.
        // `station` is never in `merged` - `feature.station` is reserved
        // and rejected at validation (8.4) - so without it check_pin
        // finds no station row and is a PERMANENT NO-OP: a constraint
        // like `retry.order.after: 'station'` would be treated as
        // vacuous rather than rejected, and the reported order would
        // omit the one feature whose position is supposedly pinned.
        $fororder = $merged;
        $fororder['station'] = ['active' => true];
        $ordered = resolve_order($fororder);
        check_pin($ordered);

        return [
            'ordered' => array_map(fn($o) => (string) $o['name'], $ordered),
            'merged' => $merged,
            'from' => $from,
        ];
    }

    /**
     * The fleet feature view: instance x feature, effective options, and
     * which config level set each (design 8.7).
     *
     * The filter is either a STRING - shorthand for "this instance or
     * this api", loose - or a map ['instance'?, 'api'?, 'feature'?].
     * Only the map form can express the question the view exists for:
     * ['feature' => 'debug'], "is debug on anywhere?", the one that is
     * twenty greps today.
     *
     * @return array<int, array<string, mixed>>
     */
    public function features(mixed $filter = null): array
    {
        $loose = is_string($filter);
        $f = is_array($filter) ? $filter : [];
        $want_instance = $loose ? $filter : ($f['instance'] ?? null);
        $want_api = $loose ? $filter : ($f['api'] ?? null);

        $rows = [];
        foreach ($this->instances() as $r) {
            if ($loose) {
                if (null !== $want_instance &&
                    $r['name'] !== $want_instance && $r['api'] !== $want_api) {
                    continue;
                }
            } else {
                if (null !== $want_instance &&
                    $r['name'] !== $want_instance && $r['api'] !== $want_instance) {
                    continue;
                }
                if (null !== $want_api && $r['api'] !== $want_api) {
                    continue;
                }
            }
            $rows[] = array_merge(
                ['instance' => $r['name'], 'api' => $r['api']],
                $this->features_of($r['name']));
        }

        // `feature` filters the ROWS, not the instances: an instance
        // that does not carry the named feature is not part of the
        // answer, and the rows that remain are narrowed to it so the
        // view answers "where is debug on, and with what" rather than
        // "here is everything, go and look".
        $want = $loose ? null : ($f['feature'] ?? null);
        if (null === $want) {
            return $rows;
        }
        $out = [];
        foreach ($rows as $row) {
            if (!array_key_exists($want, $row['merged'])) {
                continue;
            }
            $out[] = [
                'instance' => $row['instance'],
                'api' => $row['api'],
                'ordered' => array_values(array_filter($row['ordered'],
                    fn($n) => $n === $want)),
                'merged' => [$want => $row['merged'][$want]],
                'from' => [$want => $row['from'][$want] ?? []],
            ];
        }
        return $out;
    }

    /**
     * Eagerly resolve and construct every ACTIVE declared instance - for
     * CI (design 6.6). The point is to turn availability errors, which
     * are deliberately deferred to first use, into ONE failure at a
     * moment somebody is watching.
     *
     * @return array{ok: array<int, string>, failed: array<int, array<string, mixed>>}
     */
    public function check(): array
    {
        $ok = [];
        $failed = [];
        foreach ($this->instances() as $row) {
            if (!$row['active']) {
                continue;
            }
            try {
                // 8.5 runs FIRST and needs no construction: the schema
                // arrives with the factory, not with a live client, so a
                // feature typo is a CI failure rather than a setting
                // that quietly did nothing in production.
                $entry = factory_for($row['api']);
                if (null !== $entry) {
                    $faults = check_features(
                        $this->features_of($row['name'])['merged'],
                        $entry['descriptor']);
                    if (0 < count($faults)) {
                        $failed[] = [
                            'name' => $row['name'],
                            'code' => (string) $faults[0]['code'],
                            'message' => implode('; ', array_map(
                                fn($x) => (string) $x['message'], $faults)),
                        ];
                        continue;
                    }
                }
                $this->sdk($row['name']);
                $ok[] = $row['name'];
            } catch (\Throwable $e) {
                $failed[] = [
                    'name' => $row['name'],
                    'code' => $e instanceof StationError ? $e->code() : null,
                    'message' => $e->getMessage(),
                ];
            }
        }
        return ['ok' => $ok, 'failed' => $failed];
    }

    /**
     * Batch-resolve secrets (design 5.5).
     *
     * With no argument it warms the ACTIVE declared instances only,
     * because reaching for a credential belonging to a disabled
     * integration is the wrong default. warm(names) warms exactly what
     * it is given, inactive included, because an explicit name is an
     * explicit request.
     *
     * THE REGISTRY IS THE AUTHORITY: a registered instance already
     * carries the resolved name, in-code `secret` feature option
     * included. A NAME NOBODY DECLARED OR REGISTERED IS A MISS, not a
     * lookup - a wider fallback would let a typo like `stripe$prodd`
     * derive a secret name and call the provider, so a nonexistent
     * instance could be reported `warmed` off a shared api-level
     * credential. Registered OR declared, and nothing else.
     *
     * php is synchronous and has no async idiom, so the plan is resolved
     * SERIALLY over the DEDUPLICATED secret names rather than
     * concurrently. The deduplication is the half that matters here: the
     * broker's cache is keyed by secret name, so several instances
     * sharing one api-level `secret` cost one round-trip either way.
     *
     * @param array<int, string>|null $names
     * @return array{warmed: array<int, string>, missed: array<int, string>}
     */
    public function warm(?array $names = null): array
    {
        $wanted = $names;
        if (null === $wanted) {
            $wanted = [];
            foreach ($this->instances() as $r) {
                if ($r['active']) {
                    $wanted[] = $r['name'];
                }
            }
        }

        $warmed = [];
        $missed = [];
        /** @var array<string, array<int, string>> $bysecret */
        $bysecret = [];
        foreach ($wanted as $name) {
            $name = (string) $name;
            $entry = $this->registry[$name] ?? null;
            if (null === $entry && !isset($this->profile['sdk'][$name])) {
                $missed[] = $name;
                continue;
            }
            // R2 runs no chain here, and solo has no proxy to hold its grant.
            $block = $this->block_for($name);
            if ((null !== $entry && 'R2' === $entry['rung'])
                || (is_array($block) && 'proxy' === ($block['resolve'] ?? null))) {
                $missed[] = $name;
                continue;
            }
            // A hoisted credential answers for its own instance alone, so
            // it stays out of the lookup a secret name shares.
            if ($this->broker->hoisted($name)) {
                $warmed[] = $name;
                continue;
            }
            $secretname = null !== $entry && null !== $entry['secretname']
                ? (string) $entry['secretname']
                : secretname_of($this->declared_ref($name), 0,
                    is_array($block) ? ($block['secret'] ?? null) : null);
            $bysecret[$secretname][] = $name;
        }

        foreach ($bysecret as $secretname => $snames) {
            $okay = true;
            try {
                $this->broker->value($snames[0], (string) $secretname);
            } catch (\Throwable $e) {
                $okay = false;
            }
            foreach ($snames as $n) {
                if ($okay) {
                    $warmed[] = $n;
                } else {
                    $missed[] = $n;
                }
            }
        }

        sort($warmed, SORT_STRING);
        sort($missed, SORT_STRING);
        return ['warmed' => $warmed, 'missed' => $missed];
    }

    /**
     * Every DECLARED instance (design 6.1) - a different question from
     * plugins(), and the answers differ routinely: a lazily-started
     * instance is `active: true` and not yet live.
     *
     * @return array<int, array<string, mixed>>
     */
    public function instances(): array
    {
        $names = array_keys($this->profile['sdk']);
        sort($names, SORT_STRING);
        $out = [];
        foreach ($names as $name) {
            $name = (string) $name;
            $block = $this->profile['sdk'][$name];
            $entry = $this->registry[$name] ?? null;
            $out[] = [
                'name' => $name,
                'api' => refapi($name),
                // `active: false` means BARRED FROM RUNNING - a
                // declaration that stays in the file and here while
                // being refused a client.
                'active' => false !== ($block['active'] ?? null),
                'live' => null !== $entry,
                'rung' => null !== $entry ? $entry['rung'] : 'none',
                'block' => $block,
            ];
        }
        return $out;
    }

    // --- the query/observe surface (design station.md 3.2, 6) ---

    /**
     * One entry per LIVE INSTANCE (design 6.1), and EXHAUSTIVE:
     * auto-tagged entries are NOT collapsed here, because inspection,
     * health reporting and cleanup all need to enumerate the clients
     * create() produced, which is exactly when you most want them.
     * Truncation is a presentation decision and belongs to status().
     *
     * @return array<int, array<string, mixed>>
     */
    public function plugins(): array
    {
        $out = [];
        foreach ($this->registry as $e) {
            $out[] = [
                'name' => $e['name'],
                'api' => $e['api'],
                // Retained: it is the api, which is what `slug` always
                // meant here, and dropping it would break every consumer
                // for no gain while the two are equal for untagged
                // instances.
                'slug' => $e['api'],
                'descriptor' => $e['descriptor'],
                'rung' => $e['rung'],
                'secretname' => $e['secretname'],
                'warnings' => $e['warnings'],
            ];
        }
        return $out;
    }

    /**
     * Design 7.4: accepts an INSTANCE name and returns its api's
     * descriptor - one value shared by every instance of that api.
     *
     * @return array<string, mixed>
     */
    public function descriptor_of(string $name): array
    {
        $entry = $this->registry[$name] ?? null;
        if (null === $entry) {
            throw new StationError('station_no_plugin', 'unknown plugin "' .
                $name . '"; known: [' .
                implode(', ', array_keys($this->registry)) . ']');
        }
        return $entry['descriptor'];
    }

    public function canonical_descriptor(string $name): string
    {
        return canonical_serialize($this->descriptor_of($name));
    }

    /** @return array<int, array<string, mixed>> */
    public function events(): array
    {
        return $this->buffer->events();
    }

    /** Subscribe; the returned callable unsubscribes. */
    public function tap(callable $fn): callable
    {
        return $this->buffer->tap($fn);
    }

    /** @return array<string, mixed> */
    public function status(): array
    {
        $plugins = [];
        foreach ($this->plugins() as $p) {
            // Design 7.1: the registry is keyed by INSTANCE, so a status
            // page that projects only `slug` shows two indistinguishable
            // rows for `stripe$test` and `stripe$live` and omits the
            // names it is keyed by - an operator cannot tell which one
            // is unhealthy. `slug` stays for compatibility; `name` and
            // `api` are what answer the question.
            $plugins[] = ['name' => $p['name'], 'api' => $p['api'],
                'slug' => $p['slug'], 'rung' => $p['rung']];
        }
        return [
            'mode' => 'solo',
            'profile' => $this->profile['name'],
            'plugins' => $plugins,
            'events' => $this->buffer->status(),
        ];
    }

    public function redact(string $text): string
    {
        return $this->broker->scrub($text);
    }

    public function refresh_secrets(): void
    {
        $this->broker->refresh();
    }

    /** close(): flush (solo: nothing in flight), then warn of what no instance used. */
    public function close(): void
    {
        if ($this->closed) {
            return;
        }
        foreach ($this->unused() as $warn) {
            $this->emit(['t' => now_ms(), 'kind' => 'station', 'meta' => ['warn' => $warn]]);
        }
        $this->closed = true;
        self::_reset_if($this);
    }

    /**
     * What validation cannot see: a declared instance nothing built, and an
     * api block whose free-form key no instance shares.
     *
     * @return list<string>
     */
    private function unused(): array
    {
        $out = [];
        $built = [];
        $apis = [];
        foreach (array_keys($this->registry) as $name) {
            $built[$this->declared_ref((string) $name)] = true;
            $apis[refapi((string) $name)] = true;
        }
        $refs = array_map('strval', array_keys($this->profile['sdk']));
        sort($refs, SORT_STRING);
        foreach ($refs as $ref) {
            $apis[refapi($ref)] = true;
            if (!isset($built[$ref]) &&
                false !== ($this->profile['sdk'][$ref]['active'] ?? null)) {
                $out[] = 'declared instance "' . $ref . '" was never built';
            }
        }
        $slugs = array_map('strval', array_keys($this->profile['api']));
        sort($slugs, SORT_STRING);
        foreach ($slugs as $slug) {
            if (!isset($apis[$slug])) {
                $out[] = 'api block "' . $slug . '" is referenced by no instance';
            }
        }
        return $out;
    }

    public function is_closed(): bool
    {
        return $this->closed;
    }

    // --- internals ---

    /**
     * @param class-string $sdk_class
     * @param array<string, mixed>|null $opts
     */
    private function construct(string $sdk_class, ?array $opts): object
    {
        if ($this->closed) {
            throw new StationError('station_no_plugin', 'station is closed');
        }
        $opts = $opts ?? [];
        $names = [];
        foreach (['as', 'instance'] as $k) {
            if (null !== ($opts[$k] ?? null)) {
                $names[$k] = $opts[$k];
            }
        }
        $ref = named_ref(array_merge(station_entry_of($opts['feature'] ?? null), $names));
        $client = new $sdk_class($this->assemble($ref, $names, $opts, true));
        if (null === $ref) {
            $this->warn_unapplied($client, $opts);
        }
        return $client;
    }

    /**
     * An unnamed connect learns its api from the SDK's config during
     * construction: too late for the block's options or base to reach the SDK.
     *
     * @param array<string, mixed> $options
     */
    private function warn_unapplied(object $client, array $options): void
    {
        $entry = $this->_bound_entry($client);
        $block = null === $entry ? null : $this->block_for($entry['name']);
        if (null === $block) {
            return;
        }
        $declared = is_array($block['options'] ?? null)
            ? array_map('strval', array_keys($block['options'])) : [];
        if (null !== ($block['base'] ?? null)) {
            $declared[] = 'base';
        }
        $missed = array_values(array_filter($declared,
            fn($k) => !array_key_exists($k, $options)));
        if ([] === $missed) {
            return;
        }
        sort($missed, SORT_STRING);
        $this->emit([
            't' => now_ms(), 'kind' => 'station', 'plugin' => $entry['name'],
            'api' => $entry['api'],
            'meta' => ['warn' => 'instance "' . $entry['name'] . '" declares options [' .
                implode(', ', $missed) . '] that reach the SDK only when the instance ' .
                'is named before construction; pass { instance: "' . $entry['name'] . '" }'],
        ]);
    }

    /** @param array<string, mixed> $ev */
    private function emit(array $ev): void
    {
        $this->buffer->emit($ev);
    }

    private function emit_http(string $name, mixed $corr, string $fullurl,
        mixed $fetchdef, int $status, int $started, int $bytes): void
    {
        $host = '';
        $path = '';
        $parts = parse_url($fullurl);
        if (is_array($parts) && isset($parts['scheme'], $parts['host'])) {
            $host = strtolower($parts['host']);
            // Mirror the ts URL.host: the port rides along unless it is
            // the scheme default.
            $port = $parts['port'] ?? null;
            $scheme = strtolower((string) ($parts['scheme'] ?? ''));
            $default = 'https' === $scheme ? 443 : ('http' === $scheme ? 80 : null);
            if (null !== $port && $port !== $default) {
                $host .= ':' . $port;
            }
            $path = (string) ($parts['path'] ?? '/');
        } else {
            $path = without_userinfo($fullurl);
        }
        $this->emit([
            't' => $started, 'kind' => 'http', 'plugin' => $name,
            'api' => refapi($name), 'corr' => $corr,
            'http' => [
                'method' => is_array($fetchdef) && is_string($fetchdef['method'] ?? null)
                    ? $fetchdef['method'] : 'GET',
                'host' => $host, 'path' => $path, 'status' => $status,
                'durationMs' => now_ms() - $started, 'bytes' => $bytes,
            ],
        ]);
    }

    private function emit_err(string $name, mixed $fctx, mixed $err): void
    {
        $st = is_object($fctx) && is_array($fctx->meta ?? null)
            ? ($fctx->meta['station'] ?? null) : null;

        $code = null;
        if ($err instanceof StationError) {
            $code = $err->code();
        } elseif (is_object($err) && is_string($err->sdk_code ?? null) &&
            '' !== $err->sdk_code) {
            $code = $err->sdk_code;
        }

        $message = $err instanceof \Throwable
            ? $err->getMessage()
            : (is_scalar($err) ? (string) $err : print_r($err, true));

        $ev_err = [
            // The scrub keeps an upstream echo of a credential out of
            // the event stream (design station.md 7 as revised:
            // exact-value, no length floor).
            'message' => $this->redact($message),
        ];
        if (null !== $code) {
            $ev_err['code'] = $code;
        }
        $this->emit([
            // Design 7.3's grouping contract: `plugin` is the INSTANCE
            // and `api` is what groups its siblings. Construction events
            // carrying both while runtime events carried only one is
            // grouping that works exactly until it is used.
            't' => now_ms(), 'kind' => 'error', 'plugin' => $name,
            'api' => refapi($name),
            'corr' => is_array($st) ? ($st['corr'] ?? null) : null,
            'err' => $ev_err,
        ]);
    }
}

// An SDK whose autoload file Composer ran before this one left its
// factory here for the library to register.
foreach ($GLOBALS['voxgig_station_pending'] ?? [] as [$api, $factory]) {
    provide($api, $factory);
}
unset($GLOBALS['voxgig_station_pending']);
