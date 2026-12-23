package Voxgig::Station::Attach;

# The library's half of the wire (docs/design/station-attach.md), a port
# of typescript/src/attach.ts, which is canonical. The decisions are pure,
# so the corpus's `degrade`, `envelope` and `redact` sections run them as
# they are; Voxgig::Station::ProxyLink holds the link itself.

use strict;
use warnings;

use Cwd ();
use Digest::SHA ();
use Exporter 'import';
use Encode ();
use File::Basename ();
use File::Spec ();
use JSON::PP ();
use MIME::Base64 ();

use Voxgig::Station::Error ();
use Voxgig::Station::Secrets qw(encode_query_value substitute);

our @EXPORT_OK = qw(
  ATTACH_WAIT BACKOFF_MIN CALL_TIMEOUT CLOSE_WAIT FLUSH_DELAY FORWARD_TIMEOUT
  POLL_TIMEOUT PROBE_TIMEOUT QUEUE_MAX
);

use constant {
    PROTOCOL    => '1',
    DEFAULT_URL => 'http://127.0.0.1:8299',

    # Milliseconds, as the canonical's are.
    PROBE_TIMEOUT => 1000,
    ATTACH_WAIT   => 3000,
    CALL_TIMEOUT  => 5000,

    # The proxy's own upstream timeout is 30s.
    FORWARD_TIMEOUT => 35_000,
    FLUSH_DELAY     => 250,
    QUEUE_MAX       => 1000,
    CLOSE_WAIT      => 1000,
    BACKOFF_MIN     => 1000,
    BACKOFF_MAX     => 30_000,

    # The proxy holds a long-poll for 25s by default.
    POLL_TIMEOUT => 35_000,
};

my %EMPTY_STATUS = map { $_ => 1 } ( 204, 205, 304 );
my %RENEWS       = map { $_ => 1 } qw(station_no_session station_grant_expired);
my %OURS_REFUSED = map { $_ => 1 } qw(station_forward_invalid station_register_invalid);

sub token_path {
    my $home = $ENV{HOME};
    $home = ( getpwuid($<) )[7] unless defined $home && '' ne $home;
    return File::Spec->catfile( defined $home ? $home : '', '.voxgig', 'station', 'token' );
}

sub proof {
    my ( $token, $nonce ) = @_;
    return Digest::SHA::hmac_sha256_hex( _bytes($nonce), _bytes($token) );
}

# The literal NAME of the nearest Makefile.PL up from the root, within its
# repository, else the main script's file name. A Makefile.PL is read,
# never run.
sub app_name {
    my ( $root, $main ) = @_;
    $main = $0 unless defined $main;
    my $folder = Cwd::abs_path( defined $root ? $root : '.' );
    while ( defined $folder ) {
        my $name = _makefile_name( File::Spec->catfile( $folder, 'Makefile.PL' ) );
        return $name if defined $name;
        my $parent = File::Basename::dirname($folder);
        last if -e File::Spec->catfile( $folder, '.git' ) || $parent eq $folder;
        $folder = $parent;
    }
    my $base = "$main";
    $base =~ s{/+\z}{};
    $base =~ s{\A.*/}{}s;
    return $base;
}

# Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
sub discover {
    my ( $proxy, $env ) = @_;
    return $proxy if 'auto' ne $proxy && 'require' ne $proxy;
    return defined $env && '' ne $env ? $env : DEFAULT_URL;
}

# station-attach.md 1: where the link starts, before any probe answers.
sub opening {
    my ( $proxy, $env, $token ) = @_;
    return { link => 'off' } if 'off' eq $proxy;

    my $url = discover( $proxy, $env );
    if ( !defined http_base($url) ) {
        return {
            link  => 'solo',
            url   => $url,
            cause => 'not found: "' . ( defined $url ? $url : '' ) . '" is not an http(s) URL',
        };
    }
    return { link => 'probing', url => $url } if $token;
    return { link => 'solo', url => $url, cause => 'not found' };
}

