package Voxgig::Station::Adapter;

# The station side of the plugin contract (design station.md 3), in ONE
# place: feature_binding() is what both entry paths delegate to -
#  - the GENERATED station feature (sdkgen-station's perl template) calls
#    it from its init() and forwards its hook methods;
#  - the library's carried adapter (adapter_feature, the adopt/connect
#    retrofit for SDKs generated without the feature) is a thin shell over
#    the same call.
# Registration at init, wrap position verified, transport wrapped with
# copy-on-inject, hooks bridged to op events, nothing written into the
# SDK's options. Anything changed here changes both paths - which is the
# point.
#
# A port of typescript/src/adapter.ts, which is canonical.

use strict;
use warnings;

use Hash::Util::FieldHash ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Time::HiRes ();

use Voxgig::Station::Error ();

use Exporter 'import';
our @EXPORT_OK = qw(adapter_anchor adapter_feature feature_binding result_outcome);

my $CORR_SEQ = 0;

# The station wrap marker (ts's __station__ property). Perl coderefs
# carry no properties and blessing one would break the SDK's
# ref($x) eq 'CODE' checks, so the mark lives in a fieldhash - keys are
# garbage-collected with the coderefs, so addresses are never stale.
Hash::Util::FieldHash::fieldhash( my %WRAP_MARK );

sub _is_station_wrap {
    my ($fn) = @_;
    return ( ref($fn) eq 'CODE' && $WRAP_MARK{$fn} ) ? 1 : 0;
}

# The hook bridge handed back to the feature (design station.md 3 item
# 3): operation semantics correlated with the HTTP events via a
# per-operation id stashed on the SDK's own ctx (the 'station$' slot on
# the blessed context hash).
{

    package Voxgig::Station::FeatureBinding;

    sub new {
        my ( $class, $station, $name ) = @_;
        return bless { station => $station, slug => $name }, $class;
    }

    # The INSTANCE name. The accessor keeps its spelling so the generated
    # adapter contract is unchanged; for a single-instance project it IS
    # the api slug, exactly as before (design station.md 7.1).
    sub slug { return $_[0]->{slug} }

    # 16: an operation the allowlist refuses ends through the SDK's own
    # short-circuit, an error of its own class in out.point.
    sub PrePoint {
        my ( $self, $ctx ) = @_;
        $ctx->{'station$'} = {
            corr  => 'c' . ( ++$CORR_SEQ ),
            start => int( Time::HiRes::time() * 1000 ),
        };
        my $refused = $self->{station}->_denied( $self->{slug}, $ctx );
        $ctx->{out}{point} = $refused
          if defined $refused && ref( $ctx->{out} ) && 'HASH' eq Scalar::Util::reftype( $ctx->{out} );
        return;
    }

    sub PreDone {
        my ( $self, $ctx ) = @_;
        $self->{station}->_op_event( $self->{slug}, $ctx,
            Voxgig::Station::Adapter::result_outcome($ctx) );
        return;
    }

    sub PreUnexpected {
        my ( $self, $ctx ) = @_;
        $self->{station}->_op_event( $self->{slug}, $ctx, 'unexpected' );
        return;
    }
}

# Resolve the station a binding names: a live handle, a coderef closure
# (how connect/adopt/options ride the handle through the generated
# make_options, whose deep clone would flatten a blessed object), or
# undef.
sub _resolve_station {
    my ($handle) = @_;
    return $handle if blessed($handle) && $handle->isa('Voxgig::Station');
    if ( ref($handle) eq 'CODE' ) {
        my $station = eval { $handle->() };
        return $station
          if blessed($station) && $station->isa('Voxgig::Station');
    }
    return undef;
}

