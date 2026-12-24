# RUN: perl -It t/quickstart.t
#
# The (station.md 11) walkthroughs, run for real: the two-line quickstart
# against a live test API, injection at the transport seam, options and
# prepare that never hold the key, the allowlist, and the event stream. The SDK is
# a REAL generated SDK (taskpad, built by sdkgen from an OpenAPI spec
# with the station feature installed) served by the taskpad test server -
# nothing here is mocked. Mirrors typescript/test/quickstart.test.ts and
# ruby/test/quickstart_test.rb.
#
# The generated SDK loads its VENDORED station library
# (feature/station/lib) by absolute path, so this file deliberately does
# NOT `use Voxgig::Station` from the checkout: an SDK keeps a station
# loaded before it, and the copy the SDK ships is the copy under test.
#
# Without a generated perl SDK checkout (STATION_TEST_PERL_SDK, or the
# default locations below) it skips rather than fails.

use strict;
use warnings;

use Cwd ();
use File::Basename qw(dirname);
use File::Spec;
use HTTP::Tiny ();
use JSON::PP ();
use Test::More;
use lib File::Spec->catdir( File::Basename::dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;

my $HERE = dirname( File::Spec->rel2abs(__FILE__) );

my $SDK_ROOT = defined $ENV{STATION_TEST_SDKS}
  ? $ENV{STATION_TEST_SDKS}
  : '/home/user/voxgig-sdk';

my ($SDK_DIR) = grep {
    defined $_ && -e File::Spec->catfile( $_, 'lib', 'TaskpadSDK.pm' )
  } (
    $ENV{STATION_TEST_PERL_SDK},
    File::Spec->catdir( $SDK_ROOT, 'st-perl-sdk',  'perl' ),
    File::Spec->catdir( $SDK_ROOT, 'taskpad-sdk', 'perl' ),
  );

my $SERVER_JS = File::Spec->catfile( $HERE, '..', '..', 'test', 'api',
    'taskpad', 'server.js' );

if ( !defined $SDK_DIR || !-e $SERVER_JS ) {
    BAIL_OUT('STATION_REQUIRE_SDKS is set but there is no generated perl SDK - run `make fixtures`')
      if $ENV{STATION_REQUIRE_SDKS};
    plan skip_all => 'no generated perl SDK checkout (set STATION_TEST_PERL_SDK)';
}

my $APIKEY = 'taskpad-key-101';

# Own port: other suites may hold the SDK's default 8902.
my $PORT        = defined $ENV{TASKPAD_PORT} ? $ENV{TASKPAD_PORT} : 8924;
my $BASE        = 'http://localhost:' . $PORT;
my $PLACEHOLDER = '[station:taskpad]';

# Start the taskpad test server (killed in END).
my $SERVER_PID = fork();
die 'fork failed' unless defined $SERVER_PID;
if ( 0 == $SERVER_PID ) {
    $ENV{TASKPAD_PORT}   = $PORT;
    $ENV{TASKPAD_APIKEY} = $APIKEY;
    open( STDOUT, '>', File::Spec->devnull );
    open( STDERR, '>', File::Spec->devnull );
    exec( 'node', $SERVER_JS ) or die "cannot exec node: $!";
}

END {
    if ( $SERVER_PID && 0 != $SERVER_PID ) {

        # waitpid writes the child's wait status into $?, which perl
        # would then use as THIS process's exit code - keep ours.
        local $?;
        kill( 'TERM', $SERVER_PID );
        waitpid( $SERVER_PID, 0 );
    }
}

# Wait for the server to accept connections (any HTTP response is ready).
{
    my $ready = 0;
    for ( 1 .. 50 ) {
        my $res = HTTP::Tiny->new( timeout => 1 )->get( $BASE . '/api/todo' );
        if ( $res->{status} && 599 != $res->{status} ) { $ready = 1; last }
        select( undef, undef, undef, 0.1 );
    }
    die 'taskpad server did not start' unless $ready;
}

# Load the generated SDK - which loads the vendored station library.
require( Cwd::abs_path( File::Spec->catfile( $SDK_DIR, 'lib', 'TaskpadSDK.pm' ) ) );

sub reset_env {
    Voxgig::Station->reset;
    delete $ENV{TASKPAD_APIKEY};
    return;
}

sub events_of {
    my ( $station, $kind ) = @_;
    return [ grep { $kind eq $_->{kind} } @{ $station->events } ];
}

sub events_json {
    my ($station) = @_;
    return JSON::PP->new->allow_blessed(1)->convert_blessed(1)
      ->allow_unknown(1)->encode( $station->events );
}

sub shows {
    return JSON::PP->new->allow_blessed(1)->allow_unknown(1)->canonical->encode( $_[0] );
}

# 5.0.0 renamed options_map to options.
sub sdk_options {
    my ($sdk) = @_;
    return $sdk->can('options_map') ? $sdk->options_map : $sdk->options;
}

sub hoist_warns {
    my ($station) = @_;
    return [ grep { 'station' eq $_->{kind} && 0 <= index( ( $_->{meta}{warn} || '' ), 'hoisted' ) }
          @{ $station->events } ];
}

subtest 'two lines, secret from the documented env var' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->connect( 'TaskpadSDK', { base => $BASE } );

    my $result = $pad->Todo->list;
    is( ref $result, 'ARRAY', 'list() returns entities' );
    ok( 0 < scalar @$result, 'non-empty' );

    # The op and http events correlate via corr (3, 6).
    my $http = events_of( $station, 'http' );
    my $op   = events_of( $station, 'op' );
    is( scalar @$http, 1, 'one http event' );
    is( scalar @$op,   1, 'one op event' );
    ok( defined $http->[0]{corr}, 'corr present' );
    is( $http->[0]{corr}, $op->[0]{corr}, 'correlated' );
    is( $http->[0]{http}{status}, 200,    'wire status' );
    is( $op->[0]{op}{entity},  'todo', 'entity' );
    is( $op->[0]{op}{op},      'list', 'op' );
    is( $op->[0]{op}{outcome}, 'ok',   'outcome' );

    $station->close;
};

