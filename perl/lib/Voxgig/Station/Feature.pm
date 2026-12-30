package Voxgig::Station::Feature;

# Feature management (design station.md 8): the three-level merge, the
# constraint-and-band resolver, which is plugin's, and the
# descriptor-derived checker.
#
# A port of typescript/src/feature.ts, which is canonical. Voxgig::Plugin
# is located and loaded by Voxgig::Station's bootstrap before this
# module is used.
#
# ONE PERL NOTE, AND IT RUNS THROUGH THE WHOLE FILE: a perl hash has NO
# key order (`keys` is randomised per hash), and 8.4 makes declaration
# order load-bearing - it is the LAST tie-break of the feature order.
# So every map this module BUILDS is an insertion-ordered map
# (Voxgig::Station::Struct::ordered_map, struct's own tied hash), and
# every map it READS is walked through `mapkeys`, which answers
# insertion order where there is one and sorted keys where there is
# none. A config parsed from station.json carries its order (the
# reader is struct's); a config passed in code as a plain perl hash
# has none to carry, and falls back to sorted - this port's one
# behavioural divergence on 8.4's last tie-break, stated in README.md.

use strict;
use warnings;
use utf8;

use JSON::PP ();
use Scalar::Util qw(blessed looks_like_number);

use Voxgig::Station::Descriptor ();
use Voxgig::Station::Error ();
use Voxgig::Station::Struct qw(mapkeys ordered_map);

use Exporter 'import';
our @EXPORT_OK = qw(
  BAND_DEFAULT BAND_STATION BAND_TEST RESERVED_KEYS
  checkfeatures checkpin composefeatures defaultband featuremap featuresources
  mergefeatures resolveorder
);

sub _ismap  { return ref( $_[0] ) eq 'HASH' ? 1 : 0 }
sub _islist { return ref( $_[0] ) eq 'ARRAY' ? 1 : 0 }

# Exactly boolean false - a JSON::PP boolean or struct's own. A plain 0
# is a number, and `false !== 0` in the canonical, so it is not this.
sub _isfalse {
    my ($val) = @_;
    return 0 unless defined $val && ref $val;
    return 0
      unless JSON::PP::is_bool($val)
      || ( blessed($val) && 'Voxgig::Struct::Bool' eq ref($val) );
    return $val ? 0 : 1;
}

# ---------------------------------------------------------------------
# 8.3 - the merge
# ---------------------------------------------------------------------

# Reserved on a feature entry: not options, and never passed through to
# the SDK's own option map.
our @RESERVED_KEYS = ( 'active', 'order' );
my %RESERVED = map { $_ => 1 } @RESERVED_KEYS;

sub RESERVED_KEYS { return @RESERVED_KEYS }

# `feature` is the ONE key where 3.3's shallow-per-key rule is wrong:
# composition is the entire point, a fleet default plus a per-instance
# tweak. So it is a TWO-LEVEL merge - per feature name, then per option
# key - and NO DEEPER. A map-valued option REPLACES wholesale, which is
# what `{"$MERGE": {"deep": 2}}` states and what a port defaulting to a
# deep merge would silently get wrong.
#
# NO DEFAULTS ARE SYNTHESIZED HERE - the caller passes RAW blocks. An
# entry mentioned at one level with only a tuning key must NOT
# synthesize `active` and switch on a feature a broader level turned
# off. That is the 3.3 defect one level down.
sub mergefeatures {
    my ($sources) = @_;
    my $out = ordered_map();

    for my $src ( @{ _islist($sources) ? $sources : [] } ) {
        next unless _ismap($src);
        for my $name ( mapkeys($src) ) {
            my $entry = $src->{$name};
            if ( !_ismap($entry) ) { $out->{$name} = $entry; next }

            # Per option key, and NOT deeper.
            my $at = $out->{$name};
            if ( !_ismap($at) ) { $at = ordered_map(); $out->{$name} = $at }
            $at->{$_} = $entry->{$_} for mapkeys($entry);
        }
    }
    return $out;
}

# The six sources for one instance, in 3.3's order extended by the
# profile level:
#
#   1 base.feature            4 overlay.feature
#   2 base.api[<api>].feature 5 overlay.api[<api>].feature
#   3 base.sdk[<ref>].feature 6 overlay.sdk[<ref>].feature
#
# PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and within a profile
# the narrower block wins. Assembled here rather than at the call site
# so the order lives in exactly one place.
sub featuresources {
    my ( $base, $overlay, $api, $ref ) = @_;
    return [
        _at( $base,    undef, undef ),
        _at( $base,    'api', $api ),
        _at( $base,    'sdk', $ref ),
        _at( $overlay, undef, undef ),
        _at( $overlay, 'api', $api ),
        _at( $overlay, 'sdk', $ref ),
    ];
}

