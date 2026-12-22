package Voxgig::Station::ProxyLink;

# The link to the local proxy, a port of ProxyLink in typescript/src/attach.ts.
# Perl runs one thread (station.md 6), so every exchange is a non-blocking
# socket moved on by the calls into this link: a probe, a registration or a
# batch of events advances whenever the application next reaches it, and a
# wait pumps until its answer or its bound.

use strict;
use warnings;

use Encode ();
use Errno ();
use IO::Select ();
use IO::Socket::IP ();
use JSON::PP ();
use Scalar::Util ();
use Socket ();
use Time::HiRes ();

use Voxgig::Station::Attach qw(
  ATTACH_WAIT BACKOFF_MIN CALL_TIMEOUT CLOSE_WAIT FLUSH_DELAY FORWARD_TIMEOUT
  POLL_TIMEOUT PROBE_TIMEOUT QUEUE_MAX
);
use Voxgig::Station::Descriptor ();
use Voxgig::Station::Struct ();

# Refused before a byte left the process, so a direct send cannot repeat it.
my %UNDELIVERED = map { $_ => 1 } qw(ECONNREFUSED EHOSTUNREACH ENETUNREACH EADDRNOTAVAIL);

my %PHRASES = (
    100 => 'Continue',             101 => 'Switching Protocols',
    200 => 'OK',                   201 => 'Created',
    202 => 'Accepted',             203 => 'Non-Authoritative Information',
    204 => 'No Content',           205 => 'Reset Content',
    206 => 'Partial Content',      300 => 'Multiple Choices',
    301 => 'Moved Permanently',    302 => 'Found',
    303 => 'See Other',            304 => 'Not Modified',
    305 => 'Use Proxy',            307 => 'Temporary Redirect',
    308 => 'Permanent Redirect',   400 => 'Bad Request',
    401 => 'Unauthorized',         402 => 'Payment Required',
    403 => 'Forbidden',            404 => 'Not Found',
    405 => 'Method Not Allowed',   406 => 'Not Acceptable',
    407 => 'Proxy Authentication Required', 408 => 'Request Timeout',
    409 => 'Conflict',             410 => 'Gone',
    411 => 'Length Required',      412 => 'Precondition Failed',
    413 => 'Content Too Large',    414 => 'URI Too Long',
    415 => 'Unsupported Media Type', 416 => 'Range Not Satisfiable',
    417 => 'Expectation Failed',   421 => 'Misdirected Request',
    422 => 'Unprocessable Content', 426 => 'Upgrade Required',
    428 => 'Precondition Required', 429 => 'Too Many Requests',
    431 => 'Request Header Fields Too Large', 451 => 'Unavailable For Legal Reasons',
    500 => 'Internal Server Error', 501 => 'Not Implemented',
    502 => 'Bad Gateway',          503 => 'Service Unavailable',
    504 => 'Gateway Timeout',      505 => 'HTTP Version Not Supported',
    511 => 'Network Authentication Required',
);

my $MONOTONIC = eval { Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ); 1 };

sub new {
    my ( $class, $proxy, $warn, $app ) = @_;
    my $self = bless {
        warn        => $warn,
        warns       => [],
        app         => defined $app ? "$app" : '',
        mode        => 'require' eq $proxy ? 'require' : 'auto',
        state       => 'probing',
        cause       => '',
        ever        => 0,
        next_probe  => 0,
        backoff     => BACKOFF_MIN,
        known       => {},
        sessions    => {},
        registering => {},
        queue       => [],
        drops       => 0,
        posting     => 0,
        flush_at    => undef,
        beat_at     => undef,
        beat_every  => 0,
        exchanges   => [],
        epoch       => 0,
        depth       => 0,
        closing     => 0,
    }, $class;

    $self->{token} = Voxgig::Station::Attach::read_token();
    my $start = Voxgig::Station::Attach::opening( $proxy, $ENV{VOXGIG_STATION_URL},
        defined $self->{token} );
    $self->{url}  = 'off' eq $start->{link} ? '' : $start->{url};
    $self->{base} = Voxgig::Station::Attach::http_base( $self->{url} );
    if ( 'off' eq $start->{link} ) {
        $self->{state} = 'closed';
    }
    elsif ( 'solo' eq $start->{link} ) {
        $self->_solo( $start->{cause} );
    }
    else {
        $self->_probe;
    }
    $self->_deliver;
    return $self;
}

sub url { return $_[0]{url} }

# The state route() reads; a probe that outlived its wait counts as failed
# once settled.
sub link_state {
    my ( $self, $settled ) = @_;
    return 'solo' if 'closed' eq $self->{state} || ( $settled && 'probing' eq $self->{state} );
    return $self->{state};
}

sub attached_now  { return 'attached' eq $_[0]{state} ? 1 : 0 }
sub current_cause { return $_[0]{cause} }

sub attached {
    my ( $self, $wait ) = @_;
    $self->_maybe_reprobe;
    $self->_until( _mono() + $wait, sub { 'probing' ne $self->{state} } );
    $self->_deliver;
    return $self->attached_now;
}

sub bind {
    my ( $self, $ref, $descriptor, $instance ) = @_;
    $self->{known}{$ref} = {
        descriptor => $descriptor,
        instance   => defined $instance ? $instance : $ref,
    };
    $self->_session_start($ref);
    $self->_deliver;
    return;
}

# A lost proxy is probed again, with backoff, and whatever is in flight moves on.
sub poke {
    my ($self) = @_;
    $self->_maybe_reprobe;
    $self->_pump(0);
    $self->_deliver;
    return;
}