# Resolve the station this activation binds to: an explicit handle in the
# feature options (connect/adopt and st->options pass one), else the
# ambient instance. No station open -> undef: an activated feature with
# no opened station is an inert no-op that emits nothing and fails
# nothing (design station.md 3.1).
sub feature_binding {
    my ( $ctx, $fopts ) = @_;
    $fopts = {} unless ref($fopts) eq 'HASH';

    my $station = _resolve_station( $fopts->{station} );
    $station = Voxgig::Station->current unless defined $station;
    return undef unless defined $station;

    my $client = $ctx->{client};

    # Same construction, second arrival (generated feature + carried
    # adapter both active on one client): the first bind won, this one is
    # inert. See Voxgig::Station::_bound_entry.
    return undef if defined $station->_bound_entry($client);

    my $utility    = $ctx->{utility};
    my $calleropts = $fopts->{calleropts};

    # Position guard (design station.md 3.3): the wrap must sit
    # immediately outside the base transport - inside retry/cache/
    # ratelimit - or its http events stop being wire truth. Position in
    # the client's features list IS init order, so verify it and fail
    # loudly.
    #
    # One perl-specific tolerance (the rb port's, for the same reason):
    # the generated feature factory FALLS BACK to an inert base feature
    # for unknown names, so an activated station entry on a pre-station
    # SDK appends a stray named "base" (the ts constructor skips such
    # names instead). A base feature has a no-op init - it can never wrap
    # or record the transport - so strays are excluded from the order
    # check, which keeps the guard's actual meaning: nothing that could
    # wrap sits between the base transport and station.
    my @names;
    for my $f ( @{ ref( $client->{features} ) eq 'ARRAY' ? $client->{features} : [] } ) {
        my $name;
        if ( blessed($f) && $f->can('get_name') ) {
            $name = $f->get_name;
        }
        elsif ( ref($f) && exists $f->{name} ) {
            $name = $f->{name};
        }
        push @names, defined $name && !ref $name ? $name : '';
    }
    my @order = grep { 'base' ne $_ } @names;
    my ($self_at) = grep { 'station' eq $order[$_] } 0 .. $#order;
    my ($test_at) = grep { 'test' eq $order[$_] } 0 .. $#order;
    my $expected = defined $test_at ? $test_at + 1 : 0;
    if ( !defined $self_at || $self_at != $expected ) {
        Voxgig::Station::Error::fail( 'station_wrap_order',
            'station must init immediately after the base transport; '
              . 'feature order is [' . join( ', ', @names ) . ']' );
    }

    # Registration is driven by station now: `fopts->{instance}` is where
    # station puts the instance name it knew before construction began,
    # and _register falls back to the descriptor slug, which is today's
    # behaviour for a bare connect(SDK). It reads the SDK's options and
    # writes nothing into them: an SDK reads its options once, before any
    # feature inits (design station.md 3.6).
    my ($binding) =
      $station->_register( $client, $ctx->{config}, $ctx->{options}, $calleropts, $fopts );

    # The INSTANCE name, not the api slug. Everything below keys on it -
    # the placeholder, the transport wrap, the op events - because two
    # live instances of one api must be distinguishable at each
    # (design station.md 7.1, 7.3).
    my $name = $binding->{plugin};

    # Wrap the transport. Copy-on-inject (design station.md 5.3) happens
    # inside Voxgig::Station::_transport; auth-inactive plugins skip
    # credential planning but the wrap still observes.
    my $inner = $utility->{fetcher};
    if ( _is_station_wrap($inner) ) {
        Voxgig::Station::Error::fail( 'station_bound_twice',
            'plugin "' . $name . '" already carries a station wrap' );
    }
    my $wrapped = sub {
        my ( $fctx, $fullurl, $fetchdef ) = @_;
        return $station->_transport( $name, $inner, $fctx, $fullurl, $fetchdef );
    };
    $WRAP_MARK{$wrapped} = 1;
    $utility->{fetcher} = $wrapped;

    return Voxgig::Station::FeatureBinding->new( $station, $name );
}

# The carried adapter: the retrofit path for SDKs generated without the
# station feature (design station.md 3.1 adopt). A duck-typed feature
# whose init/hooks delegate to feature_binding - it exists so
# connect/adopt work on any regenerated SDK, and it must stay
# behaviorally identical to the generated feature template in
# sdkgen-station. The station handle - the station, or the closure its
# construction made - rides on the adapter object itself.
{

    package Voxgig::Station::AdapterFeature;

    sub new {
        my ( $class, $station, $calleropts ) = @_;
        return bless {
            version    => '0.0.1',
            name       => 'station',
            active     => 1,
            station    => $station,
            calleropts => $calleropts,
            _binding   => undef,
            _options   => Voxgig::Station::Adapter::adapter_anchor(
                ref($calleropts) eq 'HASH' ? $calleropts->{feature} : undef ),
        }, $class;
    }

    sub get_version { return $_[0]->{version} }
    sub get_name    { return $_[0]->{name} }
    sub get_active  { return $_[0]->{active} }

    sub init {
        my ( $self, $ctx, $fopts ) = @_;
        $fopts = {} unless ref($fopts) eq 'HASH';
        $self->{_binding} = Voxgig::Station::Adapter::feature_binding(
            $ctx,
            {
                %$fopts,
                station    => $self->{station},
                calleropts => $self->{calleropts},
            }
        );
        return;
    }

    sub PrePoint {
        my ( $self, $ctx ) = @_;
        $self->{_binding}->PrePoint($ctx) if $self->{_binding};
        return;
    }

    sub PreDone {
        my ( $self, $ctx ) = @_;
        $self->{_binding}->PreDone($ctx) if $self->{_binding};
        return;
    }

    sub PreUnexpected {
        my ( $self, $ctx ) = @_;
        $self->{_binding}->PreUnexpected($ctx) if $self->{_binding};
        return;
    }
}

sub adapter_feature {
    my ( $station, $calleropts ) = @_;
    return Voxgig::Station::AdapterFeature->new( $station, $calleropts );
}

# The generated constructor adds the active features, test first and the
# rest by name, and only then the carried adapter, at its anchor or else
# last.
sub adapter_anchor {
    my ($fmap) = @_;
    my @names;
    if ( ref($fmap) eq 'ARRAY' ) {
        @names = map { $_->{name} } grep {
            ref($_) eq 'HASH'
              && defined $_->{name}
              && 'station' ne $_->{name}
              && _active( $_->{active} )
        } @$fmap;
    }
    elsif ( ref($fmap) eq 'HASH' ) {
        @names = sort grep {
            my $entry = $fmap->{$_};
            'station' ne $_ && ref($entry) eq 'HASH' && _active( $entry->{active} )
        } keys %$fmap;
    }
    return { '__after__' => 'test' } if grep { 'test' eq $_ } @names;
    return @names ? { '__before__' => $names[0] } : {};
}

sub _active {
    my ($v) = @_;
    return 0 unless defined $v;
    return 0 if ref $v
      && !( JSON::PP::is_bool($v) || ( blessed($v) && 'Voxgig::Struct::Bool' eq ref($v) ) );
    return $v ? 1 : 0;
}

sub result_outcome {
    my ($ctx) = @_;
    my $result = ref($ctx) ? $ctx->{result} : undef;
    return 'unknown' if !defined $result;
    return 'err'     if defined $result->{err};

    my $ok = $result->{ok};
    return 'err' if defined $ok && !( $ok ? 1 : 0 );
    return 'ok';
}

1;
