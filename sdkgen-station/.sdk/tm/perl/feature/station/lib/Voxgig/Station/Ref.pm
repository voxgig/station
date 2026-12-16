package Voxgig::Station::Ref;

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(NAME_RULE TAG_RULE check_instance_name check_instance_tag);

# --- the instance ref grammar (design station.md 6.1) ---
#
# The joint ref grammar is plugin's: a name, then optionally `$` and a
# tag. The split is on the FIRST `$`, so `a$b$c` is a good name with a
# bad tag. Voxgig::Station's bootstrap loads Voxgig::Plugin before this
# module is used.
#
# Plugin tells a string from a number by the scalar's flags, and to a
# perl caller `as => 1` is the tag `1`, so each goes as a string.
sub check_instance_name {
    my ($name) = @_;
    return 0 unless defined $name && !ref $name;
    return Voxgig::Plugin::check_name("$name") ? 1 : 0;
}

sub check_instance_tag {
    my ($tag) = @_;
    return 0 unless defined $tag && !ref $tag;
    return Voxgig::Plugin::check_tag("$tag") ? 1 : 0;
}

use constant NAME_RULE => 'a name starts with a letter or `@` and uses '
  . '`[a-zA-Z0-9.~_-/]`, max 1024';

use constant TAG_RULE => 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024';

1;
