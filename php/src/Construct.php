<?php

/**
 * What station hands an SDK's constructor (design station.md 3.6, the
 * `construct` corpus section). Nothing is written into an SDK's options
 * after this.
 *
 * A port of typescript/src/construct.ts, which is canonical.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Kind.php';
require_once __DIR__ . '/Descriptor.php';

/** The names any sdkgen SDK has used for a credential option. */
const CREDENTIAL_OPTIONS = ['apikey', 'token', 'username', 'password', 'secret'];

/** What one construction took out, opaque to var_dump and print_r. */
final class Taken
{
    /** @param array<string, mixed> $values */
    public function __construct(public readonly array $values, public readonly bool $named)
    {
    }

    public function __debugInfo(): array
    {
        return [];
    }
}

/**
 * @param array<string, mixed>|null $auth
 * @return list<string>
 */
function credential_options(?array $auth): array
{
    if (null === $auth || empty($auth['active'])) {
        return [];
    }
    $out = [];
    foreach (is_listv($auth['credential'] ?? null) ? $auth['credential'] : [] as $c) {
        $out[] = string_text(mval($c, 'option') ?? '');
    }
    return $out;
}

/** Auth is switched off where the options' `auth` is null or not active. */
function switched_off(mixed $opts): bool
{
    if (!is_map($opts)) {
        return false;
    }
    $entries = map_entries($opts);
    if (array_key_exists('auth', $entries) && null === $entries['auth']) {
        return true;
    }
    return is_map($entries['auth'] ?? null) && false === mval($entries['auth'], 'active');
}

/**
 * The credential options taken out of `opts`, the options without them,
 * and, for a known API key or bearer token, the placeholder at each.
 *
 * @param array<string, mixed>|null $auth
 * @return array{options: array<string, mixed>, calleropts: array<string, mixed>, taken: array<string, mixed>}
 */
function strip(?array $auth, bool $known, mixed $opts, string $placeholder): array
{
    $ids = credential_options($auth);
    $signs = 'hmac' === ($auth['kind'] ?? null);
    $names = CREDENTIAL_OPTIONS;
    if ($known) {
        $names = array_values(array_unique(array_merge(CREDENTIAL_OPTIONS, $ids)));
        sort($names, SORT_STRING);
        $names = array_values(array_filter($names,
            fn($name) => !($signs && in_array($name, $ids, true))));
    }

    $options = is_map($opts) ? map_entries($opts) : [];
    $taken = [];
    foreach ($names as $name) {
        $out = take_out($options, explode('.', $name));
        if ($out['had']) {
            $options = $out['map'];
            $taken[$name] = $out['value'];
        }
    }

    $calleropts = $options;
    foreach (array_merge(CREDENTIAL_OPTIONS, ['key'], $known ? $ids : []) as $name) {
        $calleropts = take_out($calleropts, explode('.', $name))['map'];
    }

    $kind = $auth['kind'] ?? null;
    if ($known && null !== $auth && !empty($auth['active']) && !switched_off($opts) &&
        ('apikey' === $kind || 'bearer' === $kind)) {
        foreach ($ids as $id) {
            $options = put_in($options, explode('.', $id), $placeholder);
        }
    }

    return ['options' => $options, 'calleropts' => $calleropts, 'taken' => $taken];
}

/** @param array<string, mixed>|null $auth */
function rung_of(?array $auth, bool $switched, mixed $resolve = null): string
{
    if (null === $auth || empty($auth['active']) || 'hmac' === ($auth['kind'] ?? null) || $switched) {
        return 'none';
    }
    return 'proxy' === $resolve ? 'R2' : 'R1';
}

/**
 * What became of the values construction took out, once the instance's
 * auth is known, and which credential options the SDK still holds.
 *
 * @param array<string, mixed>|null $auth
 * @param array<string, mixed> $taken
 * @return array{hoisted: array<string, string>, dropped: list<string>, kept: list<string>}
 */
