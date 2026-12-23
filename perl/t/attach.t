# RUN: prove -Ilib -It t/attach.t
#
# station-attach.md 8: the library against a fake proxy that speaks the
# wire. ruby/test/attach_test.rb is the suite this one ports, with java's
# wire cases, as this port reads the wire itself.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path ();
use File::Spec;
use File::Temp ();
use IO::Select ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Socket ();
use Test::More;
use Time::HiRes ();

use lib File::Spec->catdir( dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;
use StationAttachKit;

use Voxgig::Station;
use Voxgig::Station::Attach ();
use Voxgig::Station::Factory ();
use Voxgig::Station::ProxyLink ();

# A generated perl SDK in miniature: features from `extend`, inited with
# the station entry of the feature list the station composed.
{

    package AcmeSDK;

    our $CONFIG = StationAttachKit::sdk_config('acme');

    sub new {
        my ( $class, $options ) = @_;
        my $self = bless { mode => 'live', features => [], options => { %{ $options || {} } } }, $class;
        $self->{utility} = {
            fetcher => sub { return ( { status => 200, headers => {}, body => 'direct' }, undef ) },
        };
        my $ctx = {
            client  => $self,
            utility => $self->{utility},
            options => $self->{options},
            config  => $CONFIG,
        };
        my $given = $self->{options}{feature};
        my ($fopts) = grep { ref($_) eq 'HASH' && 'station' eq ( $_->{name} // '' ) }
          @{ ref($given) eq 'ARRAY' ? $given : [] };
        for my $feature ( @{ $self->{options}{extend} || [] } ) {
            push @{ $self->{features} }, $feature;
            $feature->init( $ctx, { %{ $fopts || {} } } );
        }
        return $self;
    }
}

sub json { return JSON::PP->new->utf8->decode( $_[0] ) }

sub put {
    my ( $file, $text ) = @_;
    File::Path::make_path( dirname($file) );
    open( my $fh, '>', $file ) or die "$file: $!\n";
    print {$fh} $text;
    close $fh;
    return;
}

sub count_of {
    my ( $fake, $path ) = @_;
    my @calls = $fake->calls($path);
    return scalar @calls;
}

sub nth_call {
    my ( $fake, $path, $n ) = @_;
    my @calls = $fake->calls($path);
    return $calls[$n];
}

sub granted {
    my ( $grant, $ttl, $version ) = @_;
    return {
        state           => 'approved',
        resolve         => 'proxy',
        ttlSeconds      => 300,
        grant           => $grant,
        grantTtlSeconds => defined $ttl ? $ttl : 900,
        ( defined $version ? ( version => $version ) : () ),
    };
}

sub polls_from {
    my ($fake) = @_;
    return [ map { ( ( $_->query // '' ) =~ /version=(\d+)/ )[0] } $fake->calls('/v1/policy/acme') ];
}

sub states {
    my ($st) = @_;
    return [ map { $_->{state} } @{ $st->status->{proxy}{sessions} } ];
}

sub ended {
    my ( $fake, $sid ) = @_;
    return grep { 'DELETE' eq $_->method && $sid eq ( $_->get('Station-Session') // '' ) }
      $fake->calls('/v1/session');
}

# Calls into the station for a while, as an application would, so a link
# that would poll again has its chance.
sub idle {
    my ( $st, $ms ) = @_;
    my $stop = mono() + $ms;
    while ( mono() < $stop ) {
        $st->status;
        Time::HiRes::sleep(0.01);
    }
    return;
}

sub batches_with {
    my ( $fake, $plugin ) = @_;
    return grep {
        grep { my $ev = eval { json($_) }; ref($ev) eq 'HASH' && $plugin eq ( $ev->{plugin} // '' ) }
          split /\n/, $_->body
    } $fake->calls('/v1/events');
}

sub keyed_url {
    my ( $h, $rest ) = @_;
    return 'http://api.test/x?key=' . uri_component( $h->options->{apikey} ) . ( $rest // '' );
}

attach_case 'carries the operation as an envelope' => sub {
    my $home = with_token(ATTACH_TOKEN);
    my $app  = File::Spec->catdir( $home, 'app' );
    put( File::Spec->catfile( $app, 'Makefile.PL' ),
        "use ExtUtils::MakeMaker;\nWriteMakefile(\n    NAME => 'attach-app',\n);\n" );
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url, folder => $app );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);

    my $opctx = $h->op;
    $h->start($opctx);
    my $res = must( $h, 'http://api.test/notes?q=1', undef, $opctx );
    is( $res->{status},                  201,                'the upstream status' );
    is( $res->{headers}{'x-rep'},        'a, b',             'a repeated header, joined' );
    is( $res->{headers}{'content-type'}, 'application/json', 'the upstream type' );
    is( body_text($res), '{"echo":"http://api.test/notes?q=1"}', 'the body' );
    is_deeply( $res->{json}->(), { echo => 'http://api.test/notes?q=1' }, 'the body, parsed' );
    is( scalar @$direct, 0, 'nothing goes direct' );
    $h->done( $opctx, 'note', 'list' );

    my $reg = json( nth_call( $fake, '/v1/register', 0 )->body );
    is( $reg->{instance},           'acme',       'the instance' );
    is( $reg->{process}{lang},      'perl',       'the language' );
    is( $reg->{process}{pid},       $$,           'the process' );
    is( $reg->{process}{app},       'attach-app', 'the application, from its Makefile.PL' );
    is( $reg->{descriptor}{slug},   'acme',       'the descriptor' );

    my $fwd   = nth_call( $fake, '/v1/forward', 0 );
    my $https = http_events($st);
    is_deeply( [ map { $_->{http}{status} } @$https ], [201], 'one http event' );
    is( $fwd->get('Station-Session'), 's1',   'the session' );
    is( $fwd->get('Station-Plugin'),  'acme', 'the instance' );
    ok( defined $https->[0]{corr}, 'the operation has a correlation id' );
    is( $fwd->get('Station-Corr'),   $https->[0]{corr}, 'which the forward carries' );
    is( $fwd->get('Station-Redact'), 'authorization',   'the header holding the value is named' );
    is_deeply( [ $fwd->all_of('Station-Grant') ], [], 'no grant' );
    is_deeply(
        env_of($fwd),
        {
            url     => 'http://api.test/notes?q=1',
            method  => 'GET',
            headers => { authorization => 'Bearer ' . ATTACH_VALUE },
            body    => '',
        },
        'the envelope'
    );
    for my $call ( $fake->all ) {
        is_deeply( [ $call->all_of('User-Agent') ], [],
            'the wire carries no agent of its own: ' . $call->path );
    }
    ok( !events_hold( $st, ATTACH_VALUE ), 'no event carries the value' );

    $st->close;
    my @ended = $fake->calls('/v1/session');
    is( scalar @ended, 1, 'close ends the session' );
    is( $ended[0]->method,                  'DELETE', 'by DELETE' );
    is( $ended[0]->get('Station-Session'), 's1',     'naming it' );
    my $reached = 0;
    for my $call ( $fake->calls('/v1/events') ) {
        for my $line ( split /\n/, $call->body ) {
            my $ev = eval { json($line) };
            $reached ||= ref($ev) eq 'HASH'
              && 'http' eq ( $ev->{kind}   // '' )
              && 'acme' eq ( $ev->{plugin} // '' );
        }
    }
    ok( $reached, 'the events reached the proxy' );
    for my $call ( grep { '/v1/forward' ne $_->path } $fake->all ) {
        ok( index( $call->body, ATTACH_VALUE ) < 0,
            'only the envelope carries the value, and Station-Redact names it: ' . $call->path );
    }
    ok( !( grep { 0 == index( $_->path, '/v1/policy/' ) } $fake->all ),
        'a binding without a version starts no poll' );
};

attach_case 'events reach the proxy in a batch while the station is open' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    ok( wait_until( 'the batch', 3000, sub { scalar batches_with( $fake, 'acme' ) } ), 'the batch' );
    is( ( batches_with( $fake, 'acme' ) )[0]->get('Station-Session'), 's1', "the batch's session" );
    is( $st->status->{mode}, 'attached', 'still attached' );
};

attach_case 'a registration and an event carry each number as the canonical writes it' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my $inf    = 9**9**9;
    my $config = sdk_config('acme');
    $config->{feature}{test} = {
        options => {
            n    => 100.0,
            big  => 2**63,
            max  => 9223372036854775807,
            tiny => 5e-324,
            list => [ 1e21, 0.1 + 0.2 ],
            none => $inf - $inf,
            over => -$inf,
        },
    };
    my ( $h, $direct ) = bound_named( $st, 'acme', $config );
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    is( scalar @$direct, 0, 'nothing goes direct' );
    my $reg = nth_call( $fake, '/v1/register', 0 )->body;
    ok(
        0 <= index(
            $reg,
            '"options":{"big":9223372036854776000,"list":[1e+21,0.30000000000000004],'
              . '"max":9223372036854776000,"n":100,"none":null,"over":null,"tiny":5e-324}'
        ),
        'the registration'
    ) or diag $reg;

    $st->_emit(
        {
            t      => 1,
            kind   => 'station',
            plugin => 'acme',
            meta   => {
                note  => 'numbers',
                big   => 2**63,
                tiny  => 5e-324,
                list  => [ 1e21, 0.1 + 0.2 ],
                over  => $inf,
                bytes => "caf\xc3\xa9",
                chars => "\x{2603}",
                bad   => "caf\xe9",
            },
        }
    );
    my $lines = sub {
        [ grep { /"note":"numbers"/ } map { split /\n/, $_->body } $fake->calls('/v1/events') ];
    };
    ok( wait_until( 'the event', 3000, sub { scalar @{ $lines->() } } ), 'the event is sent' );
    is_deeply(
        $lines->(),
        [     '{"kind":"station","meta":{"bad":"caf' . "\xef\xbf\xbd" . '","big":9223372036854776000,'
            . '"bytes":"caf' . "\xc3\xa9" . '","chars":"' . "\xe2\x98\x83" . '",'
            . '"list":[1e+21,0.30000000000000004],"note":"numbers","over":null,"tiny":5e-324},"plugin":"acme","t":1}'
        ],
        'the event'
    );
};

attach_case 'a batch the proxy answers 404 registers its session again' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        events  => sub { 1 == $_[0] ? 404 : 200 },
        binding => always( { state => 'approved', resolve => 'library', ttlSeconds => 300, version => 1 } ),
        policy  => sub { return undef },
    );
    my $st = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    ok( wait_until( 'a second registration', 3000, sub { 2 == count_of( $fake, '/v1/register' ) } ),
        'the session the proxy forgot registers again' );
    cmp_ok( $st->status->{proxy}{events}{dropped}, '>', 0, 'its batch is dropped' );
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'the next operation goes through' );
    is( nth_call( $fake, '/v1/forward', 1 )->get('Station-Session'), 's2', 'under the new session' );
    is( $st->status->{mode}, 'attached', 'still attached' );
    wait_until( 'the new session polls', 3000, sub { 2 == count_of( $fake, '/v1/policy/acme' ) } );
    wait_until( 'the forgotten session\'s poll is cut', 1000, sub { 1 == $fake->cuts } );
    is_deeply( [ $fake->cuts ], ['/v1/policy/acme'], 'the forgotten session\'s poll ends with it' );
};

attach_case 'without a token is solo at once' => sub {
    with_token('');
    my $st = attach_station();
    is_deeply( warns($st), ['proxy absent (not found); running solo'], 'one warning, naming the cause' );
    is( $st->status->{mode},           'solo', 'solo' );
    is( $st->status->{proxy}{state}, 'solo', 'the link is solo' );
};

for my $case ( [ 'wrong', 'is wrong' ], [ 'none', 'is missing' ], [ 'latin1', 'is not ascii' ] ) {
    my ( $proof, $how ) = @$case;
    attach_case "a proxy whose proof $how reads as absence" => sub {
        with_token(ATTACH_TOKEN);
        my $fake = start_fake( proof => $proof );
        my $st   = attach_station( proxy => $fake->url );
        solo($st);
        is_deeply( warns($st), ['proxy absent (proof-of-token failed); running solo'], 'the cause' );
        my ( $h, $direct ) = bound_acme($st);
        is( body_text( must( $h, 'http://api.test/x' ) ), 'direct', 'the operation goes direct' );
        is( scalar @$direct, 1, 'once' );
        is( $direct->[0]{def}{headers}{authorization},
            'Bearer ' . ATTACH_VALUE, 'with the credential placed' );
        ok( count_of( $fake, '/v1/health' ), 'the probe reached it' );
        is_deeply( [ grep { '/v1/health' ne $_ } map { $_->path } $fake->all ],
            [], 'nothing but the probe reaches it' );
    };
}

attach_case 'an https url runs solo, as perl attaches over http only' => sub {
    with_token(ATTACH_TOKEN);
    my $st = attach_station( proxy => 'https://127.0.0.1:9' );
    solo($st);
    is_deeply( warns($st), ['proxy absent (not found: perl attaches over http only); running solo'],
        'the cause' );
};

attach_case 'require fails each operation naming the cause' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    $fake->stop;
    set_env( 'VOXGIG_STATION_URL', $fake->url );
    my $st = attach_station( proxy => 'require' );
    my ( $h, $direct ) = bound_acme($st);
    my $err = station_error( $h, 'http://api.test/x' );
    is( $err->code, 'station_no_proxy', 'fails closed' );
    like( $err->message, qr/\(not found\)/, 'naming the cause' );
    is( scalar @$direct, 0, 'no request leaves the process unproxied' );
};

attach_case 'require waits for the probe, then sends through the proxy' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    set_env( 'VOXGIG_STATION_URL', $fake->url );
    my $st = attach_station( proxy => 'require' );
    my ( $h, $direct ) = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    is( scalar @$direct, 0, 'nothing goes direct' );
};

attach_case 'r2 never resolves in process' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => always( granted('g1') ) );
    my $st   = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ($h)  = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    my $fwd = nth_call( $fake, '/v1/forward', 0 );
    is( $fwd->get('Station-Grant'), 'g1', 'under the grant' );
    is_deeply( [ $fwd->all_of('Station-Redact') ], [], 'with nothing to redact' );
    is( env_of($fwd)->{headers}{authorization}, 'Bearer [station:acme]', 'the placeholder rides' );
    is( $st->plugins->[0]{rung}, 'R2', 'rung R2' );
};

attach_case 'r2 without a proxy fails closed' => sub {
    with_token('');
    my $st = attach_station( sdk => via_proxy() );
    my ( $h, $direct ) = bound_acme($st);
    my $err = station_error( $h, 'http://api.test/x' );
    is( $err->code, 'station_no_proxy', 'fails closed' );
    like( $err->message, qr/resolve: proxy/, 'naming the rule' );
    is( scalar @$direct, 0, 'never falls back to the chain' );
};

attach_case 'r2 pending approval fails closed naming the approval' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( { state => 'pending', resolve => 'library', ttlSeconds => 300 } ) );
    my $st  = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ($h) = bound_acme($st);
    my $err = station_error( $h, 'http://api.test/x' );
    is( $err->code, 'station_no_proxy', 'fails closed' );
    like( $err->message, qr/voxgig-station approve acme/, 'naming the approval' );
    is( count_of( $fake, '/v1/forward' ), 0, 'nothing is forwarded' );
};

attach_case "the proxy's refusals map onto the catalog" => sub {
    with_token(ATTACH_TOKEN);
    my @answers = (
        [ 403, [], '{"error":{"code":"station_host_allow","message":"egress denied"}}' ],
        [ 400, [], '{"error":{"code":"station_forward_invalid","message":"bad envelope"}}' ],
        [ 502, [], '{"error":{"code":"station_upstream","message":"upstream request failed: refused"}}' ],
    );
    my $fake = start_fake( forward => sub { return $answers[ $_[2] - 1 ] } );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);

    my $host = station_error( $h, 'http://api.test/x' );
    is( $host->code,    'station_host_allow',                 'a host refusal' );
    is( $host->message, 'station_host_allow: egress denied', 'with the proxy\'s message' );
    is( station_error( $h, 'http://api.test/x' )->code, 'station_protocol', 'an envelope refused' );

    my ( $res, $err ) = $h->request('http://api.test/x');
    ok( !defined $res, 'no response' );
    ok( defined $err && !blessed($err), 'an upstream failure is the transport\'s kind of error' );
    like( $err, qr/upstream request failed/, 'with its message' );
    is( $st->status->{mode}, 'attached', 'a refusal is not a lost proxy' );
};

