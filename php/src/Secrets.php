<?php

/**
 * The secret broker (design station.md 5): sekreto resolves, station
 * places. The broker holds resolved values privately - they never enter
 * options, events, or captures; the SDK sees only the placeholder.
 *
 * A port of typescript/src/secrets.ts, which is canonical. Synchronous
 * throughout - the php SDK pipeline is synchronous, and so is sekreto's
 * php port.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Error.php';
require_once __DIR__ . '/Sekreto.php';

/**
 * Design 7.2: keyed by INSTANCE. Two live instances of one api MUST have
 * distinct placeholders or the injection seam cannot tell which
 * credential a header wants. For an untagged instance this is the api
 * slug, so the single-instance case is unchanged to the byte.
 */
function placeholder_for(string $name): string
{
    return '[station:' . $name . ']';
}

/** A Basic credential's one value: the Base64 of the first, a colon and the second. */
function basic_composite(string $first, string $second): string
{
    return base64_encode($first . ':' . $second);
}

/** Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX. */
function encode_query_value(string $value): string
{
    return rawurlencode($value);
}

function placeholder_match_at(string $text, int $at, int $end, string $placeholder): int
{
    $i = $at;
    $len = strlen($placeholder);
    for ($k = 0; $k < $len; $k++) {
        $ch = $placeholder[$k];
        if ($i < $end && $text[$i] === $ch) {
            $i++;
            continue;
        }
        $hex = substr($text, $i + 1, 2);
        if ($i + 3 <= $end && '%' === $text[$i] &&
            2 === strspn($hex, '0123456789abcdefABCDEF') && hexdec($hex) === ord($ch)) {
            $i += 3;
            continue;
        }
        return -1;
    }
    return $i - $at;
}

/**
 * The placeholder becomes the value in header values and in the URL
 * query, where an SDK percent-encodes it (any hex case) and the value is
 * encoded in turn. The path and fragment are never touched; the headers
 * are a copy.
 *
 * @param array<string, mixed>|null $headers
 * @return array{url: string, headers: array<string, mixed>}
 */
function substitute(string $url, ?array $headers, string $placeholder, string $value): array
{
    $out = $headers ?? [];
    if ('' === $placeholder) {
        return ['url' => $url, 'headers' => $out];
    }

    foreach ($out as $h => $v) {
        if (is_string($v) && str_contains($v, $placeholder)) {
            $out[$h] = str_replace($placeholder, $value, $v);
        }
    }

    $q = strpos($url, '?');
    $hash = strpos($url, '#');
    if (false === $q || (false !== $hash && $hash < $q)) {
        return ['url' => $url, 'headers' => $out];
    }
    $end = false === $hash ? strlen($url) : $hash;
    $encoded = encode_query_value($value);
    $query = '';
    for ($i = $q + 1; $i < $end;) {
        $n = placeholder_match_at($url, $i, $end, $placeholder);
        if (0 < $n) {
            $query .= $encoded;
            $i += $n;
        } else {
            $query .= $url[$i];
            $i++;
        }
    }
    return ['url' => substr($url, 0, $q + 1) . $query . substr($url, $end), 'headers' => $out];
}

/** Whether the placeholder is where substitute() would find it. */
function holds(string $url, ?array $headers, string $placeholder): bool
{
    if ('' === $placeholder) {
        return false;
    }
    foreach ($headers ?? [] as $v) {
        if (is_string($v) && str_contains($v, $placeholder)) {
            return true;
        }
    }
    $q = strpos($url, '?');
    $hash = strpos($url, '#');
    if (false === $q || (false !== $hash && $hash < $q)) {
        return false;
    }
    $end = false === $hash ? strlen($url) : $hash;
    for ($i = $q + 1; $i < $end; $i++) {
        if (0 < placeholder_match_at($url, $i, $end, $placeholder)) {
            return true;
        }
    }
    return false;
}

/**
 * The placeholder where the SDK placed no credential, by the proxy's
 * rules (fillCredential): a request that holds one keeps what it holds.
 * The headers are a copy.
 *
 * @param array{in: string, name: string, prefix: string}|false|null $place
 * @param array<string, mixed>|null $headers
 * @return array{url: string, defurl?: string, headers: array<string, mixed>}
 */
