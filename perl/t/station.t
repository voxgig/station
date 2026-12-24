# RUN: prove -Ilib -It t/
# RUN-SOME: perl -Ilib -It t/station.t
#
# Focused unit tests for the parts the corpus cannot express without an
# SDK: construction and the binding (wrap position, what each holds), the
# transport middleware (copy-on-inject, mock skip, status-0 mapping,
# hosts policy + manual redirects, require-proxy fail-closed, secret
# miss), and the event surface. A miniature duck-typed SDK stands in for
# a generated one, mirroring the generated perl feature-test harness
# idiom (plain hashes for client/utility/ctx, ($response, $err) tuples).

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Spec;
use File::Temp ();
use JSON::PP ();
use MIME::Base64 ();
use Scalar::Util qw(blessed refaddr reftype);
use Test::More;

# The loader fixtures resolve by NAME from @INC, exactly as a configured
# `package` does - the point of the check being that a config file can
# only name something the ordinary module path already reaches.
use lib File::Spec->catdir( dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;

use Voxgig::Station;
use Voxgig::Station::Error qw(is_known_code);
use Voxgig::Station::Adapter qw(adapter_feature feature_binding);
use Voxgig::Station::Factory qw(factory_for provide provided reset_factories);
use Voxgig::Station::Feature qw(RESERVED_KEYS checkfeatures);
use Voxgig::Station::Loader qw(camelify check_package factory_from_module);
use Voxgig::Station::Secrets qw(placeholder_for);
use Voxgig::Station::Profile qw(select_profile);
use Voxgig::Station::Shape qw(
  BLOCK_DEFAULTS MERGE_SENSITIVE PROFILE_DEFAULTS config_shape normalize_config
);
use Voxgig::Station::Struct qw(mapkeys);

my $CONFIG = {
    main => {
        name    => 'GnarlyPets',
        slug    => 'gnarly-pets',
        version => '0.0.1',
        target  => 'perl',
    },
    feature => { test => {} },
    options => {
        base   => 'http://localhost:8903',
        auth   => { prefix => 'Bearer' },
        entity => { pet => {} },
    },
    entity => {},
};

my $PLACEHOLDER = '[station:gnarly-pets]';

sub okres {
    my ( $status, $headers ) = @_;
    return {
        status     => defined $status ? $status : 200,
        statusText => 'OK',
        headers    => defined $headers ? $headers : {},
        json       => sub { undef },
        body       => '',
    };
}

# Build a bound miniature client: station feature first (bare SDK), a
# stub inner transport, and the station wrap installed by
# feature_binding.
sub bind_client {
    my ( $station, $inner, $opts ) = @_;
    $opts = {} unless defined $opts;

    my $client  = { mode => 'live', features => [], options => undef };
    my $utility = { fetcher => $inner };

    my $options = {
        apikey  => defined $opts->{apikey} ? $opts->{apikey} : '',
        base    => 'http://localhost:8903',
        feature => { station => { active => 1 } },
        %{ $opts->{extra} || {} },
    };
    $client->{options} = $options;

    my $ctx = {
        client  => $client,
        utility => $utility,
        options => $options,
        config  => defined $opts->{config} ? $opts->{config} : {%$CONFIG},
    };

    my $feature =
      adapter_feature( $station, defined $opts->{calleropts} ? $opts->{calleropts} : {} );
    push @{ $client->{features} }, @{ $opts->{pre_features} || [] };
    push @{ $client->{features} }, $feature;
    push @{ $client->{features} }, @{ $opts->{post_features} || [] };

    my $fopts = { %{ $options->{feature}{station} }, %{ $opts->{fopts} || {} } };
    $feature->init( $ctx, $fopts );

    return {
        client  => $client,
        utility => $utility,
        ctx     => $ctx,
        feature => $feature,
        options => $options,
    };
}

sub events_of {
    my ( $station, $kind ) = @_;
    return [ grep { $kind eq $_->{kind} } @{ $station->events } ];
}

# The station warnings, less the solo-mode notice.
sub credential_warns {
    my ($station) = @_;
    return [ map { $_->{meta}{warn} }
          grep { 0 != index( $_->{meta}{warn} // '', 'proxy ' ) } @{ events_of( $station, 'station' ) } ];
}

sub reset_env {
    Voxgig::Station->reset;

    # The factory table is PROCESS-GLOBAL by design (6.2 path 1 is module
    # self-registration, which happens once per process), so a suite that
    # registers factories has to be able to put the process back.
    reset_factories();
    delete $ENV{GNARLY_PETS_APIKEY};
    delete $ENV{VOXGIG_STATION_PROFILE};
    return;
}

# A miniature GENERATED SDK for the declarative front door: a
# module-level config constant beside a constructor that runs the
# `extend` features the way a generated constructor does. Deliberately a
# PRE-STATION SDK (its own config declares no station feature), which is
# the 3.1 retrofit case build() has to carry the adapter for.
{

    package StubSDK;

    # The transport a test reads what was sent from.
    our $INNER;

    our $CONFIG = {
        main => {
            name    => 'GnarlyPets',
            slug    => 'gnarly-pets',
            version => '0.0.1',
            target  => 'perl',
        },
        feature => {
            retry => {
                options => { retries => 1, wait => 100 },
                strict  => JSON::PP::true
            },
            test => {},
        },
        options => {
            base   => 'http://localhost:8903',
            auth   => { prefix => 'Bearer' },
            entity => { pet => {} },
        },
        entity => {},
    };

    sub config { return $CONFIG }

    sub new {
        my ( $class, $options ) = @_;
        my $self = bless {
            mode     => 'live',
            features => [],
            options  => { %{ $options || {} } },
        }, $class;

        $self->{utility} =
          { fetcher => $StubSDK::INNER // sub { return ( main::okres(), undef ) } };
        $self->{ctx} = {
            client  => $self,
            utility => $self->{utility},
            options => $self->{options},
            config  => $class->config,
        };

        # sdkgen's list form names its entries; a generated SDK reads them so.
        my $given = $self->{options}{feature};
        my ($fopts) =
          ref($given) eq 'ARRAY'
          ? grep { 'station' eq ( $_->{name} // '' ) } @$given
          : ( ( $given || {} )->{station} );
        for my $feature ( @{ $self->{options}{extend} || [] } ) {
            push @{ $self->{features} }, $feature;
            $feature->init( $self->{ctx}, { %{ $fopts || {} } } );
        }
        return $self;
    }
}

{

    package BillingSDK;
    our @ISA    = ('StubSDK');
    our $CONFIG = {
        %{$StubSDK::CONFIG},
        main => {
            %{ $StubSDK::CONFIG->{main} },
            name => 'Billing',
            slug => 'billing'
        },
    };
    sub config { return $CONFIG }
}

# One scheme, HTTP Basic, whose two credentials station places as one value.
{

    package LobSDK;
    our @ISA    = ('StubSDK');
    our $CONFIG = {
        main    => { name => 'Lob', slug => 'lob', version => '1.0.0', target => 'perl' },
        feature => { test => {} },
        options => { base => 'http://lob:1', auth => { prefix => 'Basic' } },
        needs   => [ 'username', 'password' ],
        schemes => [
            {
                kind  => 'basic',
                name  => 'BasicAuth',
                needs => [ 'username', 'password' ],
                auth  => { prefix => 'Basic' }
            }
        ],
        entity => {},
    };
    sub config { return $CONFIG }
}

sub stub_factory {
    return {
        construct => sub { return StubSDK->new( $_[0] ) },
        config    => $StubSDK::CONFIG,
    };
}

# --- ambient instance (design station.md 10.2) ---

subtest 'open is idempotent and conflicts error' => sub {
    reset_env();
    my $a = Voxgig::Station->open( { config => undef } );
    my $b = Voxgig::Station->open( { config => undef } );
    is( refaddr($a), refaddr($b), 'same instance' );
    my $err = do {
        local $@;
        eval { Voxgig::Station->open( { config => undef, profile => 'prod' } ) };
        $@;
    };
    is( $err->code, 'station_open_conflict', 'conflicting open errors' );
    is( refaddr( Voxgig::Station->current ), refaddr($a), 'current is ambient' );
    Voxgig::Station->reset;
    is( Voxgig::Station->current, undef, 'reset drops ambient' );
};

subtest 'close resets ambient and warns of what no instance used' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $st = Voxgig::Station->open(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        api => {
                            'gnarly-pets' => { base => 'http://s' },
                            'gnarly-ptes' => { base => 'http://t' },
                            pets          => {},
                            billing       => {},
                        },
                        sdk => {
                            'gnarly-pets$eu' => {},
                            'gnarly-pets$us' => {},
                            'gnarly-pets$ca' => {},
                            'pets$off'       => { active => JSON::PP::false },
                        },
                    }
                },
            }
        }
    );
    $st->sdk('gnarly-pets$eu');
    $st->create('gnarly-pets$ca');
    $st->connect('BillingSDK');
    my $before = scalar @{ $st->events };
    $st->close;
    my @events = @{ $st->events };
    my @warns  = map { $_->{meta}{warn} }
      grep { 'station' eq $_->{kind} && defined $_->{meta}{warn} }
      @events[ $before .. $#events ];
    is_deeply(
        \@warns,
        [
            'declared instance "gnarly-pets$us" was never built',
            'api block "gnarly-ptes" is referenced by no instance',
        ],
        'the instance nothing built, and the api block nothing used'
    );
    is( Voxgig::Station->current, undef, 'close resets ambient' );
};

# --- binding (design station.md 3) ---

subtest 'binding registers and writes nothing into options' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'k-123';
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );

    is_deeply(
        $b->{options},
        {
            apikey  => '',
            base    => 'http://localhost:8903',
            feature => { station => { active => 1 } },
        },
        'the options are as the SDK was given them'
    );
    is( scalar @{ $st->plugins }, 1, 'one plugin' );
    is( $st->plugins->[0]{slug}, 'gnarly-pets', 'slug' );
    is( $st->plugins->[0]{rung}, 'R1',          'rung' );
    is( scalar @{ events_of( $st, 'construct' ) }, 1, 'construct event' );
    is( $st->descriptor_of('gnarly-pets')->{target}, 'perl', 'descriptor target' );
};

subtest 'binding holds a credential the SDK places itself' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    my $seen;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            $seen = $fetchdef->{headers}{authorization};
            return ( okres(), undef );
        },
        { apikey => 'r7' }
    );

    is( $b->{options}{apikey}, 'r7', 'the options keep it' );
    is_deeply(
        credential_warns($st),
        [     'the SDK\'s options [apikey] hold a credential station did not put there, '
            . 'which the SDK places itself and station holds only to scrub; construct the '
            . 'SDK through station to have it hold the credential' ],
        'one warning, naming the remedy'
    );

    # The SDK's own credential goes out as it placed it, resolving nothing.
    my ( $res, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx},
        'http://localhost:8903/x',
        { method => 'GET', headers => { authorization => 'Bearer r7' } }
    );
    is( $err, undef, 'no error' );
    is( $res->{status}, 200, 'ok' );
    is( $seen, 'Bearer r7', 'sent as the SDK placed it' );

    # ...and the scrub covers it, whatever its length (no 4-char floor -
    # sekreto's own redact would leave a 2-char value in place).
    is( $st->redact('r7'), '[redacted]', 'exact-value scrub, no floor' );
};

subtest 'construction hoists a resident credential' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $seen;
    local $StubSDK::INNER = sub { $seen = $_[2]{headers}{authorization}; return ( okres(), undef ) };
    my $st = Voxgig::Station->new( { config => undef } );
    my $sdk = $st->connect( 'StubSDK', { instance => 'gnarly-pets', apikey => 'resident-1' } );
    is( $sdk->{options}{apikey}, $PLACEHOLDER, 'constructed with the placeholder' );
    is_deeply(
        credential_warns($st),
        [     'a resident credential [apikey] was hoisted out of the SDK\'s options into the '
            . 'broker, for instance "gnarly-pets", which places it on each request; prefer '
            . 'configuring the secret name and letting sekreto resolve it' ],
        'the hoist warning'
    );

    my ( $res, $err ) = $sdk->{utility}{fetcher}->(
        $sdk->{ctx},
        'http://localhost:8903/x',
        { method => 'GET', headers => { authorization => 'Bearer ' . $PLACEHOLDER } }
    );
    is( $err, undef, 'no error' );
    is( $res->{status}, 200, 'ok' );
    is( $seen, 'Bearer resident-1', 'the hoisted value goes in its place' );
    is( $st->redact('resident-1'), '[redacted]', 'held for the scrub' );
};

