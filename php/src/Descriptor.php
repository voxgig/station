<?php

/**
 * The descriptor normalizer and canonical serializer (design station.md 4):
 * a VIEW over the embedded config every generated SDK carries - never a
 * second model. Legacy configs (no main.slug/version/target) get fixed
 * sentinels plus a warning.
 *
 * A port of typescript/src/descriptor.ts, which is canonical. All data is
 * string-keyed associative arrays, matching the generated PHP SDKs' config
 * arrays and the conformance corpus.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Error.php';
require_once __DIR__ . '/Kind.php';
require_once __DIR__ . '/Sekreto.php';

/**
 * The ONLY way to build an env-var token in station, mirroring sdkgen's
 * packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
 * `secretname` corpus section pins the round-trip against sekreto's
 * envkey() and sdkgen's envName() - the one place three grammars meet.
 */
function envtoken(mixed $name): string
{
    $out = strtoupper((string) ($name ?? ''));
    $out = preg_replace('/[^A-Z0-9]+/', '_', $out) ?? '';
    return trim($out, '_');
}

/**
 * The default sekreto name for a plugin (design station.md 5.1):
 * envtoken(slug) lowercased, plus '.apikey'. sekreto's envkey() then
 * yields exactly the env var the SDK's README documents:
 * gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential, Basic's
 * password, takes '.secret'.
 */
function secretname_default(string $slug, ?int $index = null): string
{
    return strtolower(envtoken($slug)) . (1 === $index ? '.secret' : '.apikey');
}

/** A block's `secret` names credentials by position; a string is a list of one. */
function written_secret(mixed $secret, int $index): ?string
{
    $name = is_listv($secret) ? ($secret[$index] ?? null) : (0 === $index ? $secret : null);
    return is_string($name) && '' !== $name ? $name : null;
}

const SECRET_ORDINALS = ['first', 'second'];

/**
 * A profile's `secret` and the station feature's option are checked alike:
 * one name, or a list of at most two, each a name sekreto accepts.
 */
function check_secret(mixed $secret, string $where): void
{
    sekreto_load();
    if (!is_listv($secret)) {
        if (!\Voxgig\Sekreto\Name::valid($secret)) {
            throw new StationError('station_secret_name',
                $where . 'secret name rejected by sekreto: ' . jsonify($secret));
        }
        return;
    }
    if (count(SECRET_ORDINALS) < count($secret)) {
        throw new StationError('station_config_invalid',
            $where . 'secret lists ' . count($secret) . ' secret names, but an ' .
            'instance has at most two credentials (§5.1)');
    }
    foreach ($secret as $i => $name) {
        if (!\Voxgig\Sekreto\Name::valid($name)) {
            throw new StationError('station_secret_name',
                $where . SECRET_ORDINALS[$i] . ' secret name rejected by sekreto: ' .
                jsonify($name));
        }
    }
}

/**
 * The station feature's own `secret` option: unset when null or '', its
 * default, and otherwise checked, since the SDK passes any value through.
 */
function secret_option(string $ref, mixed $option): mixed
{
    if (null === $option || '' === $option) {
        return null;
    }
    check_secret($option, 'instance "' . $ref . '" feature "station" option "secret": ');
    return $option;
}

/** The option replaces the block's whole wherever it is set. */
function secretname_of(string $ref, int $index, mixed $secret = null, mixed $option = null): string
{
    return written_secret(secret_option($ref, $option) ?? $secret, $index)
        ?? secretname_default($ref, $index);
}

/**
 * Best-effort slug from a camel name, for SDKs whose embedded config
 * predates main.slug (design station.md 4 legacy sentinels). The hyphen
 * caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
 * 'voxgig-solardemo' - callers surface a warning event when this path is
 * taken.
 */
function legacy_slug(string $name): string
{
    return strtolower($name);
}

/**
 * Normalize a generated SDK's embedded config into descriptor v1
 * (design station.md 4). Returns ['descriptor' => ..., 'warnings' => ...].
 *
 * @param mixed $config          the SDK's embedded config array
 * @param mixed $active_features options['feature'] map (activation state)
 * @return array{descriptor: array<string,mixed>, warnings: string[]}
 */
