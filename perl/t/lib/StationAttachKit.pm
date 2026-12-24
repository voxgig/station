package StationAttachKit;

# station-attach.md 8: a fake proxy that speaks the wire and records what it
# is sent, and an SDK in miniature bound to the station by the carried
# adapter. ruby/test/attachkit.rb is the kit this one ports. The fake answers
# from processes of its own, since the library runs in this one's only thread.

use strict;
use warnings;

use Digest::SHA ();
use Exporter 'import';
use File::Path ();
use File::Spec ();
use File::Temp ();
use IO::Select ();
use IO::Socket::IP ();
use JSON::PP ();
use POSIX ();
use Scalar::Util qw(blessed);
use Test::More ();
use Time::HiRes ();

use Voxgig::Station;
use Voxgig::Station::Adapter ();
use Voxgig::Station::Secrets ();

use constant {
    ATTACH_TOKEN => 'token-attach-5f1e2d3c4b5a6978',
    ATTACH_VALUE => 'sk_live_attach_1',
};

our @EXPORT = qw(
  ATTACH_TOKEN ATTACH_VALUE via_proxy carries_binding always wire_failure
  write_token uri_component sdk_config
  bound_acme bound_named body_text warns warns_with http_events env_of events_hold
  attach_case cleanup set_env with_token start_fake attach_station
  wait_until attached solo a_session must station_error flunk mono
);

our ( @CLEANUPS, @STATIONS );

my $DUMP = JSON::PP->new->canonical->allow_nonref->allow_blessed->convert_blessed->allow_unknown;

sub via_proxy { return { acme => { resolve => 'proxy' } } }

sub carries_binding {
    return { state => 'approved', resolve => 'library', ttlSeconds => 300, carries => [ 'body', 'url' ] };
}

sub always {
    my ($binding) = @_;
    return sub { return $binding };
}

sub wire_failure {
    my ( $code, $message ) = @_;
    return { error => { code => $code, message => $message } };
}

sub write_token {
    my ( $home, $token ) = @_;
    my $folder = File::Spec->catdir( $home, '.voxgig', 'station' );
    File::Path::make_path( $folder, { mode => 0700 } );
    open( my $fh, '>', File::Spec->catfile( $folder, 'token' ) ) or die "token: $!\n";
    print {$fh} ( defined $token ? $token : ATTACH_TOKEN ) . "\n";
    close $fh;
    return;
}