function fill(mixed $place, string $placeholder, string $url, ?string $defurl, ?array $headers): array
{
    $out = $headers ?? [];
    $filled = ['url' => $url, 'headers' => $out];
    if (null !== $defurl) {
        $filled['defurl'] = $defurl;
    }
    if (!is_array($place) || holds($url, $out, $placeholder) ||
        (null !== $defurl && holds($defurl, null, $placeholder))) {
        return $filled;
    }

    if ('query' === $place['in']) {
        $filled['url'] = fill_query($url, $place['name'], $placeholder);
        if (null !== $defurl) {
            $filled['defurl'] = fill_query($defurl, $place['name'], $placeholder);
        }
        return $filled;
    }

    if ('cookie' === $place['in']) {
        $pair = $place['name'] . '=' . $placeholder;
        $at = null;
        foreach (array_keys($out) as $h) {
            if (null === $at && 'cookie' === strtolower((string) $h)) {
                $at = $h;
            }
        }
        if (null === $at) {
            $out['cookie'] = $pair;
            $filled['headers'] = $out;
            return $filled;
        }
        $jar = is_string($out[$at]) ? $out[$at] : '';
        foreach (explode(';', $jar) as $c) {
            if (explode('=', trim($c))[0] === $place['name']) {
                return $filled;
            }
        }
        $out[$at] = '' === $jar ? $pair : $jar . '; ' . $pair;
        $filled['headers'] = $out;
        return $filled;
    }

    $name = strtolower($place['name']);
    $same = array_values(array_filter(array_keys($out),
        fn($h) => $name === strtolower((string) $h)));
    foreach ($same as $h) {
        if (is_string($out[$h]) && '' !== $out[$h]) {
            return $filled;
        }
    }
    foreach ($same as $h) {
        unset($out[$h]);
    }
    $out[$name] = '' === $place['prefix'] ? $placeholder : $place['prefix'] . ' ' . $placeholder;
    $filled['headers'] = $out;
    return $filled;
}

/** A URL holding a parameter of that name, as a form decoder reads it, keeps it. */
function fill_query(string $url, string $name, string $placeholder): string
{
    $hash = strpos($url, '#');
    $end = false === $hash ? strlen($url) : $hash;
    $q = strpos(substr($url, 0, $end), '?');
    if (false !== $q) {
        foreach (explode('&', substr($url, $q + 1, $end - $q - 1)) as $pair) {
            $cut = strpos($pair, '=');
            if ($name === form_decode(false === $cut ? $pair : substr($pair, 0, $cut))) {
                return $url;
            }
        }
    }
    $sep = false === $q ? '?' : ($q === $end - 1 ? '' : '&');
    return substr($url, 0, $end) . $sep . encode_query_value($name) . '=' .
        encode_query_value($placeholder) . substr($url, $end);
}

/** A key with a malformed escape names no parameter, as Go's ParseQuery skips it. */
function form_decode(string $text): ?string
{
    if (1 === preg_match('/%(?![0-9A-Fa-f]{2})/', $text)) {
        return null;
    }
    return urldecode($text);
}

/**
 * Every form of every value is matched against the original text and the
 * union of the matches redacted, so no replacement can hide another form.
 *
 * @param array<int, string> $values
 */
function redact_values(string $text, array $values): string
{
    $forms = [];
    foreach ($values as $value) {
        if ('' !== $value) {
            $forms[] = $value;
            $forms[] = encode_query_value($value);
        }
    }
    $reach = function (int $at) use ($text, $forms): int {
        $end = $at;
        foreach ($forms as $form) {
            $len = strlen($form);
            if ($at + $len > $end && substr($text, $at, $len) === $form) {
                $end = $at + $len;
            }
        }
        return $end;
    };

    $out = '';
    $size = strlen($text);
    for ($i = 0; $i < $size;) {
        $stop = $reach($i);
        if ($stop === $i) {
            $out .= $text[$i];
            $i++;
            continue;
        }
        for ($j = $i + 1; $j < $stop; $j++) {
            $stop = max($stop, $reach($j));
        }
        $out .= '[redacted]';
        $i = $stop;
    }
    return $out;
}