subtest 'Basic: the profile names both credentials by position, and the feature option replaces them whole' => sub {
    my $seen;
    local $StubSDK::INNER = sub { $seen = $_[2]{headers}{authorization}; return ( okres(), undef ) };
    my $sent = sub {
        my ( $secret, $opts ) = @_;
        reset_env();
        provide( 'lob', { construct => sub { return LobSDK->new( $_[0] ) }, config => $LobSDK::CONFIG } );
        my $st = Voxgig::Station->new(
            {
                config => {
                    station  => 1,
                    profiles => {
                        default => {
                            secrets => {
                                providers => [
                                    {
                                        kind   => 'memory',
                                        values => {
                                            LOB_USER   => 'alice',
                                            LOB_PASS   => 'open sesame',
                                            LOB_ADMIN  => 'root',
                                            LOB_SECRET => 'derived',
                                        }
                                    }
                                ]
                            },
                            sdk => { lob => { secret => $secret } },
                        }
                    },
                }
            }
        );
        my $sdk = defined $opts ? $st->connect( 'LobSDK', $opts ) : $st->sdk('lob');
        my ( undef, $err ) =
          $sdk->{utility}{fetcher}->( $sdk->{ctx}, 'http://lob:1/x', { method => 'GET', headers => {} } );
        my $first = $st->plugins->[0]{secretname};
        $st->close;
        return [ $first,
            defined $err ? "$err" : MIME::Base64::decode_base64( substr( $seen // '', length 'Basic ' ) ) ];
    };
    my $option = sub { return { instance => 'lob', feature => { station => { secret => $_[0] } } } };

    is_deeply( $sent->( [ 'lob.user', 'lob.pass' ] ), [ 'lob.user', 'alice:open sesame' ], 'both named' );
    is_deeply( $sent->( ['lob.user'] ), [ 'lob.user', 'alice:derived' ], 'a list of one' );
    is_deeply( $sent->('lob.user'), [ 'lob.user', 'alice:derived' ], 'a string is a list of one' );
    is_deeply( $sent->( [ 'lob.user', 'lob.pass' ], $option->('lob.admin') ),
        [ 'lob.admin', 'root:derived' ], 'the option replaces the list whole' );
    is_deeply( $sent->( [ 'lob.user', 'lob.pass' ], $option->('') ),
        [ 'lob.user', 'alice:open sesame' ], 'an empty option is unset' );
    is_deeply( $sent->( 'lob.user', $option->( [ 'lob.admin', 'lob.pass' ] ) ),
        [ 'lob.admin', 'root:open sesame' ], 'a list option names both' );
};

subtest 'a station secret option that is not a name or a list of names fails construction' => sub {
    reset_env();
    provide( 'lob', { construct => sub { return LobSDK->new( $_[0] ) }, config => $LobSDK::CONFIG } );
    my $st    = Voxgig::Station->new( { config => undef } );
    my $where = 'instance "lob" feature "station" option "secret": ';
    for my $case (
        [ 3,                     'station_secret_name: ' . $where . 'secret name rejected by sekreto: 3' ],
        [ [ 'lob.user', 7 ],     'station_secret_name: ' . $where . 'second secret name rejected by sekreto: 7' ],
        [ [ 'a.b', 'c.d', 'e.f' ], 'station_config_invalid: ' . $where . 'secret lists 3 secret names' ],
      )
    {
        my ( $secret, $message ) = @$case;
        my $err = do {
            local $@;
            eval { $st->connect( 'LobSDK', { instance => 'lob', feature => { station => { secret => $secret } } } ); 1 }
              ? undef
              : $@;
        };
        ok( defined $err && 0 == index( "$err", $message ), $message ) or diag( defined $err ? "$err" : 'no error' );
    }
    $st->close;

    # Perl's scalars are untyped: the number is refused, the string "3" is a name.
    my $named = Voxgig::Station->new( { config => undef } );
    $named->connect( 'LobSDK', { instance => 'lob', feature => { station => { secret => '3' } } } );
    is( $named->plugins->[0]{secretname}, '3', 'the string "3" is a name sekreto accepts' );
    $named->close;
};

subtest 'an unnamed construction strips the key and says how to hold it' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    local $ENV{GNARLY_PETS_APIKEY} = 'from-env';
    my $seen;
    local $StubSDK::INNER = sub { $seen = $_[2]{headers}{authorization}; return ( okres(), undef ) };
    my $st = Voxgig::Station->new( { config => undef } );
    my $sdk = $st->connect( 'StubSDK', { apikey => 'resident-1', token => 'other' } );

    ok( !exists $sdk->{options}{apikey}, 'the key is taken out' );
    ok( !exists $sdk->{options}{token},  'every credential name is' );
    is_deeply(
        credential_warns($st),
        [
                'a resident credential [apikey] was hoisted out of the SDK\'s options into the '
              . 'broker, for instance "gnarly-pets", which places it on each request; prefer '
              . 'configuring the secret name and letting sekreto resolve it',
            'construction took [token] out of the SDK\'s options, and instance "gnarly-pets" '
              . 'does not use them; pass { instance: "gnarly-pets" } to name the instance '
              . 'before construction'
        ],
        'what was hoisted, and what was dropped'
    );

    # The SDK places nothing, so the transport places the placeholder and
    # the hoisted value goes in its place.
    my ( undef, $err ) = $sdk->{utility}{fetcher}
      ->( $sdk->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} } );
    is( $err,  undef,               'no error' );
    is( $seen, 'Bearer resident-1', 'placed by the transport' );
};

subtest 'wrap order guard ignores inert base strays' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );

    # The generated feature factory falls back to a base feature for
    # unknown names (a pre-station SDK given an active station entry) -
    # the stray can never wrap, so the guard excludes it.
    bind_client( $st, sub { return ( okres(), undef ) },
        { pre_features => [ { name => 'base' } ] } );
    is( scalar @{ $st->plugins }, 1, 'bound' );
};

subtest 'second bind of same client is inert' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );

    my $second = adapter_feature( $st, {} );
    push @{ $b->{client}{features} }, $second;
    $second->init( $b->{ctx}, { %{ $b->{options}{feature}{station} } } );

    is( scalar @{ $st->plugins }, 1, 'still one plugin' );
    ok( Voxgig::Station::Adapter::_is_station_wrap( $b->{utility}{fetcher} ),
        'single wrap retained' );
};

subtest 'binding a second client of the same slug errors' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    bind_client( $st, sub { return ( okres(), undef ) } );
    my $err = do {
        local $@;
        eval { bind_client( $st, sub { return ( okres(), undef ) } ) };
        $@;
    };
    is( $err->code, 'station_bound_twice', 'slug check' );
};

subtest 'profile base applied unless caller base wins' => sub {
    reset_env();
    my $config = {
        station  => 1,
        profiles => {
            default =>
              { sdk => { 'gnarly-pets' => { base => 'http://profile:9' } } }
        },
    };
    my $st = Voxgig::Station->new( { config => $config } );
    is( $st->options( 'gnarly-pets', {} )->{base}, 'http://profile:9', 'profile base applied' );
    is( $st->options( 'gnarly-pets', { base => 'http://caller:7' } )->{base},
        'http://caller:7', 'caller base wins' );

    # Binding writes nothing: the base reaches an SDK only by construction.
    my $b = bind_client( $st, sub { return ( okres(), undef ) }, { calleropts => {} } );
    is( $b->{options}{base}, 'http://localhost:8903', 'binding leaves the base' );
};

# --- the transport middleware (design station.md 3.3, 5.3) ---

subtest 'copy-on-inject' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'wire-key-9';
    my $st = Voxgig::Station->new( { config => undef } );
    my $seen;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            $seen = $fetchdef;
            return ( okres( 200, { 'content-length' => '12' } ), undef );
        }
    );

    my $fetchdef = {
        method  => 'GET',
        headers => { authorization => 'Bearer ' . $PLACEHOLDER },
    };
    $b->{feature}->PrePoint( $b->{ctx} );
    my ( $res, $err ) =
      $b->{utility}{fetcher}->( $b->{ctx}, 'http://localhost:8903/api/pet', $fetchdef );

    is( $err, undef, 'no error' );
    is( $res->{status}, 200, 'ok' );

    # The wire got the real value...
    is( $seen->{headers}{authorization}, 'Bearer wire-key-9', 'injected' );

    # ...and the caller-visible fetchdef still holds the placeholder
    # (copy-on-inject: ctrl.explain / ctx.spec share this hash).
    is( $fetchdef->{headers}{authorization}, 'Bearer ' . $PLACEHOLDER,
        'placeholder kept' );
    isnt( refaddr( $fetchdef->{headers} ), refaddr( $seen->{headers} ),
        'headers were copied' );

    # The http event is wire truth, correlated with the op.
    $b->{ctx}{op}     = { entity => 'pet', name => 'list' };
    $b->{ctx}{result} = { ok     => 1 };
    $b->{feature}->PreDone( $b->{ctx} );

    my $http = events_of( $st, 'http' );
    my $op   = events_of( $st, 'op' );
    is( scalar @$http, 1, 'one http event' );
    is( scalar @$op,   1, 'one op event' );
    is( $http->[0]{corr}, $op->[0]{corr}, 'correlated' );
    is( $http->[0]{http}{status}, 200,              'status' );
    is( $http->[0]{http}{bytes},  12,               'bytes' );
    is( $http->[0]{http}{host},   'localhost:8903', 'host keeps port' );
    is( $http->[0]{http}{path},   '/api/pet',       'path' );
    is( $op->[0]{op}{entity},  'pet',  'entity' );
    is( $op->[0]{op}{op},      'list', 'op' );
    is( $op->[0]{op}{outcome}, 'ok',   'outcome' );

    # No credential anywhere in the event stream.
    my $blob = JSON::PP->new->allow_blessed(1)->convert_blessed(1)
      ->allow_unknown(1)->encode( $st->events );
    ok( 0 > index( $blob, 'wire-key-9' ), 'no credential in events' );
};

subtest 'no injection into mock transports' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'never-on-mock';
    my $st = Voxgig::Station->new( { config => undef } );
    my $seen;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            $seen = $fetchdef->{headers}{authorization};
            return ( okres(), undef );
        }
    );

    $b->{client}{mode} = 'test';
    my ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx},
        'http://localhost:8903/x',
        { method => 'GET', headers => { authorization => 'Bearer ' . $PLACEHOLDER } }
    );
    is( $err, undef, 'no error' );

    # Placeholder rides through untouched; the http event still records
    # the mock attempt.
    is( $seen, 'Bearer ' . $PLACEHOLDER, 'no injection' );
    is( scalar @{ events_of( $st, 'http' ) }, 1, 'mock attempt recorded' );
};

subtest 'http event userinfo runs to the last @' => sub {
    reset_env();
    my @cases = ( [ 'https://u:p@ss@h/x', 'h', '/x' ], );
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );
    $b->{client}{mode} = 'test';
    for my $case (@cases) {
        $b->{utility}{fetcher}
          ->( $b->{ctx}, $case->[0], { method => 'GET', headers => {} } );
    }
    is_deeply(
        [ map { [ $_->{http}{host}, $_->{http}{path} ] } @{ events_of( $st, 'http' ) } ],
        [ map { [ $_->[1], $_->[2] ] } @cases ],
        'host and path of each request'
    );
};

subtest 'http event keeps no userinfo of a URL it reports whole' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );
    $b->{client}{mode} = 'test';
    for my $url ( 'https://u:s3cret@h x/y', 'https://u:p@h:99999/x' ) {
        $b->{utility}{fetcher}->( $b->{ctx}, $url, { method => 'GET', headers => {} } );
    }
    my $shown = JSON::PP->new->canonical->encode(
        [ map { $_->{http} } @{ events_of( $st, 'http' ) } ] );
    unlike( $shown, qr/s3cret/,  'no password' );
    unlike( $shown, qr/u:p\@/,   'no userinfo' );
};

subtest 'status-0 is a transport failure' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'status-zero-key';
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client(
        $st,
        sub {
            return (
                {
                    status     => 0,
                    statusText => 'Connection refused: boom',
                    headers    => {},
                    json       => sub { undef },
                    body       => undef,
                },
                undef
            );
        }
    );

    my ( $res, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} }
    );
    is( $err, undef, 'tuple err stays undef' );
    is( $res->{status}, 0, 'status 0 response' );

    my $http = events_of( $st, 'http' );
    my $errs = events_of( $st, 'error' );
    is( scalar @$http, 1, 'one http event' );
    is( $http->[0]{http}{status}, 0, 'http status 0' );
    is( scalar @$errs, 1, 'one error event' );
    ok( 0 <= index( $errs->[0]{err}{message}, 'Connection refused' ),
        'statusText surfaced' );
};

# An IPv6 host keeps its brackets, and neither a port nor the userinfo, a
# raw `@` in its password among it, reaches the host.
subtest 'the hosts policy compares the hostname URL.hostname reads' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'k';
    my @cases = (
        [ '[::1]',    'http://[::1]:8080/x',             1 ],
        [ '[::1]',    'http://[::2]:8080/x',             0 ],
        [ 'api.test', 'https://api.test:443/x',          1 ],
        [ 'api.test', 'https://evil.test:443/x',         0 ],
        [ 'api.test', 'https://u:p@ss@api.test/x',       1 ],
        [ 'api.test', 'https://api.test:x@evil.test/x',  0 ],
        [ 'api.test', 'https://API.TEST/x',              1 ],
        [ 'api.test', 'https://EVIL.TEST/x',             0 ],
    );
    for my $case (@cases) {
        my ( $host, $url, $allowed ) = @$case;
        my $st = Voxgig::Station->new( { config => { station => 1, profiles =>
              { default => { sdk => { 'gnarly-pets' => { policy => { hosts => [$host] } } } } } } } );
        my $b = bind_client( $st, sub { return ( okres(), undef ) } );
        my ( undef, $err ) =
          $b->{utility}{fetcher}->( $b->{ctx}, $url, { method => 'GET', headers => {} } );
        is( defined $err ? $err->code : undef,
            $allowed ? undef : 'station_host_allow', "$host against $url" );
    }
};

subtest 'hosts policy denies off-list egress and forces manual redirects' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'k';
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            'gnarly-pets' => {
                                policy =>
                                  { hosts => [ 'localhost', 'api.other.example' ] }
                            }
                        }
                    }
                },
            }
        }
    );
    my $seen;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            $seen = $fetchdef;
            return ( okres(), undef );
        }
    );

    # On-list host: allowed, and the senddef carries the manual-redirect
    # flag (8.2 - a 3xx must ride back rather than pull a credentialed
    # follow-up; the generated perl transport honours this slot).
    my ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} }
    );
    is( $err, undef, 'on-list allowed' );
    is( $seen->{redirect}, 'manual', 'manual redirects under a hosts policy' );

    # Off-list host: denied at the seam, transport never called.
    $seen = undef;
    ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx}, 'http://evil.example/x', { method => 'GET', headers => {} }
    );
    is( $seen, undef, 'transport not called' );
    is( $err->code, 'station_host_allow', 'denied' );
    my $errs = events_of( $st, 'error' );
    is( $errs->[-1]{err}{code}, 'station_host_allow', 'error event code' );
};

