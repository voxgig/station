package Voxgig::Station::Construct;

# What station hands an SDK's constructor (design station.md 3.6, the
# `construct` corpus section). Nothing is written into an SDK's options
# after this.
#
# A port of typescript/src/construct.ts, which is canonical.

use strict;
use warnings;

use JSON::PP ();
use Scalar::Util qw(blessed);

use Voxgig::Station::Descriptor ();

use Exporter 'import';
our @EXPORT_OK = qw(
  classify construct credential_names credential_options option_value place_of rung_of
  strip switched_off
);

# The names any sdkgen SDK has used for a credential option.
my @CREDENTIAL_OPTIONS = qw(apikey token username password secret);

sub credential_names { return @CREDENTIAL_OPTIONS }

sub _ismap { return ref( $_[0] ) eq 'HASH' ? 1 : 0 }

sub _isbool {
    my ($val) = @_;
    return 0 unless defined $val && ref $val;
    return JSON::PP::is_bool($val)
      || ( blessed($val) && 'Voxgig::Struct::Bool' eq ref($val) ) ? 1 : 0;
}

sub _truthy {
    my ($val) = @_;
    return 0 unless defined $val;
    return ( $val ? 1 : 0 ) if _isbool($val) || !ref $val;
    return 0;
}

# A JSON false, or a defined plain falsy scalar, as a generated SDK reads one.
sub _isfalse {
    my ($val) = @_;
    return 0 unless defined $val;
    return ( $val ? 0 : 1 ) if _isbool($val);
    return 0 if ref $val;
    return $val ? 0 : 1;
}

# Checked before anything stringifies the value, which no number is here.
sub _isstring {
    my ($val) = @_;
    return defined $val
      && !ref $val
      && !Voxgig::Station::Descriptor::created_as_number($val) ? 1 : 0;
}

sub _nonempty {
    my ($val) = @_;
    return _isstring($val) && '' ne $val ? 1 : 0;
}

sub _path { return [ split /\./, $_[0], -1 ] }

sub credential_options {
    my ($auth) = @_;
    return () unless _ismap($auth) && _truthy( $auth->{active} );
    return map { _ismap($_) && defined $_->{option} ? "$_->{option}" : '' }
      @{ ref( $auth->{credential} ) eq 'ARRAY' ? $auth->{credential} : [] };
}

# Auth is switched off where the options' `auth` is null or not active.
sub switched_off {
    my ($opts) = @_;
    return 0 unless _ismap($opts);
    return 1 if exists $opts->{auth} && !defined $opts->{auth};
    return _ismap( $opts->{auth} ) && _isfalse( $opts->{auth}{active} ) ? 1 : 0;
}

sub _kind {
    my ($auth) = @_;
    return _ismap($auth) && defined $auth->{kind} && !ref $auth->{kind} ? "$auth->{kind}" : '';
}

# The credential options taken out of `opts`, the options without them,
# and, for a known API key or bearer token, the placeholder at each.
sub strip {
    my ( $auth, $known, $opts, $placeholder ) = @_;
    my @ids   = credential_options($auth);
    my %isid  = map { $_ => 1 } @ids;
    my $signs = 'hmac' eq _kind($auth);
    my @names = @CREDENTIAL_OPTIONS;
    if ($known) {
        my %seen;
        @names = grep { !( $signs && $isid{$_} ) }
          sort grep { !$seen{$_}++ } @CREDENTIAL_OPTIONS, @ids;
    }

    my $options = _ismap($opts) ? $opts : {};
    my %taken;
    for my $name (@names) {
        my ( $map, $had, $value ) = _take_out( $options, _path($name) );
        next unless $had;
        $options = $map;
        $taken{$name} = $value;
    }

    my $calleropts = $options;
    for my $name ( @CREDENTIAL_OPTIONS, 'key', ( $known ? @ids : () ) ) {
        ($calleropts) = _take_out( $calleropts, _path($name) );
    }

    my $kind = _kind($auth);
    if (   $known
        && _ismap($auth)
        && _truthy( $auth->{active} )
        && !switched_off($opts)
        && ( 'apikey' eq $kind || 'bearer' eq $kind ) ) {
        $options = _put_in( $options, _path($_), $placeholder ) for @ids;
    }

    return { options => $options, calleropts => $calleropts, taken => \%taken };
}