sub _at {
    my ( $level, $kind, $key ) = @_;
    return undef unless _ismap($level);
    return $level->{feature} unless defined $kind;
    my $map = $level->{$kind};
    return undef unless _ismap($map) && defined $key;
    my $block = $map->{$key};
    return _ismap($block) ? $block->{feature} : undef;
}

# ---------------------------------------------------------------------
# 8.4 - activation and order
# ---------------------------------------------------------------------

# `test` substitutes the base transport, so it takes the innermost band;
# `station` sits immediately outside it, pinned; everything else is band
# 0, outside station. HIGHER IS FURTHER IN.
#
# THE DEFAULT IS TODAY'S BEHAVIOUR EXPRESSED IN THE NEW MODEL rather
# than as a special case: a project that writes no `order` anywhere sees
# exactly today's nesting.
use constant BAND_DEFAULT => 0;
use constant BAND_STATION => 100;
use constant BAND_TEST    => 200;

sub defaultband {
    my ($name) = @_;
    return BAND_TEST    if 'test' eq $name;
    return BAND_STATION if 'station' eq $name;
    return BAND_DEFAULT;
}

# A feature named in the config is one you are ASKING for, so an entry
# with no `active` is active.
sub _active {
    my ($entry) = @_;
    return !_isfalse($entry) if !_ismap($entry);
    return !_isfalse( $entry->{active} );
}

# `before`/`after` take a feature name or a list of them, stringified.
sub _listof {
    my ($val) = @_;
    return [] unless defined $val;
    return [ map { defined $_ ? "$_" : '' } @{ _islist($val) ? $val : [$val] } ];
}

# Resolve the activation order: constraints, then bands, then the
# feature's position in the merged map.
#
# `before`/`after` are SATISFIED VACUOUSLY when the named feature is
# absent - `after: 'test'` loads fine in a project with no test feature,
# which is sdkgen's `__after__` behaviour kept rather than reinvented.
#
# Constraints beat bands; bands break ties no constraint decides;
# remaining ties break by declaration position, so the result is a
# stable topological sort with no alphabetical accident in it.
#
# Returns OUTERMOST FIRST, the direction plugin's chain composes in;
# composefeatures turns it into the constructor's init order.
sub resolveorder {
    my ($merged) = @_;
    $merged = {} unless _ismap($merged);

    my @names = grep { _active( $merged->{$_} ) } mapkeys($merged);
    my %at;
    $at{ $names[$_] } = $_ for 0 .. $#names;

    my @band = map { _bandof( $_, $merged->{$_} ) } @names;
    my @rank = _ranks(@band);

    # Plugin orders refs and a feature name need not be one: send
    # positions. It tells a number from a string by the scalar's flags,
    # so `pos` and the band are numbers no string context has touched.
    my @bindings;
    for my $i ( 0 .. $#names ) {
        my $order = _orderof( $merged->{ $names[$i] } );
        push @bindings,
          {
            ref   => 'f' . $i,
            pos   => 0 + $i,
            order => {
                band   => $rank[$i],
                after  => _positions( $order->{after},  \%at ),
                before => _positions( $order->{before}, \%at ),
            },
          };
    }

    my $refs;
    if ( !eval { $refs = Voxgig::Plugin::resolve_order( \@bindings ); 1 } ) {
        my $err = $@;
        die $err unless 'plugin_order_cycle' eq Voxgig::Plugin::codeof($err);
        my @stuck =
          sort map { $names[ substr( $_, 1 ) ] } @{ $err->{details}{cycle} };
        Voxgig::Station::Error::fail( 'station_feature_order',
            'feature ordering constraints form a cycle among ['
              . join( ', ', @stuck ) . ']' );
    }

    return [
        map {
            my $i = substr( $_, 1 );
            { name => $names[$i], band => $band[$i], entry => $merged->{ $names[$i] } }
        } @$refs
    ];
}

sub _orderof {
    my ($entry) = @_;
    my $order = _ismap($entry) ? $entry->{order} : undef;
    return _ismap($order) ? $order : {};
}

sub _bandof {
    my ( $name, $entry ) = @_;
    my $band = _orderof($entry)->{band};
    return _isnumber($band) ? 0 + $band : defaultband($name);
}

# An older plugin's band is an integer and station's is any number, so
# each band goes as its place among the distinct bands, counted by value.
sub _ranks {
    my @band = @_;
    my @levels;
    for my $one ( sort { $a <=> $b } @band ) {
        push @levels, $one unless @levels && $levels[-1] == $one;
    }
    return map {
        my $one = $_;
        scalar grep { $_ < $one } @levels
    } @band;
}