sub mode_request {
    my ( $policy, $mode ) = @_;
    local $ENV{GNARLY_PETS_APIKEY} = 'k';
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles =>
                  { default => { sdk => { 'gnarly-pets' => { policy => $policy } } } },
            }
        }
    );
    my $called = 0;
    my $b = bind_client( $st, sub { $called = 1; return ( okres(), undef ) } );
    $b->{client}{mode} = defined $mode ? $mode : 'live';
    my ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} }
    );
    return ( $st, $err, $called );
}

subtest 'policy mode block refuses with its own code' => sub {
    reset_env();
    my ( $st, $err, $called ) = mode_request( { mode => 'block' } );
    ok( !$called, 'transport not called' );
    is( ( ref $err ? $err->code : $err ), 'station_blocked', 'code' );
    like( "$err", qr/mode "block"/, 'message' );
    my $errs = events_of( $st, 'error' );
    is_deeply( [ map { $_->{err}{code} } @$errs ], ['station_blocked'], 'error event' );

    ( $st, $err, $called ) =
      mode_request( { mode => 'block', hosts => ['localhost'] } );
    ok( !$called, 'block wins over hosts that admit the host' );
    is( ( ref $err ? $err->code : $err ), 'station_blocked', 'code with hosts' );
};

subtest 'policy modes that need a proxy fail station_no_proxy' => sub {
    reset_env();
    for my $mode (qw(record replay mock)) {
        my ( undef, $err, $called ) = mode_request( { mode => $mode } );
        ok( !$called, "$mode: transport not called" );
        is( ( ref $err ? $err->code : $err ), 'station_no_proxy', "$mode: code" );
    }
};

subtest 'policy mode live or absent passes, and only live is gated' => sub {
    reset_env();
    for my $case ( [ { mode => 'live' }, 'live' ], [ {}, 'live' ],
        [ { mode => 'block' }, 'test' ] )
    {
        my ( undef, $err, $called ) = mode_request(@$case);
        is( $err, undef, 'no error' );
        ok( $called, 'transport called' );
    }
};

subtest 'require proxy fails on the operation path' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'k';
    my $st = Voxgig::Station->new( { config => undef, proxy => 'require' } );

    # Construction succeeds (non-blocking open, design station.md 2.1)...
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );

    # ...and every operation fails closed.
    my ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} }
    );
    is( $err->code, 'station_no_proxy', 'fail closed on op' );
};

subtest 'missing secret is no_value on the op path' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );

    my ( undef, $err ) = $b->{utility}{fetcher}->(
        $b->{ctx},
        'http://localhost:8903/x',
        { method => 'GET', headers => { authorization => $PLACEHOLDER } }
    );
    is( $err->code, 'station_secret_no_value', 'no_value code' );
    ok( 0 <= index( "$err", 'station_secret_no_value' ), 'code in message' );
    my $errs = events_of( $st, 'error' );
    is( scalar @$errs, 1, 'one error event' );
    is( $errs->[0]{err}{code}, 'station_secret_no_value', 'event code' );
};

# sekreto keeps every kind but its built-ins behind a plugin definition, so
# this pins that the broker passes the full set. minivault reads no file
# until a lookup, so the vault need not exist.
subtest 'a profile naming a plugin kind opens' => sub {
    reset_env();
    my $vault = File::Spec->catfile( File::Spec->tmpdir, 'station-absent.skmv' );
    my $st    = eval {
        Voxgig::Station->new(
            {
                config => {
                    station  => 1,
                    profiles => {
                        default => {
                            secrets => {
                                providers => [
                                    {
                                        kind       => 'minivault',
                                        passphrase => 'p',
                                        file       => $vault,
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        );
    };
    is( $@, '', 'open accepts the kind' );
    ok( $st && 'default' eq $st->status->{profile}, 'opened under that profile' );
};

subtest 'secret option overrides the default name' => sub {
    reset_env();
    local $ENV{CUSTOM_TOKEN} = 'custom-9';
    my $st      = Voxgig::Station->new( { config => undef } );
    my $client  = { mode => 'live', features => [], options => undef };
    my $seen;
    my $utility = {
        fetcher => sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            $seen = $fetchdef->{headers}{authorization};
            return ( okres(), undef );
        }
    };
    my $options = {
        apikey  => '',
        base    => 'http://localhost:8903',
        feature => { station => { active => 1, secret => 'custom.token' } },
    };
    $client->{options} = $options;
    my $ctx = {
        client  => $client,
        utility => $utility,
        options => $options,
        config  => {%$CONFIG},
    };
    my $feature = adapter_feature( $st, {} );
    push @{ $client->{features} }, $feature;
    $feature->init( $ctx, { %{ $options->{feature}{station} } } );

    my ( undef, $err ) = $utility->{fetcher}->(
        $ctx,
        'http://localhost:8903/x',
        { method => 'GET', headers => { authorization => $PLACEHOLDER } }
    );
    is( $err, undef, 'resolved' );
    is( $seen, 'custom-9', 'override name used' );
};

# A credential an `in: query` security scheme places in the URL.
my $QUERY_URL =
  'http://localhost:8903/api/pet?fields=id%2Cname&token=%5Bstation%3Agnarly-pets%5D';
my $WIRE_URL = 'http://localhost:8903/api/pet?fields=id%2Cname&token=tok%21en%201';

subtest 'a query-placed credential reaches the wire, and nothing else' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'tok!en 1';
    my $st = Voxgig::Station->new( { config => undef } );
    my @seen;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl, $fetchdef ) = @_;
            push @seen, [ $fullurl, $fetchdef ];
            return ( okres(), undef );
        }
    );

    my $fetchdef = { url => $QUERY_URL, method => 'GET', headers => {} };
    my ( undef, $err ) = $b->{utility}{fetcher}->( $b->{ctx}, $QUERY_URL, $fetchdef );

    is( $err,              undef,     'no error' );
    is( scalar @seen,      1,         'one send' );
    is( $seen[0][0],       $WIRE_URL, 'the encoded value reaches the inner transport' );
    is( $seen[0][1]{url},  $WIRE_URL, 'and the sent copy url' );
    is( $fetchdef->{url}, $QUERY_URL, 'the SDK fetchdef keeps the placeholder' );

    my $blob = JSON::PP->new->allow_blessed(1)->convert_blessed(1)
      ->allow_unknown(1)->encode( $st->events );
    ok( 0 > index( $blob, 'tok%21en%201' ), 'no encoded value in events' );
    ok( 0 > index( $blob, 'tok!en 1' ),     'no value in events' );
};

{

    package MsgError;

    use overload '""' => sub { $_[0]->{msg} }, fallback => 1;

    sub new { return bless { msg => $_[1] }, $_[0] }

    sub with { my ( $self, $slot, $val ) = @_; $self->{$slot} = $val; return $self }
}

subtest 'a transport error quoting the URL is scrubbed' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'tok!en 1';
    my $fetch = sub {
        my ($b) = @_;
        return $b->{utility}{fetcher}
          ->( $b->{ctx}, $QUERY_URL, { method => 'GET', headers => {} } );
    };

    my $st = Voxgig::Station->new( { config => undef } );
    my ( undef, $err ) =
      $fetch->( bind_client( $st, sub { return ( undef, 'failed: GET ' . $_[1] ) } ) );
    ok( 0 > index( $err, 'tok%21en%201' ), 'a returned string is scrubbed' );
    ok( 0 <= index( $err, '[redacted]' ), 'and marked' );
    my $blob = JSON::PP->new->allow_blessed(1)->convert_blessed(1)
      ->allow_unknown(1)->encode( $st->events );
    ok( 0 > index( $blob, 'tok%21en%201' ), 'no encoded value in events' );

    ( undef, $err ) = $fetch->(
        bind_client(
            Voxgig::Station->new( { config => undef } ),
            sub { return ( undef, MsgError->new( 'failed: GET ' . $_[1] ) ) }
        )
    );
    ok( 0 > index( "$err", 'tok%21en%201' ), 'an error object is scrubbed in place' );
    isa_ok( $err, 'MsgError' );

    eval {
        $fetch->(
            bind_client(
                Voxgig::Station->new( { config => undef } ),
                sub { die 'failed: GET ' . $_[1] . "\n" }
            )
        );
    };
    my $died = $@;
    ok( 0 > index( $died, 'tok%21en%201' ), 'a thrown error is scrubbed' );
    ok( 0 <= index( $died, '[redacted]' ), 'and marked' );
};

{
    # Its text is built from a slot no scrub rewrites.
    package OpaqueError;

    use overload '""' => sub { 'GET ' . ${ $_[0] } }, fallback => 1;

    sub new { my $url = $_[1]; return bless \$url, $_[0] }
}

# Every string a dump of the error reaches.
sub shows {
    my ($v) = @_;
    return defined $v ? $v : '' if !ref $v;
    my $out = blessed($v) ? "$v" : '';
    $out .= ${$v} if 'SCALAR' eq reftype($v) && defined ${$v};
    return $out unless 'HASH' eq reftype($v);
    return $out . join '', map { shows( $v->{$_} ) } sort keys %$v;
}

subtest 'a transport error cause chain is scrubbed' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'tok!en 1';
    my $fail = sub {
        my ($make) = @_;
        my $b = bind_client( Voxgig::Station->new( { config => undef } ),
            sub { return ( undef, $make->( $_[1] ) ) } );
        my ( undef, $err ) = $b->{utility}{fetcher}
          ->( $b->{ctx}, $QUERY_URL, { method => 'GET', headers => {} } );
        my $shown = shows($err);
        ok( 0 > index( $shown, 'tok%21en%201' ), "scrubbed: $shown" );
        return $err;
    };

    my $err = $fail->( sub {
        MsgError->new('fetch failed')->with( previous => bless { url => $_[0] }, 'UrlError' );
    } );
    isa_ok( $err->{previous}, 'UrlError', 'the held error is kept' );
    ok( 0 <= index( $err->{previous}{url}, '[redacted]' ), 'and scrubbed in place' );

    $err = $fail->( sub {
        MsgError->new('fetch failed')->with( previous => OpaqueError->new( $_[0] ) );
    } );
    ok( !exists $err->{previous}, 'a held error that cannot be scrubbed is dropped' );

    $err = $fail->( sub { OpaqueError->new( $_[0] ) } );
    ok( !ref $err, 'an error that cannot be scrubbed comes back as its text' );
};

subtest 'an error quoting only the fetchdef url is scrubbed' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'tok!en 1';
    my $fetch = sub {
        my ($b) = @_;
        return $b->{utility}{fetcher}->(
            $b->{ctx},
            'http://localhost:8903/api/pet',
            { url => $QUERY_URL, method => 'GET', headers => {} }
        );
    };

    my ( undef, $err ) = $fetch->(
        bind_client(
            Voxgig::Station->new( { config => undef } ),
            sub { return ( undef, 'failed: GET ' . $_[2]{url} ) }
        )
    );
    ok( 0 > index( $err, 'tok%21en%201' ), 'a returned string is scrubbed' );
    ok( 0 <= index( $err, '[redacted]' ), 'and marked' );

    eval {
        $fetch->(
            bind_client(
                Voxgig::Station->new( { config => undef } ),
                sub { die 'failed: GET ' . $_[2]{url} . "\n" }
            )
        );
    };
    my $died = $@;
    ok( 0 > index( $died, 'tok%21en%201' ), 'a thrown error is scrubbed' );
    ok( 0 <= index( $died, '[redacted]' ), 'and marked' );
};

subtest 'a status-0 response after a placement is scrubbed' => sub {
    reset_env();
    local $ENV{GNARLY_PETS_APIKEY} = 'tok!en 1';
    my $st = Voxgig::Station->new( { config => undef } );
    my $sent;
    my $b = bind_client(
        $st,
        sub {
            my ( $fctx, $fullurl ) = @_;
            $sent = {
                status     => 0,
                statusText => 'Connection refused: GET ' . $fullurl,
                headers    => { 'content-type' => 'text/plain' },
                json       => sub { undef },
                body       => 'no answer from ' . $fullurl,
                err        => MsgError->new( 'failed: GET ' . $fullurl ),
            };
            return ( $sent, undef );
        }
    );

    my ( $res, $err ) = $b->{utility}{fetcher}
      ->( $b->{ctx}, $QUERY_URL, { method => 'GET', headers => {} } );
    is( $err,           undef, 'tuple err stays undef' );
    is( $res->{status}, 0,     'status kept' );
    for my $text ( $res->{statusText}, $res->{body}, "$res->{err}" ) {
        ok( 0 > index( $text, 'tok%21en%201' ), "scrubbed: $text" );
        ok( 0 <= index( $text, '[redacted]' ), 'and marked' );
    }
    is_deeply( $res->{headers}, { 'content-type' => 'text/plain' }, 'headers pass through' );
    is( ref $res->{json}, 'CODE', 'json reader kept' );

    # Nothing placed: the response comes back untouched.
    ($res) = $b->{utility}{fetcher}
      ->( $b->{ctx}, 'http://localhost:8903/x', { method => 'GET', headers => {} } );
    is( refaddr($res), refaddr($sent), 'an unplaced response is the same object' );
};

{

    package ClosedSDK;

    sub new { return bless { options => $_[1] }, $_[0] }
}

subtest 'connect keeps as and instance out of the SDK options' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );

    my $sdk = $st->connect( 'ClosedSDK', { as => 'spare', base => 'http://x' } );
    is_deeply( [ sort keys %{ $sdk->{options} } ], [qw(base extend feature)],
        'no station-only keys' );
    is( $sdk->{options}{feature}{station}{as}, 'spare', 'the tag rides the station entry' );

    $sdk = $st->adopt( 'ClosedSDK', { instance => 'gnarly-pets$spare' } );
    is_deeply( [ sort keys %{ $sdk->{options} } ], [qw(extend feature)],
        'no station-only keys' );
    is( $sdk->{options}{feature}{station}{instance},
        'gnarly-pets$spare', 'the ref rides the station entry' );
};

