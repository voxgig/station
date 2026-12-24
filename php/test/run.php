<?php

/**
 * RUN: php test/run.php
 * RUN-SOME: php test/run.php secretname
 *
 * The station conformance suite plus focused unit tests. The conformance
 * half is the pure-contract part of the design's (station.md 13) corpus,
 * from spec/station.json, through voxgig/omni - the same file every port
 * runs. The unit half covers the parts the corpus cannot express without
 * an SDK: the binding (wrap position, placeholder planting, hoist), the
 * transport middleware (copy-on-inject, mock skip, status-0 mapping,
 * hosts policy, require-proxy fail-closed, secret miss), and the event
 * surface - a miniature duck-typed SDK stands in for a generated one,
 * mirroring the generated php feature-test harness idiom.
 *
 * No third-party test framework: a failing omni check throws OmniError,
 * and the assert helpers throw RuntimeException, so `make test` needs no
 * composer install (the sekreto/php harness pattern).
 */

declare(strict_types=1);

namespace Voxgig\Station\Test;

use Voxgig\Omni\Runner;
use Voxgig\Sekreto\SekretoError;
use Voxgig\Station\EventBuffer;
use Voxgig\Station\SecretBroker;
use Voxgig\Station\Station;
use Voxgig\Station\StationError;
use Voxgig\Station\TransportWrap;

use function Voxgig\Station\adapter_anchor;
use function Voxgig\Station\adapter_feature;
use function Voxgig\Station\allow_check;
use function Voxgig\Station\block_of;
use function Voxgig\Station\camelify;
use function Voxgig\Station\canonical_serialize;
use function Voxgig\Station\check_features;
use function Voxgig\Station\check_package;
use function Voxgig\Station\check_pin;
use function Voxgig\Station\config_scope;
use function Voxgig\Station\config_shape;
use function Voxgig\Station\construct;
use function Voxgig\Station\envtoken;
use function Voxgig\Station\factory_for;
use function Voxgig\Station\factory_from_module;
use function Voxgig\Station\feature_sources;
use function Voxgig\Station\fill;
use function Voxgig\Station\instance_options;
use function Voxgig\Station\instance_ref;
use function Voxgig\Station\known_code;
use function Voxgig\Station\merge_features;
use function Voxgig\Station\normalize_config;
use function Voxgig\Station\normalize_descriptor;
use function Voxgig\Station\number_text;
use function Voxgig\Station\parse_config;
use function Voxgig\Station\placeholder_for;
use function Voxgig\Station\provide;
use function Voxgig\Station\provided;
use function Voxgig\Station\reset_factories;
use function Voxgig\Station\resolve_order;
use function Voxgig\Station\resolve_profile;
use function Voxgig\Station\secretname_of;
use function Voxgig\Station\sekreto_ask;
use function Voxgig\Station\sekreto_load;
use function Voxgig\Station\select_profile;
use function Voxgig\Station\substitute;
use function Voxgig\Station\validate_config;

require_once __DIR__ . '/../src/Station.php';

/** Find the shared spec directory by walking up from this file. */
function specfile(string $name): string
{
    $dir = __DIR__;
    for ($i = 0; $i < 8; $i++) {
        $cand = $dir . '/spec/' . $name;
        if (file_exists($cand)) {
            return $cand;
        }
        $dir = dirname($dir);
    }
    throw new \RuntimeException('station: spec not found: ' . $name);
}

/** omni is a sibling checkout, not a published package (yet). */
function omnihome(): string
{
    $cands = [
        getenv('OMNI_HOME') ?: null,
        __DIR__ . '/../../../omni',
        __DIR__ . '/../../../../omni',
        '/workspace/omni',
        '/home/user/omni',
    ];

    foreach ($cands as $cand) {
        if (null !== $cand && file_exists($cand . '/spec/fib.json')) {
            return $cand;
        }
    }

    throw new \RuntimeException('station: voxgig/omni not found - set OMNI_HOME');
}

require_once omnihome() . '/php/src/Runner.php';

$only = $argv[1] ?? null;
$pass = 0;
$fail = 0;

/** Run one named test case, reporting pass or fail. */
function testcase(string $name, callable $body): void
{
    global $only, $pass, $fail;

    if (null !== $only && $name !== $only) {
        return;
    }

    Station::reset();
    reset_factories();
    putenv('GNARLY_PETS_APIKEY');
    putenv('VOXGIG_STATION_PROFILE');

    try {
        $body();
        $pass++;
        echo "ok   - $name\n";
    } catch (\Throwable $err) {
        $fail++;
        echo "FAIL - $name\n" . $err->getMessage() . "\n";
    } finally {
        Station::reset();
        reset_factories();
        putenv('GNARLY_PETS_APIKEY');
        putenv('VOXGIG_STATION_PROFILE');
    }
}

// --- tiny assertion helpers ---

function eq(mixed $want, mixed $got, string $msg = ''): void
{
    if ($want !== $got) {
        throw new \RuntimeException('eq failed' . ('' === $msg ? '' : ' (' . $msg . ')') .
            ': want=' . var_export($want, true) . ' got=' . var_export($got, true));
    }
}

function ok(mixed $cond, string $msg = ''): void
{
    if (true !== (bool) $cond) {
        throw new \RuntimeException('ok failed' . ('' === $msg ? '' : ': ' . $msg));
    }
}

function raises(callable $body, string $code): StationError
{
    try {
        $body();
    } catch (StationError $e) {
        eq($code, $e->code(), 'error code');
        return $e;
    }
    throw new \RuntimeException('expected StationError ' . $code . ', none thrown');
}

/** Spec nulls arrive as omni's NULLMARK sentinel; restore them. */
function denull(mixed $val): mixed
{
    if (Runner::NULLMARK === $val) {
        return null;
    }
    if (is_array($val)) {
        $out = [];
        foreach ($val as $k => $v) {
            $out[$k] = denull($v);
        }
        return $out;
    }
    return $val;
}

// =====================================================================
// Conformance: spec/station.json through voxgig/omni (station.md 13)
// =====================================================================

// The secretname round-trip checks against sekreto's own envkey().
\Voxgig\Station\sekreto_load();

$R = (Runner::makeRunner(specfile('station.json')))('station');
$spec = $R['spec'];
$runset = $R['runset'];

/**
 * One instance of a fake SDK, solo: one request through its transport, or
 * one operation through its hooks. The events of that kind, less clock and
 * corr.
 */
function events_of(array $vin): array
{
    $station = new Station(['config' => null]);
    $config = ['main' => ['name' => $vin['plugin'], 'slug' => $vin['plugin'], 'version' => '1.0.0'],
        'feature' => [], 'options' => [], 'entity' => []];
    $b = bind($station,
        fn($_c, $_u, $_d) => [['status' => 200, 'headers' => ['content-length' => '0']], null],
        ['config' => $config]);
    $b['client']->mode = 'test';

    $kind = isset($vin['http']) ? 'http' : 'op';
    if ('http' === $kind) {
        ($b['utility']->fetcher)($b['ctx'], $vin['http']['url'],
            ['method' => $vin['http']['method'], 'headers' => []]);
    } else {
        $b['ctx']->op = new FakeOp($vin['op']['entity'], $vin['op']['name']);
        foreach ($vin['op']['stages'] as $stage) {
            [$hook, $outcome] = array_pad(explode(':', $stage, 2), 2, null);
            if (null !== $outcome) {
                $b['ctx']->result = new FakeResult('ok' === $outcome);
            }
            $b['feature']->$hook($b['ctx']);
        }
    }

    $keys = 'http' === $kind ? ['method', 'host', 'path', 'status'] : ['entity', 'op', 'outcome'];
    $shown = [];
    foreach ($station->events() as $e) {
        if ($kind === $e['kind']) {
            $shown[] = ['kind' => $kind, 'plugin' => $e['plugin'], 'api' => $e['api'],
                $kind => array_intersect_key($e[$kind], array_flip($keys))];
        }
    }
    $station->close();
    return $shown;
}

/**
 * One request through a fake SDK's transport, its credentials hoisted by
 * position: what the inner transport is handed, and what the SDK's own
 * fetchdef and options hold after the request.
 *
 * @param array<string, mixed> $vin
 * @return array<string, mixed>
 */
function inject_of(array $vin): array
{
    $station = new Station(['config' => null]);
    $config = array_merge($vin['config'], [
        'main' => ['name' => $vin['plugin'], 'slug' => $vin['plugin'], 'version' => '1.0.0'],
        'feature' => [], 'entity' => []]);
    foreach ($vin['held'] as $i => $value) {
        $station->_hoist($vin['plugin'], $value, $i);
    }
    $sent = null;
    $b = bind($station, function ($_c, $url, $def) use (&$sent) {
        $sent = ['url' => $url, 'defurl' => $def['url'] ?? null, 'headers' => $def['headers'] ?? null];
        return [['status' => 200, 'headers' => ['content-length' => '0']], null];
    }, ['config' => $config, 'options' => $vin['options']]);
    $b['client']->mode = $vin['mode'];

    $fetchdef = $vin['fetchdef'];
    ($b['utility']->fetcher)($b['ctx'], $vin['url'], $fetchdef);
    $station->close();
    return ['sent' => $sent, 'kept' => ['headers' => $fetchdef['headers'],
        'options' => $b['ctx']->options, 'url' => $fetchdef['url']]];
}

/**
 * A text through the scrub, the held values hoisted; or one request through
 * a fake SDK's transport, its credential hoisted before it binds, that
 * fails quoting the URLs it was handed, and a header where one is named, or
 * answers: the error the SDK sees, the http and error events, and whether
 * every event reads clean.
 *
 * @param array<string, mixed> $vin
 * @return mixed
 */
