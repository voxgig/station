<?php

declare(strict_types=1);

namespace Voxgig\Station;

require_once __DIR__ . '/Plugin.php';

/**
 * The joint ref grammar (§6.1) is plugin's: a name, then optionally `$`
 * and a tag.
 */
function check_instance_name(mixed $name): bool
{
    plugin_load();
    return \Voxgig\Plugin\check_name($name);
}

function check_instance_tag(mixed $tag): bool
{
    plugin_load();
    return \Voxgig\Plugin\check_tag($tag);
}

const NAME_RULE = 'a name starts with a letter or `@` and uses '
    . '`[a-zA-Z0-9.~_-/]`, max 1024';

const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024';
