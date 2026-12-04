<?php

/**
 * Locate and load voxgig/struct's php port, which validate_config needs
 * at open(), in the order Sekreto.php finds sekreto.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Installed.php';

function struct_home(string $marker = 'php/src/Struct.php'): string
{
    $cands = [
        installed_home('voxgig/struct'),
        getenv('STRUCT_HOME') ?: null,
        __DIR__ . '/../../../struct',
        __DIR__ . '/../../../../struct',
        '/workspace/struct',
        '/home/user/struct',
    ];

    foreach ($cands as $cand) {
        if (null !== $cand && file_exists($cand . '/' . $marker)) {
            return realpath($cand) ?: $cand;
        }
    }

    throw new \RuntimeException(
        'station: voxgig/struct (php) not found - set STRUCT_HOME'
    );
}

function struct_load(): void
{
    if (class_exists('\\Voxgig\\Struct\\Struct')) {
        return;
    }
    require_once struct_home() . '/php/src/Struct.php';
}