sub session {
    my ( $self, $ref, $wait ) = @_;
    $wait = ATTACH_WAIT unless defined $wait;
    $self->_session_start($ref) unless $self->{sessions}{$ref};
    $self->_until(
        _mono() + $wait,
        sub {
            $self->{sessions}{$ref}
              || ( !$self->{registering}{$ref} && 'probing' ne $self->{state} );
        }
    );
    $self->_deliver;
    return $self->{sessions}{$ref};
}

# A fresh session and grant: a grant renews only by re-registering.
sub renew {
    my ( $self, $ref ) = @_;
    $self->_retire($ref);
    return $self->session($ref);
}

sub ageing {
    my ( $self, $sess ) = @_;
    my $ttl = $sess->{binding}{grantTtlSeconds};
    return ( defined $ttl && $ttl > 0 && _mono() - $sess->{at} > $ttl * 1000 * 2 / 3 ) ? 1 : 0;
}

# Lost after attaching (station.md 14): solo now, and probe again with backoff.
sub lose {
    my ( $self, $cause ) = @_;
    $self->_lose($cause);
    $self->_deliver;
    return;
}

sub queue_event {
    my ( $self, $event, $ref ) = @_;
    return if 'closed' eq $self->{state};
    return
      if 'solo' eq $self->{state}
      && !Voxgig::Station::Attach::reprobes( $self->{mode}, $self->{ever} );

    my $line = eval { _json($event) };
    return unless defined $line;
    push @{ $self->{queue} }, [ $line, $ref ];
    while ( @{ $self->{queue} } > QUEUE_MAX ) {
        shift @{ $self->{queue} };
        $self->{drops}++;
    }
    $self->_schedule_flush;
    return;
}

sub status {
    my ($self) = @_;
    my $out = { url => $self->{url}, state => $self->{state} };
    $out->{cause} = $self->{cause} if '' ne $self->{cause};
    $out->{sessions} = [
        map {
            {
                instance => $_->{ref},
                state    => $_->{binding}{state},
                resolve  => $_->{binding}{resolve},
            }
        } $self->_ordered
    ];
    $out->{events} = { queued => scalar @{ $self->{queue} }, dropped => $self->{drops} };
    return $out;
}

# The queue flushed and every session ended, within CLOSE_WAIT.
sub close {
    my ($self) = @_;
    return if 'closed' eq $self->{state};

    $self->_stop_timers;
    $self->{closing} = 1;
    if ( 'attached' eq $self->{state} ) {
        my $until = _mono() + CLOSE_WAIT;
        $self->_until( $until, sub { !$self->{posting} } );
        $self->_flush;

        # A registration still in flight settles first, so its session is ended too.
        $self->_until( $until, sub { !$self->{posting} && !%{ $self->{registering} } } );
        my @ending = map { $self->_end_session( $_->{id} ) } $self->_ordered;
        $self->_until( $until, sub { !grep { !$_->{done} } @ending } );
    }
    $self->{state}    = 'closed';
    $self->{sessions} = {};
    $self->_drop_all;
    $self->_deliver;
    return;
}

# One operation through POST /v1/forward. The outcome is one of
# {response, status}, {refused, message}, {lost, message}, or {failed}
# reading a relayed body.
sub forward {
    my ( $self, $sess, $corr, $env, %opt ) = @_;
    my $body = eval { _json($env) };
    return { failed => 'the envelope is not JSON' } unless defined $body;

    my $headers = Voxgig::Station::Attach::forward_headers( $sess->{id}, $sess->{instance},
        $corr, $opt{grant}, $opt{redact}, $opt{credential} );
    my $ex = $self->_start( 'POST', '/v1/forward', $headers, $body, FORWARD_TIMEOUT, [], 1 );
    $self->_until( undef, sub { $ex->{done} } );
    $self->_deliver;

    my $raw = $ex->{pairs};
    if ( !defined Voxgig::Station::Attach::header( $raw, 'station-status' ) ) {
        return _unanswered( $ex->{error} ) if $ex->{error};
        my $answer = Voxgig::Station::Attach::answer_of( $raw, $ex->{body} );
        return $answer unless $answer->{lost};
        return {
            lost    => { delivered => 1 },
            message => 'proxy answered ' . $ex->{status} . ' without an upstream status',
        };
    }

    my $answer = Voxgig::Station::Attach::answer_of( $raw, undef );
    return $answer if defined $answer->{refused};
    my $status = $answer->{response}{status};
    my $up     = _header_map( $answer->{response}{headers} );
    if ( $answer->{response}{empty} ) {
        # As HTTP::Tiny leaves one: no body for a 204 or a 304, an empty one for a 205.
        my $none = $status =~ /\A[23]04\z/ ? undef : '';
        return { response => _fetched( $status, $up, $none ), status => $status };
    }
    return { failed => _describe( $ex->{error} ) } if $ex->{error};
    return { response => _fetched( $status, $up, $ex->{body} ), status => $status };
}

sub _lose {
    my ( $self, $cause ) = @_;
    return unless 'attached' eq $self->{state};
    $self->_unfollow($_) for values %{ $self->{sessions} };
    $self->{sessions}    = {};
    $self->{registering} = {};
    $self->_solo($cause);
    return;
}

sub _solo {
    my ( $self, $cause ) = @_;
    $self->{state} = 'solo';
    $self->{cause} = $cause;
    $self->_stop_timers;
    if ( Voxgig::Station::Attach::reprobes( $self->{mode}, $self->{ever} ) ) {
        $self->{next_probe} = _mono() + $self->{backoff};
        $self->{backoff}    = Voxgig::Station::Attach::next_backoff( $self->{backoff} );
    }
    push @{ $self->{warns} }, $cause;
    return;
}