sub rung_of {
    my ( $auth, $switched, $resolve ) = @_;
    return 'none'
      if !_ismap($auth)
      || !_truthy( $auth->{active} )
      || 'hmac' eq _kind($auth)
      || $switched;
    return defined $resolve && !ref $resolve && 'proxy' eq $resolve ? 'R2' : 'R1';
}

# What became of the values construction took out, once the instance's
# auth is known, and which credential options the SDK still holds.
sub classify {
    my ( $auth, $taken, $options, $placeholder, $rung ) = @_;
    my @ids  = credential_options($auth);
    my %isid = map { $_ => 1 } @ids;
    my ( %hoisted, @dropped );
    for my $name ( sort keys %{ _ismap($taken) ? $taken : {} } ) {
        my $value = $taken->{$name};
        next unless _nonempty($value) && $placeholder ne $value;
        if ( 'none' ne $rung && $isid{$name} ) {
            $hoisted{$name} = $value;
        }
        else {
            push @dropped, $name;
        }
    }
    my @kept = sort grep {
        my $value = option_value( $options, $_ );
        _nonempty($value) && $placeholder ne $value
    } @ids;
    return { hoisted => \%hoisted, dropped => \@dropped, kept => \@kept };
}

# Where the transport wrap puts the placeholder the SDK did not.
sub place_of {
    my ( $auth, $opts, $rung ) = @_;
    return JSON::PP::false if 'none' eq $rung || !_ismap($auth);
    my $own   = _ismap($opts) && _ismap( $opts->{auth} ) ? $opts->{auth} : {};
    my $where = lc( defined $auth->{in} && !ref $auth->{in} ? $auth->{in} : 'header' );
    my $at    = 'query' eq $where || 'cookie' eq $where ? $where : 'header';
    my $name =
        _nonempty( $own->{name} )  ? $own->{name}
      : _nonempty( $auth->{name} ) ? $auth->{name}
      :                              'Authorization';
    return {
        in     => $at,
        name   => 'header' eq $at ? lc($name) : $name,
        prefix => _isstring( $own->{prefix} ) ? $own->{prefix}
        : defined $auth->{prefix} && !ref $auth->{prefix} ? "$auth->{prefix}"
        : '',
    };
}

# The whole construction step, as the corpus states it.
sub construct {
    my ( $spec, $placeholder ) = @_;
    my $auth     = $spec->{auth};
    my $opts     = $spec->{opts};
    my $stripped = strip( $auth, _truthy( $spec->{known} ), $opts, $placeholder );
    my $rung     = rung_of( $auth, switched_off($opts), $spec->{resolve} );
    my $sorted =
      classify( $auth, $stripped->{taken}, $stripped->{options}, $placeholder, $rung );
    return {
        calleropts => $stripped->{calleropts},
        dropped    => $sorted->{dropped},
        hoisted    => $sorted->{hoisted},
        kept       => $sorted->{kept},
        options    => $stripped->{options},
        place      => place_of( $auth, $stripped->{options}, $rung ),
        rung       => $rung,
    };
}

sub _take_out {
    my ( $map, $keys ) = @_;
    my ( $key, @rest ) = @$keys;
    return ( $map, 0 ) unless _ismap($map) && exists $map->{$key};
    if ( !@rest ) {
        my %others = %$map;
        my $value  = delete $others{$key};
        return ( \%others, 1, $value );
    }
    my ( $inner, $had, $value ) = _take_out( $map->{$key}, \@rest );
    return ( $map, 0 ) unless $had;
    my %out = %$map;
    if ( _ismap($inner) && !%$inner ) {
        delete $out{$key};
    }
    else {
        $out{$key} = $inner;
    }
    return ( \%out, 1, $value );
}

sub _put_in {
    my ( $map, $keys, $value ) = @_;
    my ( $key, @rest ) = @$keys;
    my %base = _ismap($map) ? %$map : ();
    $base{$key} = @rest ? _put_in( $base{$key}, \@rest, $value ) : $value;
    return \%base;
}

sub option_value {
    my ( $options, $id ) = @_;
    my $at = $options;
    for my $key ( @{ _path($id) } ) {
        return undef unless _ismap($at) && exists $at->{$key};
        $at = $at->{$key};
    }
    return $at;
}

1;
