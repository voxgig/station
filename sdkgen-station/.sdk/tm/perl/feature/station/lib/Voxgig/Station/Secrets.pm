package Voxgig::Station::Secrets;

# The secret broker (design station.md 5): sekreto resolves, station
# places. The broker holds resolved values privately - they never enter
# options, events, or captures; the SDK sees only the placeholder.
#
# A port of typescript/src/secrets.ts, which is canonical. Voxgig::Sekreto
# and Voxgig::Sekreto::Plugins are located and loaded by Voxgig::Station's
# bootstrap before this module is used (vendored side-by-side, @INC,
# SEKRETO_HOME, or a sibling checkout).

use strict;
use warnings;

use File::Spec ();
use MIME::Base64 ();
use Scalar::Util qw(blessed);

use Voxgig::Station::Error ();

use Exporter 'import';
our @EXPORT_OK = qw(basic_composite encode_query_value fill holds placeholder_for substitute);

# Keyed by INSTANCE (design station.md 7.2). Two live instances of one
# api must have distinct placeholders or the injection seam cannot tell
# which credential a header wants. For an untagged instance this IS the
# api slug, so the single-instance case is unchanged to the byte.
sub placeholder_for {
    my ($name) = @_;
    return '[station:' . ( defined $name ? $name : '' ) . ']';
}

# A Basic credential's one value: the Base64 of the first, a colon and the
# second.
sub basic_composite {
    my ( $first, $second ) = @_;
    my $pair = $first . ':' . $second;
    utf8::encode($pair) if utf8::is_utf8($pair);
    return MIME::Base64::encode_base64( $pair, '' );
}

# Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case
# %XX. A byte string, such as a value read from the environment, is
# already UTF-8.
sub encode_query_value {
    my ($value) = @_;
    my $bytes = defined $value ? "$value" : '';
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    $bytes =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord($1))/ge;
    return $bytes;
}

sub _match_at {
    my ( $text, $at, $end, $placeholder ) = @_;
    my $i = $at;
    for my $ch ( split //, $placeholder ) {
        if ( $i < $end && substr( $text, $i, 1 ) eq $ch ) {
            $i++;
            next;
        }
        if (   $i + 3 <= $end
            && '%' eq substr( $text, $i, 1 )
            && substr( $text, $i + 1, 2 ) =~ /\A[0-9A-Fa-f]{2}\z/
            && hex( substr( $text, $i + 1, 2 ) ) == ord($ch) ) {
            $i += 3;
            next;
        }
        return -1;
    }
    return $i - $at;
}

# The placeholder becomes the value in header values and in the URL
# query, where an SDK percent-encodes it (any hex case) and the value is
# encoded in turn. The path and fragment are never touched; the headers
# are a copy.
sub substitute {
    my ( $url, $headers, $placeholder, $value ) = @_;
    my $out = { %{ ref($headers) eq 'HASH' ? $headers : {} } };
    return { url => $url, headers => $out } if '' eq $placeholder;

    for my $h ( keys %$out ) {
        my $v = $out->{$h};
        next unless defined $v && !ref $v && 0 <= index( $v, $placeholder );
        $out->{$h} = join( $value, split( /\Q$placeholder\E/, $v, -1 ) );
    }

    my $q    = index( $url, '?' );
    my $hash = index( $url, '#' );
    return { url => $url, headers => $out }
      if -1 == $q || ( -1 != $hash && $hash < $q );
    my $end     = -1 == $hash ? length($url) : $hash;
    my $encoded = encode_query_value($value);
    my $query   = '';
    for ( my $i = $q + 1 ; $i < $end ; ) {
        my $n = _match_at( $url, $i, $end, $placeholder );
        if ( 0 < $n ) {
            $query .= $encoded;
            $i += $n;
        }
        else {
            $query .= substr( $url, $i, 1 );
            $i++;
        }
    }
    return {
        url     => substr( $url, 0, $q + 1 ) . $query . substr( $url, $end ),
        headers => $out,
    };
}