sub _failed {
    my ( $self, $cause ) = @_;
    $self->_solo($cause) unless 'closed' eq $self->{state};
    return;
}

sub _maybe_reprobe {
    my ($self) = @_;
    return if 'solo' ne $self->{state} || !defined $self->{base};
    return
      if !Voxgig::Station::Attach::reprobes( $self->{mode}, $self->{ever} )
      || _mono() < $self->{next_probe};

    # A proxy started since the last probe may have written the token, or a new one.
    $self->{token} = Voxgig::Station::Attach::read_token();
    return $self->_failed('not found') unless defined $self->{token};
    $self->{state} = 'probing';
    $self->_probe;
    return;
}

sub _probe {
    my ($self) = @_;
    return $self->_failed('not found: perl attaches over http only')
      if 'https' eq $self->{base}{scheme};
    my $nonce = _nonce();
    return $self->_failed('not found: /dev/urandom cannot be read') unless defined $nonce;

    my $probe = Voxgig::Station::Attach::probe_request( $self->{token}, $nonce );
    $self->_start( $probe->{method}, $probe->{path}, $probe->{headers}, undef, PROBE_TIMEOUT,
        [ '_probed', $self->{token}, $nonce ] );
    return;
}

# Nothing the far end sends may break the probe: nobody waits on it under auto.
sub _probed {
    my ( $self, $ex, $token, $nonce ) = @_;
    return unless 'probing' eq $self->{state};
    if ( $ex->{error} ) {
        my $cause = Voxgig::Station::Attach::verdict( $token, $nonce, undef )->{cause};
        $cause .= ': ' . _describe( $ex->{error} ) unless _undelivered( $ex->{error} );
        return $self->_failed($cause);
    }

    my $answer = Voxgig::Station::Attach::verdict(
        $token, $nonce,
        {
            status => $ex->{status},
            body   => $ex->{body},
            proof  => Voxgig::Station::Attach::header( $ex->{pairs}, 'station-proof' ),
        }
    );
    return $self->_failed( $answer->{cause} ) if 'solo' eq $answer->{link};

    $self->{state}   = 'attached';
    $self->{cause}   = '';
    $self->{ever}    = 1;
    $self->{backoff} = BACKOFF_MIN;
    $self->{epoch}++;
    $self->_session_start($_) for sort keys %{ $self->{known} };
    $self->_start_beat;
    $self->_schedule_flush;
    return;
}

sub _session_start {
    my ( $self, $ref ) = @_;
    return
      if $self->{registering}{$ref}
      || 'attached' ne $self->{state}
      || $self->{closing};
    my $known = $self->{known}{$ref};
    return unless $known;

    my $body = eval {
        _json(
            {
                descriptor => $known->{descriptor},
                process    => { pid => $$ + 0, lang => 'perl', app => $self->{app} },
                instance   => $known->{instance},
            }
        );
    };
    return unless defined $body;
    $self->{registering}{$ref} = $self->_start(
        'POST', '/v1/register', { 'content-type' => 'application/json' },
        $body, CALL_TIMEOUT, [ '_registered', $ref, $self->{epoch}, $known->{instance} ]
    );
    return;
}

sub _registered {
    my ( $self, $ex, $ref, $epoch, $instance ) = @_;
    my $current = $self->{registering}{$ref};
    delete $self->{registering}{$ref}
      if $current && Scalar::Util::refaddr($current) == Scalar::Util::refaddr($ex);
    return if $epoch != $self->{epoch} || 'attached' ne $self->{state};

    return $self->_lose( 'lost: ' . _describe( $ex->{error} ) ) if $ex->{error};
    my $parsed = _parse_json( $ex->{body} );
    my $sid    = ref($parsed) eq 'HASH' ? $parsed->{session} : undef;
    if (   200 != $ex->{status}
        || !defined $sid
        || ref $sid
        || !Voxgig::Station::Attach::is_string($sid) )
    {
        my $failure = Voxgig::Station::Attach::wire_error( $ex->{body} );
        return $self->_lose( 'register refused: '
              . ( defined $failure ? $failure->{code} : 'status ' . $ex->{status} ) );
    }

    $self->{sessions}{$ref} = {
        id       => $sid,
        ref      => $ref,
        instance => $instance,
        binding  => _binding_of( $parsed->{binding} ),
        at       => _mono(),
    };
    return $self->_post_own( $ref, $sid ) if $self->{closing};
    $self->_start_beat;
    $self->_schedule_flush;
    $self->_follow( $self->{sessions}{$ref} );
    return;
}

# The close ends this session next, so what waited for it goes now.
sub _post_own {
    my ( $self, $ref, $sid ) = @_;
    my ( @own, @keep );
    for my $item ( @{ $self->{queue} } ) {
        if ( defined $item->[1] && $ref eq $item->[1] ) {
            push @own, $item->[0];
        }
        else {
            push @keep, $item;
        }
    }
    $self->{queue} = \@keep;
    $self->_post( $sid, \@own ) if @own;
    return;
}

sub _end_session {
    my ( $self, $sid ) = @_;
    return $self->_start( 'DELETE', '/v1/session', { 'station-session' => $sid },
        undef, CLOSE_WAIT, [] );
}

sub _retire {
    my ( $self, $ref ) = @_;
    my $old = delete $self->{sessions}{$ref} or return;
    $self->_unfollow($old);
    $self->_end_session( $old->{id} );
    return;
}