subtest 'options() hands a named instance its declared options' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            notes => {
                                base    => 'http://127.0.0.1:9',
                                options => {
                                    headers => { 'x-api-version' => '2022-06-28' },
                                    prefix  => '/v1'
                                }
                            }
                        }
                    }
                }
            }
        }
    );
    my %named = %{ $st->options( 'notes', { suffix => '.json' } ) };
    delete $named{feature};
    is_deeply(
        \%named,
        {
            base    => 'http://127.0.0.1:9',
            headers => { 'x-api-version' => '2022-06-28' },
            prefix  => '/v1',
            suffix  => '.json'
        },
        'the block options sit under the caller'
    );
    my %unnamed = %{ $st->options( { suffix => '.json' } ) };
    delete $unnamed{feature};
    is_deeply( \%unnamed, { suffix => '.json' }, 'an unnamed call is untouched' );
};

subtest 'options() keeps the array form, with station in its pinned place' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            notes      => {},
                            'notes$eu' => { options => { prefix => '/eu' } },
                        }
                    }
                }
            }
        }
    );
    my $names = sub { [ map { $_->{name} } @{ $_[0] } ] };

    my $bare = $st->options( { feature => [ { name => 'retry', active => 1 } ] } )->{feature};
    is_deeply( $names->($bare), [qw(station retry)], 'station first' );
    ok( $bare->[0]{active}, 'station is active' );

    my $tested = $st->options(
        { feature => [ { name => 'test', active => 1 }, { name => 'retry', active => 1 } ] } )
      ->{feature};
    is_deeply( $names->($tested), [qw(test station retry)], 'station after test' );

    my $moved = $st->options(
        {
            feature => [
                { name => 'retry',   active   => 1 },
                { name => 'station', instance => 'notes$eu' },
                { name => 'test',    active   => 1 },
            ]
        }
    );
    is_deeply( $names->( $moved->{feature} ), [qw(retry test station)], 'moved to its place' );
    is( $moved->{feature}[2]{instance}, 'notes$eu', 'the caller station entry is kept' );
    is( $moved->{prefix}, '/eu', 'the instance is read from the array' );
};

subtest 'options() names the instance from a top-level instance or as' => sub {
    for my $named ( { instance => 'gnarly-pets$eu' }, { as => 'gnarly-pets$eu' } ) {
        reset_env();
        my $st = Voxgig::Station->new(
            {
                config => {
                    station  => 1,
                    profiles => {
                        default => {
                            sdk => {
                                'gnarly-pets' =>
                                  { options => { headers => { 'x-api-version' => '1' } } },
                                'gnarly-pets$eu' => { options => { prefix => '/eu' } },
                            }
                        }
                    }
                }
            }
        );
        my $built   = $st->options( { %$named, suffix => '.json' } );
        my %sdkopts = %$built;
        delete $sdkopts{feature};
        is_deeply( \%sdkopts, { prefix => '/eu', suffix => '.json' }, 'merged, names stripped' );

        my $client = { mode => 'live', features => [], options => undef };
        my $ctx    = {
            client  => $client,
            utility => { fetcher => sub { return; } },
            options => {%$built},
            config  => {%$CONFIG},
        };
        my $feature = adapter_feature( $st, {} );
        push @{ $client->{features} }, $feature;
        $feature->init( $ctx, { %{ $built->{feature}{station} } } );
        is_deeply( [ map { $_->{name} } @{ $st->plugins } ],
            ['gnarly-pets$eu'], 'registered under the named ref' );
    }
};

subtest 'connect and adopt hand a named instance its declared options' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            notes => {
                                base    => 'http://127.0.0.1:9',
                                options => {
                                    headers => { 'x-api-version' => '2022-06-28' },
                                    prefix  => '/v1'
                                }
                            }
                        }
                    }
                }
            }
        }
    );
    my $want = {
        base    => 'http://127.0.0.1:9',
        headers => { 'x-api-version' => '2022-06-28' },
        prefix  => '/v1',
    };
    my $plain = sub {
        my %o = %{ $_[0]{options} };
        delete @o{qw(feature extend)};
        return \%o;
    };

    is_deeply( $plain->( $st->connect( 'ClosedSDK', { instance => 'notes' } ) ),
        $want, 'connect' );
    is_deeply( $plain->( $st->adopt( 'ClosedSDK', { instance => 'notes' } ) ),
        $want, 'adopt' );
    is_deeply(
        $plain->(
            $st->connect( 'ClosedSDK',
                { feature => { station => { instance => 'notes' } } } )
        ),
        $want,
        'the station entry names it too'
    );

    is_deeply(
        $plain->(
            $st->connect(
                'ClosedSDK',
                {
                    as      => 'notes$',
                    headers => { 'x-caller' => 'yes' },
                    suffix  => '.json'
                }
            )
        ),
        {
            base    => 'http://127.0.0.1:9',
            headers => { 'x-caller' => 'yes' },
            prefix  => '/v1',
            suffix  => '.json'
        },
        'the caller wins per top-level key, as in build()'
    );
};