sub holds {
    my ( $url, $headers, $placeholder ) = @_;
    return 0 if !defined $placeholder || '' eq $placeholder;
    for my $v ( values %{ ref($headers) eq 'HASH' ? $headers : {} } ) {
        return 1 if defined $v && !ref $v && 0 <= index( $v, $placeholder );
    }
    $url = defined $url ? "$url" : '';
    my $q    = index( $url, '?' );
    my $hash = index( $url, '#' );
    return 0 if -1 == $q || ( -1 != $hash && $hash < $q );
    my $end = -1 == $hash ? length($url) : $hash;
    for ( my $i = $q + 1 ; $i < $end ; $i++ ) {
        return 1 if 0 < _match_at( $url, $i, $end, $placeholder );
    }
    return 0;
}

# The placeholder where the SDK placed no credential (design station.md
# 5.3), by the proxy's rules. The headers are a copy.
sub fill {
    my ( $place, $placeholder, $url, $defurl, $headers ) = @_;
    my $out    = { %{ ref($headers) eq 'HASH' ? $headers : {} } };
    my $filled = { url => $url, headers => $out };
    $filled->{defurl} = $defurl if defined $defurl;
    return $filled
      if ref($place) ne 'HASH'
      || holds( $url, $out, $placeholder )
      || ( defined $defurl && !ref $defurl && holds( $defurl, undef, $placeholder ) );

    my $in   = defined $place->{in}   ? $place->{in}   : 'header';
    my $name = defined $place->{name} ? $place->{name} : '';
    if ( 'query' eq $in ) {
        $filled->{url} = _fill_query( $url, $name, $placeholder );
        $filled->{defurl} = _fill_query( $defurl, $name, $placeholder )
          if defined $defurl && !ref $defurl;
        return $filled;
    }

    if ( 'cookie' eq $in ) {
        my $pair = $name . '=' . $placeholder;
        my ($at) = grep { 'cookie' eq lc $_ } sort keys %$out;
        if ( !defined $at ) {
            $out->{cookie} = $pair;
            return $filled;
        }
        my $jar = defined $out->{$at} && !ref $out->{$at} ? $out->{$at} : '';
        for my $cookie ( split /;/, $jar, -1 ) {
            ( my $trimmed = $cookie ) =~ s/\A\s+|\s+\z//g;
            return $filled if ( ( split /=/, $trimmed, -1 )[0] // '' ) eq $name;
        }
        $out->{$at} = '' eq $jar ? $pair : $jar . '; ' . $pair;
        return $filled;
    }

    my $lower = lc $name;
    my @same  = grep { $lower eq lc $_ } keys %$out;
    return $filled
      if grep { defined $out->{$_} && !ref $out->{$_} && '' ne $out->{$_} } @same;
    delete @$out{@same};
    my $prefix = defined $place->{prefix} ? $place->{prefix} : '';
    $out->{$lower} = '' eq $prefix ? $placeholder : $prefix . ' ' . $placeholder;
    return $filled;
}

# The query separator follows the proxy's: none after a bare `?`.
sub _fill_query {
    my ( $url, $name, $placeholder ) = @_;
    my $hash = index( $url, '#' );
    my $end  = -1 == $hash ? length($url) : $hash;
    my $q    = index( substr( $url, 0, $end ), '?' );
    if ( -1 != $q ) {
        for my $pair ( split /&/, substr( $url, $q + 1, $end - $q - 1 ), -1 ) {
            my $cut = index( $pair, '=' );
            my $key = _form_decode( -1 == $cut ? $pair : substr( $pair, 0, $cut ) );
            return $url if defined $key && $key eq $name;
        }
    }
    my $sep = -1 == $q ? '?' : $q == $end - 1 ? '' : '&';
    return substr( $url, 0, $end )
      . $sep
      . encode_query_value($name) . '='
      . encode_query_value($placeholder)
      . substr( $url, $end );
}

# A malformed escape decodes to nothing, as decodeURIComponent refuses it.
sub _form_decode {
    my ($text) = @_;
    my $bytes = $text;
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    $bytes =~ tr/+/ /;
    return undef if $bytes =~ /%(?![0-9A-Fa-f]{2})/;
    $bytes =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return utf8::decode($bytes) ? $bytes : undef;
}

# Every form of every value is matched against the original text and the
# union of the matches redacted, so no replacement can hide another form.
sub _redact_values {
    my ( $text, $values ) = @_;
    my @forms = map { ( $_, encode_query_value($_) ) }
      grep { defined $_ && '' ne $_ } @$values;
    my $reach = sub {
        my ($at) = @_;
        my $end = $at;
        for my $form (@forms) {
            my $len = length $form;
            $end = $at + $len
              if $at + $len > $end && substr( $text, $at, $len ) eq $form;
        }
        return $end;
    };

    my $out = '';
    my $i   = 0;
    while ( $i < length $text ) {
        my $stop = $reach->($i);
        if ( $stop == $i ) {
            $out .= substr( $text, $i, 1 );
            $i++;
            next;
        }
        for ( my $j = $i + 1 ; $j < $stop ; $j++ ) {
            my $end = $reach->($j);
            $stop = $end if $end > $stop;
        }
        $out .= '[redacted]';
        $i = $stop;
    }
    return $out;
}

# The text of a store's file, undef where it is absent.
sub slurp {
    my ( $kind, $file ) = @_;
    if ( open( my $handle, '<', $file ) ) {
        local $/ = undef;
        my $text = <$handle>;
        return $text // '' if close($handle);
    }
    elsif ( $!{ENOENT} || $!{ENOTDIR} ) {
        return undef;
    }
    return Voxgig::Sekreto::fail("sekreto: $kind provider cannot read $file: $!");
}

# sekreto's `dotenv` and `file` stores, with the read checked: its Perl
# port opens a folder as a file, and takes any read that fails for an empty
# one. A definition named for a built-in kind replaces it.
sub stores {
    return (
        Voxgig::Sekreto::Providers::providerplugin( 'dotenv',
            sub { Voxgig::Station::Secrets::Dotenv->new( $_[0]{file} || '.env', $_[0]{prefix} ) } ),
        Voxgig::Sekreto::Providers::providerplugin( 'file',
            sub { Voxgig::Station::Secrets::File->new( $_[0]{dir} || '', $_[0]{prefix} ) } ),
    );
}

{

    package Voxgig::Station::Secrets::Dotenv;

    our @ISA = ('Voxgig::Sekreto::Providers::Dotenv');

    sub load {
        my ($self) = @_;
        return $self->{values} //= Voxgig::Sekreto::parsedotenv(
            Voxgig::Station::Secrets::slurp( 'dotenv', $self->{file} ) );
    }
}

