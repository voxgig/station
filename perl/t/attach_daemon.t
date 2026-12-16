# RUN: prove -Ilib -It t/attach_daemon.t
#
# station-attach.md 8: the library against the real daemon from proxy/,
# built with `make -C proxy build`. It skips, naming why, when absent.
# ruby/test/attach_daemon_test.rb is the suite this one ports.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path ();
use File::Spec;
use File::Temp ();
use HTTP::Tiny ();
use IO::Socket::IP ();
use JSON::PP ();
use POSIX ();
use Test::More;

use lib File::Spec->catdir( dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;
use StationAttachKit;

use Voxgig::Station;

use constant DAEMON_VALUE => 'sk_live_daemon_7';

my $BIN =
  ( defined $ENV{STATION_PROXY_BIN} && '' ne $ENV{STATION_PROXY_BIN} )
  ? $ENV{STATION_PROXY_BIN}
  : File::Spec->catfile( dirname( File::Spec->rel2abs(__FILE__) ), '..', '..', 'proxy', 'voxgig-station' );

plan skip_all => 'no daemon at ' . $BIN . ' (make -C proxy build)' unless -f $BIN;

my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

# The daemon's own API, as a client of it calls it.
{

    package Wire;

    sub new {
        my ( $class, $url, $token ) = @_;
        return bless { url => $url, token => $token }, $class;
    }

    sub url { return $_[0]{url} }

    sub call {
        my ( $self, $method, $path, $body ) = @_;
        my $headers = { Authorization => 'Bearer ' . $self->{token}, 'Station-Protocol' => '1' };
        my %req     = ( headers => $headers );
        if ( defined $body ) {
            $req{content} = $JSON->encode($body);
            $headers->{'Content-Type'} = 'application/json';
        }
        my $res = HTTP::Tiny->new( timeout => 10 )->request( $method, $self->{url} . $path, \%req );
        return $JSON->decode( $res->{content} );
    }
}

sub dumped { return $JSON->encode( $_[0] ) }

sub holds_none {
    my ( $what, $value ) = @_;
    return unlike( dumped($value), qr/\Q${\ DAEMON_VALUE}\E/, $what . ' holds none of the value' );
}

sub header_of {
    my ( $req, $name ) = @_;
    for my $pair ( @{ $req->{pairs} } ) {
        return $pair->[1] if lc( $pair->[0] ) eq $name;
    }
    return '';
}

sub home {
    my $home = File::Temp::tempdir( 'station-daemon-XXXXXX', TMPDIR => 1 );
    cleanup( sub { File::Path::remove_tree($home) } );
    return $home;
}

sub spawn {
    my ( $args, $home, $out ) = @_;
    my $pid = fork;
    die 'fork: ' . $! . "\n" unless defined $pid;
    if ( !$pid ) {
        $ENV{HOME} = $home;
        open( STDIN,  '<', File::Spec->devnull );
        open( STDOUT, '>', defined $out ? $out : File::Spec->devnull );
        open( STDERR, '>', File::Spec->devnull );
        exec( $BIN, @$args ) or POSIX::_exit(127);
    }
    cleanup(
        sub {
            kill 'KILL', $pid;
            waitpid( $pid, 0 );
        }
    );
    return $pid;
}

sub put {
    my ( $file, $value ) = @_;
    open( my $fh, '>', $file ) or die $file . ': ' . $! . "\n";
    print {$fh} $JSON->encode($value);
    close $fh;
    return;
}

sub slurp {
    my ($file) = @_;
    open( my $fh, '<', $file ) or return undef;
    local $/;
    my $text = <$fh>;
    close $fh;
    return $text;
}

sub token_in {
    my ($file) = @_;
    my $token = slurp($file);
    $token =~ s/\s+\z//;
    return $token;
}

# A daemon whose config declares `sdk`, in front of an API that answers
# with `answer`.
sub with_daemon {
    my ( $sdk, $answer ) = @_;
    my $home   = home();
    my $config = File::Spec->catfile( $home, 'station.json' );
    put( $config, { station => 1, profiles => { default => { sdk => $sdk } } } );

    my $api = start_fake( api => $answer );

    my $free = IO::Socket::IP->new( LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1 )
      or die 'free port: ' . $! . "\n";
    my $addr = '127.0.0.1:' . $free->sockport;
    close $free;
    spawn( [ 'run', '--listen', $addr, '--config', $config ], $home );

    my $token_file = File::Spec->catfile( $home, '.voxgig', 'station', 'token' );
    wait_until(
        'the daemon',
        10_000,
        sub {
            -f $token_file
              && 200 == HTTP::Tiny->new( timeout => 1 )->get( 'http://' . $addr . '/v1/health' )->{status};
        }
    );
    my $wire = Wire->new( 'http://' . $addr, token_in($token_file) );

    set_env( 'HOME',               $home );
    set_env( 'VOXGIG_STATION_URL', '' );
    set_env( 'ACME_APIKEY',        DAEMON_VALUE );
    return ( 'http://' . $addr, $api, $wire );
}

# The daemon in testkit mode: its clock moves only when told, and the
# transcript answers for the API, so nothing reaches a network.
sub with_testkit {
    my ( $config, $transcript ) = @_;
    my $home            = home();
    my $config_file     = File::Spec->catfile( $home, 'station.json' );
    my $transcript_file = File::Spec->catfile( $home, 'transcript.json' );
    my $out             = File::Spec->catfile( $home, 'testkit.out' );
    put( $config_file,     $config );
    put( $transcript_file, $transcript );
    spawn( [ 'testkit', '--config', $config_file, '--transcript', $transcript_file, '--session-ttl', '1h' ],
        $home, $out );

    my $line;
    wait_until(
        'testkit announcing itself',
        10_000,
        sub {
            my $text = slurp($out);
            ($line) = ( defined $text ? $text : '' ) =~ /\A([^\n]*)\n/;
            return defined $line;
        }
    );
    my $announced = $JSON->decode($line);

    set_env( 'HOME',               $home );
    set_env( 'VOXGIG_STATION_URL', '' );
    return Wire->new( $announced->{url}, token_in( $announced->{tokenFile} ) );
}

sub daemon_station {
    my ( $proxy, $config ) = @_;
    my $st = Voxgig::Station->new( { proxy => $proxy, config => $config } );
    push @StationAttachKit::STATIONS, $st;
    cleanup( sub { $st->close } );
    wait_until( 'attached', 5000, sub { 'attached' eq $st->status->{mode} } );
    return $st;
}

sub bound_to_daemon {
    my ($st) = @_;
    return StationAttachKit::Harness->new( $st, 'acme',
        sub { flunk( 'nothing may go direct: ' . $_[1] ) } );
}

sub session_ids {
    my ($wire) = @_;
    return [ map { $_->{session} } @{ $wire->call( 'GET', '/v1/status' )->{sessions} || [] } ];
}

# The API echoes the credential back: design 15's capture case.
attach_case 'forwards, captures without the credential, and ends the session' => sub {
    my ( $url, $api, $wire ) = with_daemon(
        { acme => { capture => 'full' } },
        sub {
            my ($req) = @_;
            return ( [ [ 'Content-Type', 'text/plain' ], [ 'X-Rep', 'a' ], [ 'X-Rep', 'b' ] ],
                'you sent ' . header_of( $req, 'authorization' ) );
        }
    );
    my $st = daemon_station( $url, undef );
    my $h  = bound_to_daemon($st);

    my $opctx = $h->op;
    $h->start($opctx);
    my $res = must( $h, $api->url . '/echo', undef, $opctx );
    is( $res->{status},          200,   'the status' );
    is( $res->{headers}{'x-rep'}, 'a, b', 'repeated headers joined' );
    is( body_text($res), 'you sent Bearer ' . DAEMON_VALUE, 'the API got the real value' );

    my $captures = $wire->call( 'GET', '/v1/traffic?plugin=acme' )->{captures};
    is( scalar @$captures, 1, 'one capture' );
    my $capture = $captures->[0];
    my $corr    = http_events($st)->[0]{corr};
    ok( defined $corr, 'the http event has a corr' );
    is( $capture->{corr},   $corr,  'the capture has the same corr' );
    is( $capture->{status}, 200,    "the capture's status" );
    is( $capture->{depth},  'full', 'Station-Redact let the daemon keep the bodies' );
    holds_none( 'the capture', $capture );

    like( dumped( $wire->call( 'GET', '/v1/status' ) ), qr/acme/, "the session is live in the daemon's status" );
    $st->close;
    unlike( dumped( $wire->call( 'GET', '/v1/status' )->{sessions} ), qr/acme/, 'close ended the session' );
};

attach_case 'fails the read of a body the API cuts short, and stays attached' => sub {
    my ( $url, $api, $wire ) = with_daemon(
        { acme => {} },
        sub {
            my ($req) = @_;
            return ( [], '{"partial":"seven', 100 ) if '/short' eq $req->{target};
            return ( [ [ 'Content-Encoding', 'gzip' ] ], 'this is not gzip' ) if '/gzip' eq $req->{target};
            return ( [], 'whole' );
        }
    );
    my $st = daemon_station( $url, undef );
    my $h  = bound_to_daemon($st);
    for my $path ( '/short', '/gzip' ) {
        my ( $res, $err ) = $h->request( $api->url . $path );
        ok( defined $err, 'the read of ' . $path . ' through the proxy fails too' )
          or diag( 'got ' . $res->{status} . ' with ' . ( $res->{body} // '' ) );
    }
    is( $st->status->{mode}, 'attached', 'a body that failed is not a lost proxy' );
    is( body_text( must( $h, $api->url . '/whole' ) ), 'whole', 'the next call reads whole' );
    my @reasons = map { $_->{reason} // '' } @{ $wire->call( 'GET', '/v1/traffic?plugin=acme' )->{captures} };
    is( scalar( grep { /upstream body failed/ } @reasons ), 2, 'the daemon recorded both failures' )
      or diag( dumped( \@reasons ) );
};

attach_case 'places a credential in the query and carries bytes, capturing neither' => sub {
    my ( $url, $api, $wire ) = with_daemon(
        { acme => { capture => 'full' } },
        sub {
            my ($req) = @_;
            return ( [ [ 'Content-Type', 'text/plain' ] ], 'you sent ' . $req->{target} );
        }
    );
    my $st = daemon_station( $url, undef );
    my $h  = bound_to_daemon($st);

    my $target = $api->url . '/up?key=' . uri_component( $h->options->{apikey} );
    my $sent   = "\x00\xff\xfe\x01";
    my $res    = must( $h, $target,
        { method => 'PUT', body => $sent, headers => { 'content-type' => 'application/octet-stream' } } );
    is( $res->{status}, 200, 'the status' );
    is( body_text($res), 'you sent /up?key=' . DAEMON_VALUE, 'the API got the value in its query' );
    is_deeply( [ map { $_->body } $api->all ], [$sent], 'and the bytes as the SDK sent them' );

    my $capture = $wire->call( 'GET', '/v1/traffic?plugin=acme' )->{captures}[0];
    is( $capture->{reqUrl}, $target, 'the capture keeps the placeholder' );
    ok( JSON::PP::is_bool( $capture->{reqBinary} ) && $capture->{reqBinary}, 'reqBinary' );
    is( $capture->{reqBodyBytes}, 4, 'reqBodyBytes' );
    ok( JSON::PP::is_bool( $capture->{replayable} ) && !$capture->{replayable}, 'not replayable' );
    ok( !exists $capture->{reqBody}, 'bytes are recorded by their size alone' );
    is( $capture->{resBody}, 'you sent /up?key=[redacted]', 'the answer redacted' );
    holds_none( 'the capture', $capture );
};

attach_case 'renews a grant the testkit clock expires, and sends once more' => sub {
    my @exchanges = map {
        {
            name    => $_,
            request => {
                method  => 'GET',
                url     => 'https://api.acme.test/item',
                headers => { authorization => 'Bearer ' . DAEMON_VALUE },
            },
            response => { headers => { 'content-type' => 'text/plain' }, body => $_ },
        }
    } qw(first second);
    my $wire = with_testkit(
        {
            station  => 1,
            profiles => {
                default => {
                    secrets =>
                      { providers => [ { kind => 'memory', values => { ACME_APIKEY => DAEMON_VALUE } } ] },
                    sdk => {
                        acme => {
                            resolve => 'proxy',
                            capture => 'full',
                            policy  => { hosts => ['api.acme.test'] },
                        },
                    },
                },
            },
        },
        { transcript => 1, exchanges => \@exchanges }
    );

    $wire->call( 'POST', '/v1/approve/acme' );
    my $st = daemon_station( $wire->url,
        { station => 1, profiles => { default => { sdk => { acme => { resolve => 'proxy' } } } } } );
    my $h = bound_to_daemon($st);
    unlike( $h->options->{apikey}, qr/\Q${\ DAEMON_VALUE}\E/, 'the application never holds the value' );

    is( body_text( must( $h, 'https://api.acme.test/item' ) ), 'first', 'the first answer' );
    my %before = map { $_ => 1 } @{ session_ids($wire) };

    my $clock = $wire->call( 'POST', '/v1/testkit/clock', { advance => '16m' } )->{clock};
    is( $clock, '2026-01-01T00:16:00Z', 'the clock moved' );
    is( body_text( must( $h, 'https://api.acme.test/item' ) ),
        'second', 'the daemon refused the expired grant, and the library renewed it and sent once more' );

    ok( ( grep { !$before{$_} } @{ session_ids($wire) } ), 'renewal registered a new session' );
    my $kit = $wire->call( 'GET', '/v1/testkit' );
    is_deeply( [ map { $_->{used} ? 1 : 0 } @{ $kit->{exchanges} } ], [ 1, 1 ], 'both exchanges used' );
    is( $kit->{unmatched}, 0, 'every request the daemon sent was one the transcript expected' );
    my $traffic = $wire->call( 'GET', '/v1/traffic?plugin=acme' );
    is( scalar @{ $traffic->{captures} }, 2, 'two captures' );
    holds_none( 'the traffic', $traffic );
};

attach_case 'an approval and a revocation reach a running station through its policy poll' => sub {
    my $wire = with_testkit(
        {
            station  => 1,
            profiles => {
                default => {
                    secrets =>
                      { providers => [ { kind => 'memory', values => { ACME_APIKEY => DAEMON_VALUE } } ] },
                    sdk => {
                        acme => {
                            resolve => 'proxy',
                            capture => 'full',
                            policy  => { hosts => ['api.acme.test'] },
                        },
                    },
                },
            },
        },
        {
            transcript => 1,
            exchanges  => [
                {
                    name    => 'item',
                    request => {
                        method  => 'GET',
                        url     => 'https://api.acme.test/item',
                        headers => { authorization => 'Bearer ' . DAEMON_VALUE },
                    },
                    response => { headers => { 'content-type' => 'text/plain' }, body => 'item' },
                }
            ],
        }
    );
    my $st = daemon_station( $wire->url,
        { station => 1, profiles => { default => { sdk => { acme => { resolve => 'proxy' } } } } } );
    my $h     = bound_to_daemon($st);
    my $state = sub { join ',', map { $_->{state} } @{ $st->status->{proxy}{sessions} } };
    wait_until( 'pending', 5000, sub { 'pending' eq $state->() } );
    my %pending = map { $_ => 1 } @{ session_ids($wire) };

    $wire->call( 'POST', '/v1/approve/acme' );
    wait_until( 'approved', 5000, sub { 'approved' eq $state->() } );
    wait_until( 'the session the pending policy bound is ended',
        5000, sub { 1 == @{ session_ids($wire) } } );
    my $approved = session_ids($wire);
    ok( !$pending{ $approved->[0] }, 'the approval registered the instance again, before any call' );

    is( body_text( must( $h, 'https://api.acme.test/item' ) ), 'item', 'the call answers' );
    is_deeply( session_ids($wire), $approved, 'the call went with the grant that registration brought' );

    $wire->call( 'DELETE', '/v1/grants/acme' );
    wait_until(
        'registered again',
        5000,
        sub {
            my $now = session_ids($wire);
            1 == @$now && $approved->[0] ne $now->[0];
        }
    );
    is( $state->(), 'approved', 'a revocation ends the grant, and the instance registers again under its approval' );
};

done_testing;