function scrub_of(array $vin): mixed
{
    $station = new Station(['config' => null]);
    if (array_key_exists('text', $vin)) {
        foreach ($vin['held'] as $i => $value) {
            $station->_hoist('held' . $i, $value);
        }
        $out = $station->redact($vin['text']);
        $station->close();
        return $out;
    }
    $answer = $vin['answer'];
    $config = array_merge(['feature' => [], 'options' => ['server' => [], 'auth' => ['prefix' => 'Bearer']]],
        $vin['config'] ?? [],
        ['main' => ['name' => $vin['plugin'], 'slug' => $vin['plugin'], 'version' => '1.0.0'],
            'entity' => []]);
    $bound = ['config' => $config, 'hoist' => $vin['apikey'] ?? null];
    if (array_key_exists('options', $vin)) {
        $bound['options'] = $vin['options'];
    }
    $b = bind($station, function ($_c, $url, $def) use ($answer) {
        if (!empty($answer['fail'])) {
            $quote = $answer['quote'] ?? null;
            $quoted = null === $quote ? '' : ' ' . $quote . ': ' . $def['headers'][$quote];
            return [null, new \RuntimeException('failed: GET ' . $url . ' (' . ($def['url'] ?? '') . ')'
                . $quoted)];
        }
        return [['status' => $answer['status'], 'body' => $answer['body'],
            'headers' => ['content-length' => (string) strlen($answer['body'])]], null];
    }, $bound);
    $b['client']->mode = 'live';

    $err = null;
    try {
        [$_res, $failure] = ($b['utility']->fetcher)($b['ctx'], $vin['url'], $vin['fetchdef']);
        if (null !== $failure) {
            $err = $failure instanceof \Throwable ? $failure->getMessage() : (string) $failure;
        }
    } catch (\Throwable $e) {
        $err = $e->getMessage();
    }
    $every = json_encode($station->events(), JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
    $events = [];
    foreach ($station->events() as $e) {
        if ('http' === $e['kind']) {
            $events[] = ['kind' => 'http', 'status' => $e['http']['status']];
        } elseif ('error' === $e['kind']) {
            $events[] = ['kind' => 'error', 'message' => $e['err']['message']];
        }
    }
    $out = ['events' => $events, 'clean' => $every === $station->redact($every)];
    if (null !== $err) {
        $out['err'] = $err;
    }
    $station->close();
    return $out;
}

/**
 * One request through a fake SDK's transport with no proxy anywhere, the
 * instance's block in the station's profile, as the operation `op` where it
 * is given: how many requests reached the wire, the error the SDK gets back,
 * and the http and error events.
 *
 * @param array<string, mixed> $vin
 * @return array<string, mixed>
 */
function solo_of(array $vin): array
{
    $station = new Station(['proxy' => $vin['proxy'], 'config' => ['station' => 1,
        'profiles' => ['default' => ['sdk' => [$vin['plugin'] => $vin['block'] ?? (object) []]]]]]);
    $options = ['server' => []];
    if (!empty($vin['auth'])) {
        $options['auth'] = ['prefix' => 'Bearer'];
    }
    $config = ['main' => ['name' => $vin['plugin'], 'slug' => $vin['plugin'], 'version' => '1.0.0'],
        'feature' => [], 'options' => $options, 'entity' => []];
    $sent = 0;
    $b = bind($station, function ($_c, $_url, $_def) use (&$sent) {
        $sent++;
        return [['status' => 200], null];
    }, ['config' => $config]);
    $b['client']->mode = $vin['mode'];
    $b['ctx']->op = null === ($vin['op'] ?? null) ? null : (object) $vin['op'];

    $err = null;
    try {
        [$_res, $failure] = ($b['utility']->fetcher)($b['ctx'], $vin['url'],
            ['method' => 'GET', 'headers' => []]);
        if (null !== $failure) {
            $err = $failure instanceof \Throwable ? $failure->getMessage() : (string) $failure;
        }
    } catch (\Throwable $e) {
        $err = $e->getMessage();
    }
    $events = [];
    foreach ($station->events() as $e) {
        if ('http' === $e['kind']) {
            $events[] = ['kind' => 'http', 'status' => $e['http']['status']];
        } elseif ('error' === $e['kind']) {
            $events[] = ['kind' => 'error', 'code' => $e['err']['code'],
                'message' => $e['err']['message']];
        }
    }
    $out = ['sent' => $sent, 'events' => $events];
    if (null !== $err) {
        $out['err'] = $err;
    }
    $station->close();
    return $out;
}

/**
 * A fake SDK whose features init in the order given, each wrapping the
 * transport the one before it left, then each request as one operation:
 * what reached the wire, and the http and op events station saw.
 *
 * @param array<string, mixed> $vin
 * @return array<string, mixed>
 */
function order_of(array $vin): array
{
    $station = new Station(['config' => null]);
    $config = ['main' => ['name' => $vin['plugin'], 'slug' => $vin['plugin'], 'version' => '1.0.0'],
        'feature' => [], 'options' => [], 'entity' => []];
    $statuses = $vin['statuses'];
    $sent = 0;
    $answer = fn($status) => [['status' => $status, 'headers' => ['content-length' => '0']], null];
    $wrap = function (string $name, callable $inner) use ($answer): callable {
        if ('test' === $name) {
            return fn($_c, $_u, $_d) => $answer(200);
        }
        if ('retry' === $name) {
            return function ($c, $u, $d) use ($inner) {
                [$res, $err] = $inner($c, $u, $d);
                for ($i = 0; $i < 2 && null === $err && 503 === $res['status']; $i++) {
                    [$res, $err] = $inner($c, $u, $d);
                }
                return [$res, $err];
            };
        }
        $memo = [];
        return function ($c, $u, $d) use ($inner, &$memo) {
            if (!array_key_exists($u, $memo)) {
                $memo[$u] = $inner($c, $u, $d);
            }
            return $memo[$u];
        };
    };

    $names = $vin['features'];
    $at = array_search('station', $names, true);
    $fetcher = function ($_c, $_u, $_d) use ($statuses, &$sent, $answer) {
        return $answer($statuses[$sent++] ?? 200);
    };
    foreach (array_slice($names, 0, $at) as $name) {
        $fetcher = $wrap($name, $fetcher);
    }
    try {
        $b = bind($station, $fetcher, ['config' => $config,
            'pre_features' => array_map(fn($n) => new FakeFeature($n), array_slice($names, 0, $at)),
            'post_features' => array_map(fn($n) => new FakeFeature($n), array_slice($names, $at + 1))]);
    } catch (\Throwable $err) {
        $station->close();
        throw $err;
    }
    $b['client']->mode = in_array('test', $names, true) ? 'test' : 'live';
    foreach (array_slice($names, $at + 1) as $name) {
        $b['utility']->fetcher = $wrap($name, $b['utility']->fetcher);
    }

    for ($i = 0; $i < $vin['requests']; $i++) {
        $b['ctx']->op = new FakeOp('note', 'list');
        $b['ctx']->result = null;
        $b['feature']->PrePoint($b['ctx']);
        [$res] = ($b['utility']->fetcher)($b['ctx'], 'https://api.example.com/v1/notes',
            ['method' => 'GET', 'headers' => []]);
        $b['ctx']->result = new FakeResult($res['status'] < 400);
        $b['feature']->PreDone($b['ctx']);
    }

    $events = [];
    foreach ($station->events() as $e) {
        if ('http' === $e['kind']) {
            $events[] = ['kind' => 'http', 'status' => $e['http']['status']];
        } elseif ('op' === $e['kind']) {
            $events[] = ['kind' => 'op', 'outcome' => $e['op']['outcome']];
        }
    }
    $station->close();
    return ['sent' => $sent, 'events' => $events];
}

/**
 * ONE DRIVER PER SECTION THIS PORT RUNS, keyed by the corpus section
 * name - the tests below are REGISTERED FROM THIS TABLE, so a section
 * listed here cannot silently not run, and `sections-covered` closes the
 * other direction.
 *
 * @var array<string, callable>
 */
$DRIVERS = [
    'secretname' => function ($vin) {
        $secretname = secretname_of($vin['slug'], $vin['index'] ?? 0,
            denull($vin['secret'] ?? null), denull($vin['option'] ?? null));
        return [
            'envtoken' => envtoken($vin['slug']),
            'secretname' => $secretname,
            'envkey' => \Voxgig\Sekreto\Name::envkey($secretname),
        ];
    },

    'placeholder' => fn($slug) => placeholder_for($slug),

    'substitute' => fn($vin) => substitute($vin['url'], $vin['headers'] ?? null,
        $vin['placeholder'], $vin['value']),

    'construct' => fn($vin) => construct(denull($vin), placeholder_for($vin['plugin'])),

    'fill' => fn($vin) => fill(denull($vin['place']), $vin['placeholder'], $vin['url'],
        $vin['defurl'] ?? null, denull($vin['headers'] ?? null)),

    'allow' => fn($vin) => allow_check(denull($vin['allow'] ?? null), $vin['op'] ?? null,
        $vin['method'] ?? null),

    'descriptor' => fn($vin) => normalize_descriptor(denull($vin['config']),
        denull($vin['feature'] ?? null))['descriptor'],

    'descriptorwarnings' => fn($vin) => count(normalize_descriptor(
        denull($vin['config']), denull($vin['feature'] ?? null))['warnings']),

    'canonical' => fn($vin) => canonical_serialize(denull($vin)),

    // Normalize, then validate (design 4.2). The entry is a RAW config
    // in, and either the normalized output or the expected error out -
    // the two steps are one pipeline and a port that splits them is free
    // to validate the wrong form.
    'config' => fn($vin) => validate_config(normalize_config(
        is_string($vin) ? parse_config($vin) : denull($vin))),

    // The 3.3 merge, and the whole of this port's profile contract. A
    // `ref` asks for the options that named instance is constructed with.
    'instance' => function ($vin) {
        $profile = resolve_profile(denull($vin['config']), $vin['profile']);
        if (null === ($vin['ref'] ?? null)) {
            return $profile;
        }
        return instance_options(block_of($profile, $vin['ref']),
            denull($vin['opts'] ?? null));
    },

    // Design 8's pure half (10.1): the three-level merge with its depth
    // boundary, the 8.4 order resolution, and the 8.5 option checker. ONE
    // driver, THREE entry shapes - `check` selects the checker, `merged`
    // the resolver, anything else the merge - because a port that guessed
    // from looser cues would run the wrong subject on a mistyped entry.
    'feature' => function ($vin) {
        if (null !== ($vin['check'] ?? null)) {
            $keys = ['code' => 1, 'feature' => 1, 'key' => 1]
                + (($vin['message'] ?? false) ? ['message' => 1] : []);
            return array_map(
                fn($f) => array_intersect_key($f, $keys),
                check_features(denull($vin['check']),
                    ['features' => denull($vin['features'])]));
        }
        if (null !== ($vin['merged'] ?? null)) {
            $ordered = resolve_order(denull($vin['merged']));
            check_pin($ordered);
            return array_map(fn($o) => $o['name'], $ordered);
        }
        return merge_features(feature_sources(
            denull($vin['base'] ?? null), denull($vin['overlay'] ?? null),
            $vin['api'] ?? null, $vin['ref'] ?? null));
    },

    // Design 6.1's `as` rule: pure over (api, opts), so it is
    // corpus-shaped rather than driver-shaped even though it decides a
    // registry key.
    'instanceref' => fn($vin) => instance_ref($vin['api'],
        denull($vin['opts'] ?? null)),

    'errors' => fn($code) => known_code($code),

    'event' => fn($vin) => events_of(denull($vin)),

    'inject' => fn($vin) => inject_of(denull($vin)),

    'order' => fn($vin) => order_of(denull($vin)),
    'scrub' => fn($vin) => scrub_of(denull($vin)),
    'solo' => fn($vin) => solo_of(denull($vin)),
];

$NO_WIRE = 'no wire client yet: W5.8 attaches tier A after go and python';

/**
 * The sections this port deliberately does NOT run, with the reason - an
 * entry here is a DECISION, not an omission.
 *
 * @var array<string, string>
 */
$PENDING = [
    'degrade' => $NO_WIRE,
    'envelope' => $NO_WIRE,
    'redact' => $NO_WIRE,
];

/**
 * Section completeness: the sections RUN plus the explicit PENDING list
 * must exactly cover what spec/station.json carries. A section added to
 * the corpus and not picked up here fails loudly instead of silently not
 * running; a section removed or renamed while this port still lists it
 * fails too, so a stale driver or a stale pin is caught rather than
 * rotting.
 *
 * Reads the corpus file DIRECTLY as raw JSON - not through the omni
 * runner, which resolves and normalizes a named section and would hide
 * one it never resolved.
 */
testcase('sections-covered', function () use ($DRIVERS, $PENDING) {
    $raw = json_decode(file_get_contents(specfile('station.json')) ?: '',
        true, 512, JSON_THROW_ON_ERROR);
    $present = array_map('strval', array_keys($raw['primary']['station']));
    sort($present, SORT_STRING);
    $covered = array_map('strval',
        array_merge(array_keys($DRIVERS), array_keys($PENDING)));
    sort($covered, SORT_STRING);
    eq($present, $covered, 'corpus sections run or pinned pending');
});

// The per-section tests are REGISTERED BY ITERATING $DRIVERS, never
// written out by hand: a section in the table either has a test that
// runs or is not in the table at all, and the guard above catches that.
foreach ($DRIVERS as $section => $driver) {
    testcase($section, function () use ($spec, $runset, $section, $driver) {
        ok(null !== ($spec[$section] ?? null), 'corpus section missing: ' . $section);
        $runset($spec[$section], $driver);
    });
}

// =====================================================================
// Unit: a miniature generated-SDK stand-in (station.md 3, 5.3, 6)
// =====================================================================

// The secretname corpus above already loaded sekreto (Name::envkey).

#[\AllowDynamicProperties]
class FakeUtility
{
    public mixed $fetcher = null;
}

#[\AllowDynamicProperties]
class FakeClient
{
    public string $mode = 'live';
    public array $features = [];
    public ?array $options = null;
}

class FakeOp
{
    public function __construct(public string $entity, public string $name)
    {
    }
}

class FakeResult
{
    public function __construct(public bool $ok, public mixed $err = null)
    {
    }
}

#[\AllowDynamicProperties]
class FakeCtx
{
    public array $meta = [];
    public mixed $op = null;
    public mixed $result = null;
    public mixed $entity = null;

    public function __construct(
        public mixed $client,
        public mixed $utility,
        public array $options,
        public mixed $config,
    ) {
    }
}

class FakeFeature
{
    public function __construct(public string $name)
    {
    }

    public function get_name(): string
    {
        return $this->name;
    }
}

const CONFIG = [
    'main' => ['name' => 'GnarlyPets', 'slug' => 'gnarly-pets',
        'version' => '0.0.1', 'target' => 'php'],
    'feature' => ['test' => []],
    'options' => [
        'base' => 'http://localhost:8903',
        'auth' => ['prefix' => 'Bearer'],
        'entity' => ['pet' => []],
    ],
    'entity' => [],
];

const PLACEHOLDER = '[station:gnarly-pets]';

/**
 * Build a bound miniature client: station feature first (bare SDK), a
 * stub inner transport, and the station wrap installed by
 * feature_binding.
 *
 * @return array{client: FakeClient, utility: FakeUtility, ctx: FakeCtx, feature: object, options: array<string,mixed>}
 */
function bind(Station $station, callable $inner, array $opts = []): array
{
    $client = new FakeClient();
    $utility = new FakeUtility();
    $utility->fetcher = $inner;

    $options = $opts['options'] ?? [
        'apikey' => $opts['apikey'] ?? '',
        'base' => 'http://localhost:8903',
        'feature' => ['station' => ['active' => true]],
    ];
    $client->options = $options;
    $config = $opts['config'] ?? CONFIG;
    if (null !== ($opts['hoist'] ?? null)) {
        $station->_hoist((string) $config['main']['slug'], $opts['hoist']);
    }

    $ctx = new FakeCtx($client, $utility, $options, $config);

    $feature = adapter_feature($station, $opts['calleropts'] ?? []);
    foreach ($opts['pre_features'] ?? [] as $f) {
        $client->features[] = $f;
    }
    $client->features[] = $feature;
    foreach ($opts['post_features'] ?? [] as $f) {
        $client->features[] = $f;
    }

    $fopts = array_merge($options['feature']['station'] ?? ['active' => true],
        $opts['fopts'] ?? [], ['station' => $station, 'calleropts' => $opts['calleropts'] ?? []]);
    $feature->init($ctx, $fopts);

    return ['client' => $client, 'utility' => $utility, 'ctx' => $ctx,
        'feature' => $feature, 'options' => $options];
}

/** @return list<string> the station warnings, less the solo-mode notice */
function credential_warns(Station $st): array
{
    return array_values(array_map(fn($e) => $e['meta']['warn'], array_filter($st->events(),
        fn($e) => 'station' === $e['kind'] && !str_starts_with($e['meta']['warn'], 'proxy '))));
}

/** @return array<string, mixed> */
function okres(int $status = 200, array $headers = []): array
{
    return ['status' => $status, 'statusText' => 'OK', 'headers' => $headers,
        'json' => fn() => null, 'body' => ''];
}

// --- ambient instance (station.md 10.2) ---

testcase('open_is_idempotent_and_conflicts_error', function () {
    $a = Station::open(['config' => null]);
    $b = Station::open(['config' => null]);
    ok($a === $b, 'same ambient instance');
    raises(fn() => Station::open(['config' => null, 'profile' => 'prod']),
        'station_open_conflict');
    ok($a === Station::current());
    Station::reset();
    eq(null, Station::current());
});

testcase('close_resets_ambient_and_warns_of_a_declared_instance_never_built', function () {
    $st = Station::open(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => ['typo-slug' => ['base' => 'http://x']]]],
    ]]);
    $st->close();
    $warns = array_values(array_filter($st->events(), fn($e) =>
        'station' === $e['kind'] &&
        str_contains((string) ($e['meta']['warn'] ?? ''), 'typo-slug')));
    eq(['declared instance "typo-slug" was never built'],
        array_map(fn($e) => $e['meta']['warn'], $warns));
    eq(null, Station::current());
});

// --- binding (station.md 3) ---

testcase('binding_registers_and_writes_nothing_into_options', function () {
    putenv('GNARLY_PETS_APIKEY=k-123');
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);

    eq($b['options'], $b['client']->options);
    eq($b['options'], $b['ctx']->options);
    eq(1, count($st->plugins()));
    eq('gnarly-pets', $st->plugins()[0]['slug']);
    eq('R1', $st->plugins()[0]['rung']);
    $construct = array_values(array_filter($st->events(),
        fn($e) => 'construct' === $e['kind']));
    eq(1, count($construct));
    eq('php', $st->descriptor_of('gnarly-pets')['target']);
});

testcase('binding_holds_a_credential_the_sdk_places_itself', function () {
    $st = new Station(['config' => null]);
    $seen = null;
    $b = bind($st, function ($_c, $_u, $d) use (&$seen) {
        $seen = $d['headers']['authorization'];
        return [okres(), null];
    }, ['apikey' => 'resident-1']);

    eq('resident-1', $b['client']->options['apikey']);
    $warns = credential_warns($st);
    eq(['the SDK\'s options [apikey] hold a credential station did not put there, which ' .
        'the SDK places itself and station holds only to scrub; construct the SDK through ' .
        'station to have it hold the credential'], $warns);

    // The SDK's own credential goes out as it placed it, resolving nothing.
    [$res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => ['authorization' => 'Bearer resident-1']]);
    eq(null, $err);
    eq(200, $res['status']);
    eq('Bearer resident-1', $seen);
    // ...and the scrub covers it, whatever its length (no 4-char floor).
    eq('[redacted]', $st->redact('resident-1'));
});

testcase('second_bind_of_same_client_is_inert', function () {
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);

    // Same client, second arrival (generated feature + carried adapter):
    // must no-op, not raise, and not double-wrap.
    $second = adapter_feature($st, []);
    $b['client']->features[] = $second;
    $fopts = array_merge($b['options']['feature']['station'],
        ['station' => $st, 'calleropts' => []]);
    $second->init($b['ctx'], $fopts);

    eq(1, count($st->plugins()));
    ok($b['utility']->fetcher instanceof TransportWrap, 'single wrap marker');
});

testcase('binding_a_second_client_of_same_slug_errors', function () {
    $st = new Station(['config' => null]);
    bind($st, fn($_c, $_u, $_d) => [okres(), null]);
    raises(fn() => bind($st, fn($_c, $_u, $_d) => [okres(), null]),
        'station_bound_twice');
});

testcase('profile_base_applied_unless_caller_base_wins', function () {
    $config = [
        'station' => 1,
        'profiles' => ['default' => [
            'sdk' => ['gnarly-pets' => ['base' => 'http://profile:9']],
        ]],
    ];
    $st = new Station(['config' => $config]);
    eq('http://profile:9', $st->options('gnarly-pets', [])['base']);
    eq('http://caller:7', $st->options('gnarly-pets', ['base' => 'http://caller:7'])['base']);

    // Binding writes nothing: the base reaches an SDK only by construction.
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null], ['calleropts' => []]);
    eq('http://localhost:8903', $b['client']->options['base']);
});

// --- the transport middleware (station.md 3.3, 5.3) ---

testcase('inject_copy_on_inject', function () {
    putenv('GNARLY_PETS_APIKEY=wire-key-9');
    $st = new Station(['config' => null]);
    $seen = null;
    $b = bind($st, function ($_c, $_u, $d) use (&$seen) {
        $seen = $d;
        return [okres(200, ['content-length' => '12']), null];
    });

    $fetchdef = ['method' => 'GET',
        'headers' => ['authorization' => 'Bearer ' . PLACEHOLDER]];
    $b['feature']->PrePoint($b['ctx']);
    [$res, $err] = ($b['utility']->fetcher)($b['ctx'],
        'http://localhost:8903/api/pet', $fetchdef);

    eq(null, $err);
    eq(200, $res['status']);
    // The wire got the real value...
    eq('Bearer wire-key-9', $seen['headers']['authorization']);
    // ...and the caller-visible fetchdef still holds the placeholder
    // (copy-on-inject: ctrl.explain / ctx.spec share that array's value).
    eq('Bearer ' . PLACEHOLDER, $fetchdef['headers']['authorization']);

    // The http event is wire truth, correlated with the op.
    $b['ctx']->op = new FakeOp('pet', 'list');
    $b['ctx']->result = new FakeResult(true);
    $b['feature']->PreDone($b['ctx']);

    $http = array_values(array_filter($st->events(), fn($e) => 'http' === $e['kind']));
    $op = array_values(array_filter($st->events(), fn($e) => 'op' === $e['kind']));
    eq(1, count($http));
    eq(1, count($op));
    eq($http[0]['corr'], $op[0]['corr']);
    ok(null !== $http[0]['corr']);
    eq(200, $http[0]['http']['status']);
    eq(12, $http[0]['http']['bytes']);
    eq('localhost:8903', $http[0]['http']['host']);
    eq('/api/pet', $http[0]['http']['path']);
    eq('pet', $op[0]['op']['entity']);
    eq('list', $op[0]['op']['op']);
    eq('ok', $op[0]['op']['outcome']);
    // No credential anywhere in the event stream.
    ok(!str_contains(json_encode($st->events()) ?: '', 'wire-key-9'));
});

testcase('no_injection_into_mock_transports', function () {
    putenv('GNARLY_PETS_APIKEY=never-on-mock');
    $st = new Station(['config' => null]);
    $seen = null;
    $b = bind($st, function ($_c, $_u, $d) use (&$seen) {
        $seen = $d['headers']['authorization'];
        return [okres(), null];
    });

    $b['client']->mode = 'test';
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => ['authorization' => 'Bearer ' . PLACEHOLDER]]);
    eq(null, $err);
    // Placeholder rides through untouched; the http event still records
    // the mock attempt.
    eq('Bearer ' . PLACEHOLDER, $seen);
    eq(1, count(array_filter($st->events(), fn($e) => 'http' === $e['kind'])));
});

testcase('http_event_userinfo_runs_to_the_last_at', function () {
    $cases = [
        ['https://u:p@ss@h/x', 'h', '/x'],
    ];
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);
    $b['client']->mode = 'test';
    foreach ($cases as [$url]) {
        ($b['utility']->fetcher)($b['ctx'], $url, ['method' => 'GET', 'headers' => []]);
    }
    $http = array_values(array_filter($st->events(), fn($e) => 'http' === $e['kind']));
    eq(array_map(fn($c) => [$c[1], $c[2]], $cases),
        array_map(fn($e) => [$e['http']['host'], $e['http']['path']], $http));
});

testcase('status_0_is_a_transport_failure', function () {
    putenv('GNARLY_PETS_APIKEY=status-zero-key');
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $_d) => [
        ['status' => 0, 'statusText' => 'stream failure: boom',
            'headers' => [], 'json' => fn() => null, 'body' => ''],
        null,
    ]);

    [$res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    eq(null, $err);
    eq(0, $res['status']);

    $http = array_values(array_filter($st->events(), fn($e) => 'http' === $e['kind']));
    $errs = array_values(array_filter($st->events(), fn($e) => 'error' === $e['kind']));
    eq(1, count($http));
    eq(0, $http[0]['http']['status']);
    eq(1, count($errs));
    ok(str_contains($errs[0]['err']['message'], 'stream failure'));
});

testcase('hosts_policy_denies_off_list_egress', function () {
    putenv('GNARLY_PETS_APIKEY=k');
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => [
            'gnarly-pets' => ['policy' => ['hosts' => ['api.other.example']]],
        ]]],
    ]]);
    $called = false;
    $b = bind($st, function ($_c, $_u, $_d) use (&$called) {
        $called = true;
        return [okres(), null];
    });

    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    ok(!$called, 'inner transport never called');
    eq('station_host_allow', $err->code());
    $errs = array_values(array_filter($st->events(), fn($e) => 'error' === $e['kind']));
    eq('station_host_allow', $errs[0]['err']['code']);
});

/** @return array{0: Station, 1: mixed, 2: bool} */
function mode_request(array $policy, string $mode = 'live'): array
{
    putenv('GNARLY_PETS_APIKEY=k');
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => ['gnarly-pets' => ['policy' => $policy]]]],
    ]]);
    $called = false;
    $b = bind($st, function ($_c, $_u, $_d) use (&$called) {
        $called = true;
        return [okres(), null];
    });
    $b['client']->mode = $mode;
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    return [$st, $err, $called];
}