subtest 'the options and prepare never hold the key (R1)' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->connect( 'TaskpadSDK', { base => $BASE } );

    # An unnamed connect hands the SDK no credential, and the transport
    # places it (3.6): neither the options nor prepare output hold it.
    ok( 0 > index( shows( sdk_options($pad) ), $APIKEY ), 'the options never hold the key' );
    my $fetchdef = $pad->prepare( { path => '/api/todo', method => 'GET' } );
    ok( 0 > index( shows($fetchdef), $APIKEY ), 'prepare never carries the key' );

    # And the wire still gets the real value.
    my $result = $pad->Todo->list;
    is( ref $result, 'ARRAY', 'live call ok' );

    # No credential anywhere in the event stream either.
    ok( 0 > index( events_json($station), $APIKEY ), 'no key in events' );

    $station->close;
};

subtest 'a named instance is constructed with the placeholder (R1)' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->connect( 'TaskpadSDK', { instance => 'taskpad', base => $BASE } );

    is( sdk_options($pad)->{apikey}, $PLACEHOLDER, 'constructed with the placeholder' );
    my $fetchdef = $pad->prepare( { path => '/api/todo', method => 'GET' } );
    ok( 0 <= index( shows( $fetchdef->{headers} ), $PLACEHOLDER ), 'prepare carries the placeholder' );
    ok( 0 > index( shows($fetchdef), $APIKEY ), 'and never the key' );

    is( ref $pad->Todo->list, 'ARRAY', 'live call ok' );
    ok( 0 > index( events_json($station), $APIKEY ), 'no key in events' );

    $station->close;
};

subtest 'the generated feature passes a list of secret names through to station' => sub {
    reset_env();
    my $open = sub {
        return Voxgig::Station->open( { config => { station => 1, profiles => { default => {
            secrets => { providers => [ { kind => 'memory', values => { A_B => $APIKEY } } ] },
        } } } } );
    };
    my $secret = [ 'a.b', 'c.d' ];

    my $station = $open->();
    my $pad = $station->connect( 'TaskpadSDK', { base => $BASE, feature => { station => { secret => $secret } } } );
    is_deeply( sdk_options($pad)->{feature}{station}{secret}, $secret, 'the SDK keeps the list' );
    is( $station->plugins->[0]{secretname}, 'a.b', 'station names the first credential from it' );
    ok( 0 < scalar @{ $pad->Todo->list }, 'and the call carries its value' );
    $station->close;

    reset_env();
    my $refused = $open->();
    my $err = do {
        local $@;
        eval { $refused->connect( 'TaskpadSDK', { base => $BASE, feature => { station => { secret => 3 } } } ); 1 }
          ? undef
          : $@;
    };
    ok( defined $err
          && 0 == index( "$err", 'station_secret_name: instance "taskpad" feature "station" option "secret": ' ),
        'a number is refused at construction' )
      or diag( defined $err ? "$err" : 'not refused' );
    $refused->close;
};