# station-attach.md 1: the probe carries a nonce for the proof, and no token.
sub probe_request {
    my ( $token, $nonce ) = @_;
    my $path = '/v1/health?nonce=' . $nonce;
    return { method => 'GET', path => $path, headers => wire_headers( $token, $path, {} ) };
}

# station-attach.md 2: the long-poll on an instance's policy, from the
# version its binding was made at.
sub policy_path {
    my ( $instance, $version ) = @_;

    # Text, as the registration's JSON takes it, whatever its internal form.
    my $text = "$instance";
    utf8::upgrade($text);
    return '/v1/policy/' . encode_query_value($text) . '?version=' . $version;
}

# station-attach.md 1: the link after the probe's answer, or after none.
sub verdict {
    my ( $token, $nonce, $health ) = @_;
    return { link => 'solo', cause => 'not found' } unless ref($health) eq 'HASH';

    my $status = $health->{status};
    if ( _digits($status) && ( 401 == $status || 403 == $status ) ) {
        return { link => 'solo', cause => 'auth failed' };
    }

    my $failure = wire_error( $health->{body} );
    if ( defined $failure && 'station_protocol' eq $failure->{code} ) {
        return { link => 'solo', cause => 'protocol ' . PROTOCOL . ' not accepted' };
    }

    my $got = $health->{proof};
    $got = '' unless defined $got && !ref $got;
    if ( $got !~ /\A[0-9a-f]{64}\z/ || !_same( $got, proof( $token, $nonce ) ) ) {
        return { link => 'solo', cause => 'proof-of-token failed' };
    }
    return { link => 'attached' };
}

# station-attach.md 1 and 4: how one operation goes, by the link's state.
sub route {
    my ( $proxy, $link, $rung, $live ) = @_;
    return { then => $live ? 'forward' : 'direct' } if 'attached' eq $link;
    return { then => 'direct' } if 'require' ne $proxy && !( $live && 'R2' eq $rung );
    return 'probing' eq $link ? { then => 'wait' } : { raise => 'station_no_proxy' };
}

# station-attach.md 7: an operation the envelope cannot carry.
sub aside {
    my ( $proxy, $rung ) = @_;
    return { raise => 'station_no_proxy' } if strict( $proxy, $rung );
    return { then => 'direct', warn => JSON::PP::true };
}

# station-attach.md 5 and 6: what is left to do after a forward that did
# not answer. The outcome is {refused => code} or {lost => {delivered => bool}}.
sub after {
    my ( $proxy, $rung, $attempt, $outcome ) = @_;
    my $strictly = strict( $proxy, $rung );
    my $lost     = $outcome->{lost};
    if ( defined $lost ) {
        return { detach => JSON::PP::true, raise => 'station_no_proxy' } if $strictly;
        return {
            detach => JSON::PP::true,
            then   => ( ref($lost) eq 'HASH' && $lost->{delivered} ) ? 'transport' : 'direct',
        };
    }

    my $code = $outcome->{refused};
    $code = '' unless defined $code;
    return { then => 'renew' } if 0 == $attempt && $RENEWS{$code};
    return { then => 'transport' } if 'station_upstream' eq $code;
    return { raise => $code } if Voxgig::Station::Error::is_known_code($code);
    return { raise => 'station_protocol' } if $OURS_REFUSED{$code};
    return { detach => JSON::PP::true, raise => 'station_no_proxy' } if $strictly;
    return { detach => JSON::PP::true, then => 'direct' };
}

# station-attach.md 6: under auto, a link that never attached is not probed again.
sub reprobes {
    my ( $proxy, $ever ) = @_;
    return ( $ever || 'require' eq $proxy ) ? JSON::PP::true : JSON::PP::false;
}

sub next_backoff {
    my ($wait) = @_;
    my $next = $wait * 2;
    return $next < BACKOFF_MAX ? $next : BACKOFF_MAX;
}