attach_case 'an expired grant re-registers once' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( granted( 'g', undef, 1 ) ),
        forward => sub {
            return [ 403, [], '{"error":{"code":"station_grant_expired","message":"expired"}}' ]
              if 1 == $_[2];
            return [ 200, [ [ 'Station-Status', '200' ] ], 'ok' ];
        },
        policy => sub { return undef },
    );
    my $st  = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ($h) = bound_acme($st);
    wait_until( 'a poll', 3000, sub { 1 == count_of( $fake, '/v1/policy/acme' ) } );
    is( body_text( must( $h, 'http://api.test/x' ) ), 'ok', 'the second forward answers' );
    is_deeply( [ map { $_->get('Station-Session') } $fake->calls('/v1/forward') ],
        [ 's1', 's2' ], 'under a fresh session' );
    ok( wait_until( 'the old session is ended', 3000, sub { ended( $fake, 's1' ) } ),
        'the old session is ended' );
    wait_until(
        'and its poll, while the new one holds',
        3000,
        sub { 2 == count_of( $fake, '/v1/policy/acme' ) && 1 == $fake->cuts }
    );
    is_deeply( [ $fake->cuts ], ['/v1/policy/acme'], 'the renewal ends the old poll' );
};

attach_case 'a grant two thirds through its life is renewed before the next forward' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => sub { return granted( 'g' . $_[0], 1.5 ) } );
    my $st   = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ($h)  = bound_acme($st);
    must( $h, 'http://api.test/x' );
    Time::HiRes::sleep(1.1);
    must( $h, 'http://api.test/y' );
    is_deeply(
        [ map { [ $_->get('Station-Session'), $_->get('Station-Grant') ] } $fake->calls('/v1/forward') ],
        [ [ 's1', 'g1' ], [ 's2', 'g2' ] ],
        'the second forward goes under a renewed grant'
    );
    is( count_of( $fake, '/v1/register' ), 2, 'by registering again' );
};

