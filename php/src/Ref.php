<?php

declare(strict_types=1);

namespace Voxgig\Station;

/**
 * The ref grammar is the JOINT identity model's (station-and-plugin.md
 * 2, plugin design 4): a name is a package-ish specifier
 * (`^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$`), a tag is not (`^[a-zA-Z0-9.~_-]+$`
 * or empty - it MAY start with a digit because auto-tagging assigns
 * integer tags, and admits neither `@` nor `/`); both cap at 1024; the
 * split is on the FIRST `$`, so `a$b$c` is a good name with a bad tag.
 */
const REF_NAME_RE = '/^[a-zA-Z@][a-zA-Z0-9.~_\-\/]*$/';
const REF_TAG_RE = '/^[a-zA-Z0-9.~_-]+$/';
const REF_MAX = 1024;

function check_instance_name(mixed $name): bool
{
    if (!is_string($name)) {
        return false;
    }
    if (0 === strlen($name) || REF_MAX < strlen($name)) {
        return false;
    }
    return 1 === preg_match(REF_NAME_RE, $name);
}

function check_instance_tag(mixed $tag): bool
{
    if (!is_string($tag)) {
        return false;
    }
    // The empty tag is an ordinary tag: the single-instance case writes
    // no tag and never learns tags exist.
    if (0 === strlen($tag)) {
        return true;
    }
    if (REF_MAX < strlen($tag)) {
        return false;
    }
    return 1 === preg_match(REF_TAG_RE, $tag);
}

const NAME_RULE = 'a name starts with a letter or `@` and uses '
    . '`[a-zA-Z0-9.~_-/]`, max 1024';

const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024';