testcase('policy_mode_block_refuses_with_its_own_code', function () {
    [$st, $err, $called] = mode_request(['mode' => 'block']);
    ok(!$called, 'inner transport never called');
    eq('station_blocked', $err?->code());
    ok(str_contains($err->getMessage(), 'mode "block"'), $err->getMessage());
    $errs = array_values(array_filter($st->events(), fn($e) => 'error' === $e['kind']));
    eq(['station_blocked'], array_map(fn($e) => $e['err']['code'], $errs));
});

testcase('policy_mode_block_wins_over_hosts_that_admit_the_host', function () {
    [$_st, $err, $called] = mode_request(['mode' => 'block', 'hosts' => ['localhost']]);
    ok(!$called, 'inner transport never called');
    eq('station_blocked', $err?->code());
});

testcase('policy_modes_that_need_a_proxy_fail_station_no_proxy', function () {
    foreach (['record', 'replay', 'mock'] as $mode) {
        [$_st, $err, $called] = mode_request(['mode' => $mode]);
        ok(!$called, $mode . ': inner transport never called');
        eq('station_no_proxy', $err?->code());
    }
});

testcase('policy_mode_live_or_absent_passes_and_only_live_is_gated', function () {
    foreach ([[['mode' => 'live'], 'live'], [['hosts' => ['localhost']], 'live'],
        [['mode' => 'block'], 'test']]
        as [$policy, $mode]) {
        [$_st, $err, $called] = mode_request($policy, $mode);
        ok(null === $err, json_encode($policy) . ' passes');
        ok($called, json_encode($policy) . ' reaches the transport');
    }
});

/** An operation's context, as a generated SDK makes one for an entity op. */
function opctx(object $client, string $entity, string $name, array $reqmatch = []): FakeCtx
{
    $ctx = new FakeCtx($client, null, [], CONFIG);
    $ctx->op = (object) ['entity' => $entity, 'name' => $name, 'input' => 'match'];
    $ctx->reqmatch = $reqmatch;
    $ctx->out = [];
    return $ctx;
}

function allow_station(array $allow): Station
{
    putenv('GNARLY_PETS_APIKEY=k');
    return new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => ['gnarly-pets' => ['policy' => ['allow' => $allow]]]]],
    ]]);
}

testcase('policy_allow_leaves_the_sdks_own_options_allow', function () {
    $st = allow_station(['op' => ['load', 'list'], 'method' => ['GET']]);
    $own = ['op' => 'create,load,list', 'method' => 'GET,POST'];
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null], ['options' => [
        'apikey' => '', 'allow' => $own, 'feature' => ['station' => ['active' => true]]]]);
    eq($own, $b['ctx']->options['allow']);
    eq($own, $b['client']->options['allow']);
});

testcase('policy_allow_refuses_an_entity_op_at_prepoint', function () {
    $st = allow_station(['op' => ['load', 'planet.list']]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);

    $refused = opctx($b['client'], 'planet', 'create');
    $b['feature']->PrePoint($refused);
    eq('station_op_allow', $refused->out['point']->code());
    eq('station_op_allow: operation "planet.create" denied by the allow.op policy of ' .
        'plugin "gnarly-pets"', $refused->out['point']->getMessage());

    foreach ([['planet', 'load'], ['planet', 'list']] as [$entity, $name]) {
        $admitted = opctx($b['client'], $entity, $name);
        $b['feature']->PrePoint($admitted);
        ok(!isset($admitted->out['point']), $entity . '.' . $name);
    }

    $acted = opctx($b['client'], 'planet', 'create', ['$action' => 'launch']);
    $b['feature']->PrePoint($acted);
    eq('station_op_allow: operation "planet.create:launch" denied by the allow.op policy of ' .
        'plugin "gnarly-pets"', $acted->out['point']->getMessage());

    eq(['station_op_allow', 'station_op_allow'], array_values(array_map(
        fn($e) => $e['err']['code'],
        array_filter($st->events(), fn($e) => 'error' === $e['kind']))));
});

testcase('policy_allow_meets_each_request_in_the_transport_in_test_mode_too', function () {
    $st = allow_station(['op' => ['planet.load', 'direct'], 'method' => ['get']]);
    $sent = 0;
    $b = bind($st, function ($_c, $_u, $_d) use (&$sent) {
        $sent++;
        return [okres(), null];
    });
    $b['client']->mode = 'test';
    $send = function (?array $op, string $method) use ($b) {
        $b['ctx']->op = null === $op ? null : (object) $op;
        return ($b['utility']->fetcher)($b['ctx'], 'https://api.x.com/v1', ['method' => $method]);
    };

    eq(200, $send(['entity' => 'planet', 'name' => 'load'], 'GET')[0]['status']);
    eq(200, $send(['entity' => '', 'name' => 'direct'], 'GET')[0]['status']);
    eq('station_op_allow', $send(['entity' => 'planet', 'name' => 'remove'], 'GET')[1]->code());
    eq('station_method_allow', $send(['entity' => '', 'name' => 'direct'], 'POST')[1]->code());
    eq('station_method_allow', $send(null, 'DELETE')[1]->code());
    eq(2, $sent);
});

testcase('policy_allow_an_api_level_allow_reaches_a_tagged_instance', function () {
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'api' => ['gnarly-pets' => ['policy' => ['allow' => ['method' => ['GET']]]]],
            'sdk' => ['gnarly-pets$eu' => []],
        ]],
    ]]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null], ['calleropts' => [],
        'fopts' => ['as' => 'eu']]);
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'https://api.x.com/v1', ['method' => 'POST']);
    eq('station_method_allow: method "POST" denied by the allow.method policy of plugin ' .
        '"gnarly-pets$eu"', $err->getMessage());
});

// An IPv6 host keeps its brackets, and neither a port nor the userinfo,
// a raw `@` in its password among it, reaches the host.
testcase('hosts_policy_compares_the_hostname_url_hostname_reads', function () {
    putenv('GNARLY_PETS_APIKEY=k');
    $cases = [
        ['[::1]', 'http://[::1]:8080/x', true],
        ['[::1]', 'http://[::2]:8080/x', false],
        ['api.test', 'https://api.test:443/x', true],
        ['api.test', 'https://evil.test:443/x', false],
        ['api.test', 'https://u:p@ss@api.test/x', true],
        ['api.test', 'https://api.test:x@evil.test/x', false],
        ['api.test', 'https://API.TEST/x', true],
        ['api.test', 'https://EVIL.TEST/x', false],
    ];
    foreach ($cases as [$host, $url, $allowed]) {
        $st = new Station(['config' => [
            'station' => 1,
            'profiles' => ['default' => ['sdk' => [
                'gnarly-pets' => ['policy' => ['hosts' => [$host]]],
            ]]],
        ]]);
        $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);
        [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], $url,
            ['method' => 'GET', 'headers' => []]);
        eq($allowed ? null : 'station_host_allow', $err?->code(), $host . ' against ' . $url);
    }
});

testcase('hosts_policy_marks_redirects_manual', function () {
    putenv('GNARLY_PETS_APIKEY=k');
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => [
            'gnarly-pets' => ['policy' => ['hosts' => ['localhost']]],
        ]]],
    ]]);
    $seen = null;
    $b = bind($st, function ($_c, $_u, $d) use (&$seen) {
        $seen = $d;
        return [okres(), null];
    });

    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    eq(null, $err);
    // A 3xx must ride back like any other response (station.md 8.2's
    // rule at the library seam): the fetcher is told not to follow.
    eq('manual', $seen['redirect'] ?? null);
});

testcase('require_proxy_fails_on_the_operation_path', function () {
    putenv('GNARLY_PETS_APIKEY=k');
    $st = new Station(['config' => null, 'proxy' => 'require']);
    // Construction succeeds (non-blocking open, station.md 2.1)...
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);
    // ...and every operation fails closed.
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    eq('station_no_proxy', $err->code());
});

testcase('missing_secret_is_no_value_on_the_op_path', function () {
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $_d) => [okres(), null]);

    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => ['authorization' => PLACEHOLDER]]);
    eq('station_secret_no_value', $err->code());
    $errs = array_values(array_filter($st->events(), fn($e) => 'error' === $e['kind']));
    eq(1, count($errs));
    eq('station_secret_no_value', $errs[0]['err']['code']);
});

// sekreto keeps every kind but its built-ins behind a plugin definition, so
// this pins that the broker passes the full set. minivault reads no file
// until a lookup, so the vault need not exist.
testcase('a_profile_naming_a_plugin_kind_opens', function () {
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['secrets' => ['providers' => [
            ['kind' => 'minivault', 'passphrase' => 'p',
                'file' => sys_get_temp_dir() . '/station-absent.skmv'],
        ]]]],
    ]]);
    eq('default', $st->status()['profile']);
});

// A generated SDK with the secrets feature carries sekreto with no
// plugins/plugins.php, and only the plugin files of the groups its model
// turned on. Loaded first, as its classmap loads it, that copy is station's.
testcase('a_profile_opens_beside_the_sekreto_an_sdk_carries', function () {
    \Voxgig\Station\sekreto_load();
    $sekreto = dirname((string) (new \ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName(), 2);
    $env = getenv();
    $env['PLUGIN_HOME'] = dirname((string) (new \ReflectionFunction('Voxgig\Plugin\make_host'))->getFileName(), 3);
    $env['PAD_APIKEY'] = 'beside-an-sdk';

    $tmp = sys_get_temp_dir() . '/station-sdk-sekreto-' . getmypid();
    $copy = $tmp . '/feature/secrets/sekreto';
    @mkdir($copy . '/src', 0777, true);
    @mkdir($copy . '/plugins', 0777, true);
    $vault = ['boru', 'hashicorp', 'httpjson', 'runcmd'];
    try {
        foreach (glob($sekreto . '/src/*.php') ?: [] as $file) {
            copy($file, $copy . '/src/' . basename($file));
        }
        foreach ($vault as $name) {
            copy($sekreto . '/plugins/' . $name . '.php', $copy . '/plugins/' . $name . '.php');
        }
        $open = function (string $kind) use ($copy, $tmp, $env): array {
            $code = 'require ' . var_export($copy . '/src/Sekreto.php', true) . ';'
                . 'require ' . var_export(__DIR__ . '/../src/Station.php', true) . ';'
                . 'try {'
                . '  $st = new \Voxgig\Station\Station(["config" => ["station" => 1, "profiles" => ["default" => ['
                . '    "secrets" => ["providers" => [["kind" => "env"],'
                . '      ["kind" => "' . $kind . '", "addr" => "http://127.0.0.1:9", "token" => "t"]]],'
                . '    "sdk" => ["pad" => ["secret" => "pad.apikey"]]]]]]);'
                . '  echo json_encode($st->warm(["pad"])), "\n";'
                . '} catch (\Voxgig\Sekreto\SekretoError $e) {'
                . '  echo $e->getMessage(), "\n";'
                . '}'
                . 'echo json_encode(array_values(preg_grep("~/sekreto/~", get_included_files())));';
            $proc = proc_open([PHP_BINARY, '-r', $code],
                [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, $tmp, $env);
            $out = (string) stream_get_contents($pipes[1]);
            $err = (string) stream_get_contents($pipes[2]);
            fclose($pipes[1]);
            fclose($pipes[2]);
            eq(0, proc_close($proc), $out . $err);
            [$said, $files] = explode("\n", $out, 2);
            return [$said, json_decode($files, true)];
        };

        [$said, $files] = $open('hashicorp');
        eq('{"warmed":["pad"],"missed":[]}', $said);
        eq([], array_values(array_filter($files,
            fn(string $f) => !str_starts_with($f, realpath($copy) . '/'))));
        $plugins = array_values(preg_grep('~/plugins/~', $files));
        sort($plugins, SORT_STRING);
        eq(array_map(fn(string $n) => realpath($copy) . '/plugins/' . $n . '.php', $vault), $plugins);

        [$said] = $open('doppler');
        ok(1 === preg_match('~^sekreto: unknown provider kind: doppler \(available: ([^)]*)\)~', $said, $m), $said);
        $kinds = explode(', ', $m[1]);
        sort($kinds, SORT_STRING);
        eq(['boru', 'dotenv', 'env', 'file', 'hashicorp', 'memory'], $kinds);
    } finally {
        array_map('unlink', array_merge(glob($copy . '/src/*') ?: [], glob($copy . '/plugins/*') ?: []));
        foreach ([$copy . '/src', $copy . '/plugins', $copy, $tmp . '/feature/secrets', $tmp . '/feature', $tmp] as $dir) {
            @rmdir($dir);
        }
    }
});

testcase('secret_option_overrides_the_default_name', function () {
    putenv('CUSTOM_TOKEN=custom-9');
    try {
        $st = new Station(['config' => null]);
        $client = new FakeClient();
        $utility = new FakeUtility();
        $seen = null;
        $utility->fetcher = function ($_c, $_u, $d) use (&$seen) {
            $seen = $d['headers']['authorization'];
            return [okres(), null];
        };
        $options = ['apikey' => '', 'base' => 'http://localhost:8903',
            'feature' => ['station' => ['active' => true, 'secret' => 'custom.token']]];
        $client->options = $options;
        $ctx = new FakeCtx($client, $utility, $options, CONFIG);
        $feature = adapter_feature($st, []);
        $client->features[] = $feature;
        $feature->init($ctx, array_merge($options['feature']['station'],
            ['station' => $st, 'calleropts' => []]));

        [$_res, $err] = ($utility->fetcher)($ctx, 'http://localhost:8903/x',
            ['method' => 'GET', 'headers' => ['authorization' => PLACEHOLDER]]);
        eq(null, $err);
        eq('custom-9', $seen);
    } finally {
        putenv('CUSTOM_TOKEN');
    }
});

// A credential an `in: query` security scheme places in the URL.
const QUERY_URL = 'http://localhost:8903/api/pet?fields=id%2Cname&token=%5Bstation%3Agnarly-pets%5D';
const WIRE_URL = 'http://localhost:8903/api/pet?fields=id%2Cname&token=tok%21en%201';

testcase('a_query_placed_credential_reaches_the_wire_and_nothing_else', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    $st = new Station(['config' => null]);
    $seen = [];
    $b = bind($st, function ($_c, $u, $d) use (&$seen) {
        $seen[] = [$u, $d];
        return [okres(), null];
    });

    $fetchdef = ['url' => QUERY_URL, 'method' => 'GET', 'headers' => []];
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], QUERY_URL, $fetchdef);

    eq(null, $err);
    eq(1, count($seen));
    eq(WIRE_URL, $seen[0][0]);
    eq(WIRE_URL, $seen[0][1]['url']);
    eq(QUERY_URL, $fetchdef['url'], 'the SDK fetchdef keeps the placeholder');
    $events = json_encode($st->events()) ?: '';
    ok(!str_contains($events, 'tok%21en%201'), 'no encoded value in events');
    ok(!str_contains($events, 'tok!en 1'), 'no value in events');
});

testcase('a_returned_transport_error_quoting_the_url_is_scrubbed', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $u, $_d) => [null, 'failed: GET ' . $u]);

    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], QUERY_URL,
        ['method' => 'GET', 'headers' => []]);
    ok(!str_contains($err, 'tok%21en%201'), $err);
    ok(str_contains($err, '[redacted]'), $err);
    ok(!str_contains(json_encode($st->events()) ?: '', 'tok%21en%201'));
});

testcase('a_thrown_transport_error_quoting_the_url_is_scrubbed', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    $st = new Station(['config' => null]);
    $b = bind($st, function ($_c, $u, $_d) {
        throw new \RuntimeException('failed: GET ' . $u);
    });

    $thrown = null;
    try {
        ($b['utility']->fetcher)($b['ctx'], QUERY_URL, ['method' => 'GET', 'headers' => []]);
    } catch (\RuntimeException $e) {
        $thrown = $e;
    }
    ok(null !== $thrown, 'the transport error surfaces');
    ok(!str_contains($thrown->getMessage(), 'tok%21en%201'), $thrown->getMessage());
    ok(str_contains($thrown->getMessage(), '[redacted]'), $thrown->getMessage());
});

testcase('an_error_quoting_only_the_fetchdef_url_is_scrubbed', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    $url = 'http://localhost:8903/api/pet';
    $fetchdef = ['url' => QUERY_URL, 'method' => 'GET', 'headers' => []];

    $st = new Station(['config' => null]);
    $b = bind($st, fn($_c, $_u, $d) => [null, 'failed: GET ' . $d['url']]);
    [$_res, $err] = ($b['utility']->fetcher)($b['ctx'], $url, $fetchdef);
    ok(!str_contains($err, 'tok%21en%201'), $err);
    ok(str_contains($err, '[redacted]'), $err);

    $st = new Station(['config' => null]);
    $b = bind($st, function ($_c, $_u, $d) {
        throw new \RuntimeException('failed: GET ' . $d['url']);
    });
    $thrown = null;
    try {
        ($b['utility']->fetcher)($b['ctx'], $url, $fetchdef);
    } catch (\RuntimeException $e) {
        $thrown = $e;
    }
    ok(null !== $thrown, 'the transport error surfaces');
    ok(!str_contains($thrown->getMessage(), 'tok%21en%201'), $thrown->getMessage());
    ok(str_contains($thrown->getMessage(), '[redacted]'), $thrown->getMessage());
});

// A cause that keeps the URL in a property of its own.
class UrlCause extends \Exception
{
    public function __construct(public string $url)
    {
        parent::__construct('GET ' . $url);
    }
}

// The same, where the property cannot be rewritten.
class SealedCause extends \Exception
{
    public function __construct(public readonly string $url)
    {
        parent::__construct('refused');
    }
}

// Every string a printer reaches: the chain's text, and its trace arguments.
function chain_shows(\Throwable $err): string
{
    $shown = (string) $err;
    for ($link = $err; null !== $link; $link = $link->getPrevious()) {
        $trace = $link->getTrace();
        array_walk_recursive($trace, function ($v) use (&$shown) {
            $shown .= is_string($v) ? $v : '';
        });
        foreach (get_object_vars($link) as $v) {
            $shown .= is_string($v) ? $v : '';
        }
    }
    return $shown;
}