attach_case 'a lost proxy degrades r1 to direct' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    a_session($st);
    $fake->stop;

    is( body_text( must( $h, 'http://api.test/x' ) ), 'direct', 'the operation goes direct' );
    is( scalar @$direct, 1, 'once' );
    is( $st->status->{mode}, 'solo', 'the station is solo' );
    ok( ( grep { 0 == index( $_, 'proxy absent (lost: ECONNREFUSED)' ) } @{ warns($st) } ),
        'naming the cause' )
      or diag explain warns($st);
};

attach_case 'a credential in the url goes directly, with one warning' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    my $fullurl = keyed_url($h);
    must( $h, $fullurl ) for 1 .. 2;
    is( scalar @$direct, 2, 'both go direct' );
    is( count_of( $fake, '/v1/forward' ), 0, 'the proxy never sees it' );
    is( warns_with( $st, 'goes in the URL' ), 1, 'one warning' ) or diag explain warns($st);
};

attach_case 'an r2 placeholder in the url fails closed' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => always( granted('g1') ) );
    my $st   = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ( $h, $direct ) = bound_acme($st);
    my $err = station_error( $h, keyed_url($h) );
    is( $err->code, 'station_no_proxy', 'fails closed' );
    like( $err->message, qr/goes in the URL/, 'naming the gap' );
    is( scalar @$direct, 0, 'nothing goes direct' );
    is( count_of( $fake, '/v1/forward' ), 0, 'nothing is sent' );
};

attach_case 'a credential in the url rides as station-credential' => sub {
    with_token(ATTACH_TOKEN);
    my $value = "sk live/1&\x{e9}";
    utf8::upgrade($value);
    my $fake  = start_fake( binding => always( carries_binding() ) );
    my $st    = attach_station( proxy => $fake->url, value => $value );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    my $fullurl = keyed_url( $h, '&q=1' );
    is( must( $h, $fullurl )->{status}, 201, 'through the proxy' );
    is( scalar @$direct, 0, 'nothing goes direct' );
    my $fwd = nth_call( $fake, '/v1/forward', 0 );
    is( $fwd->get('Station-Credential'), 'sk%20live%2F1%26%C3%A9', 'the value, encoded for the query' );
    is( $fwd->get('Station-Redact'),     'authorization',         'the header holding it is named' );
    my $env = env_of($fwd);
    is( $env->{url}, $fullurl, 'the URL keeps its placeholder' );
    is( $env->{headers}{authorization}, 'Bearer ' . $value, 'the header holds the value' );
    is( warns_with( $st, 'goes in the URL' ), 0, 'no warning' );
    ok( !events_hold( $st, 'sk%20live' ), 'no event carries the value' );
};