subtest 'adopt hoists a resident credential' => sub {
    reset_env();

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->adopt( 'TaskpadSDK', { apikey => $APIKEY, base => $BASE } );

    ok( 0 > index( shows( sdk_options($pad) ), $APIKEY ), 'the options never hold the key' );

    my $result = $pad->Todo->list;
    is( ref $result, 'ARRAY', 'live call ok on hoisted value' );
    is( scalar @{ hoist_warns($station) }, 1, 'one hoist warning' );

    $station->close;
};

subtest 'a missing secret is station_secret_no_value on the op path' => sub {
    reset_env();

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->connect( 'TaskpadSDK', { base => $BASE } );

    my $thrown = do {
        local $@;
        eval { $pad->Todo->list };
        $@;
    };
    ok( $thrown, 'op failed' );
    ok( 0 <= index( "$thrown", 'station_secret_no_value' ), 'code in message' );

    my $errs = events_of( $station, 'error' );
    is( scalar @$errs, 1, 'one error event' );
    is( $errs->[0]{err}{code}, 'station_secret_no_value', 'event code' );

    $station->close;
};

subtest 'descriptor carries slug/version/target from the embedded config' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $station = Voxgig::Station->open( { config => undef } );
    $station->connect( 'TaskpadSDK', { base => $BASE } );

    my $d = $station->descriptor_of('taskpad');
    is( $d->{slug},     'taskpad', 'slug' );
    is( $d->{envtoken}, 'TASKPAD', 'envtoken' );
    is( $d->{target},   'perl',    'target' );
    is( $d->{version},  '0.0.1',   'version' );
    is( $d->{auth}{secretname}, 'taskpad.apikey', 'secretname default' );
    is_deeply( [ sort keys %{ $d->{entities} } ], ['todo'], 'entities' );
    ok( $d->{entities}{todo}{ops}{list}, 'list op present' );

    # The canonical form serializes (proxy dedupe input).
    is( index( $station->canonical_descriptor('taskpad'), '{"auth":' ), 0,
        'canonical serialization' );

    $station->close;
};

subtest 'test feature stays mocked: no injection into mock transports' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $station = Voxgig::Station->open( { config => undef } );
    my $pad = $station->connect(
        'TaskpadSDK',
        {
            feature => {
                test => {
                    active => 1,
                    entity => { todo => { t9 => { id => 't9', title => 'mock' } } },
                }
            }
        }
    );

    my $got = $pad->Todo->load( { id => 't9' } )->data_get;
    is( $got->{title}, 'mock', 'mock served' );

    # The http event saw the mock attempt; the placeholder was never
    # swapped (mode ne live), so no real value entered the mock store.
    is( scalar @{ events_of( $station, 'http' ) }, 1, 'mock attempt recorded' );
    ok( 0 > index( events_json($station), $APIKEY ), 'no key near the mock' );

    $station->close;
};

# The generated pipeline reaches PreDone with the 404, then PreUnexpected.
subtest 'a failed operation emits one op event' => sub {
    reset_env();
    my $station = Voxgig::Station->open( { config => undef } );
    my $pad     = $station->connect( 'TaskpadSDK',
        { feature => { test => { active => 1, entity => { todo => {} } } } } );

    my $ok = eval { $pad->Todo->load( { id => 'nope' } ); 1 };
    ok( !$ok, 'load failed' );

    my @op = @{ events_of( $station, 'op' ) };
    is_deeply( [ map { [ $_->{op}{op}, $_->{op}{outcome} ] } @op ],
        [ [ 'load', 'err' ] ], 'one op event' );

    $station->close;
};