{

    package Voxgig::Station::Secrets::File;

    our @ISA = ('Voxgig::Sekreto::Providers::File');

    sub lookup {
        my ( $self, $name ) = @_;
        my $key  = Voxgig::Sekreto::envkey( $name, $self->{prefix} );
        my $text = Voxgig::Station::Secrets::slurp( 'file', File::Spec->catfile( $self->{dir}, $key ) );
        $text =~ s/\r?\n\z// if defined $text;
        return $text;
    }
}

package Voxgig::Station::SecretBroker;

use Hash::Util::FieldHash ();

# Inside-out: the state is keyed by the broker, so a dump of the broker, or
# of anything that holds it, shows no held value.
Hash::Util::FieldHash::fieldhash my %STATE;

sub new {
    my ( $class, $providers ) = @_;
    my $self = bless {}, $class;
    $STATE{$self} = {

        # allplugins, because the profile, not station, chooses the chain:
        # sekreto keeps every kind but dotenv/env/file/memory behind a plugin
        # definition the caller passes in, so without it a profile naming
        # hashicorp or minivault fails at open() with "unknown provider kind".
        sekreto => Voxgig::Sekreto->new(
            {
                plugins   => [ @{ Voxgig::Sekreto::Plugins::allplugins() }, Voxgig::Station::Secrets::stores() ],
                providers => $providers,
            }
        ),

        # Resident credentials construction took out, by instance and
        # position (design station.md 3.6).
        overrides => {},
        cache     => {},

        # Every value this broker ever held, for the exact-value scrub.
        held => [],
    };
    return $self;
}