attach_case 'an r2 placeholder in the url goes to a proxy that carries url' => sub {
    with_token(ATTACH_TOKEN);
    my $fake =
      start_fake( binding => always( { %{ carries_binding() }, %{ granted('g1') } } ) );
    my $st = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ( $h, $direct ) = bound_acme($st);
    my $fullurl = keyed_url($h);
    is( must( $h, $fullurl )->{status}, 201, 'through the proxy' );
    is( scalar @$direct, 0, 'nothing goes direct' );
    my $fwd = nth_call( $fake, '/v1/forward', 0 );
    is( $fwd->get('Station-Grant'), 'g1', 'under the grant' );
    is_deeply( [ $fwd->all_of('Station-Credential') ], [], 'the library holds no value to send' );
    is( env_of($fwd)->{url}, $fullurl, 'the URL keeps its placeholder' );
};

attach_case 'bytes go as base64 to a proxy that carries body' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => always( carries_binding() ) );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);

    my $sent = sub {
        my ($extra) = @_;
        my $before = count_of( $fake, '/v1/forward' );
        is( must( $h, 'http://api.test/up', { %$extra, method => 'PUT' } )->{status},
            201, 'through the proxy' );
        return env_of( nth_call( $fake, '/v1/forward', $before ) );
    };

    my $raw = $sent->(
        { body => "\x00\x01\xfe\xff", headers => { 'content-type' => 'application/octet-stream' } } );
    is_deeply( $raw->{body}, { base64 => 'AAH+/w==' }, 'bytes go as base64' );
    is( $raw->{headers}{'content-type'}, 'application/octet-stream', 'with their type' );
    is( $sent->( { body => '{"a":1}' } )->{body}, '{"a":1}', 'bytes that are UTF-8 stay text' );
    is( scalar @$direct, 0, 'nothing goes direct' );
};

attach_case 'bytes go directly past a proxy that does not carry body' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    my $body = "\xff\xfe";
    must( $h, 'http://api.test/up', { method => 'PUT', body => $body } ) for 1 .. 2;
    is( scalar @$direct, 2, 'both go direct' );
    is( count_of( $fake, '/v1/forward' ), 0, 'the proxy never sees them' );
    is( $direct->[0]{def}{body}, $body, "the SDK's body goes as it was" );
    ok( !utf8::is_utf8( $direct->[0]{def}{body} ), 'as bytes' );
    is( warns_with( $st, 'is not text' ), 1, 'one warning' ) or diag explain warns($st);
};

# HTTP::Tiny streams a body that is a coderef.
attach_case 'a streamed body is carried by no proxy' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => always( carries_binding() ) );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    my $pulled = 0;
    my $body   = sub { $pulled++; return undef };
    must( $h, 'http://api.test/up', { method => 'PUT', body => $body } );
    is( scalar @$direct, 1, 'it goes direct' );
    is( count_of( $fake, '/v1/forward' ), 0, 'the proxy never sees it' );
    is( $direct->[0]{def}{body}, $body, 'as the SDK gave it' );
    is( $pulled, 0, 'the stream goes unread' );
    is( warns_with( $st, 'neither text nor bytes' ), 1, 'one warning' ) or diag explain warns($st);
};

attach_case 'what a forward carries follows the renewed binding' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => sub {
            return 1 == $_[0]
              ? carries_binding()
              : { state => 'approved', resolve => 'library', ttlSeconds => 300 };
        },
        forward => sub { return [ 404, [], '{"error":{"code":"station_no_session","message":"gone"}}' ] },
    );
    my $st = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    a_session($st);
    is( body_text( must( $h, keyed_url($h) ) ), 'direct', 'the operation goes direct' );
    is( count_of( $fake, '/v1/forward' ), 1,
        'the renewed proxy does not carry url, so the second attempt never reaches it' );
    is_deeply( [ map { $_->{url} } @$direct ],
        [ 'http://api.test/x?key=' . ATTACH_VALUE ], 'with the credential placed' );
    is( warns_with( $st, 'goes in the URL' ), 1, 'one warning' ) or diag explain warns($st);
};

# The fake sends bytes after the 204 all the same.
attach_case 'a status with no body gets an empty one' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( forward => sub { return [ 200, [ [ 'Station-Status', '204' ] ], 'stray' ] } );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    my $res = must( $h, 'http://api.test/x', { method => 'DELETE' } );
    is( $res->{status}, 204, 'the upstream status' );
    is( $res->{body}, undef, 'no body, as HTTP::Tiny reads none for a 204' );
    is( $res->{json}->(), undef, 'no json' );
    is_deeply( [ map { $_->{http}{bytes} } @{ http_events($st) } ], [0], 'no bytes counted' );
};

attach_case 'a raw success with no body reaches the sdk as its fetcher gives one' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        forward => sub {
            my ($env) = @_;
            my ($status) = $env->{url} =~ m{/(\d+)\z};
            return [ 200, [ [ 'Station-Status', $status ] ], '' ];
        }
    );
    my $st = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    my $opctx = $h->op( { response => { kind => 'raw' } } );
    $h->start($opctx);
    my %body = ( 204 => undef, 205 => '', 304 => undef );
    for my $status ( 204, 205, 304 ) {
        my $res = must( $h, 'http://api.test/raw/' . $status, undef, $opctx );
        is( $res->{status}, $status, "$status: the upstream status" );
        is( $res->{body}, $body{$status}, "$status: the body HTTP::Tiny leaves" );
        is( $res->{json}->(), undef, "$status: no json" );
    }
    is_deeply( [ map { [ $_->{http}{status}, $_->{http}{bytes} ] } @{ http_events($st) } ],
        [ [ 204, 0 ], [ 205, 0 ], [ 304, 0 ] ], 'one event of no bytes each' );
    is( scalar @$direct, 0, 'none direct' );
};

attach_case 'warm never resolves an r2 secret in process' => sub {
    with_token('');
    my $st = attach_station(
        sdk => { acme => { resolve => 'proxy' }, 'acme$later' => { resolve => 'proxy' } } );
    bound_acme($st);
    is_deeply(
        $st->warm( [ 'acme', 'acme$later' ] ),
        { warmed => [], missed => [ 'acme', 'acme$later' ] },
        'the memory store holds ACME_APIKEY, so a local resolution would have warmed it'
    );
};

attach_case 'warm reports an r2 instance warm once the proxy holds a grant' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => sub { granted( 'g' . $_[0] ) } );
    my $st   = attach_station( proxy => $fake->url, sdk => via_proxy() );
    bound_acme($st);
    is_deeply( $st->warm( ['acme'] ), { warmed => ['acme'], missed => [] }, 'warm' );
    is( count_of( $fake, '/v1/forward' ), 0, 'nothing is sent' );
};