# The SDK's own PrePoint short-circuit ends a refused operation before its
# point is chosen; the method is met in the transport.
subtest 'the allowlist refuses before the request' => sub {
    reset_env();
    my $st = Voxgig::Station->open(
        {
            config => {
                station  => 1,
                profiles => {
                    default => {
                        sdk => {
                            taskpad => {
                                policy => { allow => { op => [ 'load', 'create' ], method => ['GET'] } }
                            }
                        }
                    }
                },
            }
        }
    );
    my $pad = $st->connect(
        'TaskpadSDK',
        {
            instance => 'taskpad',
            feature  => {
                test => { active => 1, entity => { todo => { t1 => { id => 't1', title => 'mock' } } } }
            },
        }
    );

    my $refused = sub {
        my ($call) = @_;
        local $@;
        return eval { $call->(); 1 } ? '' : "$@";
    };
    my $list = $refused->( sub { $pad->Todo->list } );
    ok( 0 <= index( $list, 'station_op_allow: operation "todo.list" denied by the allow.op policy of '
              . 'plugin "taskpad"' ), 'the op is refused' )
      or diag $list;
    my $create = $refused->( sub { $pad->Todo->create( { title => 'new' } ) } );
    ok( 0 <= index( $create, 'station_method_allow: method "POST" denied by the allow.method policy '
              . 'of plugin "taskpad"' ), 'the method is refused' )
      or diag $create;
    is( $pad->Todo->load( { id => 't1' } )->data_get->{title}, 'mock', 'the load is admitted' );

    is_deeply( [ map { $_->{err}{code} } @{ events_of( $st, 'error' ) } ],
        [ 'station_op_allow', 'station_method_allow' ], 'an error event for each' );
    is( scalar @{ events_of( $st, 'http' ) }, 1, 'only the load is sent' );

    $st->close;
};

subtest 'inverted binding: SDK->new($station->options)' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $st = Voxgig::Station->open( { config => undef } );

    # The generated constructor, station-built options - the primary
    # binding form for static languages (3.1), exercised here so the
    # GENERATED feature (not the carried adapter) makes the binding.
    my $pad = TaskpadSDK->new( $st->options( 'taskpad', { base => $BASE } ) );

    is( sdk_options($pad)->{apikey}, $PLACEHOLDER, 'placeholder planted' );

    my $result = $pad->Todo->list;
    is( ref $result, 'ARRAY', 'live call ok' );

    my $http = events_of( $st, 'http' );
    my $op   = events_of( $st, 'op' );
    is( scalar @$http, 1, 'one http event' );
    is( scalar @$op,   1, 'one op event' );
    is( $http->[0]{corr}, $op->[0]{corr}, 'correlated' );
    is( $op->[0]{op}{outcome}, 'ok', 'outcome' );

    $st->close;
};

# The generated feature alone binds here, so this reads the pending record
# back through the SDK's own option handling.
subtest 'inverted binding hoists a resident credential' => sub {
    reset_env();
    my $st  = Voxgig::Station->open( { config => undef } );
    my $pad = TaskpadSDK->new( $st->options( 'taskpad', { apikey => $APIKEY, base => $BASE } ) );

    is( sdk_options($pad)->{apikey}, $PLACEHOLDER, 'placeholder planted' );
    is( scalar @{ hoist_warns($st) }, 1, 'one hoist warning' );
    is( ref $pad->Todo->list, 'ARRAY', 'live call ok' );
    ok( 0 > index( events_json($st), $APIKEY ), 'no key in events' );

    $st->close;
};

subtest 'connect on the regenerated SDK does not double-bind' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $st = Voxgig::Station->open( { config => undef } );

    # connect() activates the station entry AND rides the carried adapter
    # on extend, so this construction reaches feature_binding twice - the
    # second arrival must be inert (_bound_entry), not an error.
    my $pad = $st->connect( 'TaskpadSDK', { base => $BASE } );

    my @stations =
      grep { 'station' eq $_->get_name } @{ $pad->{features} };
    is( scalar @stations, 2,
        'both the generated feature and the carried adapter are present' );

    is( scalar @{ events_of( $st, 'construct' ) }, 1, 'one construct event' );
    is( scalar @{ $st->plugins },                  1, 'one plugin' );

    my $result = $pad->Todo->list;
    is( ref $result, 'ARRAY', 'live call ok' );

    # One wrap, one hook bridge: no doubled events either.
    is( scalar @{ events_of( $st, 'http' ) }, 1, 'one http event' );
    is( scalar @{ events_of( $st, 'op' ) },   1, 'one op event' );

    $st->close;
};