testcase('a_transport_error_cause_chain_is_scrubbed', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    // Captured arguments are what a development php.ini gives.
    $ignore = ini_set('zend.exception_ignore_args', '0');
    $send = function (callable $inner): \Throwable {
        $st = new Station(['config' => null]);
        $b = bind($st, $inner);
        try {
            ($b['utility']->fetcher)($b['ctx'], QUERY_URL, ['method' => 'GET', 'headers' => []]);
        } catch (\Throwable $e) {
            $shown = chain_shows($e);
            ok(!str_contains($shown, 'tok%21en%201'), $shown);
            ok(!str_contains($shown, 'tok!en 1'), $shown);
            return $e;
        }
        throw new \LogicException('no transport error');
    };
    try {
        $err = $send(function ($_c, $u, $_d) {
            throw new \RuntimeException('fetch failed', 0, new UrlCause($u));
        });
        ok($err->getPrevious() instanceof UrlCause, 'the cause is kept');
        ok(str_contains($err->getPrevious()->url, '[redacted]'), $err->getPrevious()->url);

        $err = $send(function ($_c, $u, $_d) {
            throw new \RuntimeException('fetch failed', 0, new SealedCause($u));
        });
        eq(null, $err->getPrevious(), 'a cause that cannot be scrubbed is cut off');

        $err = $send(function ($_c, $u, $_d) {
            throw new SealedCause($u);
        });
        ok(!($err instanceof SealedCause), 'an error that cannot be scrubbed is replaced');
    } finally {
        ini_set('zend.exception_ignore_args', (string) $ignore);
    }
});

testcase('a_status_0_response_after_a_placement_is_scrubbed', function () {
    putenv('GNARLY_PETS_APIKEY=tok!en 1');
    $st = new Station(['config' => null]);
    $sent = null;
    $b = bind($st, function ($_c, $u, $_d) use (&$sent) {
        $sent = ['status' => 0, 'statusText' => 'stream failure: GET ' . $u,
            'headers' => ['content-type' => 'text/plain'], 'json' => fn() => null,
            'body' => 'no answer from ' . $u,
            'err' => new \RuntimeException('failed: GET ' . $u)];
        return [$sent, null];
    });

    [$res, $err] = ($b['utility']->fetcher)($b['ctx'], QUERY_URL,
        ['method' => 'GET', 'headers' => []]);
    eq(null, $err);
    eq(0, $res['status']);
    foreach ([$res['statusText'], $res['body'], $res['err']->getMessage()] as $text) {
        ok(!str_contains($text, 'tok%21en%201'), $text);
        ok(str_contains($text, '[redacted]'), $text);
    }
    eq(['content-type' => 'text/plain'], $res['headers']);
    eq(null, ($res['json'])());

    // Nothing placed: the response comes back untouched.
    [$res, $err] = ($b['utility']->fetcher)($b['ctx'], 'http://localhost:8903/x',
        ['method' => 'GET', 'headers' => []]);
    ok($sent === $res, 'an unplaced response is returned as it came');
});

testcase('a_held_value_inside_another_held_values_encoded_form', function () {
    foreach ([['%', 'secret!'], ['secret!', '%']] as $held) {
        $broker = new SecretBroker([]);
        foreach ($held as $i => $value) {
            $broker->hoist('k' . $i, $value);
        }
        eq('token=[redacted]', $broker->scrub('token=secret%21'), implode(' ', $held));
    }
});

testcase('forms_that_overlap_in_the_text_are_redacted_as_one_span', function () {
    $broker = new SecretBroker([]);
    $broker->hoist('a', 'ab!');
    $broker->hoist('b', '!c');
    eq('x=[redacted]&y=[redacted]', $broker->scrub('x=ab%21c&y=!c'));
});

testcase('sekretos_own_redact_cannot_hide_an_encoded_form', function () {
    putenv('SCRUB_APIKEY=abcd');
    try {
        $broker = new SecretBroker([['kind' => 'env']]);
        eq('abcd', $broker->value('scrub', 'scrub.apikey'));
        $broker->hoist('other', 'abcd!x');
        eq('k=[redacted]', $broker->scrub('k=abcd%21x'));
    } finally {
        putenv('SCRUB_APIKEY');
    }
});

// --- events (station.md 6) ---

testcase('ring_overflow_drops_oldest_and_counts', function () {
    $buffer = new EventBuffer(3);
    for ($i = 0; $i < 5; $i++) {
        $buffer->emit(['t' => $i, 'kind' => 'station']);
    }
    eq([2, 3, 4], array_map(fn($e) => $e['t'], $buffer->events()));
    eq(['buffered' => 3, 'dropped' => 2], $buffer->status());
});

testcase('tap_serializes_and_unsubscribes', function () {
    $buffer = new EventBuffer();
    $seen = [];
    $unsub = $buffer->tap(function ($ev) use (&$seen) {
        $seen[] = $ev['t'];
    });
    $raising = $buffer->tap(function ($_ev) {
        throw new \RuntimeException('tap failure never fails the op');
    });
    $buffer->emit(['t' => 1, 'kind' => 'station']);
    $unsub();
    $raising();
    $buffer->emit(['t' => 2, 'kind' => 'station']);
    eq([1], $seen);
});

// --- profile selection (station.md 3.5) ---

testcase('env_profile_selected_unless_opt_wins', function () {
    putenv('VOXGIG_STATION_PROFILE=prod');
    eq('prod', select_profile(null));
    eq('stage', select_profile('stage'));
    putenv('VOXGIG_STATION_PROFILE');
    eq('default', select_profile(null));
});

// =====================================================================
// Unit: the declarative front door (station.md 4, 6, 8)
// =====================================================================

/** What a generated SDK reads from sdkgen's list form: the entries by name. */
function byname(mixed $feature): array
{
    if (!is_array($feature) || [] === $feature || !array_is_list($feature)) {
        return is_array($feature) ? $feature : [];
    }
    $out = [];
    foreach ($feature as $f) {
        $out[$f['name']] = array_diff_key($f, ['name' => true]);
    }
    return $out;
}

/**
 * A miniature GENERATED SDK, for the declarative path: its constructor
 * takes the options map station builds and inits the features it was
 * handed, which is the whole of what feature_binding needs.
 */
#[\AllowDynamicProperties]
class FakeSDK
{
    public const CONFIG = SDKCONFIG;

    public FakeClient $client;
    public FakeUtility $utility;
    public FakeCtx $ctx;
    public array $options;
    public static ?\Closure $inner = null;

    public function __construct(array $options)
    {
        $this->options = $options;
        $opts = $options;
        $opts['apikey'] = $options['apikey'] ?? '';
        $opts['base'] = $options['base'] ?? 'http://solar:1';

        $this->client = new FakeClient();
        $this->client->options = $opts;
        $this->utility = new FakeUtility();
        $this->utility->fetcher = self::$inner ?? fn($_c, $_u, $_d) => [okres(), null];
        $this->ctx = new FakeCtx($this->client, $this->utility, $opts, static::CONFIG);

        foreach (($options['extend'] ?? []) as $f) {
            $this->client->features[] = $f;
        }
        $fopts = byname($options['feature'] ?? null)['station'] ?? [];
        foreach ($this->client->features as $f) {
            if (is_object($f) && method_exists($f, 'init')) {
                $f->init($this->ctx, $fopts);
            }
        }
    }
}

const SDKCONFIG = [
    'main' => ['name' => 'Solar', 'slug' => 'solar',
        'version' => '1.0.0', 'target' => 'php'],
    'feature' => [
        'retry' => ['options' => ['retries' => 3, 'wait' => 100], 'strict' => true],
        'test' => [],
    ],
    'options' => ['base' => 'http://solar:1', 'auth' => ['prefix' => 'Bearer']],
    'entity' => [],
];

/** One scheme, HTTP Basic, whose two credentials station places as one value. */
class LobSDK extends FakeSDK
{
    public const CONFIG = LOBCONFIG;
}

const LOBCONFIG = [
    'main' => ['name' => 'Lob', 'slug' => 'lob', 'version' => '1.0.0', 'target' => 'php'],
    'feature' => ['test' => []],
    'options' => ['base' => 'http://lob:1', 'auth' => ['prefix' => 'Basic']],
    'needs' => ['username', 'password'],
    'schemes' => [['kind' => 'basic', 'name' => 'BasicAuth',
        'needs' => ['username', 'password'], 'auth' => ['prefix' => 'Basic']]],
    'entity' => [],
];

/** @return array<string, mixed> */
function solarfactory(): array
{
    return [
        'construct' => fn(array $options) => new FakeSDK($options),
        'config' => SDKCONFIG,
    ];
}

/**
 * The design 6.3 loader resolves a `package` through CLASS AUTOLOADING,
 * which is php's ordinary resolution from the application root. This
 * stands in for composer's PSR-4 map: `test/pkg/solar_sdk.php` is never
 * required directly, so the loader has to find `Acme\SolarSdk\SDK` the
 * way php finds any class.
 */
spl_autoload_register(function (string $class): void {
    if (str_starts_with($class, 'Acme\\SolarSdk\\')) {
        require_once __DIR__ . '/pkg/solar_sdk.php';
    } elseif (str_starts_with($class, 'StationTestGen')) {
        require_once __DIR__ . '/pkg/genpad_sdk.php';
    }
});

// --- the factory table (station.md 6.2) ---

testcase('provide_is_idempotent_and_a_different_pair_conflicts', function () {
    $f = solarfactory();
    $entry = provide('solar', $f);
    eq('solar', $entry['api']);
    eq('solar', $entry['descriptor']['slug']);
    // The SAME pair twice is ordinary - self-registration plus an
    // explicit provide() for one api.
    ok($entry === provide('solar', $f), 'same pair is a no-op');
    eq(['solar'], provided());

    raises(fn() => provide('solar', solarfactory()), 'station_factory_conflict');
});

// Composer loads the autoload files of two packages that do not depend
// on each other in an order of its own, so an SDK can load first.
testcase('a_factory_left_pending_before_the_library_loads_is_registered', function () {
    $code = '$GLOBALS["voxgig_station_pending"][] = ["solar", ["construct" => null, '
        . '"config" => ' . var_export(SDKCONFIG, true) . ']];'
        . 'require ' . var_export(__DIR__ . '/../src/Station.php', true) . ';'
        . 'echo json_encode([\Voxgig\Station\provided(), '
        . '\Voxgig\Station\factory_for("solar")["descriptor"]["slug"], '
        . 'array_key_exists("voxgig_station_pending", $GLOBALS)]);';
    $out = shell_exec(escapeshellarg(PHP_BINARY) . ' -r ' . escapeshellarg($code) . ' 2>&1');
    eq('[["solar"],"solar",false]', trim((string) $out));

    $none = 'require ' . var_export(__DIR__ . '/../src/Station.php', true) . ';'
        . 'echo json_encode(\Voxgig\Station\provided());';
    eq('[]', trim((string) shell_exec(escapeshellarg(PHP_BINARY) . ' -r ' . escapeshellarg($none) . ' 2>&1')));
});

// --- the loader's rules (station.md 6.3) ---

testcase('check_package_takes_module_names_only', function () {
    eq('acme/solar-sdk', check_package('solar', 'acme/solar-sdk'));
    foreach (['', './local', '/abs/path', '~/home', 'https://x/y',
        'pkg\\win', 'pkg/../../escape', '../up'] as $bad) {
        raises(fn() => check_package('solar', $bad), 'station_sdk_load');
    }
    // The traversal SEGMENT is not implied by the leading checks.
    eq('StripeEu', camelify('stripe-eu'));
    eq('VoxgigSolardemo', camelify('voxgig_solardemo'));
});

testcase('factory_from_module_needs_a_constructor_and_a_config', function () {
    $e = raises(fn() => factory_from_module('solar', []), 'station_sdk_load');
    ok(str_contains($e->getMessage(), 'tried [SDK, SolarSDK]'), $e->getMessage());

    $e2 = raises(fn() => factory_from_module('solar', ['SDK' => FakeSDK::class]),
        'station_sdk_load');
    ok(str_contains($e2->getMessage(), '`config` singleton'), $e2->getMessage());

    $f = factory_from_module('solar',
        ['SDK' => FakeSDK::class, 'config' => SDKCONFIG]);
    eq(SDKCONFIG, $f['config']);
    ok(($f['construct'])(['feature' => []]) instanceof FakeSDK);
});

testcase('the_loader_resolves_a_package_through_class_autoloading', function () {
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'api' => ['solar' => ['package' => 'acme/solar-sdk']],
            'sdk' => ['solar' => []],
        ]],
    ]]);
    eq([], provided());

    // No factory registered: `package` closes the loop, and the
    // constructed client is bound like any other.
    $client = $st->sdk('solar');
    ok($client instanceof \Acme\SolarSdk\SDK, 'loaded from the package');
    eq(['solar'], provided());
    eq('[station:solar]', $client->client->options['apikey']);
    eq('solar', $st->plugins()[0]['name']);
});

testcase('the_loader_builds_a_generated_sdk_from_its_config_class', function () {
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'api' => ['station-test-genpad' => ['package' => 'station-test-genpad']],
            'sdk' => ['station-test-genpad' => []],
        ]],
    ]]);
    ok($st->sdk('station-test-genpad') instanceof \StationTestGenpadSDK,
        'loaded from the package');
    eq('0.2.0', factory_for('station-test-genpad')['descriptor']['version']);

    $e = raises(fn() => \Voxgig\Station\load_sync('station-test-genbad',
        'station-test-genbad'), 'station_sdk_load');
    ok(str_contains($e->getMessage(), 'config could not be read: no config for you'),
        $e->getMessage());
});

// A global constant belongs to the application as often as to the SDK,
// so the SDK's own config class is read first. In a process of its own,
// to keep the constant out of this one.
testcase('a_global_config_constant_is_read_after_the_sdk_own', function () {
    $code = 'define("CONFIG", ["main" => ["slug" => "app", "version" => "9.9.9"]]);'
        . 'require ' . var_export(__DIR__ . '/../src/Station.php', true) . ';'
        . 'require ' . var_export(__DIR__ . '/pkg/genpad_sdk.php', true) . ';'
        . 'echo \Voxgig\Station\module_exports("station-test-genpad", '
        . '"station-test-genpad")["config"]["main"]["version"];';
    $out = shell_exec(escapeshellarg(PHP_BINARY) . ' -r ' . escapeshellarg($code) . ' 2>&1');
    eq('0.2.0', trim((string) $out));
});

testcase('load_preloads_every_declared_active_package', function () {
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => [
            'solar' => ['package' => 'acme/solar-sdk'],
            'solar$off' => ['active' => false, 'package' => 'acme/nope-sdk'],
        ]]],
    ]]);
    // php has one module system and no async, so this is a plain call.
    $st->load();
    eq(['solar'], provided());
});

// --- sdk()/create() (station.md 6.1, 6.5) ---

/** @return array<string, mixed> */
function solarconfig(array $sdk = ['solar' => []], array $extra = []): array
{
    return array_merge([
        'station' => 1,
        'profiles' => ['default' => ['sdk' => $sdk]],
    ], $extra);
}

testcase('sdk_caches_and_create_takes_the_next_free_tag', function () {
    // The static front door delegates to the one process-global table.
    Station::provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig()]);

    $a = $st->sdk('solar');
    ok($a === $st->sdk('solar'), 'sdk() caches by name');
    eq(1, count($st->plugins()));
    eq('solar', $st->plugins()[0]['name']);
    eq('solar.apikey', $st->plugins()[0]['secretname']);

    // create() is UNCACHED and registers under an auto-assigned tag.
    $b = $st->create('solar');
    ok($a !== $b, 'create() is uncached');
    eq(2, count($st->plugins()));
    eq('solar$1', $st->plugins()[1]['name']);
    eq('solar', $st->plugins()[1]['api']);
    // The secret name follows the DECLARED instance, not the tag.
    eq('solar.apikey', $st->plugins()[1]['secretname']);
    eq('solar', $st->declared_ref('solar$1'));
});

testcase('autotag_skips_a_declared_tag', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig(
        ['solar' => [], 'solar$1' => []])]);
    // `solar$1` is DECLARED but not live; declaration reserves it.
    eq('solar$2', $st->autotag('solar'));
});

testcase('an_autotagged_client_keeps_the_declared_policy', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig(['solar$eu' => [
        'policy' => ['hosts' => ['eu.solar.example']],
    ]])]);
    $client = $st->create('solar$eu');
    ok($client instanceof FakeSDK);
    // THE ALIAS IS RECORDED, NOT THE FIELDS: block_for('solar$1') has to
    // reach the declared instance's own hosts allowlist.
    eq('solar$eu', $st->declared_ref('solar$1'));
    eq(['eu.solar.example'], $st->block_for('solar$1')['policy']['hosts']);
});

testcase('availability_errors_are_fatal_at_first_use', function () {
    $st = new Station(['config' => solarconfig(
        ['solar' => [], 'dim' => ['active' => false]])]);

    $e = raises(fn() => $st->sdk('nope'), 'station_no_instance');
    ok(str_contains($e->getMessage(), 'declared: [dim, solar]'), $e->getMessage());

    raises(fn() => $st->sdk('dim'), 'station_instance_inactive');

    // No factory, and the message names the remedies this port offers.
    $e2 = raises(fn() => $st->sdk('solar'), 'station_no_factory');
    ok(str_contains($e2->getMessage(), 'Station::provide("solar"'), $e2->getMessage());
    ok(str_contains($e2->getMessage(), 'api.solar.package'), $e2->getMessage());
});

testcase('package_is_ignored_outside_the_repo_review_boundary', function () {
    $st = new Station([
        'config' => solarconfig(['solar' => ['package' => 'acme/solar-sdk']]),
        'repo_scoped' => false,
    ]);
    // EXPLICIT WINS over the in-code-config inference.
    eq(false, $st->repo_scoped);
    eq(null, $st->loader_package('solar', $st->block_for('solar')));
    $warns = array_values(array_filter($st->events(), fn($e) =>
        str_contains((string) ($e['meta']['warn'] ?? ''), 'user-level station.json')));
    eq(1, count($warns));

    // ...and `load: false` disables it even inside the boundary.
    $st2 = new Station([
        'config' => solarconfig(['solar' => ['package' => 'acme/solar-sdk']]),
        'load' => false,
    ]);
    eq(true, $st2->repo_scoped);
    eq(null, $st2->loader_package('solar', $st2->block_for('solar')));
    $st2->load();
});