attach_case 'warm reports an r2 instance missed while its approval is pending' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( { state => 'pending', resolve => 'library', ttlSeconds => 300 } ) );
    my $st = attach_station( proxy => $fake->url, sdk => via_proxy() );
    bound_acme($st);
    is_deeply( $st->warm( ['acme'] ), { warmed => [], missed => ['acme'] },
        'a session without a grant is not warm' );
    ok( count_of( $fake, '/v1/register' ), 'it registered' );
};

attach_case 'an auto station reattaches once the proxy is back' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ( $h, $direct ) = bound_acme($st);
    a_session($st);
    $fake->stop;
    must( $h, 'http://api.test/x' );
    is( $st->status->{mode}, 'solo', 'solo once the proxy is lost' );

    my $back = start_fake( port => $fake->port );
    Time::HiRes::sleep(1.1);
    must( $h, 'http://api.test/x' );
    attached($st);
    a_session( $st, 'a session again' );
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy again' );
    is( scalar @$direct, 2, 'only the operations before reattaching go direct' );
    ok( count_of( $back, '/v1/forward' ), 'the proxy that came back carries it' );
};

attach_case 'a failed reprobe waits out the next backoff' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    a_session($st);
    $fake->stop;
    must( $h, 'http://api.test/x' );
    is( $st->status->{mode}, 'solo', 'solo once the proxy is lost' );

    my $back = start_fake( proof => 'wrong', port => $fake->port );
    Time::HiRes::sleep(1.1);
    must( $h, 'http://api.test/x' );
    ok(
        wait_until(
            'one failed reprobe',
            3000,
            sub { 1 == count_of( $back, '/v1/health' ) && 'solo' eq $st->status->{proxy}{state} }
        ),
        'one failed reprobe'
    );
    must( $h, 'http://api.test/x' ) for 1 .. 5;
    Time::HiRes::sleep(0.1);
    is( count_of( $back, '/v1/health' ), 1, 'the next probe waits for the doubled backoff' );
};

attach_case 'require reads the token file again before each reprobe' => sub {
    my $home = with_token('');
    my $fake = start_fake();
    set_env( 'VOXGIG_STATION_URL', $fake->url );
    my $st = attach_station( proxy => 'require' );
    my ( $h, $direct ) = bound_acme($st);
    is( station_error( $h, 'http://api.test/x' )->code, 'station_no_proxy', 'no token, no proxy' );

    write_token($home);
    Time::HiRes::sleep(1.1);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'the token, read again, attaches it' );
    is( scalar @$direct, 0, 'nothing goes direct' );
};

attach_case 'heartbeats keep an idle session inside a short ttl' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( { state => 'approved', resolve => 'library', ttlSeconds => 0.3 } ) );
    my $st = attach_station( proxy => $fake->url );
    bound_acme($st);
    a_session($st);
    ok(
        wait_until(
            'two heartbeats',
            2000,
            sub {
                2 <= grep { '' eq $_->body && 's1' eq ( $_->get('Station-Session') // '' ) }
                  $fake->calls('/v1/events');
            }
        ),
        'two heartbeats'
    );
};

attach_case 'a create clone registers as the declared instance' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( binding => always( granted('g1') ) );
    Voxgig::Station::Factory::reset_factories();
    cleanup( sub { Voxgig::Station::Factory::reset_factories() } );
    Voxgig::Station->provide( 'acme',
        { construct => sub { return AcmeSDK->new( $_[0] ) }, config => $AcmeSDK::CONFIG } );
    my $st = attach_station( proxy => $fake->url, sdk => { 'acme$prod' => { resolve => 'proxy' } } );
    my $client = $st->create('acme$prod');
    my ( $res, $err ) = $client->{utility}{fetcher}->(
        {
            client  => $client,
            utility => $client->{utility},
            options => $client->{options},
            config  => $AcmeSDK::CONFIG,
        },
        'http://api.test/x',
        { method => 'GET', headers => { authorization => 'Bearer ' . $client->{options}{apikey} } },
    );
    ok( !defined $err, 'no error' ) or diag explain $err;
    is( $res->{status}, 201, 'through the proxy' );
    is( json( nth_call( $fake, '/v1/register', 0 )->body )->{instance},
        'acme$prod', 'registered as the declared instance' );
    is( nth_call( $fake, '/v1/forward', 0 )->get('Station-Plugin'), 'acme$prod', 'and forwarded as it' );
    is_deeply( [ map { $_->{name} } @{ $st->plugins } ], ['acme$1'], 'under its assigned tag' );
};

attach_case 'a probe that stalls after its headers fails at its deadline' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( stall => ['/v1/health'] );
    my $st   = attach_station( proxy => $fake->url );
    solo($st);
    is_deeply( warns($st), ['proxy absent (not found: timed out); running solo'], 'timed out' );
    ok( wait_until( 'the probe cut', 3000, sub { $fake->was_cut('/v1/health') } ),
        'its connection is closed' );
};

# A byte comes sooner than any one read's own bound, so only the deadline
# ends the read.
attach_case 'a probe answered a byte at a time fails at its deadline' => sub {
    with_token(ATTACH_TOKEN);
    my $fake    = start_fake( trickle => ['/v1/health'] );
    my $started = mono();
    my $st      = attach_station( proxy => $fake->url );
    solo($st);
    my $took = mono() - $started;
    is_deeply( warns($st), ['proxy absent (not found: timed out); running solo'], 'timed out' );
    cmp_ok( $took, '<', 2000, 'at the probe deadline, not the trickle' );
    ok( wait_until( 'the probe cut', 3000, sub { $fake->was_cut('/v1/health') } ),
        'its connection is closed' );
};

attach_case 'a probe whose lookup stalls fails at its deadline' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub {
        sleep 3;
        return loopback( $_[1] );
    };
    ( my $named = $fake->url ) =~ s/127\.0\.0\.1/proxy.example/;
    my $st = attach_station( proxy => $named );
    solo( $st, 2500 );
    is_deeply( warns($st), ['proxy absent (not found: timed out); running solo'], 'timed out' );
    is( count_of( $fake, '/v1/health' ), 0, 'the proxy never heard from it' );
};

attach_case 'a name\'s addresses are tried in turn until one answers' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    # The fake listens on 127.0.0.1 alone, so neither address before it answers.
    local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub {
        my $port = $_[1];
        return map {
            my ( undef, @found ) = Socket::getaddrinfo( $_, $port,
                { socktype => Socket::SOCK_STREAM(), flags => Socket::AI_NUMERICHOST() } );
            @found
        } '::1', '127.0.0.2', '127.0.0.1';
    };
    ( my $named = $fake->url ) =~ s/127\.0\.0\.1/proxy.example/;
    my $st = attach_station( proxy => $named );
    attached($st);
    my ($h) = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
};

attach_case 'require waits for the lookup of a proxy its URL names' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub {
        Time::HiRes::sleep(0.2);
        return loopback( $_[1] );
    };
    ( my $named = $fake->url ) =~ s/127\.0\.0\.1/proxy.example/;
    set_env( 'VOXGIG_STATION_URL', $named );
    my $st = attach_station( proxy => 'require' );
    my ( $h, $direct ) = bound_acme($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    is( scalar @$direct, 0, 'nothing goes direct' );
};

