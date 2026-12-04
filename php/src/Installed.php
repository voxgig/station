<?php

declare(strict_types=1);

namespace Voxgig\Station;

/**
 * Where the application's Composer installed $name, or null outside one.
 * Composer is asked for the path, not left to autoload the library,
 * because a generated SDK may load its own copy by path, and PHP keeps one.
 */
function installed_home(string $name): ?string
{
    if (!class_exists(\Composer\InstalledVersions::class)
        || !\Composer\InstalledVersions::isInstalled($name)) {
        return null;
    }
    return \Composer\InstalledVersions::getInstallPath($name);
}
