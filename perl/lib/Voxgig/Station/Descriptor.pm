package Voxgig::Station::Descriptor;

# The descriptor normalizer and canonical serializer (design station.md 4):
# a VIEW over the embedded config every generated SDK carries - never a
# second model. Legacy configs (no main.slug/version/target) get fixed
# sentinels plus a warning.
#
# A port of typescript/src/descriptor.ts, which is canonical. All data is
# string-keyed, matching the generated SDKs' config hashes and the
# conformance corpus. Perl scalars are untyped ('5' vs 5 indistinguishable
# by eye) and JSON booleans are objects, so the serializer leans on
# JSON::PP's SV-flag scalar encoding and emits booleans for anything
# boolean-shaped - including the vendored struct utility's TO_JSON-capable
# sentinels - rather than ever guessing from a string.

use strict;
use warnings;
use utf8;

use B ();
use JSON::PP ();
use POSIX ();
use Scalar::Util qw(blessed);

use Voxgig::Station::Error ();

use Exporter 'import';
our @EXPORT_OK = qw(
  SECRET_ORDINALS canonical_serialize check_secret envtoken normalize_descriptor
  secret_option secretname_default secretname_of string_text written_secret
);

# The ONLY way to build an env-var token in station, mirroring sdkgen's
# packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
# `secretname` corpus section pins the round-trip against sekreto's
# envkey() and sdkgen's envName() - the one place three grammars meet.
sub envtoken {
    my ($name) = @_;
    my $token = defined $name && !ref $name ? uc "$name" : '';
    $token =~ s/[^A-Z0-9]+/_/g;
    $token =~ s/^_+|_+$//g;
    return $token;
}

# The default sekreto name for a plugin (design station.md 5.1):
# envtoken(slug) lowercased, plus '.apikey'. sekreto's envkey() then
# yields exactly the env var the SDK's README documents:
# gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential, Basic's
# password, takes '.secret'.
sub secretname_default {
    my ( $slug, $index ) = @_;
    return lc( envtoken($slug) )
      . ( defined $index && !ref $index && 1 == $index ? '.secret' : '.apikey' );
}

# A string, as JSON reads one: a number that looks like a name is not.
sub _isstring {
    my ($val) = @_;
    return defined $val && !ref $val && !created_as_number($val) ? 1 : 0;
}

# A block's `secret` names credentials by position; a string is a list of one.
sub written_secret {
    my ( $secret, $index ) = @_;
    my $name =
        _islist($secret) ? $secret->[$index]
      : 0 == $index      ? $secret
      :                    undef;
    return _isstring($name) && '' ne $name ? "$name" : undef;
}

use constant SECRET_ORDINALS => [qw(first second)];

# A profile's `secret` and the station feature's option are checked alike:
# one name, or a list of at most two, each a name sekreto accepts.
# Voxgig::Station's bootstrap has loaded Voxgig::Sekreto by the first call.
sub check_secret {
    my ( $secret, $where ) = @_;
    my $valid = sub { _isstring( $_[0] ) && Voxgig::Sekreto::validname( $_[0] ) };

    if ( !_islist($secret) ) {
        return if $valid->($secret);
        Voxgig::Station::Error::fail( 'station_secret_name',
            $where . 'secret name rejected by sekreto: ' . canonical_serialize($secret) );
    }
    if ( @{ SECRET_ORDINALS() } < @$secret ) {
        Voxgig::Station::Error::fail( 'station_config_invalid',
                $where
              . 'secret lists '
              . scalar(@$secret)
              . ' secret names, but an instance has at most two credentials (§5.1)' );
    }
    for my $i ( 0 .. $#$secret ) {
        next if $valid->( $secret->[$i] );
        Voxgig::Station::Error::fail( 'station_secret_name',
                $where
              . SECRET_ORDINALS->[$i]
              . ' secret name rejected by sekreto: '
              . canonical_serialize( $secret->[$i] ) );
    }
    return;
}

# The station feature's own `secret` option: unset when undef or '', its
# default, and otherwise checked, since the SDK passes any value through.
sub secret_option {
    my ( $ref, $option ) = @_;
    return undef if !defined $option || ( !ref $option && '' eq $option );
    check_secret( $option, 'instance "' . $ref . '" feature "station" option "secret": ' );
    return $option;
}