attach_case 'a registration that stalls detaches at its deadline' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( stall => ['/v1/register'] );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    bound_acme($st);
    solo( $st, 7000 );
    ok( ( grep { 'proxy absent (lost: timed out); running solo' eq $_ } @{ warns($st) } ),
        'lost, timed out' )
      or diag explain warns($st);
    ok( wait_until( 'the registration cut', 3000, sub { $fake->was_cut('/v1/register') } ),
        'its connection is closed' );
};

# HTTP::Tiny sends a body that names no type as application/octet-stream,
# and so does the forward; a type the SDK names is kept.
attach_case 'a text body travels as the sdk sends it' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake();
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    my $env = sub { return env_of( nth_call( $fake, '/v1/forward', $_[0] ) ) };

    must( $h, 'http://api.test/form', { method => 'POST', body => 'a=1' } );
    is( $env->(0)->{body}, 'a=1', 'the body' );
    is( $env->(0)->{headers}{'content-type'}, 'application/octet-stream', 'with the type HTTP::Tiny gives it' );

    must( $h, 'http://api.test/form',
        { method => 'POST', body => '{}', headers => { 'Content-Type' => 'application/json' } } );
    is( $env->(1)->{headers}{'Content-Type'}, 'application/json', 'a type the SDK names is kept' );
    is_deeply( [ grep { 'content-type' eq lc $_ } keys %{ $env->(1)->{headers} } ],
        ['Content-Type'], 'and is the only one' );

    must( $h, 'http://api.test/form', { method => 'PUT' } );
    is( $env->(2)->{body}, '', 'a PUT with no body sends none' );
    ok( !exists $env->(2)->{headers}{'content-type'}, 'and no type' );

    must( $h, 'http://api.test/form', { method => 'DELETE' } );
    ok( !exists $env->(3)->{headers}{'content-type'}, 'no body, no type' );
};

attach_case 'an approval given after registering takes effect at the next operation' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => sub {
            return 1 == $_[0]
              ? { state => 'pending', resolve => 'library', ttlSeconds => 300 }
              : granted('g2');
        }
    );
    my $st  = attach_station( proxy => $fake->url, sdk => via_proxy() );
    my ($h) = bound_acme($st);
    a_session($st);
    is( must( $h, 'http://api.test/x' )->{status}, 201, 'through the proxy' );
    is( nth_call( $fake, '/v1/forward', 0 )->get('Station-Grant'), 'g2', 'under the grant given since' );
};

attach_case 'a session polls its policy from the binding\'s version and registers again once it moves' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => sub {
            return {
                state      => 1 == $_[0] ? 'pending' : 'approved',
                resolve    => 'library',
                ttlSeconds => 300,
                version    => $_[0],
            };
        },
        policy => sub {
            my ( $instance, $version, $n, $fake ) = @_;
            return 1 == $n && $fake->awaits( 'approved', 5000 ) ? { version => 2 } : undef;
        },
    );
    my $st = attach_station( proxy => $fake->url );
    bound_acme($st);
    wait_until( 'a poll', 3000, sub { 1 == count_of( $fake, '/v1/policy/acme' ) } );
    is_deeply( states($st), ['pending'], 'pending while the policy holds' );
    $fake->signal('approved');
    wait_until( 'a poll from the version that moved', 3000,
        sub { 2 == count_of( $fake, '/v1/policy/acme' ) } );
    is_deeply( polls_from($fake), [ 1, 2 ], 'each poll holds from its binding\'s version' );
    is_deeply( states($st), ['approved'], 'the binding the policy now gives' );
    ok( wait_until( 'the session the old policy bound is ended', 3000, sub { ended( $fake, 's1' ) } ),
        'the old session is ended' );
    is_deeply( [ $fake->cuts ], [], 'nothing is cut' );
    my $started = mono();
    $st->close;
    cmp_ok( mono() - $started, '<', 1000, 'close waits on no poll' );
    wait_until( 'close ended the held poll', 1000, sub { 1 == $fake->cuts } );
    is_deeply( [ $fake->cuts ], ['/v1/policy/acme'], 'close ends the held poll' );
};

attach_case 'an answer that escapes a surrogate with no partner is read' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        member  => '"x":"\ud83d"',
        binding => sub {
            return { state => 'approved', resolve => 'library', ttlSeconds => 300, version => $_[0] };
        },
        policy => sub { return 1 == $_[2] ? { version => 2 } : undef },
    );
    bound_acme( attach_station( proxy => $fake->url ) );
    wait_until( 'two polls', 3000, sub { 2 == count_of( $fake, '/v1/policy/acme' ) } );
    is_deeply( polls_from($fake), [ 1, 2 ], 'the registration and the policy are read' );
};

for my $failed ( [ 'refused', { status => 500 } ], [ 'cut short', { cut => 1 } ] ) {
    my ( $how, $answer ) = @$failed;
    attach_case "a poll answered at the same version is held again, and one $how waits for the heartbeat" => sub {
        with_token(ATTACH_TOKEN);
        my $fake = start_fake(
            binding => always( { state => 'approved', resolve => 'library', ttlSeconds => 300, version => 4 } ),
            policy  => sub {
                my ( $instance, $version, $n ) = @_;
                return $n < 3 ? { version => $version } : 3 == $n ? $answer : undef;
            },
        );
        my $st = attach_station( proxy => $fake->url );
        bound_acme($st);
        wait_until( 'three polls', 3000, sub { 3 == count_of( $fake, '/v1/policy/acme' ) } );
        idle( $st, 400 );
        is_deeply( polls_from($fake), [ 4, 4, 4 ], 'nothing polls again before the heartbeat' );
        is( count_of( $fake, '/v1/register' ), 1, 'an unmoved version registers nothing' );
        is( $st->status->{mode}, 'attached', 'a failed poll is not a lost proxy' );
    };
}

attach_case 'the heartbeat starts a refused poll again' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( { state => 'approved', resolve => 'library', ttlSeconds => 0.6, version => 1 } ),
        policy  => sub { return { status => 500 } },
    );
    my $st = attach_station( proxy => $fake->url );
    bound_acme($st);
    ok( wait_until( 'three polls', 2000, sub { count_of( $fake, '/v1/policy/acme' ) >= 3 } ),
        'each heartbeat polls again' );
};

attach_case 'losing the proxy ends the held poll' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => always( { state => 'approved', resolve => 'library', ttlSeconds => 300, version => 1 } ),
        forward => sub { return [ 401, [], '{"error":{"code":"station_token_allow","message":"no"}}' ] },
        policy  => sub { return undef },
    );
    my $st  = attach_station( proxy => $fake->url );
    my ($h) = bound_acme($st);
    wait_until( 'a poll', 3000, sub { 1 == count_of( $fake, '/v1/policy/acme' ) } );
    must( $h, 'http://api.test/x' );
    is( $st->status->{mode}, 'solo', 'the proxy is lost' );
    wait_until( 'the poll is cut', 1000, sub { 1 == $fake->cuts } );
    is_deeply( [ $fake->cuts ], ['/v1/policy/acme'], 'its poll ends' );
};

