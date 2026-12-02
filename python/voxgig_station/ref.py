import re

# The ref grammar is the JOINT identity model's (station-and-plugin.md 2,
# plugin design 4): a name is a package-ish specifier
# (`^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$`), a tag is not (`^[a-zA-Z0-9.~_-]+$`
# or empty - it MAY start with a digit because auto-tagging assigns
# integer tags, and admits neither `@` nor `/`); both cap at 1024; the
# split is on the FIRST `$`, so `a$b$c` is a good name with a bad tag.
_REF_NAME_RE = re.compile(r'[a-zA-Z@][a-zA-Z0-9.~_\-/]*\Z')
_REF_TAG_RE = re.compile(r'[a-zA-Z0-9.~_-]+\Z')
_REF_MAX = 1024


def check_instance_name(name):
    if not isinstance(name, str):
        return False
    if 0 == len(name) or _REF_MAX < len(name):
        return False
    return _REF_NAME_RE.match(name) is not None


def check_instance_tag(tag):
    if not isinstance(tag, str):
        return False
    # The empty tag is an ordinary tag: the single-instance case writes
    # no tag and never learns tags exist.
    if 0 == len(tag):
        return True
    if _REF_MAX < len(tag):
        return False
    return _REF_TAG_RE.match(tag) is not None


NAME_RULE = ('a name starts with a letter or `@` and uses '
             '`[a-zA-Z0-9.~_-/]`, max 1024')

TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'