# The option replaces the block's whole wherever it is set.
sub secretname_of {
    my ( $ref, $index, $secret, $option ) = @_;
    my $given = secret_option( $ref, $option );
    my $name = written_secret( defined $given ? $given : $secret, $index );
    return defined $name ? $name : secretname_default( $ref, $index );
}

# Best-effort slug from a camel name, for SDKs whose embedded config
# predates main.slug (design station.md 4 legacy sentinels). The hyphen
# caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
# 'voxgig-solardemo' - callers surface a warning event when this path is
# taken.
sub legacy_slug {
    my ($name) = @_;
    return defined $name && !ref $name ? lc "$name" : '';
}

sub _ismap  { return ref( $_[0] ) eq 'HASH' ? 1 : 0 }
sub _islist { return ref( $_[0] ) eq 'ARRAY' ? 1 : 0 }

# What String(value) gives in JavaScript, for a value JSON can hold.
sub string_text {
    my ($val) = @_;
    return 'null' unless defined $val;
    return $val ? 'true' : 'false' if _isbool($val);
    return join ',', map { defined $_ ? string_text($_) : '' } @$val if _islist($val);
    return '[object Object]' if _ismap($val);
    return created_as_number($val) ? number_text($val) : "$val";
}

# The text of a field for which 0 and false are none.
sub _textor {
    my ($val) = @_;
    return '' if !defined $val || ( _isbool($val) && !$val ) || ( created_as_number($val) && 0 == $val );
    return string_text($val);
}

sub _isbool {
    my ($val) = @_;
    return 0 unless defined $val && ref $val;
    return JSON::PP::is_bool($val)
      || ( blessed($val) && 'Voxgig::Struct::Bool' eq ref($val) ) ? 1 : 0;
}

# Is this value boolean-true? Handles JSON::PP booleans, the vendored
# struct utility's blessed booleans (both overload 'bool'), and plain
# scalars; non-boolean references never count as true.
sub _truthy {
    my ($val) = @_;
    return 0 if !defined $val;
    if ( ref $val ) {
        return ( $val ? 1 : 0 ) if blessed($val);
        return 0;
    }
    return $val ? 1 : 0;
}

sub _nonempty {
    my ($val) = @_;
    return defined $val && !ref $val && '' ne $val && !created_as_number($val) ? 1 : 0;
}

# A path parameter is written `:name`, or `{name}` as sdkgen writes it.
sub _param_of {
    my ($part) = @_;
    return undef unless defined $part && !ref $part;
    return substr( $part, 1 ) if 0 == index( $part, ':' );
    return substr( $part, 1, length($part) - 2 ) if $part =~ /\A\{.*\}\z/s;
    return undef;
}

# A type is a backticked struct sentinel, or a `$ONE` list of them.
sub _kind_of {
    my ($type) = @_;
    if ( _nonempty($type) ) {
        return $type =~ /\A`\$.*`\z/s
          ? substr( $type, 2, length($type) - 3 )
          : "$type";
    }
    if (   _islist($type)
        && 2 == @$type
        && _nonempty( $type->[0] )
        && '`$ONE`' eq $type->[0]
        && _islist( $type->[1] ) )
    {
        return join( '|', map { _kind_of($_) } @{ $type->[1] } );
    }
    return '';
}

my @CREDENTIAL_KINDS = qw(apikey bearer basic hmac);

# A JSON false, or a defined plain falsy scalar, as a generated SDK reads one.
sub _isfalse {
    my ($val) = @_;
    return 0 unless defined $val;
    return ( $val ? 0 : 1 ) if _isbool($val);
    return 0 if ref $val;
    return $val ? 0 : 1;
}