attach_case 'close ends a session and bounds its wait' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( stall => ['/v1/session'] );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    bound_acme($st);
    a_session($st);
    my $started = mono();
    $st->close;
    my $took = mono() - $started;
    is( count_of( $fake, '/v1/session' ), 1, 'the session is ended' );
    cmp_ok( $took, '<', 2000, 'close waits no longer than its bound' );
    is( $st->status->{proxy}{state}, 'closed', 'the link is closed' );
};

attach_case 'close sends the events queued behind a batch in flight' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        delay => sub {
            my ( $path, $body ) = @_;
            return '/v1/events' eq $path && index( $body, '/one' ) >= 0 ? 400 : 0;
        }
    );
    my $st = attach_station( proxy => $fake->url );
    attached($st);
    my ($h) = bound_acme($st);
    a_session($st);
    must( $h, 'http://api.test/one' );
    wait_until( 'the first batch', 3000, sub { grep { '/one' eq $_ } @{ $fake->posted_paths } } );
    must( $h, 'http://api.test/two' );
    $st->close;
    is_deeply( $fake->posted_paths, [ '/one', '/two' ], 'what was queued behind the batch is sent' );
};

attach_case 'a session that registers while the link closes is ended' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( delay => sub { '/v1/register' eq $_[0] && 2 == $_[2] ? 200 : 0 } );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    bound_acme($st);
    a_session($st);
    bound_named( $st, 'beta' );
    wait_until( 'the second registration', 3000, sub { 2 == count_of( $fake, '/v1/register' ) } );
    $st->close;
    is_deeply(
        [ sort map { $_->method . ' ' . $_->get('Station-Session') } $fake->calls('/v1/session') ],
        [ 'DELETE s1', 'DELETE s2' ],
        'both sessions are ended'
    );
};