function classify(?array $auth, array $taken, mixed $options, string $placeholder, string $rung): array
{
    $ids = credential_options($auth);
    $hoisted = [];
    $dropped = [];
    $names = array_map('strval', array_keys($taken));
    sort($names, SORT_STRING);
    foreach ($names as $name) {
        $value = $taken[$name];
        if (!is_string($value) || '' === $value || $placeholder === $value) {
            continue;
        }
        if ('none' !== $rung && in_array($name, $ids, true)) {
            $hoisted[$name] = $value;
        } else {
            $dropped[] = $name;
        }
    }
    $kept = [];
    foreach ($ids as $id) {
        $value = option_value($options, $id);
        if (is_string($value) && '' !== $value && $placeholder !== $value) {
            $kept[] = $id;
        }
    }
    sort($kept, SORT_STRING);
    return ['hoisted' => $hoisted, 'dropped' => $dropped, 'kept' => $kept];
}

/**
 * Where the transport wrap puts the placeholder the SDK did not.
 *
 * @param array<string, mixed>|null $auth
 * @return array{in: string, name: string, prefix: string}|false
 */
function place_of(?array $auth, mixed $opts, string $rung): array|false
{
    if ('none' === $rung || null === $auth) {
        return false;
    }
    $given = is_map($opts) ? mval($opts, 'auth') : null;
    $own = is_map($given) ? map_entries($given) : [];
    $where = strtolower(string_text($auth['in'] ?? 'header'));
    $at = 'query' === $where || 'cookie' === $where ? $where : 'header';
    $name = descriptor_nonempty($own['name'] ?? null) ? $own['name']
        : (descriptor_nonempty($auth['name'] ?? null) ? $auth['name'] : 'Authorization');
    return [
        'in' => $at,
        'name' => 'header' === $at ? strtolower($name) : $name,
        'prefix' => is_string($own['prefix'] ?? null) ? $own['prefix'] : string_text($auth['prefix'] ?? ''),
    ];
}

/**
 * The whole construction step, as the corpus states it.
 *
 * @param array<string, mixed> $spec
 * @return array<string, mixed>
 */
function construct(array $spec, string $placeholder): array
{
    $auth = is_map($spec['auth'] ?? null) ? map_entries($spec['auth']) : null;
    $opts = $spec['opts'] ?? null;
    $stripped = strip($auth, true === ($spec['known'] ?? null), $opts, $placeholder);
    $rung = rung_of($auth, switched_off($opts), $spec['resolve'] ?? null);
    $sorted = classify($auth, $stripped['taken'], $stripped['options'], $placeholder, $rung);
    return [
        'calleropts' => $stripped['calleropts'],
        'dropped' => $sorted['dropped'],
        'hoisted' => $sorted['hoisted'],
        'kept' => $sorted['kept'],
        'options' => $stripped['options'],
        'place' => place_of($auth, $stripped['options'], $rung),
        'rung' => $rung,
    ];
}

/**
 * @param list<string> $keys
 * @return array{map: mixed, had: bool, value?: mixed}
 */
function take_out(mixed $map, array $keys): array
{
    $key = $keys[0];
    if (!is_map($map)) {
        return ['map' => $map, 'had' => false];
    }
    $entries = map_entries($map);
    if (!array_key_exists($key, $entries)) {
        return ['map' => $map, 'had' => false];
    }
    if (1 === count($keys)) {
        $value = $entries[$key];
        unset($entries[$key]);
        return ['map' => $entries, 'had' => true, 'value' => $value];
    }
    $inner = take_out($entries[$key], array_slice($keys, 1));
    if (!$inner['had']) {
        return ['map' => $map, 'had' => false];
    }
    if (is_map($inner['map']) && 0 === count(map_entries($inner['map']))) {
        unset($entries[$key]);
    } else {
        $entries[$key] = $inner['map'];
    }
    return ['map' => $entries, 'had' => true, 'value' => $inner['value']];
}

/**
 * @param list<string> $keys
 * @return array<string, mixed>
 */
function put_in(mixed $map, array $keys, mixed $value): array
{
    $key = $keys[0];
    $base = is_map($map) ? map_entries($map) : [];
    $base[$key] = 1 === count($keys) ? $value : put_in($base[$key] ?? null, array_slice($keys, 1), $value);
    return $base;
}

function option_value(mixed $options, string $id): mixed
{
    $at = $options;
    foreach (explode('.', $id) as $key) {
        if (!is_map($at) || !array_key_exists($key, map_entries($at))) {
            return null;
        }
        $at = map_entries($at)[$key];
    }
    return $at;
}
