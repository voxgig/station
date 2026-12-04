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

/** @return array<int, array<string, mixed>> */
function sekreto_plugins(): array
{
    sekreto_load();
    if (!function_exists('Voxgig\\Sekreto\\Plugins\\allplugins')) {
        // From the checkout the loaded core came from: each plugin file
        // requires that checkout's src/ by relative path.
        $core = (new \ReflectionClass(\Voxgig\Sekreto\Sekreto::class))->getFileName();
        require_once dirname((string) $core, 2) . '/plugins/plugins.php';
    }
    return \Voxgig\Sekreto\Plugins\allplugins();
}