sub _positions {
    my ( $val, $at ) = @_;
    return [ map { 'f' . $at->{$_} } grep { exists $at->{$_} } @{ _listof($val) } ];
}

# Station's own position is PINNED and not orderable (8.4): an order
# that moves `station` away from immediately-outside-the-base is
# REJECTED, not honoured.
#
# The pin is INNERMOST, and the spelling matters. A chain composes with
# the FIRST binding outermost, so a pin written in sort terms - "station
# first" - would place every other wrapper between the adapter and the
# base: the exact inversion of the invariant, and one that would leave
# station's wire-truth events observing the wrong boundary while still
# looking ordered.
sub checkpin {
    my ($ordered) = @_;
    $ordered = [] unless _islist($ordered);

    my ($at) = grep { 'station' eq $ordered->[$_]{name} } 0 .. $#$ordered;
    return unless defined $at;

    my ($base) = grep { 'test' eq $ordered->[$_]{name} } 0 .. $#$ordered;
    my $want = defined $base ? $base - 1 : scalar(@$ordered) - 1;

    if ( $at != $want ) {
        Voxgig::Station::Error::fail( 'station_feature_order',
            'an ordering would move `station` away from immediately outside '
              . 'the base transport; its position is pinned innermost and is '
              . 'not orderable (§8.4)' );
    }
    return;
}

# Compose the resolved order into the ARRAY FORM the constructor takes.
# The resolver runs outermost first; the array is init order, innermost
# first, because each wrapper wraps what the earlier ones left.
sub composefeatures {
    my ($ordered) = @_;
    my @out;
    for my $row ( @{ _islist($ordered) ? $ordered : [] } ) {
        my $entry = _ismap( $row->{entry} ) ? $row->{entry} : {};
        my $out = ordered_map( name => $row->{name}, active => JSON::PP::true );
        for my $key ( mapkeys($entry) ) {
            next if $RESERVED{$key};
            $out->{$key} = $entry->{$key};
        }
        push @out, $out;
    }
    return [ reverse @out ];
}

# sdkgen's ordered list form of options.feature, or a map, as a map.
sub featuremap {
    my ($feature) = @_;
    return $feature if _ismap($feature);
    my $out = ordered_map();
    for my $f ( @{ _islist($feature) ? $feature : [] } ) {
        next unless _ismap($f) && defined $f->{name} && !ref $f->{name};
        my $entry = ordered_map();
        $entry->{$_} = $f->{$_} for grep { 'name' ne $_ } mapkeys($f);
        $out->{ $f->{name} } = $entry;
    }
    return $out;
}

# ---------------------------------------------------------------------
# 8.5 - the checker, derived from the descriptor
# ---------------------------------------------------------------------

# Check a merged feature map against the SDK'S OWN DECLARATION.
#
# The schema arrives with the FACTORY rather than with a live client
# (6.2), so this needs no construction and no network - which is what
# lets check() run it for every instance in CI.
#
# Derived from the descriptor, NEVER hand-written, so it cannot drift:
# when a feature gains an option, the next regeneration teaches station
# about it with no station change.
#
# SCALARS AGREE BY CONSTRUCTION; COMPOUND OPTIONS ARE KIND-CHECKED ONLY,
# and that limit is real and deliberate: an empty list default says
# nothing reliable about its element type and a nested map default says
# nothing about its value shapes.
#
# COLLECTS, never throws - the callers own the throw.
sub checkfeatures {
    my ( $merged, $descriptor ) = @_;
    my @faults;

    my $declared =
      ( _ismap($descriptor) && _islist( $descriptor->{features} ) )
      ? $descriptor->{features}
      : [];
    my %byname;
    for my $row (@$declared) {
        next unless _ismap($row);
        $byname{ defined $row->{name} ? "$row->{name}" : '' } = $row;
    }
    my @declarednames = sort keys %byname;

    $merged = {} unless _ismap($merged);
    for my $name ( sort keys %$merged ) {
        my $spec = $byname{$name};
        if ( !defined $spec ) {
            push @faults,
              {
                code    => 'station_feature_unknown',
                feature => $name,
                message => 'the SDK has no feature "' . $name . '"; it declares ['
                  . join( ', ', @declarednames ) . ']',
              };
            next;
        }

        my $entry = $merged->{$name};
        next unless _ismap($entry);
        my $defaults = _ismap( $spec->{options} ) ? $spec->{options} : {};
        my $typed    = _ismap( $spec->{optspec} ) ? $spec->{optspec} : {};
        my %declared = map { $_ => 1 } ( keys %$defaults, keys %$typed );
        my @declaredkeys = sort keys %declared;

        for my $key ( sort keys %$entry ) {
            next if $RESERVED{$key};

            if ( !$declared{$key} ) {

                # A feature the SDK does not close is $OPEN in its own
                # option spec, so refusing the key would be stricter than
                # the SDK.
                next unless _istrue( $spec->{strict} );
                push @faults,
                  {
                    code    => 'station_feature_option',
                    feature => $name,
                    key     => $key,
                    message => 'feature "' . $name . '" declares no option "'
                      . $key . '"; it declares [' . join( ', ', @declaredkeys ) . ']',
                  };
                next;
            }

            # sdkgen widens every declared option to admit null, and a null
            # default constrains nothing.
            next unless defined $entry->{$key};

            # The type outranks the default: sdkgen's option spec does too.
            my $want =
                exists $typed->{$key}      ? _speckinds( $typed->{$key} )
              : defined $defaults->{$key} ? [ _kindof( $defaults->{$key} ) ]
              :                             undef;
            my $got = _kindof( $entry->{$key} );
            if ( defined $want && !grep { $_ eq $got } @$want ) {
                push @faults,
                  {
                    code    => 'station_feature_option',
                    feature => $name,
                    key     => $key,
                    message => 'feature "' . $name . '" option "' . $key
                      . '" expects ' . join( ' or ', @$want ) . ', but found ' . $got . ': '
                      . Voxgig::Station::Descriptor::canonical_serialize( $entry->{$key} ),
                  };
            }
        }
    }

    return \@faults;
}

