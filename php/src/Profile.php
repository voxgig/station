<?php

/**
 * station.json lookup and profile resolution (design station.md 3.5).
 *
 * A port of typescript/src/profile.ts, which is canonical.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Descriptor.php';
require_once __DIR__ . '/Error.php';
require_once __DIR__ . '/Kind.php';
require_once __DIR__ . '/Plugin.php';
require_once __DIR__ . '/Sekreto.php';
require_once __DIR__ . '/Shape.php';

/**
 * station.json lookup: cwd upward to the repo root, then
 * ~/.voxgig/station.json (design station.md 3.5). A repo root is where
 * .git lives; with no repo the walk stops at the filesystem root.
 */
function find_config_file(?string $from = null): ?string
{
    $dir = $from ?? getcwd();
    $dir = false === $dir ? '.' : $dir;
    $dir = realpath($dir) ?: $dir;
    for (;;) {
        $candidate = $dir . DIRECTORY_SEPARATOR . 'station.json';
        if (file_exists($candidate)) {
            return $candidate;
        }
        $at_repo_root = file_exists($dir . DIRECTORY_SEPARATOR . '.git');
        $parent = dirname($dir);
        if ($at_repo_root || $parent === $dir) {
            break;
        }
        $dir = $parent;
    }
    $home = getenv('HOME') ?: '';
    if ('' !== $home) {
        $cand = $home . DIRECTORY_SEPARATOR . '.voxgig' .
            DIRECTORY_SEPARATOR . 'station.json';
        if (file_exists($cand)) {
            return $cand;
        }
    }
    return null;
}

/** @return array<string, mixed>|null */
function load_config(?string $from = null): ?array
{
    $file = find_config_file($from);
    if (null === $file) {
        return null;
    }
    $text = file_get_contents($file);
    if (false === $text) {
        return null;
    }
    // RFC 8259 8.1: the text is UTF-8. A byte order mark stays in the
    // text, where the JSON parse refuses it.
    if (1 !== preg_match('//u', $text)) {
        throw new StationError('station_config_invalid', 'station.json at ' . $file . ' is not UTF-8');
    }
    return parse_config($text, $file);
}

/**
 * A file that is not JSON is a CONFIG ERROR, not a raw parse error
 * escaping open(). Decoders disagree about an unpaired surrogate escape,
 * which I-JSON forbids, so the text is scanned before it is decoded.
 *
 * @return array<string, mixed>|null
 */
function parse_config(string $text, ?string $file = null): ?array
{
    $where = 'station.json' . (null === $file ? '' : ' at ' . $file);
    $literal = unpaired_surrogate($text);
    if (null !== $literal) {
        throw new StationError('station_config_invalid',
            $where . ' has an unpaired surrogate escape in ' . $literal);
    }
    try {
        $out = json_decode($text, true, 512, JSON_THROW_ON_ERROR);
    } catch (\JsonException $e) {
        throw new StationError('station_config_invalid',
            $where . ' is not valid JSON: ' . $e->getMessage());
    }
    if (str_contains($text, '\u0000') && zero_named($out)) {
        throw new StationError('station_config_invalid',
            $where . ' has a name that starts with \u0000, which PHP cannot hold');
    }
    // `[]` decodes as `{}` does, so the text tells the two apart.
    if (null !== $out && !str_starts_with(ltrim($text), '{')) {
        validate_config($out);
    }
    return $out;
}

// PHP refuses an object a property whose name starts with a zero byte, and
// struct's validate makes an object of each map.
function zero_named(mixed $value): bool
{
    foreach (is_array($value) ? $value : [] as $name => $one) {
        if (str_starts_with((string) $name, "\0") || zero_named($one)) {
            return true;
        }
    }
    return false;
}

/**
 * The first closed string literal, quotes included, holding a \u escape
 * for a surrogate that is not half of an escaped pair. Read by byte: no
 * byte of a multibyte character is a quote or a backslash.
 */