// --- features (station.md 8.5, 8.7) ---

testcase('features_of_merges_three_levels_with_provenance', function () {
    $config = [
        'station' => 1,
        'profiles' => [
            'default' => [
                'feature' => ['retry' => ['retries' => 1, 'wait' => 5]],
                'api' => ['solar' => ['feature' => ['retry' => ['retries' => 2]]]],
                'sdk' => ['solar$eu' => ['feature' => ['retry' => ['retries' => 3]]]],
            ],
            'prod' => ['feature' => ['retry' => ['wait' => 9]]],
        ],
    ];
    $st = new Station(['config' => $config, 'profile' => 'prod']);
    $out = $st->features_of('solar$eu');
    eq(['retries' => 3, 'wait' => 9], $out['merged']['retry']);
    eq('default.sdk', $out['from']['retry']['retries']);
    eq('prod.feature', $out['from']['retry']['wait']);
    // The implicit `station` row is ORDERING ONLY: it is in `ordered`
    // and never in `merged`.
    eq(['retry', 'station'], $out['ordered']);
    ok(!array_key_exists('station', $out['merged']), 'station is not merged');
});

testcase('policy_budget_composes_into_the_ratelimit_feature', function () {
    $st = new Station(['config' => solarconfig(['solar' => [
        'policy' => ['budget' => ['concurrency' => 2, 'rps' => 5]],
        'feature' => ['ratelimit' => ['burstiness' => 7]],
    ]])]);
    $out = $st->features_of('solar');
    eq(['burstiness' => 7, 'active' => true, 'rate' => 5, 'burst' => 2],
        $out['merged']['ratelimit']);
    eq('policy.budget', $out['from']['ratelimit']['rate']);
    eq('default.sdk', $out['from']['ratelimit']['burstiness']);
});

testcase('the_fleet_view_filters_rows_and_narrows_them', function () {
    $st = new Station(['config' => solarconfig([
        'solar' => ['feature' => ['debug' => ['level' => 1]]],
        'lunar' => ['feature' => ['retry' => ['retries' => 2]]],
    ])]);
    eq(2, count($st->features()));
    eq(1, count($st->features('solar')));
    // A `feature` filter narrows the ROWS, not the instances.
    $rows = $st->features(['feature' => 'debug']);
    eq(1, count($rows));
    eq('solar', $rows[0]['instance']);
    eq(['debug'], $rows[0]['ordered']);
    eq(['debug' => ['level' => 1]], $rows[0]['merged']);
});

testcase('an_unknown_feature_option_fails_at_build_not_silently', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig(['solar' => [
        'feature' => ['retry' => ['retires' => 5]],
    ]])]);
    $e = raises(fn() => $st->sdk('solar'), 'station_feature_option');
    ok(str_contains($e->getMessage(), 'declares no option "retires"'), $e->getMessage());

    // ...and check() reports it WITHOUT constructing anything.
    $res = $st->check();
    eq([], $res['ok']);
    eq('solar', $res['failed'][0]['name']);
    eq('station_feature_option', $res['failed'][0]['code']);
});

testcase('create_holds_the_calls_own_order_against_stations_pin', function () {
    $config = SDKCONFIG;
    $config['feature']['cache'] = [];
    provide('solar', ['construct' => fn(array $o) => new FakeSDK($o), 'config' => $config]);
    $st = new Station(['config' => solarconfig(['solar$t' => []])]);

    raises(fn() => $st->create('solar$t',
        ['feature' => ['retry' => ['order' => ['after' => 'station']]]]), 'station_feature_order');
    raises(fn() => $st->create('solar$t',
        ['feature' => [['name' => 'cache', 'order' => ['band' => 150]]]]), 'station_feature_order');

    $kept = $st->create('solar$t', ['feature' => [
        ['name' => 'retry', 'active' => true],
        ['name' => 'cache', 'order' => ['before' => 'station']]]]);
    eq(['station', 'cache', 'retry'], array_column($kept->options['feature'], 'name'));
    $st->close();
});

testcase('create_checks_the_calls_own_features_before_constructing', function () {
    $built = [];
    provide('solar', [
        'construct' => function (array $options) use (&$built) {
            $built[] = $options;
            return new FakeSDK($options);
        },
        'config' => SDKCONFIG,
    ]);
    $st = new Station(['config' => solarconfig(['solar$t' => []])]);

    raises(fn() => $st->create('solar$t',
        ['feature' => ['ratelimt' => ['active' => true]]]), 'station_feature_unknown');
    raises(fn() => $st->create('solar$t',
        ['feature' => [['name' => 'retry', 'retires' => 5]]]), 'station_feature_option');
    eq(0, count($built));

    // station's own entry is the adapter's to read, and SDKCONFIG does
    // not declare it.
    $st->create('solar$t', ['feature' => [
        'retry' => ['retries' => 3], 'station' => ['active' => true],
    ]]);
    eq(1, count($built));
});

testcase('features_of_answers_an_auto_tagged_client_from_its_declaration', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'api' => ['solar' => ['feature' => ['retry' => ['active' => true, 'retries' => 1]]]],
            'sdk' => ['solar$eu' => ['feature' => ['retry' => ['retries' => 4]]]],
        ]],
    ]]);

    $client = $st->create('solar$eu');
    eq(4, byname($client->options['feature'])['retry']['retries']);

    $view = $st->features_of('solar$1');
    eq(4, $view['merged']['retry']['retries']);
    eq('default.sdk', $view['from']['retry']['retries']);
    eq('default.api', $view['from']['retry']['active']);
});

testcase('check_constructs_every_active_instance', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig(
        ['solar' => [], 'solar$eu' => [], 'solar$off' => ['active' => false]])]);
    $res = $st->check();
    eq(['solar', 'solar$eu'], $res['ok']);
    eq([], $res['failed']);

    $rows = $st->instances();
    eq(['solar', 'solar$eu', 'solar$off'], array_map(fn($r) => $r['name'], $rows));
    eq([true, true, false], array_map(fn($r) => $r['active'], $rows));
    eq([true, true, false], array_map(fn($r) => $r['live'], $rows));
});

testcase('feature_kind_and_unknown_name_are_both_faults', function () {
    $descriptor = normalize_descriptor(SDKCONFIG, null)['descriptor'];
    $faults = check_features([
        'ghost' => [],
        'retry' => ['retries' => 'three'],
    ], $descriptor);
    eq(2, count($faults));
    eq('station_feature_unknown', $faults[0]['code']);
    ok(str_contains($faults[0]['message'], 'it declares [retry, test]'),
        $faults[0]['message']);
    eq('station_feature_option', $faults[1]['code']);
    ok(str_contains($faults[1]['message'], 'expects number, but found string'),
        $faults[1]['message']);
});

// --- secrets (station.md 5.3, 5.5) ---

testcase('warm_is_registry_or_declaration_and_nothing_else', function () {
    putenv('SOLAR_SHARED_APIKEY=v-1');
    try {
        provide('solar', solarfactory());
        // An api-level `secret` is the shared-key case: both instances
        // resolve to ONE name, so the plan deduplicates to one lookup.
        $st = new Station(['config' => [
            'station' => 1,
            'profiles' => ['default' => [
                'api' => ['solar' => ['secret' => 'solar_shared.apikey']],
                'sdk' => ['solar' => [], 'solar$eu' => [], 'lunar' => []],
            ]],
        ]]);
        eq('solar_shared.apikey', $st->block_for('solar$eu')['secret']);
        $out = $st->warm();
        eq(['solar', 'solar$eu'], $out['warmed']);
        // `lunar` derives lunar.apikey, which no store has.
        eq(['lunar'], $out['missed']);

        // A NAME NOBODY DECLARED IS A MISS, never a lookup.
        eq(['warmed' => [], 'missed' => ['solar$prodd']],
            $st->warm(['solar$prodd']));
    } finally {
        putenv('SOLAR_SHARED_APIKEY');
    }
});

testcase('warm_answers_a_hoisted_credential_for_its_own_instance_alone', function () {
    provide('solar', solarfactory());
    $warm = function (array $values, array $names): array {
        $st = new Station(['config' => [
            'station' => 1,
            'profiles' => ['default' => [
                'secrets' => ['providers' => [['kind' => 'memory', 'values' => $values]]],
                'api' => ['solar' => ['secret' => 'shared.key']],
                'sdk' => ['solar$a' => [], 'solar$b' => []],
            ]],
        ]]);
        $st->build('solar$a', null, ['apikey' => 'sk-resident-a']);
        $out = $st->warm($names);
        $st->close();
        return $out;
    };
    eq(['warmed' => ['solar$a'], 'missed' => ['solar$b']],
        $warm([], ['solar$a', 'solar$b']));
    eq(['warmed' => ['solar$a'], 'missed' => ['solar$b']],
        $warm([], ['solar$b', 'solar$a']));
    eq(['warmed' => ['solar$a', 'solar$b'], 'missed' => []],
        $warm(['SHARED_KEY' => 'sk-shared'], ['solar$a', 'solar$b']));
});

testcase('warm_asks_for_the_first_name_a_list_of_secret_names_writes', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'secrets' => ['providers' => [['kind' => 'memory', 'values' => ['SHARED_KEY' => 'sk-shared']]]],
            'api' => ['solar' => ['secret' => ['shared.key', 'shared.pass']]],
            'sdk' => ['solar$a' => [], 'solar$b' => ['secret' => []]],
        ]],
    ]]);
    eq(['warmed' => ['solar$a'], 'missed' => ['solar$b']], $st->warm());
    $st->close();
});

testcase('construction_hoists_a_resident_credential', function () {
    provide('solar', solarfactory());
    $seen = null;
    FakeSDK::$inner = function ($_c, $_u, $d) use (&$seen) {
        $seen = $d['headers']['authorization'] ?? null;
        return [okres(), null];
    };
    try {
        $st = new Station(['config' => null]);
        $sdk = $st->connect(FakeSDK::class, ['instance' => 'solar', 'apikey' => 'resident-1']);

        eq('[station:solar]', $sdk->options['apikey']);
        $warns = credential_warns($st);
        eq(['a resident credential [apikey] was hoisted out of the SDK\'s options into the ' .
            'broker, for instance "solar", which places it on each request; prefer configuring ' .
            'the secret name and letting sekreto resolve it'], $warns);

        [$res, $err] = ($sdk->utility->fetcher)($sdk->ctx, 'http://solar:1/x',
            ['method' => 'GET', 'headers' => ['authorization' => 'Bearer [station:solar]']]);
        eq(null, $err);
        eq(200, $res['status']);
        eq('Bearer resident-1', $seen);
        eq('[redacted]', $st->redact('resident-1'));
    } finally {
        FakeSDK::$inner = null;
    }
});

testcase('basic_the_profile_names_both_credentials_by_position_and_the_option_replaces_them_whole', function () {
    $seen = null;
    FakeSDK::$inner = function ($_c, $_u, $d) use (&$seen) {
        $seen = $d['headers']['authorization'] ?? null;
        return [okres(), null];
    };
    $sent = function (mixed $secret, ?array $opts = null) use (&$seen): array {
        reset_factories();
        provide('lob', ['construct' => fn(array $o) => new LobSDK($o), 'config' => LOBCONFIG]);
        $st = new Station(['config' => ['station' => 1, 'profiles' => ['default' => [
            'secrets' => ['providers' => [['kind' => 'memory', 'values' => [
                'LOB_USER' => 'alice', 'LOB_PASS' => 'open sesame',
                'LOB_ADMIN' => 'root', 'LOB_SECRET' => 'derived',
            ]]]],
            'sdk' => ['lob' => ['secret' => $secret]],
        ]]]]);
        $sdk = null === $opts ? $st->sdk('lob') : $st->connect(LobSDK::class, $opts);
        [$_res, $err] = ($sdk->utility->fetcher)($sdk->ctx, 'http://lob:1/x',
            ['method' => 'GET', 'headers' => []]);
        eq(null, $err);
        $first = $st->plugins()[0]['secretname'];
        $st->close();
        return [$first, base64_decode(substr((string) $seen, strlen('Basic ')))];
    };
    $option = fn(mixed $secret) => ['instance' => 'lob', 'feature' => ['station' => ['secret' => $secret]]];
    try {
        eq(['lob.user', 'alice:open sesame'], $sent(['lob.user', 'lob.pass']));
        eq(['lob.user', 'alice:derived'], $sent(['lob.user']));
        eq(['lob.user', 'alice:derived'], $sent('lob.user'));
        eq(['lob.admin', 'root:derived'], $sent(['lob.user', 'lob.pass'], $option('lob.admin')));
        eq(['lob.user', 'alice:open sesame'], $sent(['lob.user', 'lob.pass'], $option('')));
        eq(['lob.admin', 'root:open sesame'], $sent('lob.user', $option(['lob.admin', 'lob.pass'])));
    } finally {
        FakeSDK::$inner = null;
    }
});

testcase('a_station_secret_option_that_is_not_a_name_or_a_list_of_names_fails_construction', function () {
    provide('lob', ['construct' => fn(array $o) => new LobSDK($o), 'config' => LOBCONFIG]);
    $st = new Station(['config' => null]);
    $where = 'instance "lob" feature "station" option "secret": ';
    foreach ([
        [3, 'station_secret_name', $where . 'secret name rejected by sekreto: 3'],
        [['lob.user', 7], 'station_secret_name', $where . 'second secret name rejected by sekreto: 7'],
        [['a.b', 'c.d', 'e.f'], 'station_config_invalid', $where . 'secret lists 3 secret names'],
    ] as [$secret, $code, $message]) {
        $err = raises(fn() => $st->connect(LobSDK::class,
            ['instance' => 'lob', 'feature' => ['station' => ['secret' => $secret]]]), $code);
        ok(str_starts_with($err->getMessage(), $code . ': ' . $message), $err->getMessage());
    }
    $st->close();
});

testcase('an_unnamed_construction_strips_the_key_and_says_how_to_hold_it', function () {
    provide('solar', solarfactory());
    $seen = null;
    FakeSDK::$inner = function ($_c, $_u, $d) use (&$seen) {
        $seen = $d['headers']['authorization'] ?? null;
        return [okres(), null];
    };
    putenv('SOLAR_APIKEY=from-env');
    try {
        $st = new Station(['config' => null]);
        $sdk = $st->connect(FakeSDK::class, ['apikey' => 'resident-1', 'token' => 'other']);

        ok(!array_key_exists('apikey', $sdk->options), 'the key is taken out');
        ok(!array_key_exists('token', $sdk->options), 'every credential name is');
        $warns = credential_warns($st);
        eq(['a resident credential [apikey] was hoisted out of the SDK\'s options into the ' .
            'broker, for instance "solar", which places it on each request; prefer configuring ' .
            'the secret name and letting sekreto resolve it',
            'construction took [token] out of the SDK\'s options, and instance "solar" does ' .
            'not use them; pass { instance: "solar" } to name the instance before construction'],
            $warns);

        // The SDK places nothing, so the transport places the placeholder
        // and the hoisted value goes in its place.
        [$_res, $err] = ($sdk->utility->fetcher)($sdk->ctx, 'http://solar:1/x',
            ['method' => 'GET', 'headers' => []]);
        eq(null, $err);
        eq('Bearer resident-1', $seen);
    } finally {
        FakeSDK::$inner = null;
        putenv('SOLAR_APIKEY');
    }
});

testcase('a_memory_stores_number_is_its_text_and_a_null_falls_through', function () {
    $profile = resolve_profile(['station' => 1, 'profiles' => ['default' => ['secrets' => ['providers' => [
        ['kind' => 'memory', 'values' => ['SOLAR_APIKEY' => 1e-7, 'ODD_APIKEY' => null]],
        ['kind' => 'memory', 'values' => ['SOLAR_APIKEY' => 'weaker', 'ODD_APIKEY' => 'odd-key']],
    ]]]]], 'default');
    $broker = new SecretBroker($profile['providers']);
    eq('1e-7', $broker->value('solar', 'solar.apikey'));
    eq('odd-key', $broker->value('odd', 'odd.apikey'));
    eq('k=[redacted]', $broker->scrub('k=1e-7'));
});

testcase('an_empty_chain_asks_no_store', function () {
    putenv('SOLAR_APIKEY=from-env');
    try {
        $profile = resolve_profile(['station' => 1, 'profiles' => [
            'default' => ['secrets' => ['providers' => []]]]], 'default');
        $broker = new SecretBroker($profile['providers']);
        raises(fn() => $broker->value('solar', 'solar.apikey'), 'station_secret_no_value');
    } finally {
        putenv('SOLAR_APIKEY');
    }
});

testcase('a_store_that_cannot_be_read_fails_the_lookup_and_an_absent_one_is_a_miss', function () {
    $dir = sys_get_temp_dir() . '/station-unread-' . getmypid();
    $folders = ['folder/PAD_APIKEY', 'folder/.env', 'locked/deep'];
    foreach ($folders as $at) {
        mkdir("$dir/$at", 0777, true);
    }
    // Each kind of link, as station follows them itself.
    symlink('ring', "$dir/loop");
    symlink("$dir/loop", "$dir/ring");
    touch("$dir/plain");
    chmod("$dir/locked", 0);
    clearstatcache();
    // Root enters any folder.
    $locked = file_exists("$dir/locked/deep") ? [] : ['locked', 'locked/deep'];
    $unread = ['loop', 'loop/deep', 'folder', ...$locked];
    try {
        // The second handler takes even a silenced error, so PHP records none.
        foreach ([fn() => false, fn() => null] as $handler) {
            foreach ([...$unread, 'absent/deep', 'plain', 'plain/deep'] as $at) {
                foreach ([['kind' => 'file', 'dir' => "$dir/$at"],
                    ['kind' => 'dotenv', 'file' => "$dir/$at/.env"],
                    ['kind' => 'dotenv', 'file' => "$dir/$at"]] as $store) {
                    $broker = new SecretBroker([$store,
                        ['kind' => 'memory', 'values' => ['PAD_APIKEY' => 'weaker']]]);
                    set_error_handler($handler);
                    try {
                        $got = $broker->value('pad', 'pad.apikey');
                    } catch (StationError $e) {
                        ok(str_contains($e->getMessage(), 'provider cannot read'), $e->getMessage());
                        $got = $e->code();
                    } finally {
                        restore_error_handler();
                    }
                    eq(in_array($at, $unread, true) ? 'station_secret_error' : 'weaker', $got, json_encode($store));
                }
            }
        }
    } finally {
        chmod("$dir/locked", 0700);
        foreach ([...$folders, 'folder', 'locked'] as $at) {
            rmdir("$dir/$at");
        }
        array_map('unlink', ["$dir/loop", "$dir/ring", "$dir/plain"]);
        rmdir($dir);
    }
});