# sdkgen writes `auth.name` and `auth.in` only where they differ from a
# header named Authorization, and its newer configs `in` on the scheme alone.
sub _auth_of {
    my ( $config, $slug ) = @_;
    my $given  = _ismap( $config->{options} ) ? $config->{options}{auth} : undef;
    my $opts   = _ismap($given) ? $given : {};
    my $active = defined $given && !_isfalse( $opts->{active} ) ? 1 : 0;
    my $auth   = {
        active     => $active ? JSON::PP::true : JSON::PP::false,
        prefix     => _textor( $opts->{prefix} ),
        secretname => secretname_default($slug),
        credential => [],
    };
    return $auth unless $active;

    my $primary = _primary_scheme($config);
    $auth->{name} = "$opts->{name}" if _nonempty( $opts->{name} );
    my $where =
        _nonempty( $opts->{in} ) ? $opts->{in}
      : _ismap( $primary->{auth} ) ? $primary->{auth}{in}
      :                              undef;
    $auth->{in} = "$where" if _nonempty($where);

    $auth->{kind} = _credential_kind( $primary->{kind}, $opts, $where );

    my $needs = $config->{needs};
    my @options =
        _islist($needs) && @$needs ? map { string_text($_) } @$needs[ 0 .. ( @$needs > 1 ? 1 : 0 ) ]
      : 'basic' eq $auth->{kind} ? qw(apikey secret)
      :                            qw(apikey);
    $auth->{credential} = [
        map { +{ option => $options[$_], secretname => secretname_default( $slug, $_ ) } }
          0 .. $#options
    ];
    return $auth;
}

# The scheme whose `needs` are the config's, else the first.
sub _primary_scheme {
    my ($config) = @_;
    my @schemes =
      grep { _ismap($_) } @{ _islist( $config->{schemes} ) ? $config->{schemes} : [] };
    my $needs = canonical_serialize( $config->{needs} );
    my ($same) =
      grep { _islist( $_->{needs} ) && canonical_serialize( $_->{needs} ) eq $needs } @schemes;
    return $same // $schemes[0] // {};
}

sub _credential_kind {
    my ( $declared, $opts, $where ) = @_;
    return "$declared" if _nonempty($declared) && grep { $declared eq $_ } @CREDENTIAL_KINDS;
    return 'basic' if _isbool( $opts->{basic} ) && $opts->{basic};
    return 'bearer'
      if 'bearer' eq lc( _textor( $opts->{prefix} ) ) && ( !defined $where || 'header' eq $where );
    return 'apikey';
}