function unpaired_surrogate(string $text): ?string
{
    $start = -1;
    $unpaired = false;
    $n = strlen($text);
    for ($i = 0; $i < $n; $i++) {
        $c = $text[$i];
        if (-1 === $start) {
            if ('"' === $c) {
                $start = $i;
                $unpaired = false;
            }
        } elseif ('"' === $c) {
            if ($unpaired) {
                return substr($text, $start, $i + 1 - $start);
            }
            $start = -1;
        } elseif ('\\' === $c) {
            $unit = escaped_unit($text, $i);
            if (is_high_surrogate($unit) && is_low_surrogate(escaped_unit($text, $i + 6))) {
                $i += 11;
            } elseif (is_high_surrogate($unit) || is_low_surrogate($unit)) {
                $unpaired = true;
                $i += 5;
            } else {
                $i++;
            }
        }
    }
    return null;
}

function escaped_unit(string $text, int $at): int
{
    if ('\\u' !== substr($text, $at, 2)) {
        return -1;
    }
    $digits = substr($text, $at + 2, 4);
    return 1 === preg_match('/\A[0-9A-Fa-f]{4}\z/', $digits) ? (int) hexdec($digits) : -1;
}

function is_high_surrogate(int $unit): bool
{
    return 0xD800 <= $unit && $unit <= 0xDBFF;
}

function is_low_surrogate(int $unit): bool
{
    return 0xDC00 <= $unit && $unit <= 0xDFFF;
}

/**
 * Which side of the review boundary the config came from (design 6.3).
 *
 * `package` and `export` are honoured only from REPO-SCOPED config,
 * because a user-level file is outside the repo's review boundary and a
 * `package` key arriving from it names code to import. Everything else
 * in a user-level config still applies - this narrows one key rather
 * than distrusting the file.
 */
function config_scope(?string $from = null): string
{
    $file = find_config_file($from);
    if (null === $file) {
        return 'none';
    }
    $home = getenv('HOME') ?: '';
    if ('' === $home) {
        return 'repo';
    }
    $user = $home . DIRECTORY_SEPARATOR . '.voxgig' .
        DIRECTORY_SEPARATOR . 'station.json';
    return $file === $user ? 'user' : 'repo';
}

/**
 * Profile selection: VOXGIG_STATION_PROFILE, else the open() option,
 * else 'default' (design station.md 3.5 - env vars rank above
 * station.json but below open() opts; profile NAME selection follows the
 * same order with open() opts winning).
 */
function select_profile(?string $opt_profile = null): string
{
    if (null !== $opt_profile && '' !== $opt_profile) {
        return $opt_profile;
    }
    $env = getenv('VOXGIG_STATION_PROFILE');
    if (false !== $env && '' !== $env) {
        return $env;
    }
    return 'default';
}

/**
 * The api half of a ref is the substring before the first `$`, and an
 * untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
 * point: under the old free-form identity which api an instance used
 * was itself a merged value, so a port that got the phasing wrong
 * silently picked another api's defaults.
 */
function refapi(string $ref): string
{
    $at = strpos($ref, '$');
    return false === $at ? $ref : substr($ref, 0, $at);
}

/**
 * §3.3: a block merges shallow, one key at a time, and plugin merges maps
 * deeply unless the shape says otherwise. So every map-valued block key
 * replaces, and a test holds this list to the grammar.
 */
const BLOCK_SHAPE = [
    'options' => ['$MERGE' => 'replace'],
    'policy' => ['$MERGE' => 'replace'],
    'agent' => ['$MERGE' => 'replace'],
    'feature' => ['$MERGE' => 'replace'],
];

function ladder_blocks(mixed $src): ?array
{
    if (!is_array($src)) {
        return null;
    }
    $out = [];
    foreach ($src as $k => $v) {
        if (is_array($v)) {
            $out[$k] = ['options' => $v];
        }
    }
    return $out;
}

/** @return array<int, string> */
function sortedkeys(mixed ...$maps): array
{
    $keys = [];
    foreach ($maps as $m) {
        if (is_array($m)) {
            foreach (array_keys($m) as $k) {
                $keys[(string) $k] = true;
            }
        }
    }
    $out = array_keys($keys);
    sort($out);
    return $out;
}