# station-attach.md 4 and 7: an attached operation's headers, and what
# Station-Redact and Station-Credential carry.
sub placed {
    my ( $rung, $url, $headers, $placeholder, $value, $carries ) = @_;
    $headers = {} unless ref($headers) eq 'HASH';
    my $urls = carried( $carries, 'url' );

    if ( 'R1' eq $rung ) {
        my $sent  = substitute( $url, $headers, $placeholder, $value );
        my $query = $sent->{url} ne $url;
        return { gap => 'url' } if $query && !$urls;

        my $out   = $sent->{headers};
        my $names = redact_names( [ grep { !_same_text( $out->{$_}, $headers->{$_} ) } keys %$out ] );
        return { headers => $out, redact => $names, credential => $value } if $query;
        return { headers => $out, redact => $names };
    }
    if (   'R2' eq $rung
        && !$urls
        && substitute( $url, undef, $placeholder, "\x00" )->{url} ne $url )
    {
        return { gap => 'url' };
    }
    return { headers => {%$headers}, redact => [] };
}

# station-attach.md 4: protocol 1's envelope, or undef for a body it cannot carry.
sub envelope_of {
    my ( $url, $method, $headers, $body, $carries ) = @_;
    my $sent = envelope_body( $body, carried( $carries, 'body' ) );
    return undef unless defined $sent;
    return {
        url     => $url,
        method  => uc( defined $method && '' ne $method ? "$method" : 'GET' ),
        headers => envelope_headers( ref($headers) eq 'HASH' ? $headers : {} ),
        body    => $sent,
    };
}

# station-attach.md 2: does the binding say the proxy carries this?
sub carried {
    my ( $carries, $what ) = @_;
    return 0 unless ref($carries) eq 'ARRAY';
    return ( grep { defined $_ && !ref $_ && $_ eq $what } @$carries ) ? 1 : 0;
}

# station-attach.md 4: the headers one POST /v1/forward adds.
sub forward_headers {
    my ( $session, $instance, $corr, $grant, $redact, $credential ) = @_;
    my $headers = {
        'station-session' => $session,
        'station-plugin'  => $instance,
        'content-type'    => 'application/json',
    };
    $headers->{'station-corr'}  = $corr  if defined $corr && '' ne $corr;
    $headers->{'station-grant'} = $grant if defined $grant;
    my $names = redact_names( ref($redact) eq 'ARRAY' ? $redact : [] );
    $headers->{'station-redact'} = join( ', ', @$names ) if @$names;
    $headers->{'station-credential'} = encode_query_value($credential) if defined $credential;
    return $headers;
}

# Design 8.1: every call names the protocol, and all but the probe carry the token.
sub wire_headers {
    my ( $token, $path, $headers ) = @_;
    my $out = { %{ ref($headers) eq 'HASH' ? $headers : {} } };
    $out->{'station-protocol'} = PROTOCOL;
    $out->{authorization} = 'Bearer ' . ( defined $token ? $token : '' )
      unless 0 == index( $path, '/v1/health' );
    return $out;
}

# station-attach.md 4 and 5: a forward's answer, from its flattened header pairs.
sub answer_of {
    my ( $raw, $body ) = @_;
    my $status_text = header( $raw, 'station-status' );
    if ( !defined $status_text ) {
        my $failure = wire_error($body);
        return { lost => { delivered => JSON::PP::true } } unless defined $failure;
        return { refused => $failure->{code}, message => $failure->{message} };
    }

    my $status = _digits($status_text) ? 0 + $status_text : 0;
    if ( $status < 200 || $status > 599 ) {
        return {
            refused => 'station_upstream',
            message => 'upstream status ' . lossy_text($status_text) . ' cannot be carried',
        };
    }

    my @headers;
    for ( my $i = 0 ; $i + 1 < @$raw ; $i += 2 ) {
        my $name = lc $raw->[$i];
        push @headers, [ substr( $name, length 'station-up-' ), $raw->[ $i + 1 ] ]
          if 0 == index( $name, 'station-up-' );
    }
    return {
        response => {
            status  => $status,
            headers => \@headers,
            empty   => $EMPTY_STATUS{$status} ? JSON::PP::true : JSON::PP::false,
        }
    };
}

