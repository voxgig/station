# RUN: prove -Ilib -It t/
# RUN-SOME: perl -Ilib -It t/conform.t
#
# The station conformance suite: the pure-contract half of the design's
# (station.md 13) corpus, from spec/station.json, through voxgig/omni -
# the same file every port runs. Sections that need live SDK machinery
# (event correlation) live in t/station.t and the
# generated-SDK integration flow; the corpus carries what a port can
# prove with no SDK present.
#
# TWO EXPLICIT TABLES, and the tests are REGISTERED FROM THEM:
#
#   @DRIVERS  section name -> the subject that runs it. This is the
#             opt-in surface: a section runs if and only if it is here,
#             and because registration is derived from the table a
#             section named here cannot silently fail to execute.
#   @PENDING  section name -> a written REASON for not running it. An
#             entry here is a recorded decision, not an omission.
#
# `sections-covered` then closes the other direction: it reads
# spec/station.json DIRECTLY - not through the runner, which resolves and
# normalizes a named section and would hide one it never resolved - and
# asserts that (drivers + pending) EXACTLY equals the corpus's own
# section list. A section added to the corpus and not picked up here
# fails loudly instead of never running; a section renamed away from
# under a stale driver or a stale pending pin fails too.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Spec;
use JSON::PP ();
use Test::More;
use lib File::Spec->catdir( File::Basename::dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;

# Find the shared spec directory by walking up from this file.
sub specfile {
    my ($name) = @_;
    my $dir = dirname( File::Spec->rel2abs(__FILE__) );
    for ( 1 .. 8 ) {
        my $cand = File::Spec->catfile( $dir, 'spec', $name );
        return $cand if -e $cand;
        $dir = dirname($dir);
    }
    die "station: spec not found: $name";
}

# omni is a sibling checkout, not a published distribution (yet), so its
# lib is added to @INC by path (the sekreto port's idiom).
sub omnihome {
    my $here = dirname( File::Spec->rel2abs(__FILE__) );

    for my $cand (
        $ENV{OMNI_HOME},
        File::Spec->catdir( $here, '..', '..', '..', 'omni' ),
        File::Spec->catdir( $here, '..', '..', '..', '..', 'omni' ),
        '/workspace/omni',
        '/home/user/omni',
      )
    {
        next unless defined $cand;
        return $cand if -e File::Spec->catfile( $cand, 'spec', 'fib.json' );
    }

    die 'station: voxgig/omni not found - set OMNI_HOME';
}

BEGIN { unshift @INC, File::Spec->catdir( omnihome(), 'perl', 'lib' ) }

use Voxgig::Omni::Runner qw(makeRunner);
use Voxgig::Omni::Util qw(NULLMARK islist ismap);

# Voxgig::Station's bootstrap locates Voxgig::Sekreto (vendored, @INC,
# SEKRETO_HOME, or the sibling checkout); Voxgig::Station::Struct locates
# voxgig/struct the same way, lazily.
use Voxgig::Station qw(instance_ref);
use Voxgig::Station::Adapter qw(adapter_feature);
use Voxgig::Station::Allow qw(allow_check);
use Voxgig::Station::Construct qw(construct);
use Voxgig::Station::Descriptor qw(
  canonical_serialize envtoken normalize_descriptor secretname_of
);
use Voxgig::Station::Attach ();
use Voxgig::Station::Error qw(is_known_code);
use Voxgig::Station::Feature qw(
  checkfeatures checkpin featuresources mergefeatures resolveorder
);
use Voxgig::Station::Profile
  qw(block_of instance_options parse_config resolve_profile);
use Voxgig::Station::Secrets qw(fill placeholder_for substitute);
use Voxgig::Station::Shape qw(normalize_config validate_config);
use Voxgig::Station::Struct qw(struct_parse);

# Spec nulls arrive as omni's NULLMARK sentinel; restore them so a
# subject sees what the spec means.
sub denull {
    my ($val) = @_;
    return undef if defined $val && !ref $val && NULLMARK eq $val;
    return [ map { denull($_) } @$val ] if islist($val);
    if ( ismap($val) ) {
        my %out;
        $out{$_} = denull( $val->{$_} ) for keys %$val;
        return \%out;
    }
    return $val;
}

# --- declaration order, which a perl hash cannot keep ---
#
# 8.4's LAST tie-break is the order the config declared its features in.
# The canonical library gets that free from a JavaScript object and omni
# hands this port the entry as JSON::PP parsed it - a plain perl hash,
# whose key order perl randomises per hash. So the spec file is parsed a
# SECOND time with struct's own order-preserving reader, and each
# `feature` entry's authored `merged` map is indexed by the canonical
# serialization of its `in` value.
#
# A MISS IS AN ERROR, not a shrug: the fallback would be sorted keys,
# which happens to agree with the authored order in every entry of this
# section and would therefore pass by alphabetical accident while
# silently never testing the tie-break at all.
my %MERGED_ORDER;

sub mergedorder {
    if ( !%MERGED_ORDER ) {
        my $file = specfile('station.json');
        open( my $handle, '<', $file ) or die "station: cannot read $file";
        local $/ = undef;
        my $text = <$handle>;
        close($handle);

        my $parsed = struct_parse($text);
        my $set    = $parsed->{primary}{station}{feature}{set};
        for my $entry ( @{ ref($set) eq 'ARRAY' ? $set : [] } ) {
            next unless ref($entry) eq 'HASH' && ref( $entry->{in} ) eq 'HASH';
            next unless ref( $entry->{in}{merged} ) eq 'HASH';
            $MERGED_ORDER{ canonical_serialize( $entry->{in} ) } =
              $entry->{in}{merged};
        }
    }
    my ($vin) = @_;
    my $key = canonical_serialize($vin);
    my $merged = $MERGED_ORDER{$key};
    die 'station: no authored key order for feature entry: ' . $key
      unless defined $merged;
    return $merged;
}

# The `after` entry is its own outcome: `lost` or `refused` beside the rest.
sub degrade {
    my ($d) = @_;
    if ( exists $d->{open} ) {
        my $o = $d->{open};
        return Voxgig::Station::Attach::opening( $o->{proxy}, $o->{env}, $o->{token} );
    }
    if ( exists $d->{probe} ) {
        return Voxgig::Station::Attach::probe_request( $d->{probe}{token}, $d->{probe}{nonce} );
    }
    if ( exists $d->{handshake} ) {
        my $h = $d->{handshake};
        return Voxgig::Station::Attach::verdict( $h->{token}, $h->{nonce}, $h->{health} );
    }
    if ( exists $d->{route} ) {
        my $r = $d->{route};
        return Voxgig::Station::Attach::route( $r->{proxy}, $r->{link}, $r->{rung}, $r->{live} );
    }
    if ( exists $d->{aside} ) {
        return Voxgig::Station::Attach::aside( $d->{aside}{proxy}, $d->{aside}{rung} );
    }
    if ( exists $d->{after} ) {
        my $a = $d->{after};
        return Voxgig::Station::Attach::after( $a->{proxy}, $a->{rung}, $a->{attempt}, $a );
    }
    if ( exists $d->{reprobe} ) {
        return Voxgig::Station::Attach::reprobes( $d->{reprobe}{proxy}, $d->{reprobe}{ever} );
    }

    my @waits;
    my $wait = Voxgig::Station::Attach::BACKOFF_MIN;
    while ( @waits < $d->{backoff} ) {
        push @waits, $wait;
        $wait = Voxgig::Station::Attach::next_backoff($wait);
    }
    return \@waits;
}

sub envelope {
    my ($d) = @_;
    if ( exists $d->{answer} ) {
        my $ans = $d->{answer};
        return Voxgig::Station::Attach::answer_of( [ map { @$_ } @{ $ans->{headers} } ],
            $ans->{body} );
    }
    my $r    = $d->{request};
    my $body = $r->{body};
    $body = pack( 'H*', $body->{hex} ) if ref($body) eq 'HASH';
    my $sent = Voxgig::Station::Attach::envelope_of( $r->{url}, $r->{method}, $r->{headers},
        $body, $r->{carries} );
    return { gap => 'body' } unless defined $sent;

    my $forward = Voxgig::Station::Attach::forward_headers( $r->{session}, $r->{instance},
        $r->{corr}, $r->{grant}, $r->{redact}, $r->{credential} );
    return {
        headers  => Voxgig::Station::Attach::wire_headers( $r->{token}, '/v1/forward', $forward ),
        envelope => $sent,
    };
}

# One driver per section this port RUNS, keyed by the corpus section
# name. A LIST OF PAIRS rather than a hash, because a perl hash has no
# order and the table is meant to read in the order the sections do.
# One instance of a fake SDK, solo: one request through its transport, or one
# operation through its hooks. The events of that kind, less clock and corr.
sub events_of {
    my ($vin)   = @_;
    my $station = Voxgig::Station->new( { config => undef } );
    my $options = { apikey => '', feature => { station => { active => 1 } } };
    my $client  = { mode => 'test', features => [], options => $options };
    my $utility = {
        fetcher => sub {
            return ( { status => 200, headers => { 'content-length' => '0' } }, undef );
        }
    };
    my $config = {
        main    => { name => $vin->{plugin}, slug => $vin->{plugin}, version => '1.0.0' },
        feature => {},
        options => {},
        entity  => {},
    };
    my $ctx =
      { client => $client, utility => $utility, options => $options, config => $config };
    my $feature = adapter_feature( $station, {} );
    push @{ $client->{features} }, $feature;
    $feature->init( $ctx, { active => 1 } );

    my $kind = defined $vin->{http} ? 'http' : 'op';
    if ( 'http' eq $kind ) {
        $utility->{fetcher}
          ->( $ctx, $vin->{http}{url}, { method => $vin->{http}{method}, headers => {} } );
    }
    else {
        my $opctx = { op => { entity => $vin->{op}{entity}, name => $vin->{op}{name} } };
        for my $stage ( @{ $vin->{op}{stages} } ) {
            my ( $hook, $outcome ) = split /:/, $stage;
            $opctx->{result} = { ok => ( 'ok' eq $outcome ? 1 : 0 ) } if defined $outcome;
            $feature->$hook($opctx);
        }
    }

    my @shown;
    for my $e ( grep { $kind eq $_->{kind} } @{ $station->events } ) {
        my @keys = 'http' eq $kind ? qw(method host path status) : qw(entity op outcome);
        push @shown,
          {
            kind   => $e->{kind},
            plugin => $e->{plugin},
            api    => $e->{api},
            $kind  => { map { $_ => $e->{$kind}{$_} } @keys },
          };
    }
    $station->close;
    return \@shown;
}

# One request through a fake SDK's transport, the instance's credentials
# held by the broker before it binds: what the inner transport is handed,
# and what the SDK's own fetchdef and options hold after the request.
sub inject_of {
    my ($vin)   = @_;
    my $station = Voxgig::Station->new( { config => undef } );
    my $i       = 0;
    $station->_hoist( $vin->{plugin}, $_, $i++ ) for @{ $vin->{held} };
    my $options = $vin->{options};
    my $client  = { mode => $vin->{mode}, features => [], options => $options };
    my $sent;
    my $utility = {
        fetcher => sub {
            my ( $fctx, $url, $def ) = @_;
            my $json = JSON::PP->new->canonical;
            $sent = $json->decode(
                $json->encode( { url => $url, defurl => $def->{url}, headers => $def->{headers} } ) );
            return ( { status => 200, headers => { 'content-length' => '0' } }, undef );
        }
    };
    my $config = {
        %{ $vin->{config} },
        main    => { name => $vin->{plugin}, slug => $vin->{plugin}, version => '1.0.0' },
        feature => {},
        entity  => {},
    };
    my $ctx =
      { client => $client, utility => $utility, options => $options, config => $config };
    my $feature = adapter_feature( $station, {} );
    push @{ $client->{features} }, $feature;
    $feature->init( $ctx, { active => 1 } );

    my $fetchdef = $vin->{fetchdef};
    $utility->{fetcher}->( $ctx, $vin->{url}, $fetchdef );
    $station->close;
    return {
        sent => $sent,
        kept => {
            headers => $fetchdef->{headers},
            options => $ctx->{options},
            url     => $fetchdef->{url},
        },
    };
}

# A fake SDK whose features init in the order given, each wrapping the
# transport the one before it left, then each request as one operation: what
# reached the wire, and the http and op events station saw.
sub order_of {
    my ($vin)    = @_;
    my $station  = Voxgig::Station->new( { config => undef } );
    my @names    = @{ $vin->{features} };
    my @statuses = @{ $vin->{statuses} };
    my $sent     = 0;
    my $answer   = sub {
        return ( { status => $_[0], headers => { 'content-length' => '0' } }, undef );
    };
    my $options = { apikey => '', feature => { station => { active => 1 } } };
    my $client  = {
        mode     => ( ( grep { 'test' eq $_ } @names ) ? 'test' : 'live' ),
        features => [],
        options  => $options,
    };
    my $utility = {
        fetcher => sub {
            my $status = $sent < @statuses ? $statuses[$sent] : 200;
            $sent++;
            return $answer->($status);
        }
    };
    my $config = {
        main    => { name => $vin->{plugin}, slug => $vin->{plugin}, version => '1.0.0' },
        feature => {},
        options => {},
        entity  => {},
    };
    my $ctx =
      { client => $client, utility => $utility, options => $options, config => $config };
    my $feature = adapter_feature( $station, {} );
    push @{ $client->{features} }, map { 'station' eq $_ ? $feature : { name => $_ } } @names;

    for my $name (@names) {
        my $inner = $utility->{fetcher};
        if ( 'station' eq $name ) {
            eval { $feature->init( $ctx, { active => 1 } ); 1 } or do {
                my $err = $@;
                $station->close;
                die $err;
            };
        }
        elsif ( 'test' eq $name ) {
            $utility->{fetcher} = sub { return $answer->(200) };
        }
        elsif ( 'retry' eq $name ) {
            $utility->{fetcher} = sub {
                my ( $res, $err ) = $inner->(@_);
                for ( 1 .. 2 ) {
                    last if defined $err || 503 != $res->{status};
                    ( $res, $err ) = $inner->(@_);
                }
                return ( $res, $err );
            };
        }
        elsif ( 'cache' eq $name ) {
            my %memo;
            $utility->{fetcher} = sub {
                my $url = $_[1];
                $memo{$url} //= [ $inner->(@_) ];
                return @{ $memo{$url} };
            };
        }
    }

    for ( 1 .. $vin->{requests} ) {
        my $opctx = { client => $client, op => { entity => 'note', name => 'list' } };
        $feature->PrePoint($opctx);
        my ($res) = $utility->{fetcher}
          ->( $opctx, 'https://api.example.com/v1/notes', { method => 'GET', headers => {} } );
        $opctx->{result} = { ok => ( $res->{status} < 400 ? 1 : 0 ) };
        $feature->PreDone($opctx);
    }

    my @events = map {
        'http' eq $_->{kind}
          ? { kind => 'http', status  => $_->{http}{status} }
          : { kind => 'op',   outcome => $_->{op}{outcome} }
    } grep { 'http' eq $_->{kind} || 'op' eq $_->{kind} } @{ $station->events };
    $station->close;
    return { sent => $sent, events => \@events };
}

# A text through the scrub, the held values hoisted; or one request through a
# fake SDK's transport, its credential hoisted before it binds, that fails
# quoting the URLs it was handed, and a header where one is named, or answers:
# the error the SDK sees, the http and error events, and whether every event
# reads clean.
sub scrub_of {
    my ($vin) = @_;
    my $station = Voxgig::Station->new( { config => undef } );
    if ( exists $vin->{text} ) {
        my $i = 0;
        $station->_hoist( 'held' . $i++, $_ ) for @{ $vin->{held} };
        my $out = $station->redact( $vin->{text} );
        $station->close;
        return $out;
    }
    my $answer = $vin->{answer};
    $station->_hoist( $vin->{plugin}, $vin->{apikey} ) if exists $vin->{apikey};
    my $options =
      exists $vin->{options} ? $vin->{options} : { feature => { station => { active => 1 } } };
    my $client  = { mode => 'live', features => [], options => $options };
    my $utility = {
        fetcher => sub {
            my ( $fctx, $url, $def ) = @_;
            if ( $answer->{fail} ) {
                my $quote = $answer->{quote};
                my $quoted = defined $quote ? " $quote: $def->{headers}{$quote}" : '';
                return ( undef, "failed: GET $url ($def->{url})$quoted" );
            }
            return (
                {
                    status  => $answer->{status},
                    body    => $answer->{body},
                    headers => { 'content-length' => length( $answer->{body} ) . '' },
                },
                undef
            );
        }
    };
    my $config = {
        feature => {},
        options => { server => {}, auth => { prefix => 'Bearer' } },
        %{ $vin->{config} // {} },
        main   => { name => $vin->{plugin}, slug => $vin->{plugin}, version => '1.0.0' },
        entity => {},
    };
    my $ctx =
      { client => $client, utility => $utility, options => $options, config => $config };
    my $feature = adapter_feature( $station, {} );
    push @{ $client->{features} }, $feature;
    $feature->init( $ctx, { active => 1 } );

    my $err;
    my $ok = eval {
        my ( undef, $failure ) = $utility->{fetcher}->( $ctx, $vin->{url}, $vin->{fetchdef} );
        $err = "$failure" if defined $failure;
        1;
    };
    $err = "$@" unless $ok;
    my $every  = JSON::PP->new->canonical->allow_blessed->convert_blessed->encode( $station->events );
    my @events = map {
        'http' eq $_->{kind}
          ? { kind => 'http',  status  => $_->{http}{status} }
          : { kind => 'error', message => $_->{err}{message} }
    } grep { 'http' eq $_->{kind} || 'error' eq $_->{kind} } @{ $station->events };
    my $out = {
        events => \@events,
        clean  => ( $every eq $station->redact($every) ? JSON::PP::true : JSON::PP::false ),
    };
    $out->{err} = $err if defined $err;
    $station->close;
    return $out;
}

# One request through a fake SDK's transport with no proxy anywhere, the
# instance's block in the station's profile: how many requests reached the
# wire, the error the SDK gets back, and the http and error events.
sub solo_of {
    my ($vin) = @_;
    my $station = Voxgig::Station->new(
        {
            proxy  => $vin->{proxy},
            config => {
                station  => 1,
                profiles => { default => { sdk => { $vin->{plugin} => $vin->{block} // {} } } },
            },
        }
    );
    my $options = { feature => { station => { active => 1 } } };
    my $client  = { mode => $vin->{mode}, features => [], options => $options };
    my $sent    = 0;
    my $utility = { fetcher => sub { $sent++; return ( { status => 200 }, undef ) } };
    my $config  = {
        main    => { name => $vin->{plugin}, slug => $vin->{plugin}, version => '1.0.0' },
        feature => {},
        options => $vin->{auth} ? { server => {}, auth => { prefix => 'Bearer' } } : { server => {} },
        entity  => {},
    };
    my $ctx = {
        client  => $client,
        utility => $utility,
        options => $options,
        config  => $config,
        ( defined $vin->{op} ? ( op => $vin->{op} ) : () ),
    };
    my $feature = adapter_feature( $station, {} );
    push @{ $client->{features} }, $feature;
    $feature->init( $ctx, { active => 1 } );

    my $err;
    my $ok = eval {
        my ( undef, $failure ) =
          $utility->{fetcher}->( $ctx, $vin->{url}, { method => 'GET', headers => {} } );
        $err = "$failure" if defined $failure;
        1;
    };
    $err = "$@" unless $ok;
    my @events = map {
        'http' eq $_->{kind}
          ? { kind => 'http', status => $_->{http}{status} }
          : { kind => 'error', code => $_->{err}{code}, message => $_->{err}{message} }
    } grep { 'http' eq $_->{kind} || 'error' eq $_->{kind} } @{ $station->events };
    my $out = { sent => $sent, events => \@events };
    $out->{err} = $err if defined $err;
    $station->close;
    return $out;
}

my @DRIVERS = (
    [
        secretname => sub {
            my ($vin) = @_;
            my $secretname = secretname_of( $vin->{slug}, $vin->{index} // 0,
                denull( $vin->{secret} ), denull( $vin->{option} ) );
            return {
                envtoken   => envtoken( $vin->{slug} ),
                secretname => $secretname,
                envkey     => Voxgig::Sekreto::envkey($secretname),
            };
        }
    ],

    [ placeholder => sub { return placeholder_for( $_[0] ) } ],

    [
        substitute => sub {
            my ($vin) = @_;
            return substitute( $vin->{url}, $vin->{headers}, $vin->{placeholder},
                $vin->{value} );
        }
    ],

    [
        construct =>
          sub { return construct( denull( $_[0] ), placeholder_for( $_[0]{plugin} ) ) }
    ],

    [
        fill => sub {
            my ($vin) = @_;
            return fill( denull( $vin->{place} ), $vin->{placeholder}, $vin->{url},
                $vin->{defurl}, denull( $vin->{headers} ) );
        }
    ],

    [
        allow => sub {
            my ($vin) = @_;
            return allow_check( denull( $vin->{allow} ), $vin->{op}, $vin->{method} );
        }
    ],

    [
        descriptor => sub {
            my ($vin) = @_;
            my ($descriptor) =
              normalize_descriptor( denull( $vin->{config} ), $vin->{feature} );
            return $descriptor;
        }
    ],

    [
        descriptorwarnings => sub {
            my ($vin) = @_;
            my ( undef, $warnings ) =
              normalize_descriptor( denull( $vin->{config} ), $vin->{feature} );
            return scalar @$warnings;
        }
    ],

    [ canonical => sub { return canonical_serialize( denull( $_[0] ) ) } ],

    # Normalize, then validate (design station.md 4.2). The entry is a
    # RAW config in, and either the normalized output or the expected
    # error out - the two steps are ONE pipeline, and a port that splits
    # them is free to validate the wrong form.
    [
        config => sub {
            my $raw =
              ref $_[0] ? denull( $_[0] ) : parse_config( $_[0] );
            return validate_config( normalize_config($raw) );
        }
    ],

    # The 3.3 merge, and the whole of this port's profile contract. A
    # `ref` asks for the options that named instance is constructed with.
    [
        instance => sub {
            my ($vin) = @_;
            my $profile = resolve_profile( denull( $vin->{config} ), $vin->{profile} );
            return $profile unless defined $vin->{ref};
            return instance_options( block_of( $profile, $vin->{ref} ),
                denull( $vin->{opts} ) );
        }
    ],

    # 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
    # rather than driver-shaped even though it decides a registry key.
    [ instanceref => sub { return instance_ref( $_[0]{api}, $_[0]{opts} ) } ],

    # 8's pure half: the three-level merge with its depth boundary, the
    # 8.4 order resolution, and the 8.5 option checker. ONE driver, THREE
    # entry shapes - `check` selects the checker, `merged` the resolver,
    # anything else the merge - because a port that guessed from looser
    # cues would run the wrong subject on a mistyped entry.
    [
        feature => sub {
            my ($vin) = @_;
            if ( defined $vin->{check} ) {
                my $faults = checkfeatures( denull( $vin->{check} ),
                    { features => denull( $vin->{features} ) } );
                my @keys = ( qw(code feature key), $vin->{message} ? 'message' : () );
                return [
                    map {
                        my $f = $_;
                        +{ map { exists $f->{$_} ? ( $_ => $f->{$_} ) : () } @keys }
                    } @$faults
                ];
            }
            if ( defined $vin->{merged} ) {
                my $ordered = resolveorder( mergedorder($vin) );
                checkpin($ordered);
                return [ map { $_->{name} } @$ordered ];
            }
            return mergefeatures(
                featuresources(
                    denull( $vin->{base} ), denull( $vin->{overlay} ),
                    $vin->{api},            $vin->{ref}
                )
            );
        }
    ],

    [ errors => sub { return is_known_code( $_[0] ) } ],

    [ event => sub { return events_of( denull( $_[0] ) ) } ],

    [ inject => sub { return inject_of( denull( $_[0] ) ) } ],
    [ order  => sub { return order_of( denull( $_[0] ) ) } ],
    [ scrub  => sub { return scrub_of( denull( $_[0] ) ) } ],
    [ solo   => sub { return solo_of( denull( $_[0] ) ) } ],

    [ degrade  => sub { return degrade( denull( $_[0] ) ) } ],
    [ envelope => sub { return envelope( denull( $_[0] ) ) } ],
    [
        redact => sub {
            my $d     = denull( $_[0] );
            my $value = $d->{value};
            return Voxgig::Station::Attach::placed( $d->{rung}, $d->{url}, $d->{headers},
                $d->{placeholder}, defined $value ? $value : '', $d->{carries} );
        }
    ],
);

# The sections this port deliberately does NOT run, with the reason - an
# entry here is a decision, not an omission, and the only sanctioned way
# to not run one.
my @PENDING = ();

plan tests => 1 + scalar(@DRIVERS);

# Section completeness: the sections run plus the explicit PENDING list
# must EXACTLY cover what spec/station.json carries. Read as raw JSON
# rather than through the runner, which resolves a named section and
# would hide one it never resolved.
subtest 'sections-covered' => sub {
    plan tests => 1;

    my $file = specfile('station.json');
    open( my $handle, '<', $file ) or die "station: cannot read $file";
    local $/ = undef;
    my $text = <$handle>;
    close($handle);

    my $spec = JSON::PP->new->decode($text);
    my @present = sort keys %{ $spec->{primary}{station} };
    my @covered = sort map { $_->[0] } ( @DRIVERS, @PENDING );

    is_deeply( \@covered, \@present, 'every corpus section is run or pinned' );
};

# JSON is UTF-8, and omni's reader takes the file as bytes, so the corpus
# is decoded here and handed over parsed.
my $R = makeRunner(
    do {
        open( my $handle, '<:raw', specfile('station.json') )
          or die "station: cannot read the corpus: $!";
        local $/ = undef;
        JSON::PP->new->utf8->decode(<$handle>);
    }
)->('station');

my $spec   = $R->{spec};
my $runset = $R->{runset};

for my $row (@DRIVERS) {
    my ( $section, $subject ) = @$row;
    subtest $section => sub {
        plan tests => 1;

        # A renamed section would otherwise match nothing and pass.
        if ( !defined $spec->{$section} ) {
            fail( 'corpus section missing: ' . $section );
            return;
        }

        my $ok = eval { $runset->( $spec->{$section}, $subject ); 1 };
        if ($ok) {
            pass($section);
        }
        else {
            fail($section);
            diag("$@");
        }
    };
}