subtest 'live tap sees traffic' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $st = Voxgig::Station->open( { config => undef } );
    my $pad = $st->connect( 'TaskpadSDK', { base => $BASE } );

    my @seen;
    my $unsub = $st->tap( sub { push @seen, $_[0]->{kind} } );
    $pad->Todo->list;
    $unsub->();

    ok( ( grep { 'http' eq $_ } @seen ), 'tap saw http' );
    ok( ( grep { 'op' eq $_ } @seen ),   'tap saw op' );
    is( $st->status->{mode}, 'solo', 'solo mode' );
    is_deeply(
        $st->status->{plugins},
        [ { name => 'taskpad', api => 'taskpad', slug => 'taskpad', rung => 'R1' } ],
        'status plugins'
    );

    $st->close;
};

subtest 'the options hold no secret after a live request' => sub {
    reset_env();
    local $ENV{TASKPAD_APIKEY} = $APIKEY;

    my $st  = Voxgig::Station->open( { config => undef } );
    my $pad = $st->connect( 'TaskpadSDK', { base => $BASE } );
    $pad->Todo->list;

    require Data::Dumper;
    my $shown = Data::Dumper->new( [ $pad->{options}, $st ] )->Indent(1)->Dump;
    ok( 0 > index( $shown, $APIKEY ), 'no key in the options or the station' );

    $st->close;
};

# An application that loads station and, with `import`, the SDK too. It
# counts what a second copy of either library would redefine.
my $BY_NAME_APP = <<'PERL';
my @W;
BEGIN { $SIG{__WARN__} = sub { push @W, $_[0] } }
use JSON::PP ();
use Voxgig::Station;
my ( $mode, $base ) = @ARGV;
require TaskpadSDK if 'import' eq $mode;
my $before = Voxgig::Station::Factory::provided();
my $block  = { base => $base };
$block->{package} = 'TaskpadSDK' if 'key' eq $mode;
my $station = Voxgig::Station->open( { config => { station => 1,
    profiles => { default => { sdk => { taskpad => $block } } } } } );
my $list = $station->sdk('taskpad')->Todo->list;
my @http = grep { 'http' eq $_->{kind} } @{ $station->events };
$station->close;
print JSON::PP->new->canonical->encode( {
    before    => $before,
    after     => Voxgig::Station::Factory::provided(),
    count     => scalar @$list,
    status    => [ map { $_->{http}{status} } @http ],
    redefined => scalar( grep { /redefined/ } @W ),
} );
PERL

# Each run is a fresh process, so nothing this one loaded can stand in for
# the SDK registering itself. The SDK's lib is where an application finds it.
sub by_name {
    my ($mode) = @_;
    local $ENV{TASKPAD_APIKEY} = $APIKEY;
    my $lib    = Cwd::abs_path( File::Spec->catdir( $HERE, '..', 'lib' ) );
    my $sdklib = Cwd::abs_path( File::Spec->catdir( $SDK_DIR, 'lib' ) );
    open( my $fh, '-|', $^X, '-I', $lib, '-I', $sdklib, '-e', $BY_NAME_APP,
        $mode, $BASE )
      or die "perl: $!";
    my $out = do { local $/; <$fh> };
    close $fh;
    is( $?, 0, 'the application exits cleanly' );
    return eval { JSON::PP::decode_json($out) } || {};
}

subtest 'sdk() builds the SDK the package key names, with no import of it' => sub {
    my $got = by_name('key');
    is_deeply( $got->{before}, [], 'nothing registered before' );
    is_deeply( $got->{after}, ['taskpad'], 'loading it registered it' );
    ok( 0 < ( $got->{count} // 0 ), 'list() returns entities' );
    is_deeply( $got->{status}, [200], 'one request, answered' );
    is( $got->{redefined}, 0, 'one copy of station and of struct' );
};

subtest 'an import of the SDK registers it, so sdk() needs no package key' => sub {
    my $got = by_name('import');
    is_deeply( $got->{before}, ['taskpad'], 'the import registered it' );
    ok( 0 < ( $got->{count} // 0 ), 'list() returns entities' );
    is_deeply( $got->{status}, [200], 'one request, answered' );
    is( $got->{redefined}, 0, 'one copy of station and of struct' );
};

done_testing();
