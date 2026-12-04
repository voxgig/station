<?php

/**
 * Locate and load voxgig/sekreto's php port: a copy already loadable,
 * else where the application's Composer installed it, else a checkout by
 * SEKRETO_HOME, then where a sibling checkout usually sits.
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