class SecretBroker
{
    private \Voxgig\Sekreto\Sekreto $sekreto;
    /**
     * Resident credentials construction took out, by INSTANCE and
     * position (design station.md 3.6).
     *
     * @var array<string, array<int, string>>
     */
    private array $overrides = [];
    /** @var array<string, string> */
    private array $cache = [];
    /**
     * Every value this broker ever held, for the exact-value scrub.
     *
     * @var array<int, string>
     */
    private array $held = [];

    /** @param array<int, mixed> $providers */
    /** Held values stay out of var_dump and print_r. */
    public function __debugInfo(): array
    {
        return [];
    }

    public function __construct(array $providers)
    {
        // Every plugin kind the loaded sekreto carries, because the profile,
        // not station, chooses the chain: sekreto keeps every kind but
        // dotenv/env/file/memory behind a plugin definition the caller passes
        // in, so without it a profile naming hashicorp or minivault fails at
        // open() with "unknown provider kind".
        $plugins = [...sekreto_plugins(), ...sekreto_stores()];
        $this->sekreto = new \Voxgig\Sekreto\Sekreto([
            'plugins' => $plugins,
            'providers' => $providers,
        ]);
    }

    public function hoist(string $instance, string $value, int $index = 0): void
    {
        $this->overrides[$instance][$index] = $value;
        $this->hold($value);
    }

    public function hoisted(string $instance, int $index = 0): bool
    {
        return isset($this->overrides[$instance][$index]);
    }

    /** A value the scrub keeps out of events and errors, never placed. */
    public function hold(mixed $value): void
    {
        if (is_string($value) && '' !== $value && !in_array($value, $this->held, true)) {
            $this->held[] = $value;
        }
    }

    /**
     * Resolve the value for an instance's secret name. Misses and store
     * errors keep sekreto's distinction (design station.md 5.2): a miss
     * is station_secret_no_value, a store that could not answer is
     * station_secret_error with sekreto's message intact - and never a
     * retry against a weaker store (sekreto owns the chain).
     *
     * OVERRIDES ARE KEYED BY INSTANCE; THE RESOLUTION CACHE IS KEYED BY
     * SECRET NAME (design 5.3). A hoisted credential belongs to the one
     * instance it was resident in, but a resolved VALUE belongs to the
     * name it was resolved for - so several instances sharing one
     * api-level `secret` cost one lookup rather than one each, and every
     * client an auto-tagged create() produces shares the declared
     * instance's entry instead of re-resolving per request. Keying the
     * cache by instance instead is the defect this replaces: at 26
     * instances over 20 apis it turns one store round-trip into 26.
     */
    public function value(string $instance, string $name, int $index = 0): string
    {
        if (isset($this->overrides[$instance][$index])) {
            return $this->overrides[$instance][$index];
        }
        if (isset($this->cache[$name])) {
            return $this->cache[$name];
        }

        try {
            $value = $this->sekreto->get($name);
        } catch (\Throwable $e) {
            if ($e instanceof \Voxgig\Sekreto\SekretoError &&
                str_contains($e->getMessage(), 'unknown secret')) {
                throw new StationError('station_secret_no_value',
                    'no store had "' . $name . '" for plugin "' . $instance . '"');
            }
            throw new StationError('station_secret_error', $e->getMessage());
        }

        $this->cache[$name] = $value;
        $this->hold($value);
        return $value;
    }

    /**
     * Exact-value scrub, deliberately WITHOUT sekreto's four-character
     * readability floor (design station.md 7 as revised): on boundaries
     * where the promise is absolute, every held value is scrubbed
     * whatever its length. sekreto's own redact() runs after, covering
     * values resolved by the underlying instance that station never held;
     * run first, its raw-value replacement could split an encoded form.
     */
    public function scrub(string $text): string
    {
        return $this->sekreto->redact(redact_values($text, $this->held));
    }

    /**
     * Drop caches so the next resolve asks the stores again (rotation
     * support rides on sekreto's refresh, design station.md 5.3).
     */
    public function refresh(): void
    {
        $this->cache = [];
        if (method_exists($this->sekreto, 'refresh')) {
            $this->sekreto->refresh();
        }
    }
}