# Held open while the session lives: a version that moves registers the
# instance again, and a poll that fails waits for the next heartbeat.
sub _follow {
    my ( $self, $sess ) = @_;
    my $version = $sess->{binding}{version};
    return
      if $self->{closing}
      || 'attached' ne $self->{state}
      || $sess->{poll}
      || !defined $version
      || !$self->_current($sess);

    my $path = Voxgig::Station::Attach::policy_path( $sess->{instance}, $version );
    $sess->{poll} = $self->_start( 'GET', $path, {}, undef, POLL_TIMEOUT, [ '_polled', $sess ] );
    $sess->{poll}{held} = 1;
    return;
}

sub _polled {
    my ( $self, $ex, $sess ) = @_;
    delete $sess->{poll}
      if $sess->{poll} && Scalar::Util::refaddr( $sess->{poll} ) == Scalar::Util::refaddr($ex);
    return if $ex->{error} || 200 != $ex->{status};
    my $parsed   = _parse_json( $ex->{body} );
    my $answered = ref($parsed) eq 'HASH' ? $parsed->{version} : undef;
    return
      if !_number($answered)
      || $self->{closing}
      || 'attached' ne $self->{state}
      || !$self->_current($sess);
    return $self->_follow($sess) if $answered == $sess->{binding}{version};

    $self->_retire( $sess->{ref} );
    $self->_session_start( $sess->{ref} );
    return;
}

sub _unfollow {
    my ( $self, $sess ) = @_;
    my $poll = delete $sess->{poll} or return;
    $poll->abandon;
    return;
}

sub _current {
    my ( $self, $sess ) = @_;
    my $now = $self->{sessions}{ $sess->{ref} };
    return $now && Scalar::Util::refaddr($now) == Scalar::Util::refaddr($sess);
}

sub _schedule_flush {
    my ($self) = @_;
    return
      if defined $self->{flush_at}
      || 'attached' ne $self->{state}
      || !@{ $self->{queue} };
    $self->{flush_at} = _mono() + FLUSH_DELAY;
    return;
}

# One flush at a time. An event goes under its instance's session, a
# station-wide one under the first; an instance still registering keeps its own.
sub _flush {
    my ($self) = @_;
    return if $self->{posting} || 'attached' ne $self->{state};
    my ($first) = $self->_ordered;
    return unless $first;

    my ( %lines, @order, @keep );
    for my $item ( @{ $self->{queue} } ) {
        my ( $line, $ref ) = @$item;
        my $sess = $first;
        if ( defined $ref ) {
            $sess = $self->{sessions}{$ref};
            $sess = $first if !$sess && !exists $self->{known}{$ref};
        }
        if ( !$sess ) {
            push @keep, $item;
            next;
        }
        push @order, $sess->{id} unless $lines{ $sess->{id} };
        push @{ $lines{ $sess->{id} } }, $line;
    }
    $self->{queue} = \@keep;
    $self->_post( $_, $lines{$_} ) for @order;
    return;
}

sub _post {
    my ( $self, $sid, $lines ) = @_;
    my $body = @$lines ? join( "\n", @$lines ) . "\n" : '';
    $self->{posting}++;
    $self->_start(
        'POST', '/v1/events',
        { 'station-session' => $sid, 'content-type' => 'application/x-ndjson' },
        $body, CALL_TIMEOUT, [ '_posted', $sid, scalar @$lines ]
    );
    return;
}

sub _posted {
    my ( $self, $ex, $sid, $count ) = @_;
    $self->{posting}-- if $self->{posting};
    if ( $ex->{error} ) {
        $self->{drops} += $count;
    }
    else {
        if ( 404 == $ex->{status} ) {
            for my $ref ( sort keys %{ $self->{sessions} } ) {
                next unless $self->{sessions}{$ref}{id} eq $sid;
                $self->_unfollow( delete $self->{sessions}{$ref} );
                $self->_session_start($ref);
            }
        }
        $self->{drops} += $count if 200 != $ex->{status};
    }
    $self->_schedule_flush unless $self->{posting};
    return;
}

# Every third of the shortest session TTL, at the next call that reaches the
# link: an idle process lets its sessions lapse, and a lapsed one re-registers.
sub _start_beat {
    my ($self) = @_;
    return if $self->{closing} || 'attached' ne $self->{state};
    my $every = 60_000;
    for my $sess ( values %{ $self->{sessions} } ) {
        my $ttl = $sess->{binding}{ttlSeconds};
        $every = $ttl * 1000 / 3 if defined $ttl && $ttl > 0 && $ttl * 1000 / 3 < $every;
    }
    $every = 1 if $every < 1;
    return if defined $self->{beat_at} && $every >= $self->{beat_every};
    $self->{beat_every} = $every;
    $self->{beat_at}    = _mono() + $every;
    return;
}

sub _stop_timers {
    my ($self) = @_;
    $self->{flush_at}   = undef;
    $self->{beat_at}    = undef;
    $self->{beat_every} = 0;
    return;
}

sub _timers {
    my ( $self, $now ) = @_;
    return unless 'attached' eq $self->{state};
    if ( defined $self->{flush_at} && $now >= $self->{flush_at} ) {
        $self->{flush_at} = undef;
        $self->_flush;
    }
    if ( defined $self->{beat_at} && $now >= $self->{beat_at} ) {
        $self->{beat_at} = $now + $self->{beat_every};
        $self->_follow($_) for $self->_ordered;
        $self->_flush;
        $self->_post( $_->{id}, [] ) for $self->_ordered;
    }
    return;
}

sub _ordered {
    my ($self) = @_;
    return map { $self->{sessions}{$_} } sort keys %{ $self->{sessions} };
}

