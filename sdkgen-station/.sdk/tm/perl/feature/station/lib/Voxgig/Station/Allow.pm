package Voxgig::Station::Allow;

# The allowlist, as station enforces it (design station.md 16, the
# `allow` corpus section): the keys a generated SDK checks against its
# own `allow.op`. An operation is { entity?, name, action? }.
#
# A port of typescript/src/allow.ts, which is canonical.

use strict;
use warnings;

use Scalar::Util qw(reftype);

use Voxgig::Station::Error ();

use Exporter 'import';
our @EXPORT_OK = qw(allow_check allow_refusal op_keys op_of);

my %RAW = map { $_ => 1 } qw(direct graphql);

sub allow_check {
    my ( $policy, $op, $method ) = @_;
    return 'ok' unless ref($policy) eq 'HASH';
    if ( defined $op && ref( $policy->{op} ) eq 'ARRAY' ) {
        my $admitted = _entries( $policy->{op} );
        return 'station_op_allow' unless grep { $admitted->{ uc $_ } } op_keys($op);
    }
    if ( defined $method && ref( $policy->{method} ) eq 'ARRAY' ) {
        return 'station_method_allow' unless _entries( $policy->{method} )->{ uc $method };
    }
    return 'ok';
}

# The keys an operation is admitted by, most specific first. Raw access
# is admitted by its own name alone.
sub op_keys {
    my ($op) = @_;
    my $name = defined $op->{name} ? "$op->{name}" : '';
    return ($name) if !defined $op->{entity} && $RAW{$name};
    my @keys;
    if ( defined $op->{entity} ) {
        my $base = $op->{entity} . '.' . $name;
        push @keys, $base . ':' . $op->{action} if defined $op->{action};
        push @keys, $base;
    }
    return ( @keys, $name, '*' );
}

# The operation a context names, if it names one.
sub op_of {
    my ($ctx) = @_;
    my $op = ref($ctx) ? $ctx->{op} : undef;
    return undef unless ref($op) && 'HASH' eq reftype($op) && _named( $op->{name} );
    my $input = $op->{input};
    my $req =
      defined $input && !ref $input && 'data' eq $input ? $ctx->{reqdata} : $ctx->{reqmatch};
    my $action = ref($req) eq 'HASH' ? $req->{'$action'} : undef;
    my %out = ( name => "$op->{name}" );
    $out{entity} = "$op->{entity}" if _named( $op->{entity} );
    $out{action} = $action if defined $action && !ref $action && '' ne $action;
    return \%out;
}

sub allow_refusal {
    my ( $code, $plugin, $op, $method ) = @_;
    return Voxgig::Station::StationError->new( $code,
        'station_op_allow' eq $code
        ? 'operation "' . ( op_keys( $op // { name => '' } ) )[0]
          . '" denied by the allow.op policy of plugin "' . $plugin . '"'
        : 'method "' . uc( $method // '' )
          . '" denied by the allow.method policy of plugin "' . $plugin . '"' );
}

sub _entries {
    my ($list) = @_;
    my %out;
    for my $entry (@$list) {
        next unless defined $entry && !ref $entry;
        ( my $trimmed = $entry ) =~ s/\A\s+|\s+\z//g;
        $out{ uc $trimmed } = 1 if '' ne $trimmed;
    }
    return \%out;
}

# An SDK names no entity as '' or, in older ones, '_'.
sub _named {
    my ($val) = @_;
    return defined $val && !ref $val && '' ne $val && '_' ne $val ? 1 : 0;
}

1;