function descriptor_nonempty(mixed $v): bool
{
    return is_string($v) && '' !== $v;
}

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
function descriptor_param_of(mixed $part): ?string
{
    if (!is_string($part)) {
        return null;
    }
    if (str_starts_with($part, ':')) {
        return substr($part, 1);
    }
    if (str_starts_with($part, '{') && str_ends_with($part, '}')) {
        return substr($part, 1, -1);
    }
    return null;
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
function descriptor_kind_of(mixed $type): string
{
    if (is_string($type)) {
        return str_starts_with($type, '`$') && str_ends_with($type, '`')
            ? substr($type, 2, -1) : $type;
    }
    if (is_array($type) && array_is_list($type) && 2 === count($type)
        && '`$ONE`' === $type[0] && is_array($type[1]) && array_is_list($type[1])) {
        return implode('|', array_map(fn($t) => descriptor_kind_of($t), $type[1]));
    }
    return '';
}

/**
 * sdkgen writes `auth.name` and `auth.in` only where they differ from a
 * header named Authorization, and its newer configs `in` on the scheme alone.
 *
 * @param array<string, mixed> $config
 * @return array<string, mixed>
 */
function descriptor_auth(array $config, string $slug): array
{
    $given = $config['options']['auth'] ?? null;
    $opts = is_map($given) ? map_entries($given) : [];
    $active = null !== $given && false !== ($opts['active'] ?? null);
    $auth = [
        'active' => $active,
        'prefix' => string_or_none($opts['prefix'] ?? null),
        'secretname' => secretname_default($slug),
        'credential' => [],
    ];
    if (!$active) {
        return $auth;
    }

    $primary = descriptor_primary_scheme($config);
    if (descriptor_nonempty($opts['name'] ?? null)) {
        $auth['name'] = $opts['name'];
    }
    $pauth = is_map($primary['auth'] ?? null) ? map_entries($primary['auth']) : [];
    $where = descriptor_nonempty($opts['in'] ?? null) ? $opts['in'] : ($pauth['in'] ?? null);
    if (descriptor_nonempty($where)) {
        $auth['in'] = $where;
    }

    $auth['kind'] = descriptor_credential_kind($primary['kind'] ?? null, $opts, $where);

    $needs = $config['needs'] ?? null;
    $options = is_listv($needs) && 0 < count($needs)
        ? array_map(fn($n) => string_text($n), array_slice($needs, 0, 2))
        : ('basic' === $auth['kind'] ? ['apikey', 'secret'] : ['apikey']);
    foreach ($options as $i => $option) {
        $auth['credential'][] = ['option' => $option, 'secretname' => secretname_default($slug, $i)];
    }
    return $auth;
}

/**
 * The scheme whose `needs` are the config's, else the first.
 *
 * @param array<string, mixed> $config
 * @return array<string, mixed>
 */
function descriptor_primary_scheme(array $config): array
{
    $schemes = [];
    foreach (is_listv($config['schemes'] ?? null) ? $config['schemes'] : [] as $s) {
        if (is_map($s)) {
            $schemes[] = map_entries($s);
        }
    }
    $needs = $config['needs'] ?? null;
    foreach ($schemes as $s) {
        if (is_listv($s['needs'] ?? null) && $s['needs'] === $needs) {
            return $s;
        }
    }
    return $schemes[0] ?? [];
}

/** @param array<string, mixed> $opts */
function descriptor_credential_kind(mixed $declared, array $opts, mixed $where): string
{
    if (in_array($declared, ['apikey', 'bearer', 'basic', 'hmac'], true)) {
        return $declared;
    }
    if (true === ($opts['basic'] ?? null)) {
        return 'basic';
    }
    $prefix = $opts['prefix'] ?? '';
    if ('bearer' === strtolower(is_string($prefix) ? $prefix : '') && (null === $where || 'header' === $where)) {
        return 'bearer';
    }
    return 'apikey';
}

function normalize_descriptor(mixed $config, mixed $active_features = null): array
{
    $warnings = [];
    $config = is_array($config) ? $config : [];
    $main = is_array($config['main'] ?? null) ? $config['main'] : [];
    $options = is_array($config['options'] ?? null) ? $config['options'] : [];

    $name = string_or_none($main['name'] ?? null);
    $slug = string_text($main['slug'] ?? '');
    if ('' === $slug) {
        $slug = legacy_slug($name);
        $warnings[] = 'descriptor: legacy config has no main.slug; derived "' .
            $slug . '" from the camel name - hyphens in the original name are lost';
    }

    $version = null === ($main['version'] ?? null) ? '0.0.0' : string_text($main['version']);
    $target = null === ($main['target'] ?? null) ? 'unknown' : string_text($main['target']);

    $server = [];
    $variable = $options['server']['variable'] ?? null;
    $svr = is_map($variable) ? map_entries($variable)
        : (is_array($options['server'] ?? null) ? $options['server'] : []);
    $skeys = array_map('strval', array_keys($svr));
    sort($skeys, SORT_STRING);
    foreach ($skeys as $k) {
        $server[] = ['name' => $k, 'value' => string_text($svr[$k])];
    }

    $auth = descriptor_auth($config, $slug);

    $entities = [];
    $entdefs = is_array($config['entity'] ?? null) ? $config['entity'] : [];
    $enames = array_map('strval', array_keys($entdefs));
    sort($enames, SORT_STRING);
    foreach ($enames as $ename) {
        $e = is_array($entdefs[$ename] ?? null) ? $entdefs[$ename] : [];

        $fields = [];
        foreach ((is_array($e['fields'] ?? null) ? $e['fields'] : []) as $f) {
            if (is_array($f) && null !== ($f['name'] ?? null)) {
                $kind = $f['kind'] ?? null;
                $field = ['kind' => descriptor_nonempty($kind)
                    ? $kind : descriptor_kind_of($f['type'] ?? null)];
                if (true === ($f['req'] ?? null)) {
                    $field['req'] = true;
                }
                $fields[string_text($f['name'])] = $field;
            }
        }

        $ops = [];
        $opdefs = is_array($e['op'] ?? null) ? $e['op'] : [];
        $opnames = array_map('strval', array_keys($opdefs));
        sort($opnames, SORT_STRING);
        foreach ($opnames as $opname) {
            $op = is_array($opdefs[$opname] ?? null) ? $opdefs[$opname] : [];
            $points = [];
            foreach ((is_array($op['points'] ?? null) ? $op['points'] : []) as $p) {
                if (!is_array($p)) {
                    continue;
                }
                $params = [];
                foreach ((is_array($p['parts'] ?? null) ? $p['parts'] : []) as $s) {
                    $param = descriptor_param_of($s);
                    if (null !== $param) {
                        $params[] = $param;
                    }
                }
                $orig = string_or_none($p['orig'] ?? null);
                $point = [
                    'method' => string_or_none($p['method'] ?? null),
                    'path' => '' === $orig ? string_or_none($p['path'] ?? null) : $orig,
                    'params' => $params,
                ];
                if (null !== ($p['select'] ?? null)) {
                    $point['select'] = $p['select'];
                }
                $points[] = $point;
            }
            $ops[$opname] = ['points' => $points];
        }

        $entities[$ename] = ['fields' => $fields, 'ops' => $ops];
    }

    // Design 7.4: the features list gains `options` and `transport`,
    // because it was throwing away what the SDK already embeds -
    // `config.feature[name].options` is the feature's own declared key
    // set WITH TYPED DEFAULTS, which is the schema 8.5 validates
    // against, and `transport` is the role 8.4 orders by. Both are
    // already inside the SDK; the descriptor stops discarding them.
    // ADDITIVE, so descriptor v1 consumers are unaffected and the
    // `descriptor` corpus section still passes unchanged.
    //
    // `transport` is CARRIED rather than inferred: the obvious signal,
    // an empty `hook: {}`, is wrong for station, which both wraps AND
    // dispatches hooks. Until sdkgen emits it the role checks degrade to
    // nothing rather than guessing.
    $features = [];
    $fdefs = is_array($config['feature'] ?? null) ? $config['feature'] : [];
    $factive = is_array($active_features) ? $active_features : [];
    $fnames = array_map('strval', array_keys($fdefs));
    sort($fnames, SORT_STRING);
    foreach ($fnames as $fname) {
        $fopts = $factive[$fname] ?? null;
        $fdef = is_array($fdefs[$fname] ?? null) ? $fdefs[$fname] : [];
        $row = [
            'name' => $fname,
            'active' => is_array($fopts) && true === ($fopts['active'] ?? null),
        ];
        $declopts = $fdef['options'] ?? null;
        if (is_array($declopts) && 0 < count($declopts) && !array_is_list($declopts)) {
            $row['options'] = $declopts;
        }
        $optspec = $fdef['optspec'] ?? null;
        if (is_array($optspec) && 0 < count($optspec) && !array_is_list($optspec)) {
            $row['optspec'] = $optspec;
        }
        if (is_bool($fdef['strict'] ?? null)) {
            $row['strict'] = $fdef['strict'];
        }
        $transport = string_text($fdef['transport'] ?? '');
        if ('' !== $transport) {
            $row['transport'] = $transport;
        }
        $features[] = $row;
    }

    $descriptor = [
        'station' => 1,
        'name' => $name,
        'slug' => $slug,
        'envtoken' => envtoken($slug),
        'version' => $version,
        'target' => $target,
        'base' => string_or_none($options['base'] ?? null),
        'server' => $server,
        'auth' => $auth,
        'entities' => $entities,
        'features' => $features,
    ];

    return ['descriptor' => $descriptor, 'warnings' => $warnings];
}

function digits_up(string $digits): string
{
    $i = strlen($digits);
    while (0 < $i && '9' === $digits[$i - 1]) {
        $digits[--$i] = '0';
    }
    if (0 === $i) {
        return '1' . $digits;
    }
    return substr($digits, 0, $i - 1) . ((int) $digits[$i - 1] + 1) . substr($digits, $i);
}

/**
 * The fewest digits that read back as the number, and where the point
 * falls among them: number = 0.digits x 10^point. PHP's own text of a
 * number keeps as many digits as an ini setting says.
 *
 * @return array{0: string, 1: int}
 */
function shortest_digits(float $num): array
{
    $digits = '';
    $scale = 0;
    for ($places = 0; $places <= 16; $places++) {
        [$mantissa, $exp] = explode('e', sprintf('%.' . $places . 'e', $num));
        $digits = (string) preg_replace('/\D/', '', $mantissa);
        $scale = (int) $exp - $places;
        $back = (float) ($digits . 'e' . $scale);
        // A power of two has a narrower gap below it than above, so its
        // shortest digits can lie above it while the nearest lie below.
        if ($back < $num) {
            $up = digits_up($digits);
            if ((float) ($up . 'e' . $scale) === $num) {
                $digits = $up;
                $back = $num;
            }
        }
        if ($back === $num) {
            break;
        }
    }
    return [$digits, strlen($digits) + $scale];
}

/**
 * Number::toString's text of the double nearest the number, which
 * JSON.stringify writes for a finite one.
 */
function number_text(int|float $value): string
{
    $num = (float) $value;
    if (is_nan($num)) {
        return 'NaN';
    }
    if (is_infinite($num)) {
        return 0 < $num ? 'Infinity' : '-Infinity';
    }
    $sign = $num < 0 ? '-' : '';
    [$digits, $point] = shortest_digits(abs($num));
    $k = strlen($digits);
    if ($k <= $point && $point <= 21) {
        return $sign . $digits . str_repeat('0', $point - $k);
    }
    if (0 < $point && $point <= 21) {
        return $sign . substr($digits, 0, $point) . '.' . substr($digits, $point);
    }
    if (-6 < $point && $point <= 0) {
        return $sign . '0.' . str_repeat('0', -$point) . $digits;
    }
    $exp = $point - 1;
    return $sign . $digits[0] . (1 < $k ? '.' . substr($digits, 1) : '') .
        (0 <= $exp ? 'e+' : 'e-') . abs($exp);
}

/** What String(value) gives in JavaScript, for a value JSON can hold. */
function string_text(mixed $value): string
{
    if (null === $value || is_bool($value)) {
        return json_encode($value);
    }
    if (is_int($value) || is_float($value)) {
        return number_text($value);
    }
    if (is_array($value) && array_is_list($value)) {
        return implode(',', array_map(fn($one) => null === $one ? '' : string_text($one), $value));
    }
    return is_array($value) || !(is_string($value) || $value instanceof \Stringable)
        ? '[object Object]' : (string) $value;
}

/** The text of a field for which 0 and false are none. */
function string_or_none(mixed $value): string
{
    return in_array($value, [null, false, 0, 0.0], true) ? '' : string_text($value);
}

// A string as JSON.stringify writes it, a byte that is not UTF-8 as U+FFFD.
const STRINGIFY = JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE
    | JSON_UNESCAPED_LINE_TERMINATORS | JSON_INVALID_UTF8_SUBSTITUTE;

/**
 * Canonical serialization (design station.md 4): UTF-8, object keys
 * sorted bytewise, no insignificant whitespace, minimal JSON escaping.
 * The proxy dedupes registrations by a hash of this, so every language
 * must produce identical bytes - the `canonical` corpus section carries
 * the adversarial cases.
 *
 * PHP's one representational gap: an empty map and an empty list are the
 * same value ([]), so an empty map serializes as '[]' - the same variance
 * the omni php port documents, and no descriptor field is an empty map
 * at the same path where another language would emit '{}' with data in it.
 */
function canonical_serialize(mixed $value): string
{
    if (null === $value || is_bool($value)) {
        return json_encode($value, JSON_THROW_ON_ERROR);
    }
    if (is_int($value) || is_float($value)) {
        return is_finite((float) $value) ? number_text($value) : 'null';
    }
    if (is_string($value)) {
        return json_encode($value, STRINGIFY);
    }
    if (is_array($value)) {
        if (array_is_list($value)) {
            $parts = [];
            foreach ($value as $v) {
                $parts[] = canonical_serialize($v);
            }
            return '[' . implode(',', $parts) . ']';
        }
        // Bytewise sort: PHP strcmp compares raw bytes, which for UTF-8
        // strings is exactly the byte-sequence order the spec pins.
        $keys = array_map('strval', array_keys($value));
        usort($keys, 'strcmp');
        $parts = [];
        foreach ($keys as $k) {
            $parts[] = json_encode($k, STRINGIFY) . ':' . canonical_serialize($value[$k]);
        }
        return '{' . implode(',', $parts) . '}';
    }
    if ($value instanceof \stdClass) {
        $vars = get_object_vars($value);
        if (0 === count($vars)) {
            // A deliberate map (the generated configs' (object)[] idiom)
            // keeps its map shape even when empty.
            return '{}';
        }
        return canonical_serialize($vars);
    }
    return 'null';
}