sub _start {
    my ( $self, $method, $path, $headers, $body, $timeout, $then, $relay ) = @_;
    my $ex = Voxgig::Station::ProxyLink::Exchange->new(
        base    => $self->{base},
        method  => $method,
        path    => $path,
        headers => Voxgig::Station::Attach::wire_headers(
            defined $self->{token} ? $self->{token} : '',
            $path, $headers
        ),
        body    => $body,
        timeout => $timeout,
        relay   => $relay,
        now     => _mono(),
    );
    push @{ $self->{exchanges} }, [ $ex, @$then ];
    $ex->step( _mono() );
    return $ex;
}

# Every exchange moves on once, waiting at most $wait for one to be ready.
sub _pump {
    my ( $self, $wait ) = @_;
    return if $self->{depth};
    local $self->{depth} = 1;

    my $now = _mono();
    my $due = $now + ( $wait > 0 ? $wait : 0 );
    my ( $reads, $writes ) = ( IO::Select->new, IO::Select->new );
    for my $item ( @{ $self->{exchanges} } ) {
        my $ex   = $item->[0];
        my $want = $ex->want;
        if ( !defined $want ) {
            $due = $now;
            next;
        }
        ( 'w' eq $want ? $writes : $reads )->add( $ex->handle );
        $due = $ex->due if $ex->due < $due;
    }
    for my $at ( $self->{flush_at}, $self->{beat_at} ) {
        $due = $at if defined $at && $at < $due;
    }
    my $left = $due > $now ? ( $due - $now ) / 1000 : 0;
    if ( $reads->count || $writes->count ) {
        IO::Select::select( $reads, $writes, undef, $left );
    }
    elsif ( $left > 0 ) {
        select( undef, undef, undef, $left );
    }

    $now = _mono();
    my ( @done, @live );
    for my $item ( @{ $self->{exchanges} } ) {
        $item->[0]->step($now);
        push @{ $item->[0]{done} ? \@done : \@live }, $item;
    }
    $self->{exchanges} = \@live;
    for my $item (@done) {
        my ( $ex, $method, @args ) = @$item;
        $self->$method( $ex, @args ) if defined $method;
    }
    $self->_timers($now);
    return;
}

# Pumps until $done holds, the bound passes, or nothing but a poll is left
# in flight.
sub _until {
    my ( $self, $until, $done ) = @_;
    return if $self->{depth};
    while ( !$done->() ) {
        my $now = _mono();
        last if defined $until && $now >= $until;
        last unless grep { !$_->[0]{held} } @{ $self->{exchanges} };
        $self->_pump( defined $until ? $until - $now : 1000 );
    }
    return;
}

sub _drop_all {
    my ($self) = @_;
    $_->[0]->abandon for @{ $self->{exchanges} };
    $self->{exchanges}   = [];
    $self->{registering} = {};
    $self->{posting}     = 0;
    return;
}

# A warning goes out once the link's own state is settled, as the event it
# emits comes back through the buffer's tap.
sub _deliver {
    my ($self) = @_;
    return if $self->{depth} || $self->{delivering};
    local $self->{delivering} = 1;
    while ( @{ $self->{warns} } ) {
        my $cause = shift @{ $self->{warns} };
        $self->{warn}->($cause) if ref $self->{warn} eq 'CODE';
    }
    return;
}

sub _binding_of {
    my ($raw) = @_;
    my $fields = ref($raw) eq 'HASH' ? $raw : {};
    return {
        state           => _string( $fields->{state} ) ? $fields->{state} : '',
        resolve         => _string( $fields->{resolve} ) ? $fields->{resolve} : 'library',
        ttlSeconds      => _number( $fields->{ttlSeconds} ) ? $fields->{ttlSeconds} : undef,
        grantTtlSeconds => _number( $fields->{grantTtlSeconds} ) ? $fields->{grantTtlSeconds} : undef,
        grant           => _string( $fields->{grant} ) ? $fields->{grant} : undef,
        carries         => $fields->{carries},
        version         => _number( $fields->{version} ) ? $fields->{version} : undef,
    };
}

sub _string {
    my ($v) = @_;
    return defined $v && !ref $v && Voxgig::Station::Attach::is_string($v);
}

sub _number {
    my ($v) = @_;
    return
         defined $v
      && !ref $v
      && !Voxgig::Station::Attach::is_string($v)
      && Scalar::Util::looks_like_number($v);
}

# The answer as the SDK's own fetcher shapes one it read whole.
sub _fetched {
    my ( $status, $headers, $raw ) = @_;
    my ( $parsed, $unreadable ) = ( undef, 0 );
    if ( defined $raw && $raw =~ /\S/ ) {
        $unreadable = 1
          unless eval { $parsed = Voxgig::Station::Struct::struct_parse($raw); 1 };
    }
    return {
        status     => $status,
        statusText => _phrase($status),
        headers    => $headers,
        json       => sub { $parsed },
        body       => $raw,
        unreadable => $unreadable,
    };
}

sub _phrase {
    my ($status) = @_;
    return $PHRASES{$status} if exists $PHRASES{$status};
    return $status < 400 ? 'OK' : 'Error';
}

sub _header_map {
    my ($pairs) = @_;
    my %out;
    for my $pair (@$pairs) {
        my ( $name, $value ) = @$pair;
        $out{$name} = exists $out{$name} ? $out{$name} . ', ' . $value : $value;
    }
    return \%out;
}

sub _parse_json {
    my ($bytes) = @_;
    return eval { JSON::PP->new->allow_nonref->decode( Encode::decode( 'UTF-8', $bytes ) ) };
}

# The canonical writer's text as UTF-8: JSON::PP keeps 15 digits of a
# number, and writes one that is not finite as no JSON at all.
sub _json {
    my $text = Voxgig::Station::Descriptor::canonical_serialize( _plain( $_[0] ) );
    utf8::encode($text);
    return $text;
}