/**
 * Merge the base profile ('default') with the selected overlay, on
 * plugin's option ladder: each `api` block is a definition default and
 * each `sdk` block an instance, in the base and then in the overlay.
 *
 * Design 3.3's total order for the two block levels, lowest first:
 *
 *   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
 *
 * PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
 * LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
 * namespace, then put instance over api" - that lets every instance
 * value beat every api value, so a production `api.stripe.policy` would
 * fail to override a default profile's `sdk.stripe$test.policy`,
 * silently keeping the wider allowlist in production.
 *
 * `secrets.providers` replaces wholesale, never merges (3.5, 5.2).
 *
 * @param mixed $config decoded station.json, or null
 * @return array{name: string, providers: array<int, mixed>, api: array<string, array<string, mixed>>, sdk: array<string, array<string, mixed>>}
 */
function resolve_profile(mixed $config, string $profile_name): array
{
    $profiles = is_array($config) && is_array($config['profiles'] ?? null)
        ? $config['profiles'] : [];
    $base = is_array($profiles['default'] ?? null) ? $profiles['default'] : [];
    $overlay = 'default' === $profile_name
        ? []
        : (is_array($profiles[$profile_name] ?? null) ? $profiles[$profile_name] : []);

    $providers = array_map(text_values(...),
        providers_of($overlay) ?? providers_of($base) ?? [['kind' => 'env']]);

    // Plugin raises its own error on a key outside the ref grammar, and a
    // profile resolved without validation must still refuse it as station.
    $faults = check_keys($config);
    if ([] !== $faults) {
        throw new StationError('station_instance_api', implode('; ', $faults));
    }

    plugin_load();
    $pname = 'default' === $profile_name ? '' : $profile_name;
    $ladder = function (string $ref, bool $instances) use ($base, $overlay, $pname): array {
        try {
            return \Voxgig\Plugin\resolve_options([
                'ref' => $ref,
                'shape' => BLOCK_SHAPE,
                'profile' => $pname,
                'doc' => [
                    'default' => ladder_blocks($base['api'] ?? null),
                    'instance' => $instances ? ladder_blocks($base['sdk'] ?? null) : null,
                    'profile' => [$pname => [
                        'default' => ladder_blocks($overlay['api'] ?? null),
                        'instance' => $instances ? ladder_blocks($overlay['sdk'] ?? null) : null,
                    ]],
                ],
            ]);
        } catch (\Voxgig\Plugin\PluginError $e) {
            throw new StationError('station_instance_api', $e->getMessage());
        }
    };

    // The api-level defaults in effect for this profile. A REPORT, not
    // an input to the instance merge below.
    $api = [];
    foreach (sortedkeys($base['api'] ?? null, $overlay['api'] ?? null) as $slug) {
        $api[$slug] = $ladder($slug, false);
    }

    // An api block declares no instance of its own (3.1), so the ref set
    // comes from the two `sdk` maps alone.
    $sdk = [];
    foreach (sortedkeys($base['sdk'] ?? null, $overlay['sdk'] ?? null) as $ref) {
        $merged = $ladder($ref, true);

        // Defaults are applied ONCE, to the fully merged instance. Had
        // the overlay block carried a synthesized `active` into the
        // merge, a one-key environment override would silently re-enable
        // an integration the base declared inactive.
        // The SAME table validate_config reads, at the OTHER moment
        // (Shape.php block_defaults). Plained on the way in: the
        // synthesized empty map is a validation spelling, and a resolved
        // instance is ordinary php data.
        foreach (block_defaults() as $k => $make) {
            if (!array_key_exists($k, $merged)) {
                $merged[$k] = plain($make());
            }
        }

        $sdk[$ref] = $merged;
    }

    checksecrets($sdk, $profile_name);

    return [
        'name' => $profile_name, 'providers' => $providers,
        'api' => $api, 'sdk' => $sdk,
    ];
}