sub _istrue {
    my ($val) = @_;
    return 0 unless defined $val && ref $val;
    return 0
      unless JSON::PP::is_bool($val)
      || ( blessed($val) && 'Voxgig::Struct::Bool' eq ref($val) );
    return $val ? 1 : 0;
}

my %TOKEN_KIND = (
    MAP     => 'map',     LIST    => 'list',   ARRAY   => 'list',
    STRING  => 'string',  NUMBER  => 'number', INTEGER => 'number',
    DECIMAL => 'number',  BOOLEAN => 'boolean', FUNCTION => 'function',
    NULL    => 'null',    NIL     => 'null',
);

# The kinds an `optspec` type admits, or undef when it admits any.
# The fewest alternatives a `$NOF` count requires to admit a value.
sub _leastof {
    my ($count) = @_;
    my $least = _ismap($count) ? $count->{min} : $count;
    return ( defined $least && !ref $least && looks_like_number($least) )
      ? $least
      : 0;
}

sub _speckinds {
    my ($spec) = @_;
    if ( defined $spec && !ref $spec ) {
        return [ _kindof($spec) ] unless $spec =~ /\A`\$([A-Z]+)`\z/;
        return exists $TOKEN_KIND{$1} ? [ $TOKEN_KIND{$1} ] : undef;
    }

    if ( _islist($spec) && @$spec && defined $spec->[0] && !ref $spec->[0] ) {
        my ( $head, @rest ) = @$spec;
        # A value has one kind, so the alternatives bound it only when at
        # least one of them has to admit it.
        if ( '`$NOF`' eq $head ) {
            my ( $count, @alts ) = @rest;
            return undef if _leastof($count) < 1;
            my @kinds;
            for my $alt (@alts) {
                my $some = _speckinds($alt);
                return undef unless defined $some;
                for my $k (@$some) {
                    push @kinds, $k unless grep { $_ eq $k } @kinds;
                }
            }
            return \@kinds;
        }
        if ( '`$EXACT`' eq $head ) {
            my @kinds;
            for my $v (@rest) {
                my $k = _kindof($v);
                push @kinds, $k unless grep { $_ eq $k } @kinds;
            }
            return \@kinds;
        }
    }

    return [ _kindof($spec) ];
}

# THE FEATURE kindof - deliberately NOT the shape one (which must agree
# with struct's own spellings). Unifying the two would make one of them
# wrong.
my $SCALAR_JSON = JSON::PP->new->allow_nonref(1)->allow_blessed(1)->convert_blessed(1);

sub _kindof {
    my ($val) = @_;
    return 'null' if !defined $val;
    return 'boolean' if JSON::PP::is_bool($val);
    my $r = ref $val;
    return 'list' if 'ARRAY' eq $r;
    return 'map'  if 'HASH' eq $r;
    return 'function' if 'CODE' eq $r;
    return 'map'  if '' ne $r;
    return _isnumber($val) ? 'number' : 'string';
}

# A number by SV flags, never a guess from a string: JSON::PP encodes a
# numeric scalar bare and a string quoted, which is the same test the
# canonical serializer makes.
sub _isnumber {
    my ($val) = @_;
    return 0 if !defined $val || ref $val;
    my $enc = eval { $SCALAR_JSON->encode($val) };
    return ( defined $enc && $enc =~ /^-?[0-9][0-9.eE+-]*$/ ) ? 1 : 0;
}

1;