subtest 'an unnamed connect warns that declared options cannot reach' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            'gnarly-pets' =>
                              { options => { headers => { 'x-api-version' => '1' } } }
                        }
                    }
                }
            }
        }
    );
    my $client = $st->connect( 'StubSDK', { prefix => '/mine' } );
    ok( !exists $client->{options}{headers}, 'not applied' );

    my @warns = map { $_->{meta}{warn} }
      grep { 'gnarly-pets' eq ( $_->{plugin} // '' ) && defined $_->{meta}{warn} }
      @{ $st->events };
    is( scalar @warns, 1, 'one warning' );
    ok( 0 <= index( $warns[0], '[headers]' ),                    'names the options' );
    ok( 0 <= index( $warns[0], '{ instance: "gnarly-pets" }' ), 'names the fix' );
};

subtest 'feature options: optspec keys, kinds, and strict' => sub {
    reset_env();
    my $test = {
        features => [
            {
                name    => 'test',
                active  => JSON::PP::false,
                options => { active => JSON::PP::false },
                optspec => { entity => '`$MAP`', net => '`$MAP`' },
                strict  => JSON::PP::false,
            }
        ]
    };
    is_deeply(
        checkfeatures(
            { test => { entity => { note => {} }, net => { offline => JSON::PP::true } } },
            $test
        ),
        [],
        'an optspec key is declared'
    );
    my $faults = checkfeatures( { test => { net => 'offline' } }, $test );
    ok( 0 <= index( $faults->[0]{message}, 'expects map, but found string' ),
        'and checked against its type' );

    is_deeply( checkfeatures( { test => { seed => 1 } }, $test ),
        [], 'a feature that is not strict accepts what its SDK accepts' );

    my ($descriptor) =
      Voxgig::Station::Descriptor::normalize_descriptor( $StubSDK::CONFIG, undef );
    $faults = checkfeatures( { retry => { retires => 5 } }, $descriptor );
    is( scalar @$faults, 1, 'a strict feature refuses an undeclared key' );
};

subtest 'a native callable is a function option' => sub {
    my $d = {
        features => [
            {
                name    => 'retry',
                active  => JSON::PP::false,
                options => { active => JSON::PP::false },
                optspec => { sleep => '`$FUNCTION`', label => '`$STRING`' },
                strict  => JSON::PP::false,
            }
        ]
    };
    is_deeply( checkfeatures( { retry => { sleep => sub { return; } } }, $d ),
        [], 'an anonymous sub' );
    is_deeply( checkfeatures( { retry => { sleep => \&reset_env } }, $d ),
        [], 'a named sub' );
    is( scalar @{ checkfeatures( { retry => { sleep => 'fast' } }, $d ) },
        1, 'a string is not a function' );
    is( scalar @{ checkfeatures( { retry => { label => sub { return; } } }, $d ) },
        1, 'a sub is not a string' );
};

subtest 'sdk() takes the test feature options its optspec declares' => sub {
    reset_env();
    my $config = {
        %$StubSDK::CONFIG,
        main    => { %{ $StubSDK::CONFIG->{main} }, slug => 'joplin' },
        feature => {
            test => {
                options   => { active => JSON::PP::false },
                optspec   => { entity => '`$MAP`', net => '`$MAP`' },
                strict    => JSON::PP::false,
                transport => 'base',
            }
        },
    };
    provide( 'joplin',
        { construct => sub { return ClosedSDK->new( $_[0] ) }, config => $config } );

    my $station = sub {
        return Voxgig::Station->new(
            {
                config => {
                    station  => 1,
                    profiles => {
                        default => { sdk => { joplin => { feature => { test => $_[0] } } } }
                    }
                }
            }
        );
    };
    ok( $station->( { active => JSON::PP::true, entity => { note => {} } } )->sdk('joplin'),
        'entity' );
    ok( $station->( { active => JSON::PP::true, net => { offline => JSON::PP::true } } )
          ->sdk('joplin'),
        'net' );

    my $err = do {
        local $@;
        eval { $station->( { entity => 'note' } )->sdk('joplin') };
        $@;
    };
    ok( ref $err && 0 <= index( $err->message, 'expects map, but found string' ),
        'a wrong kind is refused' );
};

# --- events (design station.md 6) ---

subtest 'ring overflow drops oldest and counts' => sub {
    my $buffer = Voxgig::Station::EventBuffer->new(3);
    $buffer->emit( { t => $_, kind => 'station' } ) for 0 .. 4;
    is_deeply( [ map { $_->{t} } @{ $buffer->events } ], [ 2, 3, 4 ], 'oldest dropped' );
    is_deeply( $buffer->status, { buffered => 3, dropped => 2 }, 'drop count' );
};

subtest 'tap serializes and unsubscribes' => sub {
    my $buffer = Voxgig::Station::EventBuffer->new;
    my @seen;
    my $unsub   = $buffer->tap( sub { push @seen, $_[0]->{t} } );
    my $raising = $buffer->tap( sub { die 'tap failure never fails the op' } );
    $buffer->emit( { t => 1, kind => 'station' } );
    $unsub->();
    $raising->();
    $buffer->emit( { t => 2, kind => 'station' } );
    is_deeply( \@seen, [1], 'unsubscribed after first' );
};

# --- profile selection (design station.md 3.5) ---

subtest 'env profile selected unless opt wins' => sub {
    reset_env();
    {
        local $ENV{VOXGIG_STATION_PROFILE} = 'prod';
        is( select_profile(undef),   'prod',  'env profile' );
        is( select_profile('stage'), 'stage', 'opt wins' );
    }
    is( select_profile(undef), 'default', 'default' );
};

# The error catalog is built from a LIST, not a qw(), and the reason is
# a real bug this pins shut: `my @CODES = qw( ... # comment ... )` takes
# every word of every comment as a code, so is_known_code once answered
# true for "#", "Features", "(design" and "8.4,". The corpus's negative
# cases ("station_made_up", "no_such_code") could never catch that - no
# spec would think to enumerate comment fragments - so the guard belongs
# here, beside the declaration it protects.
subtest 'the error catalog admits no comment fragments' => sub {
    ok( is_known_code('station_no_proxy'),      'a real code is known' );
    ok( is_known_code('station_feature_order'), 'the last real code is known' );
    for my $junk ( '#', 'Features', '(design', '8.4,', '8.5).', 'the', 'design' ) {
        ok( !is_known_code($junk), "\"$junk\" is not a code" );
    }
};

# --- the shape, as data (design station.md 4.3) ---
#
# The shape file is the artifact every port reads, so the properties the
# design leans on are asserted HERE rather than trusted: a shape edit
# that quietly reopens a map or drops a default has no other guard.
subtest 'the shape holds its documented properties' => sub {
    my $shape = config_shape();

    my $api = $shape->{profiles}{'`$CHILD`'}{api}{'`$CHILD`'};
    my $sdk = $shape->{profiles}{'`$CHILD`'}{sdk}{'`$CHILD`'};
    is( Voxgig::Station::Descriptor::canonical_serialize($api),
        Voxgig::Station::Descriptor::canonical_serialize($sdk),
        'the two block specs are identical' );

    my @sensitive = MERGE_SENSITIVE();
    is_deeply( \@sensitive, ['active'], 'MERGE_SENSITIVE is exactly [active]' );

    my %block = BLOCK_DEFAULTS();
    ok( exists $block{$_}, "merge-sensitive `$_` has a default" ) for @sensitive;

    # Every default that is NOT a container must be merge-sensitive: a
    # container merges as empty when absent, a scalar does not.
    my %issensitive = map { $_ => 1 } @sensitive;
    for my $key ( sort keys %block ) {
        my $value = $block{$key}->();
        next if ref($value) eq 'HASH' || ref($value) eq 'ARRAY';
        ok( $issensitive{$key}, "scalar default `$key` is merge-sensitive" );
    }

    # `$OPEN` re-opens a map where a foreign grammar must pass through,
    # and the ONLY such grammar is a feature entry's own options.
    my @open;
    my $walk;
    $walk = sub {
        my ( $node, $path ) = @_;
        if ( ref($node) eq 'ARRAY' ) {
            $walk->( $node->[$_], [ @$path, $_ ] ) for 0 .. $#$node;
            return;
        }
        return unless ref($node) eq 'HASH';
        for my $key ( sort keys %$node ) {
            push @open, join( '.', @$path ) if '`$OPEN`' eq $key;
            $walk->( $node->{$key}, [ @$path, $key ] );
        }
    };
    $walk->( $shape, [] );
    is_deeply(
        [ sort @open ],
        [
            'profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`',
            'profiles.`$CHILD`.feature.`$CHILD`',
            'profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`',
        ],
        'the only open nodes are the three feature entries'
    );
};

# JSON.parse's answers, each text it takes beside JSON.stringify's text of
# what it read.
subtest 'a text is JSON if JSON.parse takes it' => sub {
    my %taken = (
        '0' => '0',
        '-0' => '0',
        '-1.50' => '-1.5',
        '1E5' => '100000',
        '1e+05' => '100000',
        '0.5e-0' => '0.5',
        '0e0' => '0',
        '1e400' => 'null',
        '-1.5e-400' => '0',
        '9007199254740993.0' => '9007199254740992',
        '0.1' => '0.1',
        '1234.5678e-2' => '12.345678',
        '1.5e99999999999999999999' => 'null',
        '1.25e-99999999999999999999' => '0',
        '0.0e99999999999999999999' => '0',
        "\t\r\n null \n" => 'null',
        '[ ]' => '[]',
        "{\r\n}" => '{}',
        '"/* 1 // 2"' => '"/* 1 // 2"',
        '"\"\\\\\/\b\f\n\r\t\u00E9"' => "\"\\\"\\\\/\\b\\f\\n\\r\\t\x{e9}\"",
        "\"\x{7f}\x{2028}\x{ffff}\"" => "\"\x{7f}\x{2028}\x{ffff}\"",
        '"a\u0000b"' => '"a\u0000b"',
        '{"a":1,"b":2,"a":3}' => '{"a":3,"b":2}',
    );
    my %read = map {
        $_ => Voxgig::Station::Descriptor::canonical_serialize(
            Voxgig::Station::Profile::parse_config($_) )
    } keys %taken;
    is_deeply( \%read, \%taken, 'each text it takes reads as it reads it' );

    local $SIG{__WARN__} = sub { };
    ok( Voxgig::Station::Profile::parse_config( '[' x 600 . ']' x 600 ),
        "a text nested past JSON::PP's own limit" );

    my @refused = (
        '+1', '01', '-01', '00', '1.', '.5', '-.5', '1.e5', '1e', '1e+', '1e+-5', '1e5.5', '-',
        '--1', '1-2', '1.2.3', '0x10', '1_000', '1,5', 'NaN', 'Infinity', '-Infinity', 'nul',
        'nulls', 'True', "\"a\tb\"", "\"a\nb\"", "\"a\r\nb\"", "\"\0\"", "\"\x{1f}\"", '"\v"',
        '"\x41"', '"\\\'"', '"\0"', '"\u12"', '"\u12G4"', '"\u+123"', '"\u 123"', '"a', '"\"',
        "'a'", '[1,]', '[,1]', '[1 2]', '[1', '[1}', '{"a":1,}', '{,}', '{"a":}', '{"a"}',
        '{"a" 1}', '{a:1}', '{1:2}', '1 // c', '/* c */1', '1 1', "\x{a0}1", "\x{b}1", "\x{feff}1",
        "1\0", '', ' ',
    );
    my @took = grep {
        eval { Voxgig::Station::Profile::parse_config($_); 1 }
          || 'station_config_invalid' ne $@->{code}
    } @refused;
    is_deeply( \@took, [], 'each text it refuses is refused' );
};

subtest 'canonical: a number is written as the canonical writes it' => sub {
    my $inf = 9**9**9;
    my @cases = (
        [ 9223372036854775807.0,  '9223372036854776000' ],
        [ -9223372036854775808.0, '-9223372036854776000' ],
        [ 9007199254740991.0,     '9007199254740991' ],
        [ 4611686018427387904.0,  '4611686018427388000' ],
        [ 18446744073709551615.0, '18446744073709552000' ],
        [ 1e19,                   '10000000000000000000' ],
        [ 1e20,                   '100000000000000000000' ],
        [ 1e21,                   '1e+21' ],
        [ 9.5e21,                 '9.5e+21' ],
        [ 1.5e300,                '1.5e+300' ],
        [ 1.7976931348623157e308, '1.7976931348623157e+308' ],
        [ 5e-324,                 '5e-324' ],
        [ 2**-44,                 '5.684341886080802e-14' ],
        [ 1e-7,                   '1e-7' ],
        [ -2.5e-10,               '-2.5e-10' ],
        [ 0.000001,               '0.000001' ],
        [ 0.1 + 0.2,              '0.30000000000000004' ],
        [ 123456.789,             '123456.789' ],
        [ -123.456,               '-123.456' ],
        [ 1.5,                    '1.5' ],
        [ 100.0,                  '100' ],
        [ 0.0,                    '0' ],
        [ -0.0,                   '0' ],
        [ $inf,                   'null' ],
        [ -$inf,                  'null' ],
        [ $inf - $inf,            'null' ],
        [ 9223372036854775807,    '9223372036854776000' ],
        [ -9223372036854775808,   '-9223372036854776000' ],
        [ 18446744073709551615,   '18446744073709552000' ],
        [ 9007199254740993,       '9007199254740992' ],
        [ 100,                    '100' ],
    );
    is( Voxgig::Station::Descriptor::canonical_serialize( $_->[0] ), $_->[1], $_->[1] )
      for @cases;

    # JSON::PP alone takes some whole doubles past 2^53 for strings.
    is( Voxgig::Station::Descriptor::canonical_serialize(1e16),
        '10000000000000000', 'a whole double past 2^53 is a number' );

    is(
        Voxgig::Station::Descriptor::canonical_serialize(
            Voxgig::Station::Profile::parse_config(
                '{ "limit": 9223372036854775807, "over": 1e400, "near": 9007199254740993 }')
        ),
        '{"limit":9223372036854776000,"near":9007199254740992,"over":null}',
        'the text of an int64 maximum, and 1e400, as the reader takes them'
    );
};

# omni's runner takes 0.3 for 0.30000000000000004, and 5 for "5".
subtest 'a descriptor holds String(value) of a number' => sub {
    my ($descriptor) = Voxgig::Station::Descriptor::normalize_descriptor(
        {
            main    => { name => 0.1 + 0.2, slug => 1e21, version => 1e-7, target => 9007199254740993 },
            options => {
                auth   => { name => 5, prefix => 100.0 },
                base   => -2.5,
                server => { a    => 1.5e300, b => 0 },
            },
            entity => {
                pet => {
                    fields => [ { name => 10, kind => 'String' } ],
                    op => { load => { points => [ { method => 1.5, orig => 0, path => 2.5 } ] } },
                }
            },
            feature => { t => { transport => 0 } },
        },
        {}
    );
    is(
        Voxgig::Station::Descriptor::canonical_serialize($descriptor),
        '{"auth":{"active":true,"credential":[{"option":"apikey","secretname":"1e_21.apikey"}],'
          . '"kind":"apikey","prefix":"100","secretname":"1e_21.apikey"},"base":"-2.5",'
          . '"entities":{"pet":{"fields":{"10":{"kind":"String"}},'
          . '"ops":{"load":{"points":[{"method":"1.5","params":[],"path":"2.5"}]}}}},'
          . '"envtoken":"1E_21","features":[{"active":false,"name":"t","transport":"0"}],'
          . '"name":"0.30000000000000004",'
          . '"server":[{"name":"a","value":"1.5e+300"},{"name":"b","value":"0"}],'
          . '"slug":"1e+21","station":1,"target":"9007199254740992","version":"1e-7"}'
    );
};

subtest 'canonical: a surrogate with no partner is escaped' => sub {
    no warnings 'surrogate';
    is(
        Voxgig::Station::Descriptor::canonical_serialize( { "a\x{d800}" => "\x{dfff}b\x{ffff}" } ),
        qq({"a\\ud800":"\\udfffb\x{ffff}"}), 'in a name and in a value'
    );
};

subtest 'an answer is read as JSON.parse reads it' => sub {
    for (
        [ '\ud83d'               => "\x{fffd}" ],
        [ '\uDE00x\ud83d\ud83d'  => "\x{fffd}x\x{fffd}\x{fffd}" ],
        [ '\ud83d\ude00'         => "\x{1f600}" ],
        [ '\\\\ud83d'             => '\ud83d' ],
        [ "\xef\xbf\xbf"        => "\x{ffff}" ],
        [ "\xed\xa0\x80\xc3\xa9" => "\x{fffd}\x{e9}" ],
        [ "\xf4\x90\x80\x80"     => "\x{fffd}" ],
      )
    {
        my ( $held, $text ) = @$_;
        my $failure =
          Voxgig::Station::Attach::wire_error( '{"error":{"code":"c","message":"' . $held . '"}}' );
        is( $failure->{message}, $text, unpack 'H*', $held );
    }
    is( Voxgig::Station::Attach::wire_error('{"error":{"code":"c","message":"\ud8zz"}}'),
        undef, 'an escape that is no hex' );
};

# The normalized form is an input to VALIDATION and to nothing else, so
# the raw config every other consumer reads must come back untouched.
subtest 'normalize_config never mutates its input' => sub {
    my $raw = {
        station  => 1,
        profiles => {
            default => { sdk => { solar => { feature => { retry => {} } } } }
        },
    };
    my $before = Voxgig::Station::Descriptor::canonical_serialize($raw);
    my $out    = normalize_config($raw);

    is( Voxgig::Station::Descriptor::canonical_serialize($raw),
        $before, 'the input is unchanged' );
    ok( !exists $raw->{profiles}{default}{api}, 'no container synthesized in place' );
    ok( exists $out->{profiles}{default}{api},  'the copy has the container' );
    ok( $out->{profiles}{default}{sdk}{solar}{active}, 'the copy has `active`' );
    ok(
        $out->{profiles}{default}{sdk}{solar}{feature}{retry}{active},
        'a named feature defaults active'
    );
    is( normalize_config('nope'), 'nope', 'a non-map passes through' );
};

# --- the factory table (design station.md 6.2) ---

subtest 'provide is idempotent and conflicts loudly' => sub {
    reset_env();
    my $factory = stub_factory();

    my $entry = provide( 'gnarly-pets', $factory );
    is( $entry->{api}, 'gnarly-pets', 'entry keyed by api' );
    is( $entry->{descriptor}{slug}, 'gnarly-pets',
        'the descriptor is normalized AT PROVIDE TIME' );
    # Module self-registration PLUS an explicit provide for one api is an
    # ordinary thing for an application to end up with, so the same pair
    # twice is a no-op rather than an error.
    is( refaddr( provide( 'gnarly-pets', $factory ) ),
        refaddr($entry), 'the same pair twice is a no-op' );
    is_deeply( provided(), ['gnarly-pets'], 'provided() lists the slug' );

    my $err = do {
        local $@;
        eval {
            provide( 'gnarly-pets',
                {
                    construct => $factory->{construct},
                    config    => { %{ $factory->{config} } },
                }
            );
        };
        $@;
    };
    is( $err->code, 'station_factory_conflict', 'a different pair conflicts' );

    reset_factories();
    is_deeply( provided(), [], 'reset clears the table' );
};

# --- the loader (design station.md 6.3) ---

{

    package FakeMod::SDK;
    sub new { return bless { built => 1 }, shift }
}
{

    package FakeMod;
    our $config = { main => { slug => 'fake', version => '1.0.0' } };
}
{

    package BareMod::SDK;
    sub new { return bless {}, shift }
}
{

    package GenMod::PadSDK;
    sub new { return bless {}, shift }

    package GenMod::PadConfig;
    sub shared_config { return { main => { slug => 'pad', version => '2.0.0' } } }

    package GenMod::BrokenSDK;
    our @ISA = ('GenMod::PadSDK');

    package GenMod::BrokenConfig;
    sub shared_config { die "no config for you\n" }
}

subtest 'check_package admits module names and nothing else' => sub {
    is( check_package( 'x', 'Acme::Stripe' ), 'Acme::Stripe', 'a module name' );

    for my $bad ( '', './local', '/abs/path', '~/home', 'https://x/y',
        'a\\b', 'pkg/../../escape', 'pkg/./here' )
    {
        my $err = do {
            local $@;
            eval { check_package( 'x', $bad ) };
            $@;
        };
        is( $err->code, 'station_sdk_load', "refused: \"$bad\"" );
    }

    # A TRAVERSAL SEGMENT IS NOT A LEADING MARKER: `pkg/../../escape`
    # starts with neither `.` nor `/`, so a first-character check passes
    # it and the host resolves it from outside the named dependency.
    is( camelify('stripe-eu'),      'StripeEu',   'camelify splits and caps' );
    is( camelify('voxgig_solar.1'), 'VoxgigSolar1', 'runs of non-alphanumerics' );
};

subtest 'the loader fills the same table both paths' => sub {
    reset_env();

    # Path 1: loading the package self-registers, and the loader stops
    # there rather than reading its exports.
    ok( Voxgig::Station::Loader::load_sync( 'loadable', 'StationTestLoadable' ),
        'loaded' );
    my $entry = factory_for('loadable');
    ok( defined $entry, 'a factory arrived' );
    is( $entry->{descriptor}{slug}, 'loadable',
        'with its descriptor already normalized' );

    # The RETROFIT path: nothing self-registered, so the pair is built
    # from the module's constructor and its `config` singleton.
    ok( Voxgig::Station::Loader::load_sync( 'retrofit', 'StationTestRetrofit' ),
        'loaded' );
    is( factory_for('retrofit')->{descriptor}{slug}, 'retrofit',
        'retrofit factory built from the exports' );

    # An api that already has a factory is not loaded again.
    ok( Voxgig::Station::Loader::load_sync( 'loadable', 'StationTestLoadable' ),
        'idempotent' );
    is_deeply( provided(), [ 'loadable', 'retrofit' ], 'both registered' );
};

subtest '`package` closes the loop, and only from repo-scoped config' => sub {
    reset_env();
    my $config = {
        station  => 1,
        profiles => {
            default => {
                api => { retrofit => { package => 'StationTestRetrofit' } },
                sdk => { retrofit  => {} },
            }
        },
    };

    my $st = Voxgig::Station->new( { config => $config } );
    my $sdk = $st->sdk('retrofit');
    isa_ok( $sdk, 'StationTestRetrofit::SDK', 'constructed through the loader' );
    is( $st->plugins->[0]{name}, 'retrofit', 'and registered' );

    # `package` names CODE TO LOAD, and a user-level station.json sits
    # outside the repo's review boundary - so it is IGNORED WITH A
    # WARNING rather than imported. Everything else in that config still
    # applies; this narrows one key rather than distrusting the file.
    reset_env();
    my $user = Voxgig::Station->new( { config => $config, repo_scoped => 0 } );
    my $err = do {
        local $@;
        eval { $user->sdk('retrofit') };
        $@;
    };
    is( $err->code, 'station_no_factory', 'not loaded from a user-level file' );
    my @warns = grep {
        'station' eq $_->{kind}
          && 0 <= index( ( $_->{meta}{warn} || '' ), 'ignoring `package`' )
    } @{ $user->events };
    is( scalar @warns, 1, 'and says so once' );

    # `load => 0` is accepted and inert on the same path.
    reset_env();
    my $off = Voxgig::Station->new( { config => $config, load => 0 } );
    is( $off->loader_package( 'retrofit', $config->{profiles}{default}{api}{retrofit} ),
        undef, 'load => 0 disables the loader' );
};

subtest 'factory_from_module reads the constructor AND the config' => sub {
    my $factory = factory_from_module( 'fake', 'FakeMod' );
    isa_ok( $factory->{construct}->( {} ), 'FakeMod::SDK', 'constructed' );
    is( $factory->{config}{main}{slug}, 'fake', 'config singleton found' );

    # A module exporting a constructor but no config cannot have its
    # feature schema read before construction, which is the whole point
    # of carrying `config` (6.2).
    my $err = do {
        local $@;
        eval { factory_from_module( 'bare', 'BareMod' ) };
        $@;
    };
    is( $err->code, 'station_sdk_load', 'no config singleton is an error' );
    ok( 0 <= index( "$err", 'no `config` singleton' ), 'the message says why' );

    my $miss = do {
        local $@;
        eval { factory_from_module( 'nothing', 'FakeMod::SDK' ) };
        $@;
    };
    is( $miss->code, 'station_sdk_load', 'no constructor is an error' );
    ok( 0 <= index( "$miss", 'tried [' ), 'the message names what was tried' );
};

subtest 'factory_from_module reads a generated `<Name>Config` package' => sub {
    my $factory = factory_from_module( 'pad', 'GenMod' );
    isa_ok( $factory->{construct}->( {} ), 'GenMod::PadSDK', 'constructed' );
    is( $factory->{config}{main}{version}, '2.0.0', 'its shared_config read' );

    my $err = do {
        local $@;
        eval { factory_from_module( 'broken', 'GenMod' ) };
        $@;
    };
    is( $err->code, 'station_sdk_load', 'a config that fails is an error' );
    ok( 0 <= index( "$err", 'config could not be read: no config for you' ),
        'the message carries the failure' );
};

subtest 'the loader builds a generated SDK that registers nothing' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        api => {
                            'station-test-genpad' =>
                              { package => 'StationTestGenpadSDK' }
                        },
                        sdk => { 'station-test-genpad' => {} },
                    }
                },
            }
        }
    );
    isa_ok( $st->sdk('station-test-genpad'), 'StationTestGenpadSDK',
        'constructed through the loader' );
    is( factory_for('station-test-genpad')->{descriptor}{version},
        '0.2.0', 'with the descriptor from its shared_config' );
};