/**
 * A configured secret name sekreto would reject is caught at profile
 * load, not first request (14 station_secret_name) - and then the
 * DERIVED names are checked for uniqueness, because envtoken is lossy:
 * it collapses any run of non-alphanumerics to `_`, so `stripe$test` and
 * an untagged instance of a `stripe-test` api both derive
 * `stripe_test.apikey` and would silently share one credential.
 *
 * Two instances that EXPLICITLY name one secret are not a collision -
 * that is the shared-key case the api-level `secret` exists for. Both
 * positions count, the second derived as `.secret` (§5.1).
 *
 * @param array<string, array<string, mixed>> $sdk
 */
function checksecrets(array $sdk, string $profile_name): void
{
    $refs = array_map('strval', array_keys($sdk));
    sort($refs, SORT_STRING);

    foreach ($refs as $ref) {
        $secret = $sdk[$ref]['secret'] ?? null;
        if (null !== $secret) {
            check_secret($secret, 'profile "' . $profile_name . '" sdk "' . $ref . '": ');
        }
    }

    // Every first name before any second, so a collision of first names
    // reads the same whatever the second names hold.
    $seen = [];
    foreach (array_keys(SECRET_ORDINALS) as $index) {
        foreach ($refs as $ref) {
            $written = written_secret($sdk[$ref]['secret'] ?? null, $index);
            $derived = null === $written;
            $name = $written ?? secretname_default($ref, $index);

            $prior = $seen[$name] ?? null;
            if (null !== $prior && ($derived || $prior['derived'])) {
                throw new StationError('station_secret_collision', $prior['ref'] === $ref
                    ? 'profile "' . $profile_name . '": instance "' . $ref . '" resolves ' .
                        'both its credentials to secret name "' . $name . '", so they ' .
                        'would be one value; name the second explicitly too, as a list (§5.1)'
                    : 'profile "' . $profile_name . '": instances ' . credential_of($prior) .
                        ' and ' . credential_of(['ref' => $ref, 'index' => $index]) .
                        ' both resolve to secret name "' . $name . '", so they would share ' .
                        'one credential; name it explicitly on each, or at the api level ' .
                        'to share it deliberately (§5.1)');
            }
            if (null === $prior) {
                $seen[$name] = ['ref' => $ref, 'index' => $index, 'derived' => $derived];
            }
        }
    }
}

/** @param array{ref: string, index: int} $at */
function credential_of(array $at): string
{
    return '"' . $at['ref'] . '"' . (0 === $at['index'] ? '' : ' (second credential)');
}

/** @return array<int, mixed>|null */
function providers_of(mixed $profile): ?array
{
    $secrets = is_array($profile) ? ($profile['secrets'] ?? null) : null;
    if (!is_array($secrets)) {
        return null;
    }
    $p = $secrets['providers'] ?? null;
    return is_array($p) && array_is_list($p) ? $p : null;
}

/** A credential is text, and sekreto's memory store casts one as PHP does. */
function text_values(mixed $provider): mixed
{
    if (is_array($provider) && is_map($provider['values'] ?? null)) {
        $provider['values'] = array_map(
            fn($value) => null === $value ? null : string_text($value), $provider['values']);
    }
    return $provider;
}

/**
 * The block that governs an instance: its own, else its api's.
 *
 * @param array<string, mixed> $profile
 * @return array<string, mixed>|null
 */
function block_of(array $profile, string $ref): ?array
{
    $own = $profile['sdk'][$ref] ?? null;
    if (null !== $own) {
        return $own;
    }
    return $profile['api'][refapi($ref)] ?? null;
}

/**
 * 3.5 for a named instance: the block's `options`, then its `base`
 * (steps 3-6), under the caller's options (step 9), per top-level key.
 *
 * @param array<string, mixed>|null $block
 * @param array<string, mixed>|null $opts
 * @return array<string, mixed>
 */
function instance_options(?array $block, ?array $opts = null): array
{
    $out = is_array($block['options'] ?? null) ? $block['options'] : [];
    if (null !== ($block['base'] ?? null)) {
        $out['base'] = $block['base'];
    }
    foreach ($opts ?? [] as $k => $v) {
        $out[$k] = $v;
    }
    return $out;
}