# Normalize a generated SDK's embedded config into descriptor v1 (design
# station.md 4). Returns ( \%descriptor, \@warnings ).
sub normalize_descriptor {
    my ( $config, $active_features ) = @_;

    my @warnings;
    $config = {} unless _ismap($config);
    my $main    = _ismap( $config->{main} )    ? $config->{main}    : {};
    my $options = _ismap( $config->{options} ) ? $config->{options} : {};

    my $name = _textor( $main->{name} );
    my $slug = defined $main->{slug} ? string_text( $main->{slug} ) : '';
    if ( '' eq $slug ) {
        $slug = legacy_slug($name);
        push @warnings,
          'descriptor: legacy config has no main.slug; derived "' . $slug
          . '" from the camel name - hyphens in the original name are lost';
    }

    my $version = defined $main->{version} ? string_text( $main->{version} ) : '0.0.0';
    my $target  = defined $main->{target}  ? string_text( $main->{target} )  : 'unknown';

    my @server;
    my $svr =
        _ismap( $options->{server} ) && _ismap( $options->{server}{variable} )
      ? $options->{server}{variable}
      : _ismap( $options->{server} ) ? $options->{server}
      :                                {};
    for my $key ( sort keys %$svr ) {
        push @server, { name => $key, value => string_text( $svr->{$key} ) };
    }

    my $auth = _auth_of( $config, $slug );

    my %entities;
    my $entdefs = _ismap( $config->{entity} ) ? $config->{entity} : {};
    for my $ename ( sort keys %$entdefs ) {
        my $ent = _ismap( $entdefs->{$ename} ) ? $entdefs->{$ename} : {};

        my %fields;
        for my $field ( @{ _islist( $ent->{fields} ) ? $ent->{fields} : [] } ) {
            next unless _ismap($field) && defined $field->{name};
            my $row = {
                kind => _nonempty( $field->{kind} )
                ? "$field->{kind}"
                : _kind_of( $field->{type} )
            };
            $row->{req} = JSON::PP::true
              if _isbool( $field->{req} ) && $field->{req};
            $fields{ string_text( $field->{name} ) } = $row;
        }

        my %ops;
        my $opdefs = _ismap( $ent->{op} ) ? $ent->{op} : {};
        for my $opname ( sort keys %$opdefs ) {
            my $op = _ismap( $opdefs->{$opname} ) ? $opdefs->{$opname} : {};
            my @points;
            for my $p ( @{ _islist( $op->{points} ) ? $op->{points} : [] } ) {
                next unless _ismap($p);
                my $orig  = _textor( $p->{orig} );
                my $point = {
                    method => _textor( $p->{method} ),
                    path   => '' eq $orig ? _textor( $p->{path} ) : $orig,
                    params => [
                        grep { defined $_ }
                        map  { _param_of($_) }
                          @{ _islist( $p->{parts} ) ? $p->{parts} : [] }
                    ],
                };
                $point->{select} = $p->{select} if defined $p->{select};
                push @points, $point;
            }
            $ops{$opname} = { points => \@points };
        }

        $entities{$ename} = { fields => \%fields, ops => \%ops };
    }

    # The features list gains `options` and `transport` (design station.md
    # 8.5, 8.4), because it was throwing away what the SDK already
    # embeds: `config.feature[name].options` is the feature's own
    # declared key set WITH TYPED DEFAULTS, which with `optspec` (typed
    # keys with no default) and `strict` is the schema 8.5 validates
    # against, and `transport` is the role 8.4 orders by.
    #
    # Both are already inside the SDK; the descriptor stops discarding
    # them. ADDITIVE, so descriptor v1 consumers are unaffected and the
    # existing `descriptor` corpus section passes unchanged.
    #
    # `transport` is CARRIED rather than inferred: the obvious signal, an
    # empty `hook: {}`, is wrong for station, which both wraps AND
    # dispatches hooks. Absent until sdkgen emits it, and 8.4's role
    # checks degrade to nothing until then rather than guessing.
    my @features;
    my $fdefs   = _ismap( $config->{feature} ) ? $config->{feature} : {};
    my $factive = _ismap($active_features)     ? $active_features   : {};
    for my $fname ( sort keys %$fdefs ) {
        my $fopts = $factive->{$fname};
        my $fdef  = _ismap( $fdefs->{$fname} ) ? $fdefs->{$fname} : {};
        my $row   = {
            name   => $fname,
            active => ( _ismap($fopts) && _truthy( $fopts->{active} ) )
            ? JSON::PP::true
            : JSON::PP::false,
        };
        $row->{options} = $fdef->{options} if _ismap( $fdef->{options} );
        $row->{optspec} = $fdef->{optspec} if _ismap( $fdef->{optspec} );
        $row->{strict}  = $fdef->{strict}  if _isbool( $fdef->{strict} );
        my $transport = defined $fdef->{transport} ? string_text( $fdef->{transport} ) : '';
        $row->{transport} = $transport if '' ne $transport;
        push @features, $row;
    }

    my $descriptor = {
        station  => 1,
        name     => $name,
        slug     => $slug,
        envtoken => envtoken($slug),
        version  => $version,
        target   => $target,
        base     => _textor( $options->{base} ),
        server   => \@server,
        auth     => $auth,
        entities => \%entities,
        features => \@features,
    };

    return ( $descriptor, \@warnings );
}

# Scalar encoding leans on JSON::PP: numbers by SV flags (never a string
# guess), minimal escaping matching JSON.stringify, booleans - including
# blessed TO_JSON-capable ones like the vendored struct utility's - as
# true/false, and unencodable values as null (allow_blessed).
my $SCALAR_JSON =
  JSON::PP->new->allow_nonref(1)->allow_blessed(1)->convert_blessed(1);