sub hoist {
    my ( $self, $name, $value, $index ) = @_;
    $STATE{$self}{overrides}{$name}[ $index // 0 ] = $value;
    $self->hold($value);
    return;
}

sub hoisted {
    my ( $self, $name, $index ) = @_;
    my $held = $STATE{$self}{overrides}{$name};
    return $held && defined $held->[ $index // 0 ] ? 1 : 0;
}

# A value the scrub keeps out of events and errors, never placed.
sub hold {
    my ( $self, $value ) = @_;
    return unless defined $value && !ref $value && '' ne $value;
    my $held = $STATE{$self}{held};
    push @$held, $value unless grep { $_ eq $value } @$held;
    return;
}

# Resolve the value for an instance's secret name. Misses and store errors
# keep sekreto's distinction (design station.md 5.2): a miss is
# station_secret_no_value, a store that could not answer is
# station_secret_error with sekreto's message intact - and never a retry
# against a weaker store (sekreto owns the chain).
# OVERRIDES ARE KEYED BY INSTANCE; THE RESOLUTION CACHE IS KEYED BY
# SECRET NAME (design station.md 5.3). A hoisted credential belongs to
# the one instance it was resident in, but a resolved VALUE belongs to
# the name it was resolved for - so several instances sharing one
# api-level `secret` cost one lookup rather than one each, and every
# per-request client an auto-tagged create() produces shares the
# declared instance's entry instead of re-resolving.
#
# Keying the cache by instance instead is the defect this replaces: at
# 26 instances over 20 apis it turns one store round-trip into 26.
sub value {
    my ( $self, $instance, $name, $index ) = @_;

    my $held = $STATE{$self}{overrides}{$instance};
    my $override = $held ? $held->[ $index // 0 ] : undef;
    return $override if defined $override;

    my $cached = $STATE{$self}{cache}{$name};
    return $cached if defined $cached;

    my $value = eval { $STATE{$self}{sekreto}->get($name) };
    if ( my $err = $@ ) {
        my $msg = "$err";
        if ( Scalar::Util::blessed($err)
            && $err->isa('Voxgig::Sekreto::SekretoError')
            && 0 <= index( $msg, 'unknown secret' ) ) {
            Voxgig::Station::Error::fail( 'station_secret_no_value',
                'no store had "' . $name . '" for plugin "' . $instance . '"' );
        }
        Voxgig::Station::Error::fail( 'station_secret_error', $msg );
    }

    $STATE{$self}{cache}{$name} = $value;
    $self->hold($value);
    return $value;
}

# Exact-value scrub, deliberately WITHOUT sekreto's four-character
# readability floor (design station.md 7 as revised): on boundaries where
# the promise is absolute, every held value is scrubbed whatever its
# length. sekreto's own redactall runs after, covering values resolved by
# the underlying instance that station never held; run first, its
# raw-value replacement could split an encoded form.
sub scrub {
    my ( $self, $text ) = @_;
    my $out = Voxgig::Station::Secrets::_redact_values(
        defined $text ? "$text" : '',
        $STATE{$self}{held}
    );
    return $STATE{$self}{sekreto}->redactall($out);
}

# Drop caches so the next resolve asks the stores again (rotation support
# rides on sekreto's refresh, design station.md 5.3).
sub refresh {
    my ($self) = @_;
    $STATE{$self}{cache} = {};
    $STATE{$self}{sekreto}->refresh if $STATE{$self}{sekreto}->can('refresh');
    return;
}

1;
