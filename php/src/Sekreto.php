<?php

/**
 * Locate and load voxgig/sekreto's php port: a copy already loadable,
 * else where the application's Composer installed it, else a checkout by
 * SEKRETO_HOME, then where a sibling checkout usually sits. And ask its two
 * stores over files so that one that cannot be read fails the lookup.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Installed.php';

function sekreto_load(): void
{
    if (class_exists('\\Voxgig\\Sekreto\\Sekreto')) {
        return;
    }

    $cands = [
        installed_home('voxgig/sekreto'),
        getenv('SEKRETO_HOME') ?: null,
        __DIR__ . '/../../../sekreto',
        __DIR__ . '/../../../../sekreto',
        '/workspace/sekreto',
        '/home/user/sekreto',
    ];

    foreach ($cands as $cand) {
        if (null !== $cand && file_exists($cand . '/php/src/Sekreto.php')) {
            require_once $cand . '/php/src/Sekreto.php';
            return;
        }
    }

    throw new \RuntimeException(
        'station: voxgig/sekreto (php) not found - set SEKRETO_HOME'
    );
}

/**
 * Every plugin kind the loaded copy of sekreto carries, from that copy:
 * each plugin file requires its own copy's src/ by relative path.
 *
 * @return array<int, array<string, mixed>>
 */
function sekreto_plugins(): array
{
    sekreto_load();
    if (function_exists('Voxgig\\Sekreto\\Plugins\\allplugins')) {
        return \Voxgig\Sekreto\Plugins\allplugins();
    }
    $core = (new \ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName();
    $dir = dirname((string) $core, 2) . '/plugins';
    if (is_file($dir . '/plugins.php')) {
        require_once $dir . '/plugins.php';
        return \Voxgig\Sekreto\Plugins\allplugins();
    }

    // The copy a generated SDK carries has no plugins.php, and only the
    // plugin files of the groups its model turned on.
    foreach (glob($dir . '/*.php') ?: [] as $file) {
        require_once $file;
    }
    $plugins = [];
    foreach (\Voxgig\Sekreto\PLUGIN_KINDS as $kind) {
        $define = 'Voxgig\\Sekreto\\Plugins\\' . $kind;
        if (function_exists($define)) {
            $plugins[] = $define();
        }
    }
    return $plugins;
}

/**
 * sekreto's `dotenv` and `file` stores, each asked by sekreto_ask(). A
 * definition named for a built-in kind replaces it.
 *
 * @return array<int, array<string, mixed>>
 */
function sekreto_stores(): array
{
    sekreto_load();
    return [
        \Voxgig\Sekreto\providerplugin('dotenv', fn(array $spec) => new class (
            $spec['file'] ?? '.env',
            $spec['prefix'] ?? null
        ) extends \Voxgig\Sekreto\DotenvProvider {
            public function __construct(private string $path, ?string $prefix)
            {
                parent::__construct($path, $prefix);
            }

            public function lookup(string $name): ?string
            {
                return sekreto_ask('dotenv', $this->path, fn() => parent::lookup($name));
            }
        }),
        \Voxgig\Sekreto\providerplugin('file', fn(array $spec) => new class (
            $spec['dir'] ?? '',
            $spec['prefix'] ?? null
        ) extends \Voxgig\Sekreto\FileProvider {
            public function __construct(private string $folder, private ?string $before)
            {
                parent::__construct($folder, $before);
            }

            public function lookup(string $name): ?string
            {
                $file = $this->folder . '/' . \Voxgig\Sekreto\Name::envkey($name, $this->before);
                return sekreto_ask('file', $file, fn() => parent::lookup($name));
            }
        }),
    ];
}

/**
 * A store's answer, null where its file is absent. sekreto knows an absent
 * file by the English message PHP records for it. An application's error
 * handler may take that message, so PHP's own stands in for it, and an
 * application's language may change it. PHP also calls a file behind a loop
 * of links absent, but that store cannot answer (design station.md 5.2).
 */
function sekreto_ask(string $kind, string $file, \Closure $lookup): ?string
{
    set_error_handler(null);
    try {
        try {
            $value = @$lookup();
        } catch (\Voxgig\Sekreto\SekretoError $err) {
            if (!sekreto_absent($err->getMessage())) {
                throw $err;
            }
            $value = null;
        }
        if (null === $value && @sekreto_loops($file)) {
            throw new \Voxgig\Sekreto\SekretoError(
                "sekreto: $kind provider cannot read $file: too many levels of links"
            );
        }
        return $value;
    } finally {
        restore_error_handler();
    }
}

/** Whether a message ends as the system words ENOENT or ENOTDIR, in the language set. */
function sekreto_absent(string $message): bool
{
    foreach (function_exists('posix_strerror') ? [2, 20] : [] as $errno) {
        if (str_ends_with($message, ': ' . posix_strerror($errno))) {
            return true;
        }
    }
    return false;
}

/** Whether a path that leads nowhere runs into a loop of links. */
function sekreto_loops(string $file): bool
{
    if (str_contains($file, '://')) {
        return false;
    }
    clearstatcache();
    $links = 0;
    for ($at = $file; !file_exists($at);) {
        $dir = dirname($at);
        if (is_link($at)) {
            if (40 < ++$links) {
                return true;
            }
            $to = (string) readlink($at);
            $whole = '\\' === DIRECTORY_SEPARATOR || str_starts_with($to, '/');
            $at = $whole ? $to : $dir . '/' . $to;
        } elseif ($dir === $at) {
            return false;
        } else {
            $at = $dir;
        }
    }
    return false;
}
