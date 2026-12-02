package Voxgig::Station::Ref;

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(NAME_RULE TAG_RULE check_instance_name check_instance_tag);

# --- the instance ref grammar (design station.md 6.1) ---
#
# The ref grammar is the JOINT identity model's (station-and-plugin.md 2,
# plugin design 4): a name is a package-ish specifier, a tag is not - it
# MAY start with a digit, because auto-tagging assigns integer tags, and
# admits neither `@` nor `/`; both cap at 1024; the split is on the FIRST
# `$`, so `a$b$c` is a good name with a bad tag.
#
# `\z` rather than `$`, deliberately: perl's `$` also matches before a
# final newline, so `"stripe\n"` would pass a rule every other port
# rejects - and a registry key with a newline in it is a key nothing else
# can name.
my $REF_NAME_RE = qr{^[a-zA-Z@][a-zA-Z0-9.~_\-/]*\z};
my $REF_TAG_RE  = qr{^[a-zA-Z0-9.~_-]+\z};
my $REF_MAX     = 1024;

sub check_instance_name {
    my ($name) = @_;
    return 0 unless defined $name && !ref $name;
    return 0 if 0 == length($name) || $REF_MAX < length($name);
    return $name =~ $REF_NAME_RE ? 1 : 0;
}

sub check_instance_tag {
    my ($tag) = @_;
    return 0 unless defined $tag && !ref $tag;

    # The empty tag is an ordinary tag: the single-instance case writes
    # no tag and never learns tags exist.
    return 1 if 0 == length($tag);
    return 0 if $REF_MAX < length($tag);
    return $tag =~ $REF_TAG_RE ? 1 : 0;
}

use constant NAME_RULE => 'a name starts with a letter or `@` and uses '
  . '`[a-zA-Z0-9.~_-/]`, max 1024';

use constant TAG_RULE => 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024';

1;