# --- the declarative front door (design station.md 6) ---

sub declared_station {
    my ($sdkblocks) = @_;
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    return Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => { default => { sdk => $sdkblocks } },
            }
        }
    );
}

subtest 'sdk() caches and create() does not' => sub {
    my $st = declared_station( { 'gnarly-pets' => {} } );

    my $a = $st->sdk('gnarly-pets');
    my $b = $st->sdk('gnarly-pets');
    isa_ok( $a, 'StubSDK', 'constructed' );
    is( refaddr($a), refaddr($b), 'sdk() caches by name' );

    # The carried adapter rode `extend`, so the client is REGISTERED and
    # wrapped even though StubSDK declares no station feature of its own.
    is( scalar @{ $st->plugins }, 1, 'registered' );
    is( $st->plugins->[0]{name}, 'gnarly-pets', 'registered under the instance' );
    is( $a->{options}{apikey}, $PLACEHOLDER, 'placeholder planted' );

    my $c = $st->create('gnarly-pets');
    isnt( refaddr($c), refaddr($a), 'create() is uncached' );
    is( scalar @{ $st->plugins }, 2, 'and registers a second instance' );
    is( $st->plugins->[1]{name}, 'gnarly-pets$1', 'under an auto-assigned tag' );
    is( $st->plugins->[1]{api}, 'gnarly-pets', 'grouped by api' );
    is( $c->{options}{apikey}, '[station:gnarly-pets$1]',
        'two live instances have distinct placeholders' );
};

subtest 'the composed feature order reaches the constructor' => sub {
    reset_env();
    my $feature = { %{ $StubSDK::CONFIG->{feature} }, cache => {} };
    provide( 'gnarly-pets', {
        construct => sub { return StubSDK->new( $_[0] ) },
        config    => { %{$StubSDK::CONFIG}, feature => $feature },
    } );
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            'gnarly-pets' => {
                                feature => { test => {}, retry => { retries => 2 } }
                            }
                        }
                    }
                },
            }
        }
    );

    # `test` substitutes the base transport so it takes the innermost
    # band; everything else is band 0, outside it. The constructor takes
    # sdkgen's ordered list, in init order: innermost first.
    is_deeply( $st->features_of('gnarly-pets')->{ordered},
        [ 'retry', 'station', 'test' ], 'station is pinned outside the base' );

    my $sdk = $st->sdk('gnarly-pets');
    is_deeply(
        [ map { $_->{name} } @{ $sdk->{options}{feature} } ],
        [ 'test', 'station', 'retry' ],
        'the constructor got them innermost first'
    );

    # A constraint the alphabet disagrees with still decides the nesting,
    # and create()'s per-call features join the same merge.
    my $tuned = $st->create( 'gnarly-pets',
        { feature => { retry => { retries => 5 }, cache => { order => { before => 'retry' } } } } );
    is_deeply(
        [ map { $_->{name} } @{ $tuned->{options}{feature} } ],
        [ 'test', 'station', 'retry', 'cache' ],
        'cache outside retry'
    );
    my ($retry) = grep { 'retry' eq $_->{name} } @{ $tuned->{options}{feature} };
    is( $retry->{retries}, 5, 'a per-call key merges over the declared entry' );
    ok( $retry->{active}, 'without dropping what it did not name' );
    my $listed =
      $st->create( 'gnarly-pets', { feature => [ { name => 'retry', retries => 7 } ] } );
    my ($lretry) = grep { 'retry' eq $_->{name} } @{ $listed->{options}{feature} };
    is( $lretry->{retries}, 7, 'the list form is read by name' );

    # ...and 6.1's inverted binding takes the instance name as an
    # OPTIONAL LEADING argument, so every existing options({...}) call is
    # unchanged.
    my $named = $st->options( 'gnarly-pets$eu', { base => 'http://x' } );
    is( $named->{feature}{station}{instance}, 'gnarly-pets$eu', 'named form' );
    is( $named->{base}, 'http://x', 'extra still applies' );
    my $bare = $st->options( { base => 'http://y' } );
    ok( !exists $bare->{feature}{station}{instance}, 'bare form is unchanged' );
    is( $bare->{base}, 'http://y', 'and still carries the extra' );
};

subtest 'a declared tag reserves an auto tag' => sub {
    my $st = declared_station(
        { 'gnarly-pets' => {}, 'gnarly-pets$1' => {} } );

    # THE REGISTRY ALONE IS NOT ENOUGH: `gnarly-pets$1` is declared and
    # not yet built, so a registry-only check would hand its identity to
    # the auto-tagged client and leave instances() reporting it live with
    # the wrong client.
    is( $st->autotag('gnarly-pets'), 'gnarly-pets$2', 'declaration reserves' );
};

subtest 'build refuses an unknown or barred instance' => sub {
    my $st = declared_station(
        { 'gnarly-pets' => {}, 'gnarly-pets$off' => { active => JSON::PP::false } }
    );

    my $unknown = do {
        local $@;
        eval { $st->sdk('gnarly-pets$nope') };
        $@;
    };
    is( $unknown->code, 'station_no_instance', 'unknown instance' );
    ok( 0 <= index( "$unknown", 'declared: [' ), 'the message lists what is declared' );

    my $barred = do {
        local $@;
        eval { $st->sdk('gnarly-pets$off') };
        $@;
    };
    is( $barred->code, 'station_instance_inactive', 'active: false bars running' );

    my $rows = $st->instances;
    is( scalar @$rows, 2, 'both stay visible in instances()' );
    is( $rows->[0]{name},   'gnarly-pets',     'sorted by name' );
    is( $rows->[1]{active}, 0,                 'the barred one is inactive' );
    is( $rows->[0]{live},   0,                 'declared is not live' );
};

subtest 'no factory names only the remedies this port offers' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => { default => { sdk => { 'gnarly-pets' => {} } } },
            }
        }
    );
    my $err = do {
        local $@;
        eval { $st->sdk('gnarly-pets') };
        $@;
    };
    is( $err->code, 'station_no_factory', 'no factory' );
    ok( 0 <= index( "$err", 'Voxgig::Station->provide' ), 'names provide' );
    ok( 0 <= index( "$err", 'api.gnarly-pets.package' ), 'names the loader key' );
};

# THE ALIAS IS RECORDED, NOT THE FIELDS. Carrying the declared `secret`
# through the feature options and stopping there leaves `policy`, `base`
# and everything else behind, so an auto-tagged client silently loses its
# declared instance's hosts allowlist and falls back to the wider
# api-level one.
subtest 'an auto tag stands for its declared instance' => sub {
    my $st = declared_station(
        {
            'gnarly-pets$eu' => {
                base   => 'http://eu:9',
                policy => { hosts => ['eu.example'] },
            }
        }
    );

    $st->create('gnarly-pets$eu');
    is( $st->declared_ref('gnarly-pets$1'), 'gnarly-pets$eu', 'alias recorded' );
    is_deeply( $st->block_for('gnarly-pets$1')->{policy}{hosts},
        ['eu.example'], 'the declared policy still governs the tag' );

    # ...and so does the declared instance's secret NAME, so every
    # per-request client of one instance shares one broker cache entry.
    is( $st->plugins->[0]{secretname}, 'gnarly_pets_eu.apikey',
        'the secret name follows the declared ref, not the tag' );
};

subtest 'features_of merges, provenances and composes the budget' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        feature => { retry => { retries => 2 } },
                        sdk     => {
                            'gnarly-pets' => {
                                feature => { retry => { wait => 5 } },
                                policy  => { budget => { rps => 7, concurrency => 3 } },
                            }
                        },
                    }
                },
            }
        }
    );

    my $of = $st->features_of('gnarly-pets');
    is( $of->{merged}{retry}{retries}, 2, 'profile level survives' );
    is( $of->{merged}{retry}{wait},    5, 'block level merges per key' );
    is( $of->{from}{retry}{retries}, 'default.feature', 'provenance: profile' );
    is( $of->{from}{retry}{wait},    'default.sdk',     'provenance: block' );

    # The budget is composed INTO the merged map, so build() orders it
    # with the ordinary rules and check() validates it against the SDK's
    # own declaration rather than it quietly doing nothing.
    ok( $of->{merged}{ratelimit}{active}, 'ratelimit switched on by policy' );
    is( $of->{merged}{ratelimit}{rate},  7, 'rps -> refill rate' );
    is( $of->{merged}{ratelimit}{burst}, 3, 'concurrency -> burst' );
    is( $of->{from}{ratelimit}{rate}, 'policy.budget', 'provenance: policy' );

    # THE IMPLICIT STATION ENTRY is for ordering only: it is never in
    # `merged`, and without it checkpin would be a permanent no-op.
    ok( !exists $of->{merged}{station}, 'station is not in the merge' );
    is( $of->{ordered}[-1], 'station', 'station is pinned innermost' );

    my $rows = $st->features( { feature => 'retry' } );
    is( scalar @$rows, 1, 'the fleet view narrows to the rows carrying it' );
    is_deeply( $rows->[0]{ordered}, ['retry'], 'and narrows each row to it' );
    is_deeply( $st->features( { feature => 'nope' } ), [],
        'a feature nothing carries is an empty answer' );
};

subtest 'check() catches a feature typo without constructing' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            'gnarly-pets' =>
                              { feature => { retry => { retires => 5 } } }
                        }
                    }
                },
            }
        }
    );

    my $out = $st->check;
    is_deeply( $out->{ok}, [], 'nothing passed' );
    is( scalar @{ $out->{failed} }, 1, 'one failure' );
    is( $out->{failed}[0]{code}, 'station_feature_option', 'the typo is the code' );
    ok( 0 <= index( $out->{failed}[0]{message}, 'declares no option "retires"' ),
        'the message names the key' );
    is( scalar @{ $st->plugins }, 0, 'and nothing was constructed' );

    # ...and the same check runs on the production path, so sdk() cannot
    # silently ignore it either.
    my $err = do {
        local $@;
        eval { $st->sdk('gnarly-pets') };
        $@;
    };
    is( $err->code, 'station_feature_option', 'sdk() fails the same way' );
};