# What goes on the wire as JSON: a byte string as the UTF-8 it holds, a
# malformed sequence as U+FFFD, and a number left as the number it is.
sub _plain {
    my ($v) = @_;
    my $type = ref $v;
    return { map { _text($_) => _plain( $v->{$_} ) } keys %$v } if 'HASH' eq $type;
    return [ map { _plain($_) } @$v ] if 'ARRAY' eq $type;
    return $v if $type || !defined $v || !Voxgig::Station::Attach::is_string($v);
    return _text($v);
}

sub _text {
    my ($s) = @_;
    return $s if utf8::is_utf8($s) || $s !~ /[\x80-\xff]/;
    return Encode::decode( 'UTF-8', $s );
}

sub _unanswered {
    my ($err) = @_;
    return { lost => { delivered => _undelivered($err) ? 0 : 1 }, message => _describe($err) };
}

sub _undelivered {
    my ($err) = @_;
    return 'dns' eq $err->{kind} || ( 'errno' eq $err->{kind} && $UNDELIVERED{ $err->{name} } );
}

# Node's code for a socket error where there is one, as the canonical gives.
sub _describe {
    my ($err) = @_;
    my $kind = $err->{kind};
    return 'timed out'
      if 'timeout' eq $kind || ( 'errno' eq $kind && 'ETIMEDOUT' eq $err->{name} );
    return 'answer cut short' if 'cut' eq $kind;
    return 'ENOTFOUND'        if 'dns' eq $kind;
    return $err->{name}       if 'errno' eq $kind && '' ne $err->{name};
    return $err->{message};
}

sub _nonce {
    open( my $fh, '<:raw', '/dev/urandom' ) or return undef;
    my $got = read( $fh, my $bytes, 32 );
    CORE::close($fh);
    return defined $got && 32 == $got ? unpack( 'H*', $bytes ) : undef;
}

sub _mono {
    return 1000 * (
          $MONOTONIC
        ? Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() )
        : Time::HiRes::time()
    );
}

package Voxgig::Station::ProxyLink::Exchange;

# One HTTP/1.1 call to the proxy, on a connection of its own, read whole.
# The proxy is reached directly, whatever the environment's proxy settings,
# and its redirects are its answers.

use strict;
use warnings;

use Errno ();
use POSIX ();
use Socket ();

use constant {
    HEAD_MAX => 65_536,
    READ     => 65_536,
};

# How a name is looked up: the system's resolver, but in tests.
our $LOOKUP = sub {
    my ( $host, $port ) = @_;
    my ( $err, @found ) = Socket::getaddrinfo( $host, $port, { socktype => Socket::SOCK_STREAM() } );
    return $err ? () : @found;
};

sub new {
    my ( $class, %a ) = @_;
    my $self = bless {
        method   => $a{method},
        relay    => $a{relay},
        idle     => $a{timeout},
        deadline => $a{now} + $a{timeout},
        seen     => $a{now},
        state    => 'connect',
        buf      => '',
        body     => '',
        status   => 0,
        pairs    => [],
        headed   => 0,
        framing  => 'close',
        phase    => 'size',
        left     => 0,
        eof      => 0,
        done     => 0,
        error    => undef,
    }, $class;

    my $out = eval { _request( @a{qw(base method path headers body)} ) };
    return $self->_fail( { kind => 'broken', message => 'a header holds a line break' } )
      unless defined $out;
    $self->{out} = $out;
    return $self->_resolve( $a{base}{hostname}, $a{base}{port} );
}

sub DESTROY {
    $_[0]->_reap;
    return;
}

sub want {
    my ($self) = @_;
    return undef if $self->{done};
    return 'read' eq $self->{state} || 'lookup' eq $self->{state} ? 'r' : 'w';
}

sub handle {
    my ($self) = @_;
    return 'lookup' eq $self->{state} ? $self->{pipe} : $self->{sock};
}

# A relayed body outlives the deadline, so each read has a bound instead.
sub due {
    my ($self) = @_;
    return defined $self->{deadline} ? $self->{deadline} : $self->{seen} + $self->{idle};
}

sub step {
    my ( $self, $now ) = @_;
    return if $self->{done};

    if ( 'lookup' eq $self->{state} ) {
        while (1) {
            my $n = sysread( $self->{pipe}, my $chunk, READ );
            if ( !defined $n ) {
                next if $!{EINTR};
                return $self->_expire($now) if $!{EAGAIN} || $!{EWOULDBLOCK};
                return $self->_fail( _errno() );
            }
            last unless $n;
            $self->{found} .= $chunk;
        }
        $self->_reap;
        $self->_open( [ _infos( delete $self->{found} ) ] );
        return if $self->{done};
    }

    if ( 'connect' eq $self->{state} ) {
        if ( $self->{sock}->connect ) {
            $self->{state} = 'write';
        }
        elsif ( $!{EINPROGRESS} || $!{EALREADY} || $!{EWOULDBLOCK} || $!{EINTR} ) {
            return $self->_expire($now);
        }
        else {
            return $self->_fail( _errno() );
        }
    }

    if ( 'write' eq $self->{state} ) {
        while ( '' ne $self->{out} ) {
            local $SIG{PIPE} = 'IGNORE';
            my $n = syswrite( $self->{sock}, $self->{out} );
            if ( !defined $n ) {
                next if $!{EINTR};
                return $self->_expire($now) if $!{EAGAIN} || $!{EWOULDBLOCK};
                return $self->_fail( _errno() );
            }
            substr( $self->{out}, 0, $n, '' );
        }
        $self->{state} = 'read';
        $self->{seen}  = $now;
    }

    while (1) {
        my $n = sysread( $self->{sock}, my $chunk, READ );
        if ( !defined $n ) {
            next if $!{EINTR};
            last if $!{EAGAIN} || $!{EWOULDBLOCK};
            return $self->_fail( _errno() );
        }
        if ( 0 == $n ) {
            $self->{eof} = 1;
            last;
        }
        $self->{buf} .= $chunk;
        $self->{seen} = $now;
    }

    if ( !$self->{headed} ) {
        return $self->_expire($now) unless $self->_head;
        $self->_frame;
    }
    $self->_body unless $self->{done};
    return $self->{done} ? undef : $self->_expire($now);
}