# encodeURIComponent, over the UTF-8 of the text.
sub uri_component {
    my ($text) = @_;
    my $bytes = "$text";
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    $bytes =~ s/([^A-Za-z0-9\-_.!~*'()])/sprintf( '%%%02X', ord $1 )/ge;
    return $bytes;
}

sub mono { return 1000 * Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) }

# --- the library side ---

sub sdk_config {
    my ($slug) = @_;
    return {
        main    => { name => ucfirst $slug, slug => $slug, version => '0.0.1', target => 'perl' },
        feature => {},
        options => { base => 'http://api.test', auth => { prefix => 'Bearer' }, entity => {} },
        entity  => {},
    };
}

# acme bound to the station; what goes around the proxy answers "direct".
sub bound_acme {
    my ($st) = @_;
    return bound_named( $st, 'acme' );
}

sub bound_named {
    my ( $st, $slug, $config ) = @_;
    my @direct;
    my $base = sub {
        my ( $fctx, $fullurl, $fetchdef ) = @_;
        push @direct, { url => $fullurl, def => $fetchdef };
        return (
            { status => 200, statusText => 'OK', headers => {}, json => sub { undef }, body => 'direct' },
            undef );
    };
    return ( StationAttachKit::Harness->new( $st, $slug, $base, $config ), \@direct );
}

sub body_text {
    my ($res) = @_;
    return $res->{body};
}

sub warns {
    my ($st) = @_;
    return [
        map { $_->{meta}{warn} } grep {
                 'station' eq ( $_->{kind} // '' )
              && ref( $_->{meta} ) eq 'HASH'
              && defined $_->{meta}{warn}
              && !ref $_->{meta}{warn}
        } @{ $st->events }
    ];
}

sub warns_with {
    my ( $st, $part ) = @_;
    return scalar grep { index( $_, $part ) >= 0 } @{ warns($st) };
}

sub http_events {
    my ($st) = @_;
    return [ grep { 'http' eq ( $_->{kind} // '' ) } @{ $st->events } ];
}

sub env_of {
    my ($call) = @_;
    return JSON::PP->new->utf8->decode( $call->body );
}

sub events_hold {
    my ( $st, $text ) = @_;
    return index( $DUMP->encode( $st->events ), $text ) >= 0 ? 1 : 0;
}

# --- a case: a scope that undoes what it set up, in reverse ---

sub attach_case {
    my ( $name, $code ) = @_;
    return Test::More::subtest(
        $name => sub {
            local @CLEANUPS = ();
            local @STATIONS = ();
            my $ok  = eval { $code->(); 1 };
            my $err = $@;
            for my $undo ( reverse @CLEANUPS ) {
                eval { $undo->(); 1 } or Test::More::diag( 'cleanup: ' . $@ );
            }
            Test::More::fail( 'died: ' . $err ) unless $ok;
        }
    );
}

sub cleanup {
    my ($undo) = @_;
    push @CLEANUPS, $undo;
    return;
}

sub flunk {
    my ($what) = @_;
    die $what . "\n";
}

sub set_env {
    my ( $name, $value ) = @_;
    my $had   = exists $ENV{$name};
    my $prior = $ENV{$name};
    cleanup( sub { $had ? ( $ENV{$name} = $prior ) : delete $ENV{$name} } );
    defined $value ? ( $ENV{$name} = $value ) : delete $ENV{$name};
    return;
}

# A home of the case's own, holding the token when one is given, so no
# proxy on this machine takes part.
sub with_token {
    my ($token) = @_;
    my $home = File::Temp::tempdir( 'station-attach-XXXXXX', TMPDIR => 1 );
    cleanup( sub { File::Path::remove_tree($home) } );
    write_token( $home, $token ) if '' ne $token;
    set_env( 'HOME', $home );
    set_env( 'VOXGIG_STATION_URL', '' );
    return $home;
}

sub start_fake {
    my (%opt) = @_;
    my $fake = StationAttachKit::Fake->new(%opt);
    cleanup( sub { $fake->stop } );
    return $fake;
}

sub attach_station {
    my (%a) = @_;
    my $profile = {
        secrets => {
            providers => [
                {
                    kind   => 'memory',
                    values => { ACME_APIKEY => defined $a{value} ? $a{value} : ATTACH_VALUE },
                },
            ],
        },
    };
    $profile->{sdk} = $a{sdk} if defined $a{sdk};
    my $opts = { config => { station => 1, profiles => { default => $profile } } };
    $opts->{proxy}  = $a{proxy}  if defined $a{proxy};
    $opts->{folder} = $a{folder} if defined $a{folder};
    my $st = Voxgig::Station->new($opts);
    push @STATIONS, $st;
    cleanup( sub { $st->close } );
    return $st;
}

# The link moves only when the application calls into the station, so a
# wait calls in, as an application would.
sub wait_until {
    my ( $what, $ms, $cond ) = @_;
    my $stop = mono() + $ms;
    while (1) {
        $_->status for @STATIONS;
        return 1 if $cond->();
        flunk( $what . ': not met in ' . $ms . 'ms' ) if mono() > $stop;
        Time::HiRes::sleep(0.01);
    }
}

sub attached {
    my ($st) = @_;
    return wait_until( 'attached', 3000, sub { 'attached' eq $st->status->{mode} } );
}

sub solo {
    my ( $st, $ms ) = @_;
    return wait_until( 'solo', $ms || 3000, sub { 'solo' eq $st->status->{proxy}{state} } );
}

sub a_session {
    my ( $st, $what ) = @_;
    return wait_until( $what || 'a session', 3000,
        sub { scalar @{ $st->status->{proxy}{sessions} } } );
}

sub must {
    my ( $h, $fullurl, $extra, $opctx ) = @_;
    my ( $res, $err ) = $h->request( $fullurl, $extra, $opctx );
    flunk( 'send ' . $fullurl . ': ' . _shown($err) ) if defined $err;
    return $res;
}

sub station_error {
    my ( $h, $fullurl, $extra ) = @_;
    my ( undef, $err ) = $h->request( $fullurl, $extra );
    flunk( 'send ' . $fullurl . ': expected a station error, got ' . _shown($err) )
      unless blessed($err) && $err->isa('Voxgig::Station::StationError');
    return $err;
}

sub _shown {
    my ($v) = @_;
    return defined $v ? "$v" : 'undef';
}

# One SDK bound to the station as the carried adapter binds it, sending as
# the SDK's pipeline does: the placeholder in its auth header, as station's
# construction plants it.
package StationAttachKit::Harness;

sub new {
    my ( $class, $st, $slug, $fetcher, $config ) = @_;
    my $client  = { mode => 'live', features => [] };
    my $utility = { fetcher => $fetcher };
    my $options = { apikey => Voxgig::Station::Secrets::placeholder_for($slug) };
    $client->{options} = $options;
    my $self = bless {
        client  => $client,
        utility => $utility,
        options => $options,
        config  => $config // StationAttachKit::sdk_config($slug),
        adapter => Voxgig::Station::Adapter::adapter_feature( $st, {} ),
    }, $class;
    push @{ $client->{features} }, $self->{adapter};
    $self->{adapter}->init( $self->op, { active => 1 } );
    return $self;
}

sub options { return $_[0]{options} }
sub utility { return $_[0]{utility} }

# An operation's context, as the pipeline hands it to a hook and to the
# transport.
sub op {
    my ( $self, $point ) = @_;
    return {
        client  => $self->{client},
        utility => $self->{utility},
        options => $self->{options},
        config  => $self->{config},
        point   => $point,
    };
}

sub start {
    my ( $self, $opctx ) = @_;
    $self->{adapter}->PrePoint($opctx);
    return;
}

sub done {
    my ( $self, $opctx, $entity, $name ) = @_;
    $opctx->{op}     = { entity => $entity, name => $name };
    $opctx->{result} = { ok     => 1 };
    $self->{adapter}->PreDone($opctx);
    return;
}

sub fetch {
    my ( $self, $fullurl, $fetchdef, $opctx ) = @_;
    return $self->{utility}{fetcher}->( $opctx || $self->op, $fullurl, $fetchdef );
}

sub request {
    my ( $self, $fullurl, $extra, $opctx ) = @_;
    my $headers  = { authorization => 'Bearer ' . $self->{options}{apikey} };
    my $fetchdef = { method => 'GET' };
    for my $key ( sort keys %{ $extra || {} } ) {
        if ( 'headers' eq $key ) {
            $headers = { %$headers, %{ $extra->{headers} } };
        }
        else {
            $fetchdef->{$key} = $extra->{$key};
        }
    }
    $fetchdef->{headers} = $headers;
    return $self->fetch( $fullurl, $fetchdef, $opctx );
}

# One request as the fake read it.
package StationAttachKit::Seen;

sub new {
    my ( $class, $rec ) = @_;
    return bless $rec, $class;
}

sub method { return $_[0]{method} }
sub path   { return $_[0]{path} }
sub query  { return $_[0]{query} }
sub body   { return $_[0]{body} }

sub all_of {
    my ( $self, $name ) = @_;
    return map { $_->[1] } grep { lc( $_->[0] ) eq lc $name } @{ $self->{pairs} };
}

sub get {
    my ( $self, $name ) = @_;
    my ($first) = $self->all_of($name);
    return $first;
}

# proof is good (the default), none, wrong or latin1; stall names paths whose
# body never ends, trickle those sent a byte at a time. binding($n) answers the
# nth registration, events($n) the nth batch with its status, and forward($env,
# $req, $n) the nth forward with [status, pairs, body]. delay($path, $body, $n)
# gives the milliseconds to wait before answering the nth request on a path.
# policy($instance, $version, $n, $fake) answers the nth long-poll with a
# version, a status, a cut, or undef, which holds it until the client hangs
# up; a test lets one go on with signal($name), which it awaits. member is
# the JSON text of a member each answer gains.
# Each connection is served by a process of its own, which records the request
# before it answers.
package StationAttachKit::Fake;

use Fcntl qw(:flock O_CREAT O_RDWR);

my %PHRASE = (
    200 => 'OK',          201 => 'Created',   204 => 'No Content', 400 => 'Bad Request',
    401 => 'Unauthorized', 403 => 'Forbidden', 404 => 'Not Found', 502 => 'Bad Gateway',
);

my $RECORD = JSON::PP->new->ascii->canonical;
my $READ   = JSON::PP->new;

sub new {
    my ( $class, %opt ) = @_;
    my $server = IO::Socket::IP->new(
        LocalHost => '127.0.0.1',
        LocalPort => $opt{port} || 0,
        Listen    => 64,
        ReuseAddr => 1,
    ) or die 'fake proxy: ' . $! . "\n";
    my $self = bless {
        %opt,
        proof   => $opt{proof}   || 'good',
        stall   => $opt{stall}   || [],
        trickle => $opt{trickle} || [],
        dir     => File::Temp::tempdir( 'station-fake-XXXXXX', TMPDIR => 1, CLEANUP => 1 ),
        port    => $server->sockport,
        owner   => $$,
    }, $class;
    $self->{url} = 'http://127.0.0.1:' . $self->{port};

    my $pid = fork;
    die 'fake proxy: fork: ' . $! . "\n" unless defined $pid;
    $self->_serve_all($server) unless $pid;
    close $server;
    POSIX::setpgid( $pid, $pid );
    $self->{pid} = $pid;
    return $self;
}

sub url  { return $_[0]{url} }
sub port { return $_[0]{port} }

sub stop {
    my ($self) = @_;
    my $pid = delete $self->{pid};
    return unless $pid && $$ == $self->{owner};
    kill 'KILL', -$pid;
    kill 'KILL', $pid;
    waitpid( $pid, 0 );
    return;
}

sub DESTROY {
    my ($self) = @_;
    $self->stop;
    return;
}

sub all {
    my ($self) = @_;
    my @out;
    open( my $fh, '<', File::Spec->catfile( $self->{dir}, 'seen' ) ) or return ();
    flock( $fh, LOCK_SH );
    while ( my $line = <$fh> ) {
        my $rec = eval { $READ->decode($line) } or next;
        utf8::downgrade( $rec->{body} );
        for my $pair ( @{ $rec->{pairs} } ) {
            utf8::downgrade($_) for @$pair;
        }
        push @out, StationAttachKit::Seen->new($rec);
    }
    close $fh;
    return @out;
}

sub calls {
    my ( $self, $path ) = @_;
    return grep { $path eq $_->path } $self->all;
}

# The paths of the http events posted to /v1/events, in order.
sub posted_paths {
    my ($self) = @_;
    my @lines = map { grep { '' ne $_ } split /\n/, $_->body } $self->calls('/v1/events');
    return [
        map { $_->{http}{path} }
        grep { ref($_) eq 'HASH' && 'http' eq ( $_->{kind} // '' ) }
        map { my $line = $_; eval { $READ->decode($line) } } @lines
    ];
}

sub signal {
    my ( $self, $name ) = @_;
    $self->_append( 'signal-' . $name, '' );
    return;
}

sub awaits {
    my ( $self, $name, $ms ) = @_;
    my $stop = StationAttachKit::mono() + $ms;
    while ( !-e File::Spec->catfile( $self->{dir}, 'signal-' . $name ) ) {
        return 0 if StationAttachKit::mono() > $stop;
        Time::HiRes::sleep(0.01);
    }
    return 1;
}

sub cuts {
    my ($self) = @_;
    open( my $fh, '<', File::Spec->catfile( $self->{dir}, 'cut' ) ) or return ();
    flock( $fh, LOCK_SH );
    my @lines = <$fh>;
    close $fh;
    chomp @lines;
    return @lines;
}

sub was_cut {
    my ( $self, $path ) = @_;
    open( my $fh, '<', File::Spec->catfile( $self->{dir}, 'cut' ) ) or return 0;
    flock( $fh, LOCK_SH );
    my @lines = <$fh>;
    close $fh;
    chomp @lines;
    return scalar grep { $path eq $_ } @lines;
}

# Never returns: the process ends without running anything the test set up.
sub _serve_all {
    my ( $self, $server ) = @_;
    eval {
        POSIX::setpgid( 0, 0 );

        # A socket the test holds open must close when the test closes it.
        my $keep = fileno($server);
        for my $fd ( 3 .. 1023 ) {
            POSIX::close($fd) unless $fd == $keep;
        }
        $SIG{CHLD} = 'IGNORE';
        $SIG{PIPE} = 'IGNORE';
        while (1) {
            my $conn = $server->accept;
            if ( !$conn ) {
                next if $!{EINTR};
                last;
            }
            my $pid = fork;
            if ( defined $pid && !$pid ) {
                close $server;
                eval { $self->_serve($conn); 1 };
                POSIX::_exit(0);
            }
            close $conn;
        }
        1;
    };
    POSIX::_exit(0);
}

sub _serve {
    my ( $self, $conn ) = @_;
    my $req = _read_request($conn) or return;
    my ( $path, $query ) = split /\?/, $req->{target}, 2;
    $self->_record( $req, $path );
    if ( $self->{delay} ) {
        ( my $key = $path ) =~ s/\W/_/g;
        my $ms = $self->{delay}->( $path, $req->{body}, $self->_count( 'path' . $key ) );
        Time::HiRes::sleep( $ms / 1000 ) if $ms;
    }

    # Not a proxy but the API behind one: `api` gives [pairs] and text, and
    # a length to declare in place of the text's, which closes short of it.
    return $self->_respond( $conn, $path, 200, $self->{api}->($req) ) if $self->{api};

    # Or a server written by hand: `raw` is the bytes, and how long to hold on after.
    if ( $self->{raw} ) {
        my ( $bytes, $hold ) = @{ $self->{raw} };
        _write( $conn, $bytes );
        Time::HiRes::sleep( $hold / 1000 ) if $hold;
        return;
    }

    if ( '/v1/health' eq $path ) {
        my ($nonce) = ( defined $query ? $query : '' ) =~ /(?:\A|&)nonce=([^&]*)/;
        $nonce = '' unless defined $nonce;
        my $proof = $self->{proof};
        my @extra =
            'none' eq $proof   ? ()
          : 'latin1' eq $proof ? ( [ 'Station-Proof', "\xc3\xa9" x 64 ] )
          : 'wrong' eq $proof  ? ( [ 'Station-Proof', Digest::SHA::hmac_sha256_hex( $nonce, 'not-the-token' ) ] )
          :                      ( [ 'Station-Proof', Digest::SHA::hmac_sha256_hex( $nonce, StationAttachKit::ATTACH_TOKEN ) ] );
        return $self->_answer( $conn, $path, 200, { ok => JSON::PP::true, protocol => 1 }, \@extra );
    }

    my $auth  = _header( $req->{pairs}, 'authorization' );
    my $proto = _header( $req->{pairs}, 'station-protocol' );
    return $self->_answer( $conn, $path, 401, StationAttachKit::wire_failure( 'station_token_allow', 'no' ) )
      unless defined $auth
      && 'Bearer ' . StationAttachKit::ATTACH_TOKEN eq $auth
      && defined $proto
      && '1' eq $proto;

    if ( '/v1/register' eq $path ) {
        my $n = $self->_count('register');
        my $binding =
          $self->{binding}
          ? $self->{binding}->($n)
          : { state => 'approved', resolve => 'library', ttlSeconds => 300 };
        return $self->_answer( $conn, $path, 200, { session => 's' . $n, binding => $binding } );
    }
    if ( '/v1/events' eq $path ) {
        my $status = $self->{events} ? $self->{events}->( $self->_count('events') ) : 200;
        return $self->_answer( $conn, $path, 404, StationAttachKit::wire_failure( 'station_no_session', 'gone' ) )
          if 404 == $status;
        my $lines = grep { '' ne $_ } split /\n/, $req->{body};
        return $self->_answer( $conn, $path, 200, { accepted => $lines } );
    }
    if ( '/v1/session' eq $path ) {
        return $self->_answer( $conn, $path, 200, { ok => JSON::PP::true, removed => JSON::PP::true } );
    }
    return $self->_policy( $conn, $path, $1, $query ) if $path =~ m{\A/v1/policy/(.*)\z};
    if ( '/v1/forward' eq $path ) {
        my $n   = $self->_count('forward');
        my $env = eval { JSON::PP->new->utf8->decode( $req->{body} ) };
        $env = {} unless ref($env) eq 'HASH';
        my @answer = (
            200,
            [
                [ 'Station-Status',          '201' ],
                [ 'Station-Up-Content-Type', 'application/json' ],
                [ 'Station-Up-X-Rep',        'a' ],
                [ 'Station-Up-X-Rep',        'b' ],
            ],
            JSON::PP->new->utf8->canonical->encode( { echo => $env->{url} } ),
        );
        @answer = @{ $self->{forward}->( $env, $req, $n ) } if $self->{forward};
        return $self->_respond( $conn, $path, @answer );
    }
    return $self->_answer( $conn, $path, 404, StationAttachKit::wire_failure( 'station_no_route', $path ) );
}

sub _policy {
    my ( $self, $conn, $path, $segment, $query ) = @_;
    ( my $instance = $segment ) =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
    utf8::decode($instance);
    my ($version) = ( defined $query ? $query : '' ) =~ /(?:\A|&)version=(\d+)/;
    $version += 0 if defined $version;
    my $n   = $self->_count('policy');
    my $got = $self->{policy} ? $self->{policy}->( $instance, $version, $n, $self ) : undef;
    if ( !$got ) {
        _gone($conn);
        return $self->_append( 'cut', $path );
    }
    return CORE::close($conn) if $got->{cut};
    return $self->_answer( $conn, $path, $got->{status},
        StationAttachKit::wire_failure( 'station_no_route', 'no' ) )
      if $got->{status};
    return $self->_answer( $conn, $path, 200,
        { ref => $instance, version => $got->{version}, state => 'approved' } );
}

sub _record {
    my ( $self, $req, $path ) = @_;
    my ( undef, $query ) = split /\?/, $req->{target}, 2;
    $self->_append( 'seen',
        $RECORD->encode(
            {
                method => $req->{method},
                path   => $path,
                query  => $query,
                pairs  => $req->{pairs},
                body   => $req->{body}
            }
        ) );
    return;
}

sub _answer {
    my ( $self, $conn, $path, $status, $value, $extra ) = @_;
    my $text = JSON::PP->new->utf8->canonical->encode($value);
    $text =~ s/\}\z/,$self->{member}}/ if $self->{member};
    return $self->_respond( $conn, $path, $status,
        [ [ 'Content-Type', 'application/json' ], @{ $extra || [] } ], $text );
}

sub _respond {
    my ( $self, $conn, $path, $status, $pairs, $body, $declared ) = @_;
    my $data = defined $body ? "$body" : '';
    utf8::encode($data) if utf8::is_utf8($data);
    my @head = ( 'HTTP/1.1 ' . $status . ' ' . ( $PHRASE{$status} || 'Status' ) );
    push @head, $_->[0] . ': ' . $_->[1] for @$pairs;
    push @head, 'Content-Length: ' . ( $declared // length($data) ), 'Connection: close';
    my $out = join( "\r\n", @head ) . "\r\n\r\n";

    if ( grep { $path eq $_ } @{ $self->{stall} } ) {
        _write( $conn, $out . substr( $data, 0, 4 ) );
        _gone($conn);
        return $self->_append( 'cut', $path );
    }
    if ( grep { $path eq $_ } @{ $self->{trickle} } ) {
        _write( $conn, $out );
        $self->_append( 'cut', $path ) unless _dribbled( $conn, $data );
        return;
    }
    _write( $conn, $out . $data );
    return;
}

sub _read_request {
    my ($conn) = @_;
    my $buf = '';
    while ( index( $buf, "\r\n\r\n" ) < 0 ) {
        return undef unless sysread( $conn, $buf, 16_384, length $buf );
    }
    my $at    = index( $buf, "\r\n\r\n" );
    my @lines = split /\r\n/, substr( $buf, 0, $at );
    my $rest  = substr( $buf, $at + 4 );
    my ( $method, $target ) = split / /, shift(@lines);
    my @pairs = map {
        my ( $name, $value ) = split /:/, $_, 2;
        $value = '' unless defined $value;
        $value =~ s/\A\s+|\s+\z//g;
        [ $name, $value ]
    } @lines;
    my $length = _header( \@pairs, 'content-length' );
    $length = 0 unless defined $length;
    while ( length($rest) < $length ) {
        return undef unless sysread( $conn, $rest, 16_384, length $rest );
    }
    return { method => $method, target => $target, pairs => \@pairs, body => substr( $rest, 0, $length ) };
}

sub _header {
    my ( $pairs, $name ) = @_;
    for my $pair (@$pairs) {
        return $pair->[1] if lc( $pair->[0] ) eq $name;
    }
    return undef;
}

sub _write {
    my ( $conn, $data ) = @_;
    while ( length $data ) {
        my $n = syswrite( $conn, $data );
        return 0 unless $n;
        substr( $data, 0, $n, '' );
    }
    return 1;
}

# The client hangs up, or the fake is stopped.
sub _gone {
    my ($conn) = @_;
    1 while sysread( $conn, my $ignored, 4096 );
    return;
}

# Whether every byte went before the client hung up.
sub _dribbled {
    my ( $conn, $data ) = @_;
    for my $byte ( split //, $data ) {
        return 0 unless _write( $conn, $byte );
        next unless IO::Select->new($conn)->can_read(0.3);
        my $n = sysread( $conn, my $got, 4096 );
        return 0 unless $n;
    }
    return 1;
}

sub _append {
    my ( $self, $file, $line ) = @_;
    open( my $fh, '>>', File::Spec->catfile( $self->{dir}, $file ) ) or return;
    flock( $fh, LOCK_EX );
    syswrite( $fh, $line . "\n" );
    close $fh;
    return;
}

sub _count {
    my ( $self, $name ) = @_;
    sysopen( my $fh, File::Spec->catfile( $self->{dir}, 'count-' . $name ), O_RDWR | O_CREAT )
      or die "count: $!\n";
    flock( $fh, LOCK_EX );
    my $n = <$fh>;
    $n = ( defined $n ? $n : 0 ) + 1;
    seek( $fh, 0, 0 );
    truncate( $fh, 0 );
    print {$fh} $n;
    close $fh;
    return $n;
}

1;