sub read_token {
    my $fh;
    open( $fh, '<:raw', token_path() ) or return undef;
    local $/ = undef;
    my $bytes = <$fh>;
    close($fh);
    return undef unless defined $bytes && defined text_of($bytes);
    $bytes =~ s/\A[\s\x00]+|[\s\x00]+\z//g;
    return '' eq $bytes ? undef : $bytes;
}

# R2 and `require` never send around the proxy.
sub strict {
    my ( $proxy, $rung ) = @_;
    return ( 'require' eq $proxy || 'R2' eq ( defined $rung ? $rung : '' ) ) ? 1 : 0;
}

# The parts of an http(s) URL a connection needs, or undef.
sub http_base {
    my ($url) = @_;
    return undef unless defined $url && !ref $url;
    return undef
      unless $url =~ m{\A(https?)://(?:[^\s@/?#]*@)?(\[[0-9A-Fa-f:.]+\]|[^\s:/?#\[\]@]+)(?::([0-9]*))?([/?#][^\s]*)?\z}i;
    my ( $scheme, $host, $port, $rest ) = ( lc $1, $2, $3, $4 );
    my $default = 'https' eq $scheme ? 443 : 80;
    $port = $default unless defined $port && '' ne $port;
    return undef if $port > 65_535;
    $host =~ s/\A\[(.*)\]\z/$1/;
    my ($path) = ( defined $rest ? $rest : '' ) =~ m{\A([^?#]*)};
    $path =~ s{/+\z}{};
    return {
        scheme   => $scheme,
        hostname => $host,
        port     => 0 + $port,
        default  => ( $port == $default ? 1 : 0 ),
        path     => $path,
    };
}

# The proxy reads the names case-insensitively; one spelling and order
# keeps ports alike.
sub redact_names {
    my ($names) = @_;
    my %seen;
    return [ sort grep { !$seen{$_}++ } map { lc( defined $_ ? "$_" : '' ) } @$names ];
}

# The bytes the SDK's transport sends: a JSON string when they are UTF-8,
# a byte order mark kept, else only base64.
sub envelope_body {
    my ( $body, $bytes_carried ) = @_;
    return '' unless defined $body;
    return undef if ref $body;

    my $bytes = _bytes($body);
    my $text  = text_of($bytes);
    return $text if defined $text;
    return $bytes_carried ? { base64 => MIME::Base64::encode_base64( $bytes, '' ) } : undef;
}

# The proxy's client negotiates compression itself and hands back plain bytes.
sub envelope_headers {
    my ($headers) = @_;
    my %out;
    for my $name ( keys %$headers ) {
        my $value = $headers->{$name};
        next if !defined $value || 'accept-encoding' eq lc $name;
        $out{$name} =
          ref($value) eq 'ARRAY'
          ? [ map { header_text($_) } @$value ]
          : header_text($value);
    }
    return \%out;
}

# What String(value) gives in the canonical, for the values a header holds.
sub header_text {
    my ($value) = @_;
    return 'null' unless defined $value;
    return $value ? 'true' : 'false' if JSON::PP::is_bool($value);
    return "$value";
}

# Well-formed UTF-8 as text, else undef: noncharacters are text, and
# surrogates and code points past U+10FFFF are not.
sub text_of {
    my ($bytes) = @_;
    my $text = eval {
        no warnings;
        Encode::decode( 'utf8', $bytes, Encode::FB_CROAK() | Encode::LEAVE_SRC() );
    };
    return undef unless defined $text;
    return undef if $text =~ /[\x{D800}-\x{DFFF}]|[^\x{0}-\x{10FFFF}]/;
    return $text;
}

# An escaped pair, an escaped surrogate with no partner, or another escape.
my $HEX2    = qr/[0-9a-fA-F]{2}/;
my $ESCAPED = qr/(\\(?:u[dD][89abAB]$HEX2\\u[dD][c-fC-F]$HEX2|(u[dD][89a-fA-F]$HEX2)|.))/s;

# The value, or undef for text that is not JSON. JSON::PP refuses a
# surrogate with no partner, which reads as U+FFFD here.
sub read_json {
    my $text = lossy_text( $_[0] );
    $text =~ s/$ESCAPED/defined $2 ? '\ufffd' : $1/ge;
    return eval { JSON::PP->new->allow_nonref->decode($text) };
}

sub wire_error {
    my ($body) = @_;
    return undef unless defined $body && !ref $body;
    my $parsed = read_json($body);
    return undef unless ref($parsed) eq 'HASH';
    my $failure = $parsed->{error};
    return undef
      unless ref($failure) eq 'HASH'
      && defined $failure->{code}
      && !ref $failure->{code}
      && is_string( $failure->{code} );
    my $message = $failure->{message};
    return {
        code    => $failure->{code},
        message => ( defined $message && !ref $message && is_string($message) ) ? $message : '',
    };
}

sub _makefile_name {
    my ($file) = @_;
    my $fh;
    open( $fh, '<:raw', $file ) or return undef;
    while ( my $line = <$fh> ) {
        next unless defined text_of($line);
        my ( $quote, $name ) =
          $line =~ /\A\s*(?:WriteMakefile\s*\(\s*)?(['"]?)NAME\1\s*=>\s*(['"])(.+?)\2/ ? ( $2, $3 ) : ();
        next unless defined $name;

        # A double-quoted name that interpolates is not the literal one.
        next if '"' eq $quote && $name =~ /[\$\@\\]/;
        close($fh);
        return text_of($name);
    }
    close($fh);
    return undef;
}

sub header {
    my ( $raw, $name ) = @_;
    for ( my $i = 0 ; $i + 1 < @$raw ; $i += 2 ) {
        return $raw->[ $i + 1 ] if lc( $raw->[$i] ) eq $name;
    }
    return undef;
}

sub _digits {
    my ($v) = @_;
    return defined $v && !ref $v && $v =~ /\A[0-9]+\z/ ? 1 : 0;
}

# A character string goes out as its UTF-8; a byte string as it is.
sub _bytes {
    my ($s) = @_;
    my $out = defined $s ? "$s" : '';
    utf8::encode($out) if utf8::is_utf8($out);
    return $out;
}

# Bytes read as UTF-8, a malformed sequence replaced, as a reader would.
# Encode's strict UTF-8 replaces noncharacters too, which are text.
sub lossy_text {
    my ($s) = @_;
    my $text = defined $s ? "$s" : '';
    return $text if utf8::is_utf8($text);
    $text = Encode::decode( 'utf8', $text );
    $text =~ s/[\x{D800}-\x{DFFF}]|[^\x{0}-\x{10FFFF}]/\x{FFFD}/g;
    return $text;
}

sub _same {
    my ( $a, $b ) = @_;
    return 0 unless length($a) == length($b);
    my $diff = 0;
    $diff |= ord( substr( $a, $_, 1 ) ) ^ ord( substr( $b, $_, 1 ) ) for 0 .. length($a) - 1;
    return 0 == $diff ? 1 : 0;
}

sub _same_text {
    my ( $a, $b ) = @_;
    return !defined $b if !defined $a;
    return 0 if !defined $b;
    return "$a" eq "$b";
}

# A JSON string, as against a number the decoder handed back.
sub is_string {
    my ($v) = @_;
    require B;
    my $flags = B::svref_2object( \$v )->FLAGS;
    return ( $flags & B::SVp_POK() ) && !( $flags & ( B::SVp_IOK() | B::SVp_NOK() ) ) ? 1 : 0;
}

1;