# Canonical serialization (design station.md 4): UTF-8, object keys sorted
# bytewise, no insignificant whitespace, minimal JSON escaping. The proxy
# dedupes registrations by a hash of this, so every language must produce
# identical bytes - the `canonical` corpus section carries the adversarial
# cases. Perl's sort compares strings by code point, which for decoded
# text equals UTF-8 bytewise order (UTF-8 preserves code-point order).
sub canonical_serialize {
    my ($value) = @_;

    return 'null' if !defined $value;

    my $r = ref $value;

    if ( '' eq $r ) {
        return _number_json($value) if created_as_number($value);
        my $out = _scalar_json($value);
        return $out =~ /\A["tf]/ ? $out : _number_json($value);
    }

    if ( 'ARRAY' eq $r ) {
        return '[' . join( ',', map { canonical_serialize($_) } @$value ) . ']';
    }

    if ( 'HASH' eq $r ) {
        return '{'
          . join( ',',
            map { _scalar_json("$_") . ':' . canonical_serialize( $value->{$_} ) }
            sort keys %$value )
          . '}';
    }

    return ( $value ? 'true' : 'false' ) if JSON::PP::is_bool($value);

    if ( blessed($value) ) {
        my $out = eval { $SCALAR_JSON->encode($value) };
        return defined $out ? $out : 'null';
    }

    # Everything else (code refs, bare scalar refs) is not data: null,
    # like the canonical port's fall-through.
    return 'null';
}

# JSON.stringify escapes a surrogate that has no partner.
sub _scalar_json {
    my $out = $SCALAR_JSON->encode( $_[0] );
    $out =~ s/([\x{D800}-\x{DFFF}])/sprintf '\\u%04x', ord $1/ge;
    return $out;
}

# JSON::PP's guess, which compares the number's text with its sum with 0,
# takes some whole doubles past 2^53 for strings.
sub created_as_number {
    my $flags = B::svref_2object( \$_[0] )->FLAGS;
    return $flags & ( B::SVf_IOK | B::SVf_NOK ) && !( $flags & B::SVf_POK );
}

# JSON.stringify writes null for a number that is not finite.
sub _number_json {
    my $text = number_text( $_[0] );
    return $text =~ /n/i ? 'null' : $text;
}

# String's text of the double nearest the number. Perl's own text keeps 15
# digits, which can name another number.
sub number_text {
    my $num = unpack 'd', pack 'd', $_[0];
    return 'NaN' if $num != $num;
    return 0 < $num ? 'Infinity' : '-Infinity' if 0 != $num * 0;

    my $sign = $num < 0 ? '-' : '';
    my ( $digits, $point ) = shortest_digits( abs $num );
    my $k = length $digits;

    return $sign . $digits . '0' x ( $point - $k ) if $k <= $point && $point <= 21;
    return $sign . substr( $digits, 0, $point ) . '.' . substr( $digits, $point )
      if 0 < $point && $point <= 21;
    return $sign . '0.' . '0' x -$point . $digits if -6 < $point && $point <= 0;

    my $exp = $point - 1;
    return $sign
      . substr( $digits, 0, 1 )
      . ( 1 < $k ? '.' . substr( $digits, 1 ) : '' )
      . ( 0 <= $exp ? 'e+' : 'e-' )
      . abs $exp;
}

# The fewest digits that read back as the number, and where the point
# falls among them: number = 0.digits x 10^point.
sub shortest_digits {
    my ($num) = @_;
    for my $places ( 0 .. 16 ) {
        my ( $mantissa, $exp ) = split /e/, sprintf '%.*e', $places, $num;
        ( my $digits = $mantissa ) =~ tr/.//d;
        my $scale = $exp - $places;
        my $read  = POSIX::strtod("${digits}e$scale");

        # A power of two has a narrower gap below it than above, so its
        # shortest digits can lie above it while the nearest lie below.
        if ( $read < $num ) {
            my $up = digits_up($digits);
            ( $digits, $read ) = ( $up, $num ) if $num == POSIX::strtod("${up}e$scale");
        }

        return ( $digits, length($digits) + $scale ) if $read == $num;
    }
}

sub digits_up {
    my ($digits) = @_;
    $digits =~ s/([0-8]?)(9*)\z/( '' eq $1 ? 1 : $1 + 1 ) . '0' x length $2/e;
    return $digits;
}

1;