testcase('a_store_answers_wherever_php_can_read_it', function () {
    $dir = sys_get_temp_dir() . '/station-read-' . getmypid();
    mkdir($dir);
    file_put_contents("$dir/PAD_APIKEY", 'pad-key');
    file_put_contents("$dir/.env", "PAD_APIKEY=pad-key\n");
    file_put_contents("$dir/turned", str_rot13("PAD_APIKEY=pad-key\n"));
    try {
        // PHP opens `gone/../x` as `x`, and a filter: file_exists() finds neither.
        foreach ([['kind' => 'file', 'dir' => "$dir/gone/.."],
            ['kind' => 'dotenv', 'file' => "$dir/gone/../.env"],
            ['kind' => 'dotenv', 'file' => "php://filter/read=string.rot13/resource=$dir/turned"]] as $store) {
            $broker = new SecretBroker([$store,
                ['kind' => 'memory', 'values' => ['PAD_APIKEY' => 'weaker']]]);
            eq('pad-key', $broker->value('pad', 'pad.apikey'), json_encode($store));
        }
    } finally {
        array_map('unlink', ["$dir/PAD_APIKEY", "$dir/.env", "$dir/turned"]);
        rmdir($dir);
    }
});

testcase('an_absent_store_is_a_miss_in_the_language_the_application_set', function () {
    sekreto_load();
    // sekreto fails an absent store in any language but English. This
    // machine may have no other, so the error is made here.
    $ask = fn(int $errno) => sekreto_ask('file', '/gone', fn() => throw new SekretoError(
        'sekreto: file provider cannot read /gone: ' . posix_strerror($errno)
    ));
    foreach (['ENOENT' => 2, 'ENOTDIR' => 20] as $name => $errno) {
        eq(null, $ask($errno), $name);
    }
    foreach (['EIO' => 5, 'EACCES' => 13] as $name => $errno) {
        try {
            $got = $ask($errno);
        } catch (SekretoError $e) {
            $got = $e->getMessage();
        }
        ok(str_ends_with((string) $got, posix_strerror($errno)), $name);
    }
});

testcase('warm_runs_no_chain_for_an_instance_the_proxy_resolves', function () {
    putenv('SOLAR_APIKEY=v-1');
    putenv('SOLAR_EU_APIKEY=v-2');
    try {
        provide('solar', solarfactory());
        $st = new Station(['config' => solarconfig([
            'solar' => ['resolve' => 'proxy'], 'solar$eu' => ['resolve' => 'proxy'],
        ])]);
        eq('[station:solar]', $st->sdk('solar')->client->options['apikey']);
        eq('R2', $st->plugins()[0]['rung']);
        eq(['warmed' => [], 'missed' => ['solar', 'solar$eu']],
            $st->warm(['solar', 'solar$eu']));
    } finally {
        putenv('SOLAR_APIKEY');
        putenv('SOLAR_EU_APIKEY');
    }
});

testcase('two_instances_of_one_api_get_distinct_placeholders', function () {
    provide('solar', solarfactory());
    $st = new Station(['config' => solarconfig(['solar' => [], 'solar$eu' => []])]);
    $st->sdk('solar');
    $st->sdk('solar$eu');
    eq('[station:solar]', $st->sdk('solar')->client->options['apikey']);
    eq('[station:solar$eu]', $st->sdk('solar$eu')->client->options['apikey']);
    // Two clients of one api is the NORMAL case; two bindings of one
    // instance is still the error it was.
    raises(fn() => $st->build('solar'), 'station_bound_twice');
});

// --- the config grammar (station.md 4) ---

testcase('a_malformed_config_fails_open_with_every_error_at_once', function () {
    $e = raises(fn() => new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => ['sdk' => [
            'a' => ['bass' => 1], 'b' => ['tuba' => 2],
        ]]],
    ]]), 'station_config_invalid');
    ok(str_contains($e->getMessage(), 'sdk.a: bass'), $e->getMessage());
    ok(str_contains($e->getMessage(), 'sdk.b: tuba'), $e->getMessage());
});

testcase('the_shape_file_holds_the_invariants_the_normalizer_assumes', function () {
    $shape = config_shape();
    $block = $shape['profiles']['`$CHILD`'];

    // The two block specs are IDENTICAL - one grammar, two namespaces.
    eq($block['api']['`$CHILD`'], $block['sdk']['`$CHILD`']);

    // MERGE_SENSITIVE names `active` and only `active`, every
    // merge-sensitive key has a default, and every non-container default
    // is merge-sensitive.
    eq(['active'], \Voxgig\Station\MERGE_SENSITIVE);
    $defaults = \Voxgig\Station\block_defaults();
    foreach (\Voxgig\Station\MERGE_SENSITIVE as $k) {
        ok(array_key_exists($k, $defaults), 'no default for ' . $k);
    }
    foreach ($defaults as $k => $make) {
        $v = $make();
        if (!is_array($v) && !($v instanceof \stdClass)) {
            ok(in_array($k, \Voxgig\Station\MERGE_SENSITIVE, true),
                $k . ' is a scalar default and must be merge-sensitive');
        }
    }

    // The only `$OPEN` nodes are the three feature-entry nodes: a
    // foreign grammar passes through there and nowhere else.
    $opens = [];
    $walk = function ($node, string $path) use (&$walk, &$opens): void {
        if (!is_array($node)) {
            return;
        }
        foreach ($node as $k => $v) {
            if ('`$OPEN`' === $k) {
                $opens[] = $path;
                continue;
            }
            $walk($v, '' === $path ? (string) $k : $path . '.' . $k);
        }
    };
    $walk($shape, '');
    sort($opens, SORT_STRING);
    eq([
        'profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`',
        'profiles.`$CHILD`.feature.`$CHILD`',
        'profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`',
    ], $opens);
});

testcase('the_library_carries_the_spec_file_byte_for_byte', function () {
    eq(file_get_contents(specfile('config-shape.json')),
        file_get_contents(__DIR__ . '/../src/config-shape.json'), 'run make sync-shape');
});