sub abandon {
    my ($self) = @_;
    $self->_fail( { kind => 'cut' } ) unless $self->{done};
    return;
}

sub _expire {
    my ( $self, $now ) = @_;
    return $self->_fail( { kind => 'timeout' } ) if !$self->{done} && $now >= $self->due;
    return;
}

sub _fail {
    my ( $self, $err ) = @_;
    $self->{error} = $err;
    return $self->_finish;
}

sub _finish {
    my ($self) = @_;
    $self->{done} = 1;
    my $sock = delete $self->{sock};
    CORE::close($sock) if $sock;
    $self->_reap;
    return $self;
}

# The system resolver takes no deadline, and the link is one loop, so a
# name is looked up by a child process, whose answer is read as a socket
# is; an address is not looked up.
sub _resolve {
    my ( $self, $host, $port ) = @_;
    my ( $named, @found ) = Socket::getaddrinfo( $host, $port,
        { socktype => Socket::SOCK_STREAM(), flags => Socket::AI_NUMERICHOST() } );
    return $self->_open( \@found ) unless $named;

    my ( $in, $out );
    my $pid = pipe( $in, $out ) ? fork : undef;
    if ( !defined $pid ) {
        CORE::close($_) for grep { defined } $in, $out;
        return $self->_open( [ $LOOKUP->( $host, $port ) ] );
    }
    if ( 0 == $pid ) {
        my $keep = fileno($out);
        POSIX::close($_) for grep { $_ > 2 && $_ != $keep } _descriptors();
        my @got = eval { $LOOKUP->( $host, $port ) };
        my $flat = pack( '(w w w w/a)*', map { @$_{qw(family socktype protocol addr)} } @got );
        syswrite( $out, pack( 'N', length $flat ) . $flat );
        POSIX::_exit(0);
    }
    CORE::close($out);
    $in->blocking(0);
    @$self{qw(state pid pipe found)} = ( 'lookup', $pid, $in, '' );
    return $self;
}

sub _open {
    my ( $self, $found ) = @_;
    return $self->_fail( { kind => 'dns' } ) unless @$found;
    my $sock = IO::Socket::IP->new( PeerAddrInfo => $found, Blocking => 0 );
    return $self->_fail( _errno() ) unless $sock;
    @$self{qw(state sock)} = ( 'connect', $sock );
    return $self;
}

# A child that has not exited is ended; one already reaped, or another
# process's, is left alone.
sub _reap {
    my ($self) = @_;
    local ( $!, $? );
    my $pipe = delete $self->{pipe};
    CORE::close($pipe) if $pipe;
    my $pid = delete $self->{pid};
    return if !defined $pid || 0 != waitpid( $pid, POSIX::WNOHANG() );
    kill 'KILL', $pid;
    waitpid( $pid, 0 );
    return;
}

# What the child wrote, whole, else nothing.
sub _infos {
    my ($bytes) = @_;
    return () if length($bytes) < 4 || 4 + unpack( 'N', $bytes ) != length $bytes;
    my @flat = unpack( '(w w w w/a)*', substr( $bytes, 4 ) );
    my @out;
    while ( my ( $family, $socktype, $protocol, $addr ) = splice( @flat, 0, 4 ) ) {
        push @out, { family => $family, socktype => $socktype, protocol => $protocol, addr => $addr };
    }
    return @out;
}

# The child holds no copy of the parent's sockets, which would keep them
# open past their close.
sub _descriptors {
    for my $dir ( '/proc/self/fd', '/dev/fd' ) {
        opendir( my $dh, $dir ) or next;
        my @fds = grep { /\A\d+\z/ } readdir $dh;
        closedir $dh;
        return @fds;
    }
    return 3 .. 1023;
}

# 1xx answers are passed over; a head that never ends is cut short.
sub _head {
    my ($self) = @_;
    while (1) {
        my $at = index( $self->{buf}, "\r\n\r\n" );
        if ( $at < 0 ) {
            $self->_fail( { kind => 'broken', message => 'answer head too long' } )
              if length( $self->{buf} ) > HEAD_MAX;
            $self->_fail( { kind => 'cut' } ) if !$self->{done} && $self->{eof};
            return 0;
        }
        my @lines = split /\r\n/, substr( $self->{buf}, 0, $at + 4, '' );
        my $first = shift @lines;
        my ($status) = ( defined $first ? $first : '' ) =~ m{\AHTTP/[0-9]\.[0-9] ([0-9]{3})};
        if ( !defined $status ) {
            $self->_fail( { kind => 'broken', message => 'not an HTTP answer' } );
            return 0;
        }
        my @pairs;
        for my $line (@lines) {
            my ( $name, $value ) = split /:/, $line, 2;
            $name = '' unless defined $name;
            $name =~ s/\A\s+|\s+\z//g;
            if ( !defined $value || '' eq $name ) {
                $self->_fail( { kind => 'broken', message => 'a malformed header' } );
                return 0;
            }
            $value =~ s/\A\s+|\s+\z//g;
            push @pairs, $name, $value;
        }
        $self->{status} = 0 + $status;
        $self->{pairs}  = \@pairs;
        next if $self->{status} >= 100 && $self->{status} <= 199;
        $self->{headed} = 1;
        return 1;
    }
}