subtest "create() holds the call's own order against station's pin" => sub {
    reset_env();
    provide( 'gnarly-pets', {
        construct => sub { StubSDK->new( $_[0] ) },
        config    => { %{$StubSDK::CONFIG},
            feature => { %{ $StubSDK::CONFIG->{feature} }, cache => {} } },
    } );
    my $st = Voxgig::Station->new( { config => { station => 1,
        profiles => { default => { sdk => { 'gnarly-pets$t' => {} } } } } } );

    for my $feature ( { retry => { order => { after => 'station' } } },
        [ { name => 'cache', order => { band => 150 } } ] )
    {
        local $@;
        eval { $st->create( 'gnarly-pets$t', { feature => $feature } ) };
        is( ref($@) ? $@->code : "$@", 'station_feature_order', "refused as station.json's is" );
    }

    my $kept = $st->create( 'gnarly-pets$t', { feature => [
        { name => 'retry', active => JSON::PP::true },
        { name => 'cache', order => { before => 'station' } } ] } );
    is_deeply( [ map { $_->{name} } @{ $kept->{options}{feature} } ],
        [ 'station', 'cache', 'retry' ], 'a constraint that keeps the pin is honoured' );
};

subtest "create() checks the call's own features before constructing" => sub {
    reset_env();
    my @built;
    provide( 'gnarly-pets', {
        construct => sub { push @built, $_[0]; return StubSDK->new( $_[0] ) },
        config    => $StubSDK::CONFIG,
    } );
    my $st = Voxgig::Station->new( { config => { station => 1,
        profiles => { default => { sdk => { 'gnarly-pets$t' => {} } } } } } );

    my $fails = sub {
        my ($overrides) = @_;
        local $@;
        eval { $st->create( 'gnarly-pets$t', $overrides ) };
        return ref($@) ? $@->code : "$@";
    };
    is( $fails->( { feature => { ratelimt => { active => JSON::PP::true } } } ),
        'station_feature_unknown', 'an unknown per-call feature' );
    is( $fails->( { feature => [ { name => 'retry', retires => 5 } ] } ),
        'station_feature_option', 'a list-form typo on a strict feature' );
    is( scalar @built, 0, 'and nothing was constructed' );

    # station's own entry is the adapter's to read, and StubSDK does not
    # declare it.
    $st->create( 'gnarly-pets$t',
        { feature => { retry => { retries => 3 }, station => { active => JSON::PP::true } } } );
    is( scalar @built, 1, 'station rides through' );
};

subtest 'features_of answers an auto-tagged client from its declaration' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $st = Voxgig::Station->new( { config => { station => 1, profiles => { default => {
        api => { 'gnarly-pets' =>
              { feature => { retry => { active => JSON::PP::true, retries => 1 } } } },
        sdk => { 'gnarly-pets$eu' => { feature => { retry => { retries => 4 } } } },
    } } } } );

    my $client = $st->create('gnarly-pets$eu');
    my ($retry) = grep { 'retry' eq $_->{name} } @{ $client->{options}{feature} };
    is( $retry->{retries}, 4, 'the client is built from its declaration' );

    my $view = $st->features_of('gnarly-pets$1');
    is( $view->{merged}{retry}{retries}, 4, 'features_of reads the same' );
    is( $view->{from}{retry}{retries}, 'default.sdk', 'provenance: the declared block' );
    is( $view->{from}{retry}{active}, 'default.api', 'provenance: the api level' );
};

subtest 'warm resolves by secret name and misses what is undeclared' => sub {
    reset_env();
    local $ENV{SHARED_APIKEY} = 'shared-value';
    provide( 'gnarly-pets', stub_factory() );
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        api => { 'gnarly-pets' => { secret => 'shared.apikey' } },
                        sdk => { 'gnarly-pets' => {}, 'gnarly-pets$eu' => {} },
                    }
                },
            }
        }
    );

    my $out = $st->warm;
    is_deeply( $out->{warmed}, [ 'gnarly-pets', 'gnarly-pets$eu' ],
        'both warmed off one shared name' );
    is_deeply( $out->{missed}, [], 'nothing missed' );

    # A NAME NOBODY DECLARED OR REGISTERED IS A MISS, NOT A LOOKUP - a
    # wider fallback would let a typo derive a secret name, call the
    # provider, and report a nonexistent instance warmed off a shared
    # api-level credential.
    my $typo = $st->warm( ['gnarly-pets$prodd'] );
    is_deeply( $typo->{warmed}, [], 'the typo warmed nothing' );
    is_deeply( $typo->{missed}, ['gnarly-pets$prodd'], 'it is a miss' );
};

subtest 'warm answers a hoisted credential for its own instance alone' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $warm = sub {
        my ( $values, $names ) = @_;
        my $st = Voxgig::Station->new(
            {
                config => {
                    station  => 1,
                    profiles => {
                        default => {
                            secrets => { providers => [ { kind => 'memory', values => $values } ] },
                            api     => { 'gnarly-pets' => { secret => 'shared.key' } },
                            sdk     => { 'gnarly-pets$a' => {}, 'gnarly-pets$b' => {} },
                        }
                    },
                }
            }
        );
        $st->build( 'gnarly-pets$a', undef, { apikey => 'sk-resident-a' } );
        my $out = $st->warm($names);
        $st->close;
        return $out;
    };

    is_deeply(
        $warm->( {}, [ 'gnarly-pets$a', 'gnarly-pets$b' ] ),
        { warmed => ['gnarly-pets$a'], missed => ['gnarly-pets$b'] },
        'the hoisted instance first warms only itself'
    );
    is_deeply(
        $warm->( {}, [ 'gnarly-pets$b', 'gnarly-pets$a' ] ),
        { warmed => ['gnarly-pets$a'], missed => ['gnarly-pets$b'] },
        'the hoisted instance second is still warmed'
    );
    is_deeply(
        $warm->( { SHARED_KEY => 'sk-shared' }, [ 'gnarly-pets$a', 'gnarly-pets$b' ] ),
        { warmed => [ 'gnarly-pets$a', 'gnarly-pets$b' ], missed => [] },
        'the shared secret warms the other'
    );
};

subtest 'warm asks for the first name a list of secret names writes' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        secrets => {
                            providers => [ { kind => 'memory', values => { SHARED_KEY => 'sk-shared' } } ]
                        },
                        api => { 'gnarly-pets' => { secret => [ 'shared.key', 'shared.pass' ] } },
                        sdk => { 'gnarly-pets$a' => {}, 'gnarly-pets$b' => { secret => [] } },
                    }
                },
            }
        }
    );
    is_deeply( $st->warm, { warmed => ['gnarly-pets$a'], missed => ['gnarly-pets$b'] },
        'the list\'s first name warms; an empty list derives its own' );
    $st->close;
};

subtest 'a memory store: a number is its text, an undef falls through' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        secrets => {
                            providers => [
                                { kind => 'memory', values => { PAD_APIKEY => 1e-7, ODD_APIKEY => undef } },
                                { kind => 'memory', values => { PAD_APIKEY => 'weaker', ODD_APIKEY => 'odd-key' } },
                            ]
                        }
                    }
                },
            }
        }
    );
    is( $st->{broker}->value( 'pad', 'pad.apikey' ), '1e-7',    'the number' );
    is( $st->{broker}->value( 'odd', 'odd.apikey' ), 'odd-key', 'the undef' );
    is( $st->{broker}->scrub('k=1e-7'),              'k=[redacted]', 'scrubbed as it was sent' );
};

subtest 'an empty chain asks no store' => sub {
    reset_env();
    local $ENV{PAD_APIKEY} = 'from-env';
    my $st = Voxgig::Station->new(
        { config => { station => 1, profiles => { default => { secrets => { providers => [] } } } } } );
    ok( !eval { $st->{broker}->value( 'pad', 'pad.apikey' ); 1 }, 'refused' );
    is( $@->code, 'station_secret_no_value', 'no store had it' );
};

subtest 'a store that cannot be read fails the lookup, and an absent one is a miss' => sub {
    my $tmp = File::Temp::tempdir( CLEANUP => 1 );
    for my $at (qw(folder folder/PAD_APIKEY folder/.env locked locked/deep)) {
        mkdir "$tmp/$at" or die $!;
    }
    symlink "$tmp/loop", "$tmp/loop" or die $!;
    open( my $fh, '>', "$tmp/plain" ) or die $!;
    close $fh;
    chmod 0, "$tmp/locked";

    # Root enters any folder.
    my @locked = -e "$tmp/locked/deep" ? () : qw(locked locked/deep);
    my @unread = ( qw(loop loop/deep folder), @locked );
    for my $at ( @unread, qw(absent/deep plain plain/deep) ) {
        my $want = ( grep { $at eq $_ } @unread ) ? 'station_secret_error' : 'weaker';
        for my $store (
            { kind => 'file',   dir  => "$tmp/$at" },
            { kind => 'dotenv', file => "$tmp/$at/.env" },
            { kind => 'dotenv', file => "$tmp/$at" }
          )
        {
            my $broker = Voxgig::Station::SecretBroker->new(
                [ $store, { kind => 'memory', values => { PAD_APIKEY => 'weaker' } } ] );
            my $got = eval { $broker->value( 'pad', 'pad.apikey' ) };
            if ( my $err = $@ ) {
                like( "$err", qr/provider cannot read/, 'in the store\'s words' );
                $got = $err->code;
            }
            is( $got, $want, join( ' ', %$store ) );
        }
    }
    chmod 0700, "$tmp/locked";
};

subtest 'a memory store reads a map the application fills in after open' => sub {
    reset_env();
    my $values = { PAD_APIKEY => undef };
    my $st     = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => { default => { secrets => { providers => [ { kind => 'memory', values => $values } ] } } },
            }
        }
    );
    $values->{PAD_APIKEY} = 'filled';
    is( $st->{broker}->value( 'pad', 'pad.apikey' ), 'filled' );
};

subtest 'the broker caches by secret name, not by instance' => sub {
    reset_env();
    my $st = Voxgig::Station->new( { config => undef } );
    {
        local $ENV{SHARED_APIKEY} = 'once';
        is( $st->{broker}->value( 'a', 'shared.apikey' ), 'once', 'resolved' );
    }

    # The env var is gone; a cache keyed by INSTANCE would go back to the
    # store for `b` and fail. At 26 instances over 20 apis that is one
    # store round-trip turned into 26.
    is( $st->{broker}->value( 'b', 'shared.apikey' ), 'once',
        'a second instance of one name is a cache hit' );
};

subtest 'a held value inside another held value encoded form' => sub {
    for my $held ( [ '%', 'secret!' ], [ 'secret!', '%' ] ) {
        my $broker = Voxgig::Station::SecretBroker->new( [] );
        $broker->hoist( "k$_", $held->[$_] ) for 0 .. $#$held;
        is( $broker->scrub('token=secret%21'), 'token=[redacted]', "@$held" );
    }
};

subtest 'forms that overlap in the text are redacted as one span' => sub {
    my $broker = Voxgig::Station::SecretBroker->new( [] );
    $broker->hoist( 'a', 'ab!' );
    $broker->hoist( 'b', '!c' );
    is( $broker->scrub('x=ab%21c&y=!c'), 'x=[redacted]&y=[redacted]', 'one span' );
};

subtest 'sekreto own redact cannot hide an encoded form' => sub {
    local $ENV{SCRUB_APIKEY} = 'abcd';
    my $broker = Voxgig::Station::SecretBroker->new( [ { kind => 'env' } ] );
    is( $broker->value( 'scrub', 'scrub.apikey' ), 'abcd', 'resolves' );
    $broker->hoist( 'other', 'abcd!x' );
    is( $broker->scrub('k=abcd%21x'), 'k=[redacted]', 'sekreto runs second' );
};

sub allow_station {
    my ($allow) = @_;
    return Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles =>
                  { default => { sdk => { 'gnarly-pets' => { policy => { allow => $allow } } } } },
            }
        }
    );
}

# An entity operation's context, as the pipeline hands it to PrePoint.
sub opctx {
    my ( $client, $entity, $name, $reqmatch ) = @_;
    return {
        client   => $client,
        op       => { entity => $entity, name => $name, input => 'match' },
        reqmatch => $reqmatch // {},
        out      => {},
    };
}

subtest 'policy allow leaves the SDK own options allow' => sub {
    reset_env();
    my $own = { op => 'create,load,list', method => 'GET,POST' };
    my $b   = bind_client(
        allow_station( { op => [ 'load', 'list' ], method => ['GET'] } ),
        sub { return ( okres(), undef ) },
        { extra => { allow => {%$own} } }
    );
    my $c = bind_client( allow_station( { op => ['load'] } ), sub { return ( okres(), undef ) } );
    is_deeply( $b->{options}{allow}, $own, 'policy writes nothing into the SDK\'s allow' );
    ok( !exists $c->{options}{allow}, 'nor adds one' );
};

subtest 'policy allow refuses an entity op at PrePoint' => sub {
    reset_env();
    my $st = allow_station( { op => [ 'load', 'planet.list' ] } );
    my $b = bind_client( $st, sub { return ( okres(), undef ) } );

    my $refused = opctx( $b->{client}, 'planet', 'create' );
    $b->{feature}->PrePoint($refused);
    is( $refused->{out}{point}->code, 'station_op_allow', 'refused in out.point' );
    is( "$refused->{out}{point}",
        'station_op_allow: operation "planet.create" denied by the allow.op policy of plugin '
          . '"gnarly-pets"',
        'naming the operation'
    );

    for my $pair ( [ 'planet', 'load' ], [ 'planet', 'list' ] ) {
        my $admitted = opctx( $b->{client}, @$pair );
        $b->{feature}->PrePoint($admitted);
        ok( !exists $admitted->{out}{point}, join( '.', @$pair ) );
    }

    my $acted = opctx( $b->{client}, 'planet', 'create', { '$action' => 'launch' } );
    $b->{feature}->PrePoint($acted);
    is( "$acted->{out}{point}",
        'station_op_allow: operation "planet.create:launch" denied by the allow.op policy of '
          . 'plugin "gnarly-pets"',
        'an action names its key'
    );

    is_deeply( [ map { $_->{err}{code} } @{ events_of( $st, 'error' ) } ],
        [ 'station_op_allow', 'station_op_allow' ], 'an error event for each' );
};