// An installed station has no spec/ above it; each dependency is handed
// over where this run found it.
testcase('the_shape_loads_with_no_checkout_beside_the_library', function () {
    \Voxgig\Station\sekreto_load();
    \Voxgig\Station\struct_load();
    $home = fn(string $file) => dirname($file, 3);
    $env = getenv();
    $env['SEKRETO_HOME'] = $home((string) (new \ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName());
    $env['STRUCT_HOME'] = $home((string) (new \ReflectionClass(\Voxgig\Struct\Struct::class))->getFileName());
    $env['PLUGIN_HOME'] = $home((string) (new \ReflectionFunction('Voxgig\Plugin\make_host'))->getFileName());

    $tmp = sys_get_temp_dir() . '/station-installed-' . getmypid();
    @mkdir($tmp . '/src', 0777, true);
    try {
        foreach (glob(__DIR__ . '/../src/*') ?: [] as $file) {
            copy($file, $tmp . '/src/' . basename($file));
        }
        $code = 'require "src/Station.php";'
            . 'try {'
            . '  new \Voxgig\Station\Station(["config" => ["station" => 1, "profiles" => ['
            . '    "default" => ["sdk" => ["pad" => ["actve" => true]]]]]]);'
            . '  echo "accepted\n";'
            . '} catch (\Voxgig\Station\StationError $e) {'
            . '  echo implode("\n", preg_grep("~/src/Shape[.]php$~", get_included_files())), "\n";'
            . '  echo $e->code(), "\n";'
            . '}';
        $proc = proc_open([PHP_BINARY, '-r', $code],
            [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, $tmp, $env);
        $out = (string) stream_get_contents($pipes[1]);
        $err = (string) stream_get_contents($pipes[2]);
        fclose($pipes[1]);
        fclose($pipes[2]);
        eq(0, proc_close($proc), $out . $err);
        eq([realpath($tmp . '/src/Shape.php'), 'station_config_invalid'],
            explode("\n", trim($out)), $err);
    } finally {
        array_map('unlink', glob($tmp . '/src/*') ?: []);
        @rmdir($tmp . '/src');
        @rmdir($tmp);
    }
});

testcase('config_scope_reads_the_repo_review_boundary', function () {
    $dir = sys_get_temp_dir() . '/station-scope-' . getmypid();
    @mkdir($dir, 0777, true);
    try {
        eq('none', config_scope($dir));
        file_put_contents($dir . '/station.json', '{"station":1}');
        eq('repo', config_scope($dir));
        eq(['station' => 1], \Voxgig\Station\load_config($dir));

        file_put_contents($dir . '/station.json', '{not json');
        $e = raises(fn() => \Voxgig\Station\load_config($dir), 'station_config_invalid');
        ok(str_contains($e->getMessage(), 'is not valid JSON'), $e->getMessage());

        file_put_contents($dir . '/station.json', '{ "station": 1, "profiles": { "x\\ud800": {} } }');
        $e = raises(fn() => \Voxgig\Station\load_config($dir), 'station_config_invalid');
        eq('station_config_invalid: station.json at ' . $dir . '/station.json'
            . ' has an unpaired surrogate escape in "x\\ud800"', $e->getMessage());

        $with = fn(string $options) => '{ "station": 1, "profiles": { "default": { "sdk": '
            . '{ "joplin": { "options": ' . $options . ' } } } } }';
        foreach (['{ "\\u0000a": 1 }', '{ "list": [{ "\\u0000": null }] }'] as $options) {
            file_put_contents($dir . '/station.json', $with($options));
            $e = raises(fn() => \Voxgig\Station\load_config($dir), 'station_config_invalid');
            eq('station_config_invalid: station.json at ' . $dir . '/station.json has a name'
                . ' that starts with \\u0000, which PHP cannot hold', $e->getMessage());
        }
        file_put_contents($dir . '/station.json', $with('{ "a\\u0000b": "\\u0000c" }'));
        $options = \Voxgig\Station\load_config($dir)['profiles']['default']['sdk']['joplin']['options'];
        eq(["a\0b" => "\0c"], $options);

        // The corpus is JSON text, so it cannot carry these bytes.
        $doc = fn(string $note) => '{ "station": 1, "profiles": { "default": { "sdk": '
            . '{ "joplin": { "options": { "note": "' . $note . '" } } } } } }';
        file_put_contents($dir . '/station.json', $doc("\u{e9}\u{1F600}"));
        $note = \Voxgig\Station\load_config($dir)['profiles']['default']['sdk']['joplin']['options']['note'];
        eq(["\u{e9}", "\u{1F600}"], preg_split('//u', $note, -1, PREG_SPLIT_NO_EMPTY));

        $notUtf8 = [
            'stray' => "\xe9", 'overlong' => "\xc0\xaf", 'surrogate' => "\xed\xa0\x80",
            'outofrange' => "\xf4\x90\x80\x80", 'truncated' => "\xf0\x9f\x98",
        ];
        foreach ($notUtf8 as $shape => $bytes) {
            file_put_contents($dir . '/station.json', $doc($bytes));
            $e = raises(fn() => \Voxgig\Station\load_config($dir), 'station_config_invalid');
            eq('station_config_invalid: station.json at ' . $dir . '/station.json is not UTF-8',
                $e->getMessage(), $shape);
        }

        file_put_contents($dir . '/station.json', "\xef\xbb\xbf" . $doc('ok'));
        $e = raises(fn() => \Voxgig\Station\load_config($dir), 'station_config_invalid');
        ok(str_contains($e->getMessage(), ' is not valid JSON: '), $e->getMessage());
    } finally {
        @unlink($dir . '/station.json');
        @rmdir($dir);
    }
});

testcase('a_station_json_holds_an_object_or_null_for_no_config', function () {
    $dir = sys_get_temp_dir() . '/station-config-' . getmypid();
    @mkdir($dir, 0777, true);
    $invalid = 'station_config_invalid: Expected field station to be exactly '
        . 'equal to 1, but found no value.; Expected map, but found ';
    $texts = [
        ['null', null], [" \r\n{ }\t", null], ['[]', 'list: [].'], [' [1]', 'list: [1].'],
        ['1', 'integer: 1.'], ['"{"', 'string: {.'], ['true', 'boolean: true.'],
    ];
    try {
        foreach ($texts as [$text, $found]) {
            file_put_contents($dir . '/station.json', $text);
            $said = null;
            try {
                new Station(['folder' => $dir, 'proxy' => 'off']);
            } catch (StationError $e) {
                $said = $e->getMessage();
            }
            eq(null === $found ? null : $invalid . $found, $said, $text);
        }
    } finally {
        @unlink($dir . '/station.json');
        @rmdir($dir);
    }
});

testcase('options_takes_an_optional_leading_instance_name', function () {
    $st = new Station(['config' => null]);
    // Every existing options([...]) call is unchanged...
    $plain = $st->options(['base' => 'http://x']);
    eq('http://x', $plain['base']);
    ok(!array_key_exists('instance', $plain['feature']['station']));
    // ...and the leading name says which instance is being built.
    $named = $st->options('solar$eu', ['base' => 'http://x']);
    eq('solar$eu', $named['feature']['station']['instance']);
    eq('http://x', $named['feature']['station']['calleropts']['base']);
});

class ClosedSDK
{
    public function __construct(public array $options)
    {
    }
}

testcase('connect_keeps_as_and_instance_out_of_the_sdk_options', function () {
    $st = new Station(['config' => null]);
    $sdk = $st->connect(ClosedSDK::class, ['as' => 'spare', 'base' => 'http://x']);
    $keys = array_keys($sdk->options);
    sort($keys);
    eq(['base', 'extend', 'feature'], $keys);
    eq('spare', $sdk->options['feature']['station']['as']);

    $sdk = $st->adopt(ClosedSDK::class, ['instance' => 'solar$spare']);
    $keys = array_keys($sdk->options);
    sort($keys);
    eq(['extend', 'feature'], $keys);
    eq('solar$spare', $sdk->options['feature']['station']['instance']);
});

// A generated SDK is its own client, so the registry holds what connect
// returns.
#[\AllowDynamicProperties]
class SelfBoundSDK extends FakeClient
{
    public function __construct(array $options)
    {
        $this->options = $options;
        $utility = new FakeUtility();
        $utility->fetcher = fn($_c, $_u, $_d) => [okres(), null];
        $ctx = new FakeCtx($this, $utility, $options, SDKCONFIG);
        $fopts = byname($options['feature'] ?? null)['station'] ?? [];
        foreach (($options['extend'] ?? []) as $f) {
            $this->features[] = $f;
            $f->init($ctx, $fopts);
        }
    }
}

class BillingSDK extends FakeClient
{
    public function __construct(array $options)
    {
        $this->options = $options;
        $utility = new FakeUtility();
        $utility->fetcher = fn($_c, $_u, $_d) => [okres(), null];
        $config = SDKCONFIG;
        $config['main']['name'] = 'Billing';
        $config['main']['slug'] = 'billing';
        $ctx = new FakeCtx($this, $utility, $options, $config);
        $fopts = byname($options['feature'] ?? null)['station'] ?? [];
        foreach (($options['extend'] ?? []) as $f) {
            $this->features[] = $f;
            $f->init($ctx, $fopts);
        }
    }
}

testcase('close_warns_of_what_no_instance_used', function () {
    Station::provide('solar', solarfactory());
    $st = new Station(['config' => [
        'station' => 1,
        'profiles' => ['default' => [
            'api' => [
                'solar' => ['base' => 'http://s'], 'slaor' => ['base' => 'http://t'],
                'pets' => [], 'billing' => [],
            ],
            'sdk' => ['solar$eu' => [], 'solar$us' => [], 'solar$ca' => [],
                'pets$off' => ['active' => false]],
        ]],
    ]]);
    $st->sdk('solar$eu');
    $st->create('solar$ca');
    $st->connect(BillingSDK::class);
    $before = count($st->events());
    $st->close();
    $warns = [];
    foreach (array_slice($st->events(), $before) as $e) {
        if ('station' === $e['kind'] && isset($e['meta']['warn'])) {
            $warns[] = $e['meta']['warn'];
        }
    }
    eq(['declared instance "solar$us" was never built',
        'api block "slaor" is referenced by no instance'], $warns);
});

const NOTES = [
    'base' => 'http://127.0.0.1:9',
    'options' => ['headers' => ['x-api-version' => '2022-06-28'], 'prefix' => '/v1'],
];

function sdk_options(object $sdk): array
{
    $o = $sdk->options;
    unset($o['feature'], $o['extend']);
    return $o;
}

testcase('options_hands_a_named_instance_its_declared_options', function () {
    $st = new Station(['config' => solarconfig(['notes' => NOTES])]);
    $named = $st->options('notes', ['suffix' => '.json']);
    unset($named['feature']);
    ksort($named);
    eq(['base' => 'http://127.0.0.1:9', 'headers' => ['x-api-version' => '2022-06-28'],
        'prefix' => '/v1', 'suffix' => '.json'], $named);
    $unnamed = $st->options(['suffix' => '.json']);
    unset($unnamed['feature']);
    eq(['suffix' => '.json'], $unnamed);
});

testcase('options_keeps_the_list_form_with_station_in_its_pinned_place', function () {
    $st = new Station(['config' => solarconfig([
        'solar' => ['active' => true],
        'solar$eu' => ['options' => ['prefix' => '/eu']],
    ])]);
    $names = fn(array $feature) => array_map(fn($f) => $f['name'], $feature);

    $bare = $st->options(['feature' => [['name' => 'retry', 'active' => true]]])['feature'];
    eq(['station', 'retry'], $names($bare));
    eq(true, $bare[0]['active']);

    $tested = $st->options(['feature' => [['name' => 'test', 'active' => true],
        ['name' => 'retry', 'active' => true]]])['feature'];
    eq(['test', 'station', 'retry'], $names($tested));

    $moved = $st->options(['feature' => [['name' => 'retry', 'active' => true],
        ['name' => 'station', 'instance' => 'solar$eu'], ['name' => 'test', 'active' => true]]]);
    eq(['retry', 'test', 'station'], $names($moved['feature']));
    eq('solar$eu', $moved['feature'][2]['instance']);
    eq('/eu', $moved['prefix'] ?? null);
});

testcase('options_names_the_instance_from_a_top_level_instance_or_as', function () {
    foreach ([['instance' => 'solar$eu'], ['as' => 'solar$eu']] as $named) {
        $st = new Station(['config' => solarconfig([
            'solar' => ['options' => ['headers' => ['x-api-version' => '1']]],
            'solar$eu' => ['options' => ['prefix' => '/eu']],
        ])]);
        $built = $st->options(array_merge($named, ['suffix' => '.json']));
        $sdkopts = $built;
        unset($sdkopts['feature']);
        ksort($sdkopts);
        eq(['prefix' => '/eu', 'suffix' => '.json'], $sdkopts);

        $client = new FakeClient();
        $ctx = new FakeCtx($client, new FakeUtility(), $built, SDKCONFIG);
        $feature = adapter_feature($st, []);
        $client->features[] = $feature;
        $feature->init($ctx, $built['feature']['station']);
        eq(['solar$eu'], array_map(fn($p) => $p['name'], $st->plugins()));
    }
});

testcase('connect_and_adopt_hand_a_named_instance_its_options', function () {
    $st = new Station(['config' => solarconfig(['notes' => NOTES])]);
    $want = ['base' => 'http://127.0.0.1:9',
        'headers' => ['x-api-version' => '2022-06-28'], 'prefix' => '/v1'];
    foreach ([
        $st->connect(ClosedSDK::class, ['instance' => 'notes']),
        $st->adopt(ClosedSDK::class, ['instance' => 'notes']),
        $st->connect(ClosedSDK::class, ['feature' => ['station' => ['instance' => 'notes']]]),
    ] as $sdk) {
        $got = sdk_options($sdk);
        ksort($got);
        eq($want, $got);
    }

    // The caller wins per top-level key, as in build().
    $got = sdk_options($st->connect(ClosedSDK::class, [
        'as' => 'notes$', 'headers' => ['x-caller' => 'yes'], 'suffix' => '.json']));
    ksort($got);
    eq(['base' => 'http://127.0.0.1:9', 'headers' => ['x-caller' => 'yes'],
        'prefix' => '/v1', 'suffix' => '.json'], $got);
});

testcase('an_unnamed_connect_warns_that_options_cannot_reach', function () {
    $st = new Station(['config' => solarconfig(['solar' => [
        'options' => ['headers' => ['x-api-version' => '1']]]])]);
    $client = $st->connect(SelfBoundSDK::class, ['prefix' => '/mine']);
    ok(!array_key_exists('headers', $client->options));

    $warns = [];
    foreach ($st->events() as $e) {
        if ('solar' === ($e['plugin'] ?? null) && isset($e['meta']['warn'])) {
            $warns[] = $e['meta']['warn'];
        }
    }
    eq(1, count($warns));
    ok(str_contains($warns[0], '[headers]'), $warns[0]);
    ok(str_contains($warns[0], '{ instance: "solar" }'), $warns[0]);
});

testcase('an_undeclared_key_is_refused_only_when_strict', function () {
    $faults = check_features(['retry' => ['retires' => 5]],
        normalize_descriptor(SDKCONFIG, null)['descriptor']);
    eq(['retires'], array_map(fn($f) => $f['key'], $faults));

    $loose = ['features' => [['name' => 'retry', 'active' => false,
        'options' => ['retries' => 3], 'strict' => false]]];
    eq([], check_features(['retry' => ['retires' => 5]], $loose));
});

testcase('an_optspec_key_is_declared_and_type_checked', function () {
    $d = ['features' => [['name' => 'test', 'active' => false,
        'options' => ['active' => false],
        'optspec' => ['entity' => '`$MAP`', 'net' => '`$MAP`'], 'strict' => false]]];
    eq([], check_features(['test' => ['active' => true,
        'entity' => ['note' => []], 'net' => ['offline' => true]]], $d));
    // An empty php array is an empty map as well as an empty list.
    eq([], check_features(['test' => ['entity' => []]], $d));
    $faults = check_features(['test' => ['net' => 'offline']], $d);
    ok(str_contains($faults[0]['message'], 'expects map, but found string'),
        $faults[0]['message']);
    $faults = check_features(['test' => ['net' => [['b' => 1.0, 'a' => 2]]]], $d);
    ok(str_contains($faults[0]['message'], 'found list: [{"b":1,"a":2}]'),
        $faults[0]['message']);
});

testcase('a_native_callable_is_a_function_option', function () {
    $d = ['features' => [['name' => 'retry', 'active' => false,
        'options' => ['active' => false],
        'optspec' => ['sleep' => '`$FUNCTION`', 'label' => '`$STRING`'], 'strict' => false]]];
    foreach ([fn($ms) => $ms, function ($ms) { return $ms; }, strlen(...), \Closure::fromCallable('strlen')] as $sleep) {
        eq([], check_features(['retry' => ['sleep' => $sleep]], $d));
    }
    eq(1, count(check_features(['retry' => ['sleep' => 'fast']], $d)));
    // A callable string is a string, as struct's typify has it.
    eq([], check_features(['retry' => ['label' => 'strlen']], $d));
    eq(1, count(check_features(['retry' => ['label' => fn() => null]], $d)));
});

testcase('the_declared_order_reaches_the_constructor_as_init_order', function () {
    $config = SDKCONFIG;
    $config['feature']['cache'] = [];
    provide('solar', ['construct' => fn(array $o) => new FakeSDK($o), 'config' => $config]);
    $st = new Station(['config' => solarconfig(['solar' => ['feature' => [
        'retry' => ['retries' => 2],
        'test' => ['active' => true],
    ]]])]);
    $names = fn($client) => array_column($client->options['feature'], 'name');
    // test is the base, so it initialises first and station sits on it.
    eq(['test', 'station', 'retry'], $names($st->sdk('solar')));

    $tuned = $st->create('solar', ['feature' => [
        'retry' => ['retries' => 5], 'cache' => ['order' => ['before' => 'retry']]]]);
    eq(['test', 'station', 'retry', 'cache'], $names($tuned));
    eq(['active' => true, 'retries' => 5], byname($tuned->options['feature'])['retry']);

    $listed = $st->create('solar', ['feature' => [['name' => 'retry', 'retries' => 7]]]);
    eq(7, byname($listed->options['feature'])['retry']['retries']);
    $st->close();
});

testcase('sdk_takes_the_test_feature_options_its_optspec_declares', function () {
    $config = SDKCONFIG;
    $config['main']['slug'] = 'joplin';
    $config['feature'] = ['test' => [
        'options' => ['active' => false],
        'optspec' => ['entity' => '`$MAP`', 'net' => '`$MAP`'],
        'strict' => false, 'transport' => 'base']];
    provide('joplin', ['construct' => fn(array $o) => new ClosedSDK($o), 'config' => $config]);

    foreach ([['active' => true, 'entity' => ['note' => ['id' => 'n1']]],
              ['active' => true, 'net' => ['offline' => true]]] as $test) {
        (new Station(['config' => solarconfig(['joplin' => ['feature' => ['test' => $test]]])]))
            ->sdk('joplin');
    }

    $st = new Station(['config' => solarconfig(['joplin' => [
        'feature' => ['test' => ['entity' => 'note']]]])]);
    $e = raises(fn() => $st->sdk('joplin'), 'station_feature_option');
    ok(str_contains($e->getMessage(), 'expects map, but found string'), $e->getMessage());
});

// --- the carried adapter's place in a generated constructor (3.3) ---

class PlacementFeature
{
    public function __construct(public string $name)
    {
    }

    public function get_name(): string
    {
        return $this->name;
    }

    public function init(mixed $ctx, mixed $fopts): void
    {
        $inner = $ctx->utility->fetcher;
        if ('test' === $this->name) {
            $ctx->utility->fetcher = fn($c, $u, $d) => [['status' => 200, 'headers' => []], null];
        } elseif ('retry' === $this->name) {
            $ctx->utility->fetcher = function ($c, $u, $d) use ($inner) {
                PlacementSDK::$calls[] = 'retry';
                [$res, $err] = $inner($c, $u, $d);
                for ($i = 0; $i < 2 && null === $err && 503 === $res['status']; $i++) {
                    [$res, $err] = $inner($c, $u, $d);
                }
                return [$res, $err];
            };
        } else {
            $name = $this->name;
            $ctx->utility->fetcher = function ($c, $u, $d) use ($inner, $name) {
                PlacementSDK::$calls[] = $name;
                return $inner($c, $u, $d);
            };
        }
    }
}

/** @return list<string> */
function placement_order(array $fmap): array
{
    $names = array_values(array_filter(array_keys($fmap), 'is_string'));
    sort($names, SORT_STRING);
    if (in_array('test', $names, true)) {
        $names = array_merge(['test'], array_values(array_filter($names, fn($n) => 'test' !== $n)));
    }
    $si = array_search('station', $names, true);
    if (false !== $si) {
        array_splice($names, $si, 1);
        $ti = array_search('test', $names, true);
        array_splice($names, false === $ti ? 0 : $ti + 1, 0, ['station']);
    }
    return $names;
}

function placement_add(array &$features, object $f): void
{
    $fopts = property_exists($f, '_options') && is_array($f->_options) ? $f->_options : [];
    $before = $fopts['__before__'] ?? null;
    $after = $fopts['__after__'] ?? null;
    $replace = $fopts['__replace__'] ?? null;
    if (null !== $before || null !== $after || null !== $replace) {
        foreach ($features as $i => $ef) {
            $name = property_exists($ef, 'name') ? $ef->name : null;
            if ($before === $name) {
                array_splice($features, $i, 0, [$f]);
                return;
            }
            if ($after === $name) {
                array_splice($features, $i + 1, 0, [$f]);
                return;
            }
            if ($replace === $name) {
                $features[$i] = $f;
                return;
            }
        }
    }
    $features[] = $f;
}

/**
 * What an SDK generated without the station feature does when it is
 * constructed: make_options' feature order, the constructor's loops,
 * feature_add's anchors and feature_init, as sdkgen's php templates
 * write them. `$statuses` scripts the wire, one status per attempt.
 */
#[\AllowDynamicProperties]
class PlacementSDK
{
    public const CONFIG = [
        'main' => ['name' => 'taskpad', 'slug' => 'taskpad', 'version' => '1.0.0',
            'target' => 'php'],
        'feature' => ['cache' => ['strict' => false], 'retry' => ['strict' => false],
            'test' => ['strict' => false]],
        'options' => ['base' => 'http://api.test', 'auth' => ['prefix' => '']],
        'entity' => [],
    ];

    /** @var list<int> */
    public static array $statuses = [];

    /** @var list<string> */
    public static array $sent = [];

    /** @var list<string> */
    public static array $calls = [];

    public string $mode = 'live';
    public array $features = [];
    public array $options;
    private FakeUtility $utility;

    public function __construct(array $options)
    {
        $this->options = $options;
        // A list is init order as given; a map is ordered as above.
        $given = is_array($options['feature'] ?? null) ? $options['feature'] : [];
        $listed = [] !== $given && array_is_list($given);
        $fmap = $given;
        if ($listed) {
            $fmap = [];
            foreach ($given as $f) {
                $fmap[$f['name']] = array_diff_key($f, ['name' => true]);
            }
        }
        if (true === ($fmap['test']['active'] ?? null)) {
            $this->mode = 'test';
        }
        $this->utility = new FakeUtility();
        $this->utility->fetcher = function ($c, string $url, $def): array {
            self::$sent[] = $url;
            $status = self::$statuses[count(self::$sent) - 1] ?? 200;
            return [['status' => $status, 'headers' => []], null];
        };
        $ctx = new FakeCtx($this, $this->utility, $options, self::CONFIG);

        $extend = is_array($options['extend'] ?? null) ? $options['extend'] : [];
        $order = $listed ? array_column($given, 'name') : placement_order($fmap);
        foreach ($order as $fname) {
            if (true !== ($fmap[$fname]['active'] ?? null)) {
                continue;
            }
            if (!isset(self::CONFIG['feature'][$fname])) {
                foreach ($extend as $ef) {
                    if ($fname === $ef->get_name()) {
                        continue 2;
                    }
                }
            }
            placement_add($this->features, new PlacementFeature($fname));
        }
        foreach ($extend as $f) {
            placement_add($this->features, $f);
        }
        foreach ($this->features as $f) {
            $fopts = $fmap[$f->get_name()] ?? null;
            if (is_array($fopts) && true === ($fopts['active'] ?? null)) {
                $f->init($ctx, $fopts);
            }
        }
    }

    public function list(): mixed
    {
        $ctx = new FakeCtx($this, $this->utility, $this->options, self::CONFIG);
        $ctx->op = new FakeOp('todo', 'list');
        foreach ($this->features as $f) {
            if (method_exists($f, 'PrePoint')) {
                $f->PrePoint($ctx);
            }
        }
        [$res, $err] = ($this->utility->fetcher)($ctx, 'http://api.test/todo',
            ['method' => 'GET', 'headers' => []]);
        $ctx->result = new FakeResult(null === $err && 200 === $res['status'], $err);
        foreach ($this->features as $f) {
            if (method_exists($f, 'PreDone')) {
                $f->PreDone($ctx);
            }
        }
        return $res;
    }
}

/** @return list<string> */
function placement_names(object $client): array
{
    return array_map(fn($f) => $f->get_name(), $client->features);
}

/** @return list<array{0: string, 1: mixed}> */
function placement_wire(Station $st): array
{
    $out = [];
    foreach ($st->events() as $e) {
        if ('http' === $e['kind']) {
            $out[] = ['http', $e['http']['status']];
        } elseif ('op' === $e['kind']) {
            $out[] = ['op', $e['op']['outcome']];
        }
    }
    return $out;
}

function placement_case(array $statuses, callable $body): void
{
    PlacementSDK::$statuses = $statuses;
    PlacementSDK::$sent = [];
    PlacementSDK::$calls = [];
    putenv('TASKPAD_APIKEY=taskpad-key');
    try {
        $body();
    } finally {
        putenv('TASKPAD_APIKEY');
    }
}

testcase('adapter_anchor_after_test_when_active_else_before_the_first_by_name', function () {
    eq([], adapter_anchor(null));
    eq([], adapter_anchor([]));
    eq([], adapter_anchor(['station' => ['active' => true]]));
    eq(['__before__' => 'retry'], adapter_anchor(['retry' => ['active' => true]]));
    eq(['__before__' => 'cache'],
        adapter_anchor(['retry' => ['active' => true], 'cache' => ['active' => true]]));
    eq(['__before__' => 'retry'],
        adapter_anchor(['cache' => ['active' => false], 'retry' => ['active' => true]]));
    eq(['__before__' => 'timeout'],
        adapter_anchor(['station' => ['active' => true], 'timeout' => ['active' => true]]));
    eq(['__after__' => 'test'],
        adapter_anchor(['test' => ['active' => true], 'retry' => ['active' => true]]));
    eq(['__before__' => 'retry'],
        adapter_anchor(['test' => ['active' => false], 'retry' => ['active' => true]]));
    // sdkgen's ordered list form: list order is init order.
    eq(['__before__' => 'retry'], adapter_anchor([['name' => 'retry', 'active' => true]]));
    eq(['__before__' => 'retry'], adapter_anchor([['name' => 'retry', 'active' => true],
        ['name' => 'cache', 'active' => true]]));
    eq(['__after__' => 'test'], adapter_anchor([['name' => 'retry', 'active' => true],
        ['name' => 'test', 'active' => true]]));
    eq([], adapter_anchor([['name' => 'station', 'active' => true], ['name' => 'retry']]));
});

testcase('placement_live_with_retry_station_is_the_base_wrap', function () {
    placement_case([503, 200], function () {
        $st = new Station(['config' => null]);
        $client = $st->connect(PlacementSDK::class,
            ['feature' => ['retry' => ['active' => true]]]);
        eq(['station', 'retry'], placement_names($client));
        $client->list();
        eq(2, count(PlacementSDK::$sent));
        eq([['http', 503], ['http', 200], ['op', 'ok']], placement_wire($st));
        $st->close();
    });
});

testcase('placement_live_with_two_features_before_the_first_by_name', function () {
    placement_case([], function () {
        $st = new Station(['config' => null]);
        $client = $st->adopt(PlacementSDK::class, ['feature' => [
            'retry' => ['active' => true], 'cache' => ['active' => true]]]);
        eq(['station', 'cache', 'retry'], placement_names($client));
        $st->close();
    });
});

testcase('placement_test_mode_station_sits_on_the_mock_transport', function () {
    placement_case([], function () {
        $st = new Station(['config' => null]);
        $client = $st->connect(PlacementSDK::class, ['feature' => [
            'test' => ['active' => true], 'retry' => ['active' => true]]]);
        eq(['test', 'station', 'retry'], placement_names($client));
        $st->close();
    });
});

testcase('placement_no_other_feature_station_alone', function () {
    placement_case([], function () {
        $st = new Station(['config' => null]);
        eq(['station'], placement_names($st->connect(PlacementSDK::class, [])));
        $st->close();
    });
});

testcase('placement_the_declarative_path_places_it_the_same_way', function () {
    placement_case([503, 200], function () {
        provide('taskpad', ['construct' => fn(array $o) => new PlacementSDK($o),
            'config' => PlacementSDK::CONFIG]);
        $st = new Station(['config' => ['station' => 1, 'profiles' => ['default' => [
            'sdk' => ['taskpad' => ['feature' => ['retry' => ['active' => true]]]]]]]]);
        $client = $st->sdk('taskpad');
        eq(['station', 'retry'], placement_names($client));
        $client->list();
        eq(2, count(PlacementSDK::$sent));
        eq([['http', 503], ['http', 200], ['op', 'ok']], placement_wire($st));
        $st->close();
    });
});

testcase('placement_a_declared_order_the_alphabet_disagrees_with_reaches_the_wire', function () {
    placement_case([200], function () {
        provide('taskpad', ['construct' => fn(array $o) => new PlacementSDK($o),
            'config' => PlacementSDK::CONFIG]);
        $st = new Station(['config' => ['station' => 1, 'profiles' => ['default' => [
            'sdk' => ['taskpad' => ['feature' => [
                'retry' => ['active' => true],
                'cache' => ['active' => true, 'order' => ['before' => 'retry']],
            ]]]]]]]);
        $client = $st->sdk('taskpad');
        eq(['station', 'retry', 'cache'], placement_names($client));
        $client->list();
        eq(['cache', 'retry'], PlacementSDK::$calls);
        $st->close();
    });
});

// --- the Station out of the SDK's options (design station.md 3.1) ---

const EXPOSURE_SECRET = 'exposure-key-101';

/**
 * An SDK generated without the station feature, reduced to what the
 * carried adapter touches: the options kept as given, extend features
 * initialised in order, and a transport that answers 200.
 */
#[\AllowDynamicProperties]
class ExposureSDK
{
    public const CONFIG = [
        'main' => ['name' => 'taskpad', 'slug' => 'taskpad', 'version' => '1.0.0',
            'target' => 'php'],
        'options' => ['base' => 'http://api.test', 'auth' => ['prefix' => '']],
        'entity' => [],
    ];

    public string $mode = 'live';
    public array $features = [];
    public array $options;
    private FakeUtility $utility;
    private FakeCtx $ctx;

    public function __construct(array $options)
    {
        $this->options = $options;
        $this->utility = new FakeUtility();
        $this->utility->fetcher = fn($c, $u, $d) => [['status' => 200, 'headers' => []], null];
        $this->ctx = new FakeCtx($this, $this->utility, $options, self::CONFIG);
        foreach ($options['extend'] ?? [] as $f) {
            $this->features[] = $f;
            $f->init($this->ctx, $options['feature'][$f->get_name()] ?? []);
        }
        $this->options = $this->ctx->options;
    }

    public function call(): array
    {
        $key = $this->ctx->options['apikey'] ?? null;
        return ($this->utility->fetcher)($this->ctx, 'http://api.test/todo',
            ['method' => 'GET', 'headers' => null === $key ? [] : ['authorization' => $key]]);
    }
}

function exposure_shows(mixed $value): string
{
    ob_start();
    var_dump($value);
    return print_r($value, true) . ob_get_clean();
}

function exposure_reaches_station(mixed $value, array &$seen = []): bool
{
    if ($value instanceof Station) {
        return true;
    }
    if (is_object($value)) {
        $id = spl_object_id($value);
        if (isset($seen[$id])) {
            return false;
        }
        $seen[$id] = true;
        $value = (array) $value;
    }
    if (is_array($value)) {
        foreach ($value as $v) {
            if (exposure_reaches_station($v, $seen)) {
                return true;
            }
        }
    }
    return false;
}

testcase('http_event_keeps_no_userinfo_of_a_url_reported_whole', function () {
    eq('https://h x/y', \Voxgig\Station\without_userinfo('https://u:s3cret@h x/y'));
    eq('https://h:99999/x', \Voxgig\Station\without_userinfo('https://u:p@h:99999/x'));
    eq('https://h x/y@z', \Voxgig\Station\without_userinfo('https://h x/y@z'));
    eq('/a@b', \Voxgig\Station\without_userinfo('/a@b'));

    $st = new Station(['config' => null]);
    $b = bind($st, fn($c, $u, $d) => [okres(), null]);
    $b['client']->mode = 'test';
    foreach (['https://u:s3cret@h x/y', 'https://u:p@h:99999/x'] as $url) {
        ($b['utility']->fetcher)($b['ctx'], $url, ['method' => 'GET', 'headers' => []]);
    }
    $shown = json_encode(array_values(array_map(fn($e) => $e['http'],
        array_filter($st->events(), fn($e) => 'http' === $e['kind']))));
    ok(!str_contains($shown, 's3cret'), $shown);
    ok(!str_contains($shown, 'u:p@'), $shown);
});

testcase('exposure_a_bound_clients_options_hold_no_secret_after_a_live_request', function () {
    putenv('TASKPAD_APIKEY=' . EXPOSURE_SECRET);
    try {
        $st = Station::open(['config' => null]);
        $client = $st->connect(ExposureSDK::class, []);
        [$res, $err] = $client->call();
        eq(null, $err);
        eq(200, $res['status']);

        ok(!str_contains(exposure_shows($client->options), EXPOSURE_SECRET), 'options');
        ok(!str_contains(exposure_shows($st), EXPOSURE_SECRET), 'station');
        ok(!exposure_reaches_station($client->options['feature']), 'the options reach no Station');
        $st->close();
    } finally {
        putenv('TASKPAD_APIKEY');
    }
});

/** A generated SDK's station feature, reduced to its binding call. */
#[\AllowDynamicProperties]
class InvertedSDK
{
    public string $mode = 'live';
    public array $features;
    public mixed $binding;

    public function __construct(array $options)
    {
        $this->features = [new FakeFeature('station')];
        $utility = new FakeUtility();
        $utility->fetcher = fn($c, $u, $d) => [['status' => 200, 'headers' => []], null];
        $ctx = new FakeCtx($this, $utility, $options, ExposureSDK::CONFIG);
        $this->binding = \Voxgig\Station\feature_binding($ctx, $options['feature']['station']);
    }
}

testcase('exposure_a_station_built_only_for_its_options_lives_to_bind', function () {
    $options = (function (): array {
        return (new Station(['config' => null]))->options([]);
    })();
    gc_collect_cycles();

    $client = new InvertedSDK($options);
    ok(null !== $client->binding, 'the options still reach their Station');
    ok(!str_contains(exposure_shows($options), 'broker'), 'the options dump none of its state');
});

testcase('exposure_the_callers_own_key_does_not_ride_the_activation_entry', function () {
    $st = Station::open(['config' => null]);
    $client = $st->adopt(ExposureSDK::class, ['apikey' => EXPOSURE_SECRET]);
    $client->call();

    ok(!str_contains(exposure_shows($client->options['feature']), EXPOSURE_SECRET), 'entry');
    ok(!str_contains(exposure_shows($st), EXPOSURE_SECRET), 'station');
    $st->close();
});

testcase('exposure_inverted_binding_the_options_hold_neither', function () {
    $st = Station::open(['config' => null]);
    $options = $st->options(['apikey' => EXPOSURE_SECRET]);

    ok(!array_key_exists('apikey', $options), 'construction takes the key out');
    ok(!str_contains(exposure_shows($options), EXPOSURE_SECRET), 'options');
    ok(!str_contains(exposure_shows($st), EXPOSURE_SECRET), 'station');
    ok(!exposure_reaches_station($options), 'the options reach no Station');
    $st->close();
});

// --- the three pieces station takes from voxgig/plugin ---

class Greeter
{
    public function __construct(public string $name)
    {
    }

    public function hello(): string
    {
        return 'hi ' . $this->name;
    }
}

function order_names(array $rows): array
{
    return array_map(fn ($r) => $r['name'], $rows);
}

testcase('plugin_a_name_outside_the_ref_grammar_orders_like_any_other', function () {
    eq(['Cache!', 'retry', 'two words'], order_names(resolve_order([
        'two words' => ['order' => ['after' => 'Cache!']],
        'Cache!' => [],
        'retry' => ['order' => ['before' => 'two words']],
    ])));

    // A constraint names a feature, and plugin would match a ref's name
    // part too.
    eq(['cache$eu', 'log', 'cache'], order_names(resolve_order([
        'cache$eu' => [],
        'log' => ['order' => ['before' => 'cache']],
        'cache' => [],
    ])));

    $err = raises(fn () => resolve_order([
        'x y' => ['order' => ['after' => 'z!']],
        'z!' => ['order' => ['after' => 'x y']],
    ]), 'station_feature_order');
    eq('station_feature_order: feature ordering constraints form a cycle among [x y, z!]',
        $err->getMessage());
});

testcase('plugin_a_band_orders_by_its_value_and_keeps_it', function () {
    $rows = resolve_order([
        'far' => ['order' => ['band' => 1e12]],
        'test' => [],
        'station' => [],
        'retry' => ['order' => ['band' => 0.5]],
        'cache' => ['order' => ['band' => -3]],
        'log' => [],
        'flat' => ['order' => ['band' => 0.0]],
        'trace' => [],
    ]);
    eq([['cache', -3], ['log', 0], ['flat', 0.0], ['trace', 0], ['retry', 0.5],
        ['station', 100], ['test', 200], ['far', 1e12]],
        array_map(fn ($r) => [$r['name'], $r['band']], $rows));
});

testcase('plugin_a_code_supplied_block_hands_the_sdk_its_values_as_given', function () {
    Station::provide('solar', solarfactory());
    $agent = new Greeter('live');
    $calls = [];
    $st = new Station(['profile' => 'live', 'config' => [
        'station' => 1, 'profiles' => [
            'default' => ['api' => ['solar' => ['options' => ['agent' => new Greeter('base')]]]],
            'live' => ['sdk' => ['solar' => ['options' => [
                'agent' => $agent,
                'count' => function () use (&$calls): void {
                    $calls[] = 1;
                },
                'nested' => ['agent' => $agent],
            ]]]],
        ],
    ]]);
    $options = $st->sdk('solar')->options;
    ok($agent === $options['agent'], 'the object itself');
    ok($agent === $options['nested']['agent'], 'the nested object itself');
    ($options['count'])();
    eq([1], $calls);
    eq('hi live', $options['agent']->hello());
    $st->close();
});

testcase('plugin_a_profile_resolved_without_validation_refuses_a_key_no_ref_can_be', function () {
    foreach ([['sdk', 'bad key'], ['api', 'a b']] as [$kind, $key]) {
        $err = raises(fn () => resolve_profile(['station' => 1, 'profiles' => [
            'default' => [$kind => [$key => []]]]], 'default'), 'station_instance_api');
        ok(str_starts_with($err->getMessage(),
            'station_instance_api: profile "default" ' . $kind . ' "' . $key . '"'), $err->getMessage());
    }
});

testcase('plugin_every_map_valued_block_key_replaces_and_only_those', function () {
    $block = config_shape()['profiles']['`$CHILD`']['sdk']['`$CHILD`'];
    $mapish = function (mixed $v) use (&$mapish): bool {
        if (is_string($v)) {
            return '`$MAP`' === $v;
        }
        if (!is_array($v)) {
            return false;
        }
        if (!array_is_list($v)) {
            return true;
        }
        return 2 < count($v) && '`$NOF`' === $v[0]
            && [] !== array_filter(array_slice($v, 2), $mapish);
    };
    $maps = array_keys(array_filter($block, $mapish));
    sort($maps);
    $shape = array_keys(\Voxgig\Station\BLOCK_SHAPE);
    sort($shape);
    // Plugin merges a map deeply unless the shape says otherwise, so a
    // map-valued key missing here would widen an overlay silently.
    eq($maps, $shape);
    foreach ($maps as $k) {
        eq(['$MERGE' => 'replace'], \Voxgig\Station\BLOCK_SHAPE[$k], $k);
    }
});

// A generated SDK's sekreto requires the plugin the SDK carries beside
// it, at a path of its own, and loads first. station's order and ladder
// run on that copy, and no second copy loads.
testcase('plugin_station_takes_the_copy_an_sdk_carries', function () {
    \Voxgig\Station\plugin_load();
    $sekreto = dirname((string) (new \ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName(), 2);
    $plugin = dirname((string) (new \ReflectionFunction('Voxgig\Plugin\make_host'))->getFileName(), 2);
    $env = getenv();
    $env['PLUGIN_HOME'] = dirname($plugin);

    $tmp = sys_get_temp_dir() . '/station-sdk-plugin-' . getmypid();
    $carried = $tmp . '/feature/secrets';
    @mkdir($carried . '/sekreto/src', 0777, true);
    @mkdir($carried . '/plugin', 0777, true);
    try {
        foreach (glob($sekreto . '/src/*.php') ?: [] as $file) {
            $text = (string) file_get_contents($file);
            if ('Sekreto.php' === basename($file)) {
                $text = str_replace("require_once __DIR__ . '/Plugin.php';\nrequireplugin();\n",
                    "require_once __DIR__ . '/../../plugin/plugin.php';\n", $text, $n);
                eq(1, $n, 'sekreto requires plugin as it did');
            }
            file_put_contents($carried . '/sekreto/src/' . basename($file), $text);
        }
        foreach (glob($plugin . '/src/*.php') ?: [] as $file) {
            copy($file, $carried . '/plugin/' . basename($file));
        }

        $code = 'require ' . var_export($carried . '/sekreto/src/Sekreto.php', true) . ';'
            . 'require ' . var_export(__DIR__ . '/../src/Station.php', true) . ';'
            . '$st = new \Voxgig\Station\Station(["config" => ["station" => 1, "profiles" => ["default" => ['
            . '  "sdk" => ["pad" => ["options" => ["base" => "http://127.0.0.1:9"]]]]]]]);'
            . 'echo json_encode(array_map(fn ($r) => $r["name"], \Voxgig\Station\resolve_order(['
            . '  "log" => ["order" => ["after" => "cache"]], "cache" => []]))), "\n";'
            . 'echo json_encode(array_values(preg_grep("~/plugin/~", get_included_files())));';
        $proc = proc_open([PHP_BINARY, '-r', $code],
            [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, $tmp, $env);
        $out = (string) stream_get_contents($pipes[1]);
        $err = (string) stream_get_contents($pipes[2]);
        fclose($pipes[1]);
        fclose($pipes[2]);
        eq(0, proc_close($proc), $out . $err);
        [$order, $files] = explode("\n", $out, 2);
        eq('["cache","log"]', $order);
        $files = json_decode($files, true);
        ok([] !== $files);
        eq([], array_values(array_filter($files,
            fn (string $f) => !str_starts_with($f, realpath($carried . '/plugin') . '/'))));
    } finally {
        array_map('unlink', array_merge(glob($carried . '/sekreto/src/*') ?: [], glob($carried . '/plugin/*') ?: []));
        foreach ([$carried . '/sekreto/src', $carried . '/sekreto', $carried . '/plugin', $carried, $tmp . '/feature', $tmp] as $dir) {
            @rmdir($dir);
        }
    }
});

testcase('a_byte_that_is_not_utf8_is_written_as_the_replacement_character', function () {
    eq("{\"a\u{fffd}\":\"\u{fffd}\u{2028}/\"}", canonical_serialize(["a\xff" => "\xff\u{2028}/"]));
});

// Each text is node's JSON.stringify of the number, or its String().
testcase('a_number_is_written_as_the_canonical_writes_it', function () {
    $cases = [
        [9223372036854775807.0, '9223372036854776000'],
        [-9223372036854775808.0, '-9223372036854776000'],
        [9007199254740991.0, '9007199254740991'],
        [4611686018427387904.0, '4611686018427388000'],
        [18446744073709551615.0, '18446744073709552000'],
        [1e19, '10000000000000000000'],
        [1e20, '100000000000000000000'],
        [1e21, '1e+21'],
        [9.5e21, '9.5e+21'],
        [1.5e300, '1.5e+300'],
        [1.7976931348623157e308, '1.7976931348623157e+308'],
        [5e-324, '5e-324'],
        [2.0 ** -44, '5.684341886080802e-14'],
        [1e-7, '1e-7'],
        [-2.5e-10, '-2.5e-10'],
        [0.000001, '0.000001'],
        [0.1 + 0.2, '0.30000000000000004'],
        [123456.789, '123456.789'],
        [-123.456, '-123.456'],
        [1.5, '1.5'],
        [100.0, '100'],
        [0.0, '0'],
        [-0.0, '0'],
        [INF, 'null'],
        [-INF, 'null'],
        [NAN, 'null'],
        [PHP_INT_MAX, '9223372036854776000'],
        [PHP_INT_MIN, '-9223372036854776000'],
        [9007199254740993, '9007199254740992'],
        [100, '100'],
    ];
    foreach ($cases as [$num, $text]) {
        eq($text, canonical_serialize($num), $text);
    }

    $doc = parse_config('{ "station": 1, "least": 5e-324, "limit": 9223372036854775807, "over": 1e400, '
        . '"past": 18446744073709551615, "huge": 99999999999999999999999 }');
    eq('{"huge":1e+23,"least":5e-324,"limit":9223372036854776000,'
        . '"over":null,"past":18446744073709552000,"station":1}', canonical_serialize($doc));

    $strings = [[INF, 'Infinity'], [-INF, '-Infinity'], [NAN, 'NaN'],
        [PHP_INT_MAX, '9223372036854776000'], [0.1 + 0.2, '0.30000000000000004'],
        [1234567.5, '1234567.5'], [1e21, '1e+21'], [100.0, '100']];
    foreach ($strings as [$num, $text]) {
        eq($text, number_text($num), $text);
    }

    $d = normalize_descriptor([
        'main' => ['name' => 'Pad', 'slug' => 'pad', 'version' => 100.0, 'target' => 1e21],
        'options' => ['server' => ['port' => PHP_INT_MAX]],
    ])['descriptor'];
    eq(['100', '1e+21', '9223372036854776000'], [$d['version'], $d['target'], $d['server'][0]['value']]);
});

echo "\npass: $pass, fail: $fail\n";
exit(0 < $fail ? 1 : 0);