# Refused as Node's parser refuses them: the canonical reads no other framing.
sub _frame {
    my ($self) = @_;
    my $pairs  = $self->{pairs};
    my $coding = Voxgig::Station::Attach::header( $pairs, 'transfer-encoding' );
    my @lengths;
    for ( my $i = 0 ; $i + 1 < @$pairs ; $i += 2 ) {
        push @lengths, $pairs->[ $i + 1 ] if 'content-length' eq lc $pairs->[$i];
    }
    my ($length) = @lengths;
    return $self->_fail( { kind => 'broken', message => 'a repeated content-length' } )
      if @lengths > 1;
    return $self->_fail( { kind => 'broken', message => 'a content-length beside a transfer-encoding' } )
      if defined $coding && defined $length;
    $self->{deadline} = undef
      if $self->{relay}
      && defined Voxgig::Station::Attach::header( $pairs, 'station-status' );

    return $self->_finish
      if 'HEAD' eq $self->{method} || 204 == $self->{status} || 304 == $self->{status};
    if ( defined $coding ) {
        my @codings = split /,/, lc $coding;
        my $last    = @codings ? $codings[-1] : '';
        $last =~ s/\A\s+|\s+\z//g;
        if ( 'chunked' eq $last ) {
            $self->{framing} = 'chunked';
            return;
        }
    }
    if ( defined $length ) {
        return $self->_fail( { kind => 'broken', message => 'a malformed content-length' } )
          unless $length =~ /\A[0-9]+\z/;
        $self->{framing} = 'length';
        $self->{left}    = 0 + $length;
        return $self->_finish if 0 == $self->{left};
    }
    return;
}

sub _body {
    my ($self) = @_;
    return $self->_chunks if 'chunked' eq $self->{framing};
    if ( 'length' eq $self->{framing} ) {
        $self->_take;
        return $self->_finish if $self->{left} <= 0;
        return $self->_fail( { kind => 'cut' } ) if $self->{eof};
        return;
    }
    $self->{body} .= $self->{buf};
    $self->{buf} = '';
    return $self->{eof} ? $self->_finish : undef;
}

sub _chunks {
    my ($self) = @_;
    while (1) {
        if ( 'data' eq $self->{phase} ) {
            if ( '' eq $self->{buf} ) {
                return $self->{eof} ? $self->_fail( { kind => 'cut' } ) : undef;
            }
            $self->_take;
            $self->{phase} = 'crlf' if $self->{left} <= 0;
            next;
        }
        my $line = $self->_line;
        return unless defined $line;
        if ( 'crlf' eq $self->{phase} ) {
            $self->{phase} = 'size';
            next;
        }
        if ( 'trailer' eq $self->{phase} ) {
            return $self->_finish if '' eq $line;
            next;
        }
        my ($size) = split /;/, $line, 2;
        $size = '' unless defined $size;
        $size =~ s/\A\s+|\s+\z//g;
        ( my $digits = $size ) =~ s/\A0+//;
        return $self->_fail( { kind => 'broken', message => 'a malformed chunk size' } )
          if $size !~ /\A[0-9A-Fa-f]+\z/ || length($digits) > 15;
        $self->{left}  = hex( '' eq $digits ? '0' : $digits );
        $self->{phase} = $self->{left} ? 'data' : 'trailer';
    }
}

sub _take {
    my ($self) = @_;
    my $n = length $self->{buf};
    $n = $self->{left} if $n > $self->{left};
    $self->{body} .= substr( $self->{buf}, 0, $n, '' );
    $self->{left} -= $n;
    return;
}

sub _line {
    my ($self) = @_;
    my $at = index( $self->{buf}, "\r\n" );
    return substr( substr( $self->{buf}, 0, $at + 2, '' ), 0, $at ) if $at >= 0;
    if ( length( $self->{buf} ) > HEAD_MAX ) {
        $self->_fail( { kind => 'broken', message => 'answer line too long' } );
    }
    elsif ( $self->{eof} ) {
        $self->_fail( { kind => 'cut' } );
    }
    return undef;
}

sub _request {
    my ( $base, $method, $path, $headers, $body ) = @_;
    my $host = $base->{hostname};
    $host = '[' . $host . ']' if $host =~ /:/;
    $host .= ':' . $base->{port} unless $base->{default};
    my @lines = ( $method . ' ' . $base->{path} . $path . ' HTTP/1.1', 'host: ' . $host );
    push @lines, _field($_) . ': ' . _field( $headers->{$_} ) for sort keys %$headers;
    my $bytes = defined $body ? "$body" : undef;
    utf8::encode($bytes) if defined $bytes && utf8::is_utf8($bytes);
    push @lines, 'content-length: ' . length($bytes) if defined $bytes;
    push @lines, 'connection: close';
    return join( "\r\n", @lines ) . "\r\n\r\n" . ( defined $bytes ? $bytes : '' );
}

sub _field {
    my ($text) = @_;
    my $out = defined $text ? "$text" : '';
    utf8::encode($out) if utf8::is_utf8($out);
    die "a header holds a line break\n" if $out =~ /[\r\n\0]/;
    return $out;
}

# The errno just set, by name: scanning %! is the one core way to name it.
sub _errno {
    my $number  = 0 + $!;
    my $message = "$!";
    my ($name) = grep { $!{$_} } sort keys %!;
    return { kind => 'errno', name => defined $name ? $name : '', number => $number,
        message => $message };
}

1;
