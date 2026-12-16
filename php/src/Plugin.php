<?php

/**
 * voxgig/plugin's php port, as sekreto loads it: sekreto requires plugin as
 * it loads, and the sekreto a generated SDK carries brings that SDK's copy,
 * so station takes whichever sekreto brought, and one copy serves both.
 */

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Sekreto.php';

function plugin_load(): void
{
    if (!function_exists('Voxgig\\Plugin\\make_host')) {
        sekreto_load();
    }
}