subtest 'policy allow meets each request in the transport, in test mode too' => sub {
    reset_env();
    my $st = allow_station( { op => [ 'planet.load', 'direct' ], method => ['get'] } );
    my $sent = 0;
    my $b = bind_client( $st, sub { $sent++; return ( okres(), undef ) } );
    $b->{client}{mode} = 'test';
    my $send = sub {
        my ( $op, $method ) = @_;
        my $ctx = { %{ $b->{ctx} }, ( defined $op ? ( op => $op ) : () ) };
        return $b->{utility}{fetcher}->( $ctx, 'https://api.x.com/v1', { method => $method } );
    };

    is( ( $send->( { entity => 'planet', name => 'load' }, 'GET' ) )[0]{status}, 200, 'load' );
    is( ( $send->( { entity => '', name => 'direct' }, 'GET' ) )[0]{status}, 200, 'direct' );
    is( ( $send->( { entity => 'planet', name => 'remove' }, 'GET' ) )[1]->code,
        'station_op_allow', 'remove' );
    is( ( $send->( { entity => '_', name => 'direct' }, 'POST' ) )[1]->code,
        'station_method_allow', 'a POST' );
    is( ( $send->( undef, 'DELETE' ) )[1]->code, 'station_method_allow', 'no operation' );
    is( $sent, 2, 'only the admitted reach the transport' );
};

subtest 'policy allow at the api level reaches a tagged instance' => sub {
    reset_env();
    my $st = Voxgig::Station->new(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        api => { 'gnarly-pets' => { policy => { allow => { method => ['GET'] } } } },
                        sdk => { 'gnarly-pets$eu' => {} },
                    }
                },
            }
        }
    );
    my $b = bind_client( $st, sub { return ( okres(), undef ) },
        { fopts => { as => 'eu' } } );
    my ( undef, $err ) =
      $b->{utility}{fetcher}->( $b->{ctx}, 'https://api.x.com/v1', { method => 'POST' } );
    is( "$err",
        'station_method_allow: method "POST" denied by the allow.method policy of plugin '
          . '"gnarly-pets$eu"',
        'refused under the instance'
    );
};

subtest 'the descriptor carries a feature option schema and role' => sub {
    my ($descriptor) = Voxgig::Station::Descriptor::normalize_descriptor(
        {
            main    => { slug => 'x', version => '1.0.0', target => 'perl' },
            feature => {
                plain => {},
                retry => {
                    options   => { retries => 1 },
                    transport => 'wrap',
                },
            },
        },
        undef
    );

    my %byname = map { $_->{name} => $_ } @{ $descriptor->{features} };
    ok( !exists $byname{plain}{options}, 'absent stays absent' );
    is_deeply( $byname{retry}{options}, { retries => 1 }, 'options carried' );
    is( $byname{retry}{transport}, 'wrap', 'transport carried' );

    # 8.5 then validates against exactly that, so an option the SDK does
    # not declare is a fault rather than a setting that does nothing.
    my $faults = checkfeatures( { retry => { retries => 'many' } }, $descriptor );
    is( scalar @$faults, 1, 'one fault' );
    is( $faults->[0]{code}, 'station_feature_option', 'kind mismatch' );
    ok( 0 <= index( $faults->[0]{message}, 'expects number, but found string' ),
        'the message names both kinds' );

    is_deeply( [ RESERVED_KEYS() ], [ 'active', 'order' ],
        'reserved keys are never options' );
};

subtest 'load_config refuses an unpaired surrogate escape' => sub {
    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $file = File::Spec->catfile( $dir, 'station.json' );
    open( my $out, '>', $file ) or die "cannot write $file: $!";
    print {$out} '{ "station": 1, "profiles": { "x\\ud800": {} } }';
    close($out);
    my $err = eval { Voxgig::Station::Profile::load_config($dir); 1 } ? undef : $@;
    ok( $err, 'refused' );
    is( $err->{code}, 'station_config_invalid', 'code' );
    is( $err->{message},
        'station_config_invalid: station.json at ' . $file
          . ' has an unpaired surrogate escape in "x\\ud800"',
        'message names the file and the literal' );
};

# The corpus is JSON text, so it cannot carry these bytes.
subtest 'load_config reads UTF-8, and refuses text that is not' => sub {
    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $file = File::Spec->catfile( $dir, 'station.json' );
    my $doc  = sub {
        '{ "station": 1, "profiles": { "default": { "sdk": { "joplin": { "options": { "note": "'
          . $_[0] . '" } } } } } }';
    };
    my $write = sub {
        open( my $out, '>:raw', $file ) or die "cannot write $file: $!";
        print {$out} $_[0];
        close($out);
    };

    $write->( $doc->("\xc3\xa9\xf0\x9f\x98\x80\xef\xbf\xbf\xf4\x8f\xbf\xbf") );
    my $note = Voxgig::Station::Profile::load_config($dir)->{profiles}{default}{sdk}{joplin}{options}{note};
    is_deeply(
        [ split //, $note ],
        [ "\x{e9}", "\x{1f600}", "\x{ffff}", "\x{10ffff}" ],
        'raw UTF-8 reads as its characters'
    );

    my @not_utf8 = (
        stray      => "\xe9",
        overlong   => "\xc0\xaf",
        surrogate  => "\xed\xa0\x80",
        outofrange => "\xf4\x90\x80\x80",
        truncated  => "\xf0\x9f\x98",
    );
    my $err;
    while ( my ( $shape, $bytes ) = splice( @not_utf8, 0, 2 ) ) {
        $write->( $doc->($bytes) );
        $err = eval { Voxgig::Station::Profile::load_config($dir); 1 } ? undef : $@;
        is( $err->{message}, 'station_config_invalid: station.json at ' . $file . ' is not UTF-8',
            "refused: $shape" );
    }

    $write->( "\xef\xbb\xbf" . $doc->('ok') );
    $err = eval { Voxgig::Station::Profile::load_config($dir); 1 } ? undef : $@;
    like( $err->{message}, qr/ is not valid JSON: /, 'a byte order mark' );
};

# --- the three pieces station takes from voxgig/plugin ---

{

    # A value no JSON document holds, with a method a copy would lose.
    package Greeter;
    sub new   { return bless { name => $_[1] }, $_[0] }
    sub hello { return 'hi ' . $_[0]{name} }
}

sub declared {
    my $map = Voxgig::Station::Struct::ordered_map();
    while ( my ( $name, $entry ) = splice( @_, 0, 2 ) ) {
        $map->{$name} = $entry;
    }
    return $map;
}

sub ordered_names {
    return [ map { $_->{name} }
          @{ Voxgig::Station::Feature::resolveorder( declared(@_) ) } ];
}

sub mapish {
    my ($node) = @_;
    return 1 if 'HASH' eq ref $node;
    return defined $node && '`$MAP`' eq $node ? 1 : 0 if !ref $node;
    return 0 unless 'ARRAY' eq ref $node && 2 < @$node && '`$NOF`' eq $node->[0];
    return scalar grep { mapish($_) } @{$node}[ 2 .. $#$node ];
}

subtest 'plugin: a name outside the ref grammar orders like any other' => sub {
    is_deeply(
        ordered_names(
            'two words' => { order => { after => 'Cache!' } },
            'Cache!'    => {},
            retry       => { order => { before => 'two words' } },
        ),
        [ 'Cache!', 'retry', 'two words' ],
        'names that are no ref'
    );

    # A constraint names a feature, and plugin would match a ref's name
    # part too.
    is_deeply(
        ordered_names(
            'cache$eu' => {},
            log        => { order => { before => 'cache' } },
            cache      => {},
        ),
        [ 'cache$eu', 'log', 'cache' ],
        'a constraint keeps to the feature it names'
    );

    my $err = do {
        local $@;
        eval {
            ordered_names(
                'x y' => { order => { after => 'z!' } },
                'z!'  => { order => { after => 'x y' } },
            );
        };
        $@;
    };
    is( ref $err ? $err->message : $err,
        'station_feature_order: feature ordering constraints form a cycle '
          . 'among [x y, z!]',
        "a cycle, in station's terms" );
};

subtest 'plugin: a band orders by its value and keeps it' => sub {
    my $minus = -1e-300 * 1e-300;
    is( sprintf( '%g', $minus ), '-0', 'the second zero is the negative one' );

    my $rows = Voxgig::Station::Feature::resolveorder(
        declared(
            far     => { order => { band => 1e12 } },
            test    => {},
            station => {},
            late    => { order => { band => 0.1 + 0.2 } },
            retry   => { order => { band => 0.5 } },
            cache   => { order => { band => -3 } },
            log     => {},
            flat    => { order => { band => 0.0 } },
            minus   => { order => { band => $minus } },
            soon    => { order => { band => 0.3 } },
            trace   => {},
        )
    );

    # 0.1 + 0.2 is above 0.3, and perl writes both as 0.3.
    is_deeply(
        [ map { $_->{name} . ' ' . ( 0 == $_->{band} ? 0 : $_->{band} ) } @$rows ],
        [
            'cache -3',    'log 0',     'flat 0',   'minus 0',
            'trace 0',     'soon 0.3',  'late 0.3', 'retry 0.5',
            'station 100', 'test 200',  'far 1000000000000',
        ],
        'bands that are no integer, two zeros that are one band, and two '
          . 'bands one text'
    );
    ok( $rows->[5]{band} < $rows->[6]{band}, 'each band is the number given' );
};

subtest 'plugin: twelve features keep the order they were declared in' => sub {
    my @names = map { 'n' . $_ } 0 .. 11;
    is_deeply( ordered_names( map { $_ => {} } @names ),
        \@names, 'a position is a number to plugin, and no text' );
};

subtest 'plugin: a feature keeps the place its block declared it in' => sub {
    reset_env();
    my $feature = { %{ $StubSDK::CONFIG->{feature} }, zeta => {}, alpha => {} };
    provide( 'gnarly-pets', {
        construct => sub { return StubSDK->new( $_[0] ) },
        config    => { %{$StubSDK::CONFIG}, feature => $feature },
    } );

    # Plugin hands a block's maps back as plain hashes, which keep no
    # order, so the order is read from the config as written.
    my $st = Voxgig::Station->new(
        {
            config => Voxgig::Station::Profile::parse_config(
                '{"station":1,"profiles":{"default":{"sdk":{"gnarly-pets":'
                  . '{"feature":{"zeta":{},"alpha":{}}}}}}}'
            )
        }
    );
    is_deeply( $st->features_of('gnarly-pets')->{ordered},
        [ 'zeta', 'alpha', 'station' ], 'as written, and not as sorted' );
    is_deeply(
        [ map { $_->{name} } @{ $st->sdk('gnarly-pets')->{options}{feature} } ],
        [ 'station', 'alpha', 'zeta' ],
        'and the constructor gets them so, innermost first'
    );
    $st->close;
    reset_env();
};

subtest 'plugin: a tag written as a number is a tag' => sub {
    ok( Voxgig::Station::check_instance_tag(1),   'an integer' );
    ok( Voxgig::Station::check_instance_tag(2.5), 'a decimal' );
    ok( !Voxgig::Station::check_instance_name(7), 'and no name' );
    is( Voxgig::Station::instance_ref( 'pad', { as => 1 } ),
        'pad$1', 'through the front door' );
};

subtest 'plugin: a code-supplied block hands the SDK its values as given' => sub {
    reset_env();
    provide( 'gnarly-pets', stub_factory() );
    my $agent = Greeter->new('live');
    my @calls;
    my $st = Voxgig::Station->new(
        {
            profile => 'live',
            config  => {
                station  => 1,
                profiles => {
                    default => {
                        api => {
                            'gnarly-pets' =>
                              { options => { agent => Greeter->new('base') } }
                        }
                    },
                    live => {
                        sdk => {
                            'gnarly-pets' => {
                                options => {
                                    agent  => $agent,
                                    count  => sub { push @calls, 1 },
                                    nested => { agent => $agent },
                                }
                            }
                        }
                    },
                },
            },
        }
    );
    my $options = $st->sdk('gnarly-pets')->{options};
    is( refaddr( $options->{agent} ), refaddr($agent), 'the object itself' );
    is( refaddr( $options->{nested}{agent} ),
        refaddr($agent), 'the nested object itself' );
    $options->{count}->();
    is_deeply( \@calls, [1], 'the function itself' );
    is( $options->{agent}->hello, 'hi live', 'with its methods' );
    $st->close;
    reset_env();
};

subtest 'plugin: a profile resolved without validation refuses a key no ref can be' => sub {
    for my $one ( [ sdk => 'bad key' ], [ api => 'a b' ] ) {
        my ( $kind, $key ) = @$one;
        my $err = do {
            local $@;
            eval {
                Voxgig::Station::Profile::resolve_profile(
                    {
                        station  => 1,
                        profiles => { default => { $kind => { $key => {} } } }
                    },
                    'default'
                );
            };
            $@;
        };
        is(
            index(
                ref $err ? $err->message : $err,
                'station_instance_api: profile "default" ' . $kind . ' "' . $key . '"'
            ),
            0,
            "$kind: $key"
        ) or diag $err;
    }
};

subtest 'plugin: every map-valued block key replaces, and only those' => sub {
    my $block = config_shape()->{profiles}{'`$CHILD`'}{sdk}{'`$CHILD`'};
    my @maps  = sort grep { mapish( $block->{$_} ) } mapkeys($block);

    # Plugin merges a map deeply unless the shape says otherwise, so a
    # map-valued key missing here would widen an overlay silently.
    my $shape = Voxgig::Station::Profile::BLOCK_SHAPE();
    is_deeply( [ sort keys %$shape ], \@maps, "the block shape's keys" );
    is_deeply( $shape->{$_}, { '$MERGE' => 'replace' }, $_ ) for @maps;
};

done_testing();
