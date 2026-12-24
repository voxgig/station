<?php

/**
 * The allowlist, as station enforces it (design station.md 16, the
 * `allow` corpus section): the keys a generated SDK checks against its
 * own `allow.op`.
 *
 * A port of typescript/src/allow.ts, which is canonical. An operation is
 * ['entity' => ?string, 'name' => string, 'action' => ?string].
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Error.php';
require_once __DIR__ . '/Kind.php';

const RAW_OPS = ['direct', 'graphql'];

/** @param array<string, mixed>|null $op */
function allow_check(mixed $policy, ?array $op, ?string $method): string
{
    if (!is_map($policy)) {
        return 'ok';
    }
    $policy = map_entries($policy);
    if (null !== $op && is_listv($policy['op'] ?? null)) {
        $admitted = allow_entries($policy['op']);
        $any = false;
        foreach (op_keys($op) as $key) {
            $any = $any || isset($admitted[strtoupper($key)]);
        }
        if (!$any) {
            return 'station_op_allow';
        }
    }
    if (null !== $method && is_listv($policy['method'] ?? null)) {
        if (!isset(allow_entries($policy['method'])[strtoupper($method)])) {
            return 'station_method_allow';
        }
    }
    return 'ok';
}

/**
 * The keys an operation is admitted by, most specific first. Raw access
 * is admitted by its own name alone.
 *
 * @param array<string, mixed> $op
 * @return list<string>
 */
function op_keys(array $op): array
{
    $entity = $op['entity'] ?? null;
    $name = (string) ($op['name'] ?? '');
    if (null === $entity && in_array($name, RAW_OPS, true)) {
        return [$name];
    }
    $keys = [];
    if (null !== $entity) {
        $base = $entity . '.' . $name;
        if (null !== ($op['action'] ?? null)) {
            $keys[] = $base . ':' . $op['action'];
        }
        $keys[] = $base;
    }
    return array_merge($keys, [$name, '*']);
}

/**
 * The operation a context names, if it names one.
 *
 * @return array<string, string>|null
 */
function op_of(mixed $ctx): ?array
{
    $op = is_object($ctx) ? ($ctx->op ?? null) : null;
    $name = is_object($op) ? ($op->name ?? null) : null;
    if (!op_named($name)) {
        return null;
    }
    $req = 'data' === ($op->input ?? null) ? ($ctx->reqdata ?? null) : ($ctx->reqmatch ?? null);
    $action = mval($req, '$action');
    $out = [];
    if (op_named($op->entity ?? null)) {
        $out['entity'] = $op->entity;
    }
    $out['name'] = $name;
    if (is_string($action) && '' !== $action) {
        $out['action'] = $action;
    }
    return $out;
}

/** @param array<string, mixed>|null $op */
function allow_refusal(string $code, string $plugin, ?array $op, ?string $method): StationError
{
    return 'station_op_allow' === $code
        ? new StationError($code, 'operation "' . op_keys($op ?? ['name' => ''])[0] .
            '" denied by the allow.op policy of plugin "' . $plugin . '"')
        : new StationError($code, 'method "' . strtoupper((string) $method) .
            '" denied by the allow.method policy of plugin "' . $plugin . '"');
}

/**
 * @param list<mixed> $list
 * @return array<string, true>
 */
function allow_entries(array $list): array
{
    $out = [];
    foreach ($list as $e) {
        if (is_string($e) && '' !== trim($e)) {
            $out[strtoupper(trim($e))] = true;
        }
    }
    return $out;
}

/** An SDK names no entity as '' or, in older ones, '_'. */
function op_named(mixed $v): bool
{
    return is_string($v) && '' !== $v && '_' !== $v;
}