attach_case 'a registration that settles while the link closes posts its events, then ends' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake( delay => sub { '/v1/register' eq $_[0] && 2 == $_[2] ? 300 : 0 } );
    my $st   = attach_station( proxy => $fake->url );
    attached($st);
    bound_acme($st);
    a_session($st);
    bound_named( $st, 'beta' );
    wait_until( 'the second registration', 3000, sub { 2 == count_of( $fake, '/v1/register' ) } );
    my $started = mono();
    $st->close;
    cmp_ok( mono() - $started, '<', 1000, 'within the close\'s bound' );
    my @seen  = $fake->all;
    my @under = grep { ( $seen[$_]->get('Station-Session') // '' ) eq 's2' } 0 .. $#seen;
    my ($posted) = grep { '/v1/events' eq $seen[$_]->path } @under;
    my ($ended)  = grep { '/v1/session' eq $seen[$_]->path } @under;
    ok( defined $posted && defined $ended && $posted < $ended, 'posted under its session, then ended' );
    is_deeply(
        [
            map { my $ev = JSON::PP->new->decode($_); [ $ev->{kind}, $ev->{plugin} ] }
            grep { '' ne $_ } split /\n/, ( defined $posted ? $seen[$posted]->body : '' )
        ],
        [ [ 'construct', 'beta' ] ],
        'what was queued for its instance'
    );
};

# perl's close runs in the caller's thread, so no event can be queued during
# it; a registration that settles then is what could start a timer.
attach_case 'a session that registers while the link closes starts no heartbeat' => sub {
    with_token(ATTACH_TOKEN);
    my $fake = start_fake(
        binding => sub { { state => 'approved', resolve => 'library', ttlSeconds => 2 == $_[0] ? 0.03 : 300 } },
        delay   => sub {
            my ( $path, undef, $n ) = @_;
            return '/v1/register' eq $path && 2 == $n ? 200 : '/v1/session' eq $path ? 300 : 0;
        },
    );
    my $st = attach_station( proxy => $fake->url );
    attached($st);
    bound_acme($st);
    a_session($st);
    bound_named( $st, 'beta' );
    wait_until( 'the second registration', 3000, sub { 2 == count_of( $fake, '/v1/register' ) } );
    $st->close;
    is( count_of( $fake, '/v1/session' ), 2, 'both sessions are ended' );
    is( scalar( grep { '' eq $_->body } $fake->calls('/v1/events') ), 0, 'and no heartbeat is sent' );
};

# app_name: the Makefile.PL the canonical's package.json stands for.
subtest 'app_name' => sub {
    my $top = File::Temp::tempdir( 'station-app-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    File::Path::make_path( map { File::Spec->catdir( $top, $_ ) } qw(repo/.git repo/a/b/c bare/.git bare/src) );
    put( "$top/repo/Makefile.PL",
        "use ExtUtils::MakeMaker;\nWriteMakefile(\n    NAME    => 'outer',\n    VERSION => '1',\n);\n" );
    put( "$top/repo/a/Makefile.PL", "# WriteMakefile( NAME => 'commented' );\n" );
    put( "$top/repo/a/b/Makefile.PL",
        "WriteMakefile(\n    META_MERGE => { name => 'a-tool' },\n    NAME => \"app-\$ENV{X}\",\n);\n" );
    put( "$top/repo/inner/Makefile.PL", "WriteMakefile(\n    NAME => \"inner\", # the app\n);\n" );
    put( "$top/repo/quoted/Makefile.PL", "WriteMakefile(\n    'NAME' => 'single-quoted',\n);\n" );
    put( "$top/repo/one/Makefile.PL", "WriteMakefile( NAME => 'one-line', VERSION => '1' );\n" );
    put( "$top/Makefile.PL", "WriteMakefile( NAME => 'beyond-the-repository' );\n" );

    for my $case (
        [ 'repo/inner',  '/srv/main.pl', 'inner' ],
        [ 'repo/quoted', '/srv/main.pl', 'single-quoted' ],
        [ 'repo/one',    '/srv/main.pl', 'one-line' ],
        [ 'repo/a/b/c',  '/srv/main.pl', 'outer' ],
        [ 'bare/src',    '/srv/main.pl', 'main.pl' ],
        [ 'bare/src',    '',             '' ],
        [ 'bare/src',    '/',            '' ],
        [ 'bare/src',    '/srv/app/',    'app' ],
      )
    {
        my ( $root, $main, $want ) = @$case;
        is( Voxgig::Station::Attach::app_name( File::Spec->catdir( $top, $root ), $main ),
            $want, $root . ' "' . $main . '"' );
    }
};

# --- the wire's framing, against a server written by hand ---

sub exchange {
    my ( $url, $method, $timeout ) = @_;
    my $ex = Voxgig::Station::ProxyLink::Exchange->new(
        base    => Voxgig::Station::Attach::http_base($url),
        method  => $method || 'GET',
        path    => '/v1/x',
        headers => {},
        body    => undef,
        timeout => $timeout || 2000,
        now     => mono(),
    );
    $ex->step( mono() );
    while ( !$ex->{done} ) {
        my $sel = IO::Select->new( $ex->handle );
        'w' eq $ex->want
          ? IO::Select::select( undef, $sel, undef, 0.05 )
          : IO::Select::select( $sel, undef, undef, 0.05 );
        $ex->step( mono() );
    }
    return $ex;
}

sub answered {
    my ( $bytes, $hold ) = @_;
    return start_fake( raw => [ $bytes, $hold ] )->url;
}

sub loopback {
    my ($port) = @_;
    my ( undef, @found ) = Socket::getaddrinfo( '127.0.0.1', $port, { socktype => Socket::SOCK_STREAM() } );
    return @found;
}

attach_case 'wire: a lookup that stalls ends at its deadline' => sub {
    my $url = answered("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    ( my $named = $url ) =~ s/127\.0\.0\.1/proxy.example/;
    my $seen = File::Temp->new;
    {
        local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub {
            open( my $fh, '>', $seen->filename ) or die "pid: $!\n";
            print {$fh} $$;
            CORE::close($fh);
            sleep 3;
            return ();
        };
        my $started = mono();
        my $ex      = exchange( $named, 'GET', 300 );
        is( $ex->{error}{kind}, 'timeout', 'timed out' );
        cmp_ok( mono() - $started, '<', 1500, 'at its deadline' );
        my $pid = do { open( my $fh, '<', $seen->filename ) or die; local $/; <$fh> };
        ok( $pid && !kill( 0, $pid ), 'and its lookup ended with it' );
    }
    {
        local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub { return loopback( $_[1] ) };
        is( exchange($named)->{body}, 'ok', 'the address a lookup gives is reached' );
    }
    {
        local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub { return () };
        is( exchange($url)->{body}, 'ok', 'an address is not looked up' );
        is( exchange($named)->{error}{kind}, 'dns', 'and a name nothing answers for is not found' );
    }
};

attach_case 'wire: a body framed by its length' => sub {
    my $ex = exchange( answered("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: 1\r\nX-A: 2\r\n\r\nhelloEXTRA") );
    is( $ex->{error}, undef, 'read' );
    is( $ex->{status}, 200,     'status' );
    is( $ex->{body},   'hello', 'the length, no more' );
    is_deeply( $ex->{pairs}, [ 'Content-Length', 5, 'X-A', 1, 'X-A', 2 ], 'every header as sent, repeats kept' );
};

for my $case (
    [ 'a coding other than chunked is framed by the connection\'s end',
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nto the end", 'to the end' ],
    [ 'a chunked body', "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nT: 1\r\n\r\n",
        'abcde' ],
    [ 'a body framed by the connection\'s end', "HTTP/1.1 200 OK\r\n\r\nto the end", 'to the end' ],
    [ 'a 1xx answer is passed over',
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 'ok' ],
  )
{
    my ( $what, $bytes, $want ) = @$case;
    attach_case 'wire: ' . $what => sub {
        my $ex = exchange( answered($bytes) );
        is( $ex->{error}, undef, 'read' );
        is( $ex->{body},  $want, 'body' );
    };
}

for my $case ( [ 'HEAD', 200 ], [ 'GET', 204 ], [ 'GET', 304 ] ) {
    my ( $method, $status ) = @$case;
    attach_case "wire: $method $status has no body" => sub {
        my $url     = answered( "HTTP/1.1 $status X\r\nContent-Length: 9\r\n\r\n", 3000 );
        my $started = mono();
        my $ex      = exchange( $url, $method );
        is( $ex->{error}, undef, 'read' );
        is( $ex->{body},  '',    'empty' );
        cmp_ok( mono() - $started, '<', 1000, 'no wait for a body that never comes' );
    };
}

for my $case (
    [ 'a status line that is not HTTP', "SMTP ready\r\n\r\n", 'broken' ],
    [ 'a length that is not a number',  "HTTP/1.1 200 OK\r\nContent-Length: 1x\r\n\r\nx", 'broken' ],
    [ 'two lengths that disagree', "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx", 'broken' ],
    [ 'two lengths that agree',    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\ncontent-length: 2\r\n\r\nxx", 'broken' ],
    [ 'a length beside a transfer coding',
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nxx\r\n0\r\n\r\n", 'broken' ],
    [ 'a chunk size that is not hex', "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", 'broken' ],
    [ 'a chunk size of more than fifteen digits',
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" . ( '1' x 16 ) . "\r\n", 'broken' ],
    [ 'a body cut short', "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort", 'cut' ],
  )
{
    my ( $what, $bytes, $kind ) = @$case;
    attach_case "wire: $what fails" => sub {
        my $ex = exchange( answered($bytes) );
        is( ( $ex->{error} || {} )->{kind}, $kind, 'refused' );
    };
}

attach_case 'wire: a lookup holds none of the process\'s sockets open' => sub {
    socketpair( my $mine, my $theirs, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0 ) or die "socketpair: $!\n";
    local $Voxgig::Station::ProxyLink::Exchange::LOOKUP = sub { sleep 3; return () };
    my $ex = Voxgig::Station::ProxyLink::Exchange->new(
        base    => Voxgig::Station::Attach::http_base('http://proxy.example:9'),
        method  => 'GET',
        path    => '/v1/x',
        headers => {},
        body    => undef,
        timeout => 5000,
        now     => mono(),
    );
    CORE::close($mine);
    ok( IO::Select->new($theirs)->can_read(1) && 0 == sysread( $theirs, my $byte, 1 ),
        'a socket the process closes is closed' );
    $ex->abandon;

    my $whole = pack( 'N/a', pack( '(w w w w/a)*', 2, 1, 6, 'abcd' ) );
    is( scalar( () = Voxgig::Station::ProxyLink::Exchange::_infos($whole) ), 1, 'a whole answer is read' );
    is( scalar( () = Voxgig::Station::ProxyLink::Exchange::_infos( substr( $whole, 0, -1 ) ) ), 0,
        'and one cut short is nothing' );
};

subtest 'wire: the policy poll names its instance percent-encoded' => sub {
    is( Voxgig::Station::Attach::policy_path( "a b/\x{e9}", 3 ),
        '/v1/policy/a%20b%2F%C3%A9?version=3', 'every byte of its UTF-8 outside the unreserved set' );
};

subtest 'wire: a base without a host is no base' => sub {
    is( Voxgig::Station::Attach::http_base($_), undef, $_ ) for qw(http://:8299 http://user@:8299 http://h:99999 ftp://h);
    is( Voxgig::Station::Attach::http_base('https://h')->{port}, 443, 'https default port' );
    my $v6 = Voxgig::Station::Attach::http_base('http://[::1]:9/p/');
    is( $v6->{hostname}, '::1', 'an IPv6 host' );
    is( $v6->{path},     '/p',  'the path without its slash' );
};

attach_case 'wire: the token file is read at each call, and only UTF-8' => sub {
    my $home = with_token('');
    is( Voxgig::Station::Attach::read_token(), undef, 'no file' );
    write_token( $home, '  tok  ' );
    is( Voxgig::Station::Attach::read_token(), 'tok', 'trimmed' );
    write_token( $home, "\xfft" );
    is( Voxgig::Station::Attach::read_token(), undef, 'not UTF-8' );
    write_token( $home, '' );
    is( Voxgig::Station::Attach::read_token(), undef, 'blank' );
};

done_testing();
