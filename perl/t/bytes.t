# RUN: prove -Ilib -It t/bytes.t
#
# typescript/test/event.test.ts's 'http-event bytes', by way of
# ruby/test/bytes_test.rb, against what a perl SDK's transport returns: text
# HTTP::Tiny read in full, or the test feature's in-memory filehandle.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Spec;
use Test::More;

use lib File::Spec->catdir( dirname( File::Spec->rel2abs(__FILE__) ), 'lib' );
use StationTestIsolate;
use StationAttachKit;

use Voxgig::Station;

sub answering {
    my ($answer) = @_;
    my $seen = 0;
    return sub { return ( $answer->( ++$seen ), undef ) };
}

sub sizes {
    my ($st) = @_;
    return [ map { [ $_->{http}{status}, $_->{http}{bytes} ] } @{ http_events($st) } ];
}

sub fetched {
    my ( $h, $opctx ) = @_;
    my ( $res, $err ) = $h->fetch( 'https://h/x', { method => 'GET' }, $opctx );
    flunk( 'fetch: ' . $err ) if defined $err;
    return $res;
}

sub off_harness {
    my ($answer) = @_;
    my $st = attach_station( proxy => 'off' );
    return ( $st, StationAttachKit::Harness->new( $st, 'acme', answering($answer) ) );
}

attach_case 'bytes of a declared content-length are reported at once' => sub {
    my ( $st, $h ) =
      off_harness( sub { { status => 201, headers => { 'content-length' => '7' }, body => '' } } );

    fetched($h);
    is_deeply( sizes($st), [ [ 201, 7 ] ], 'what the response declares, not the body it holds' );
};

attach_case 'a declared length reads as parseInt reads it' => sub {
    my @declared = ( [ ' 12; x' => 12 ], [ '+3' => 3 ], [ '1e3' => 1 ], [ 'x' => 0 ], [ '' => 0 ] );
    my ( $st, $h ) = off_harness(
        sub {
            my ($n) = @_;
            return { status => 200, headers => { 'Content-Length' => $declared[ $n - 1 ][0] }, body => 'abc' };
        }
    );

    fetched($h) for @declared;
    is_deeply(
        sizes($st),
        [ map { [ 200, $_->[1] ] } @declared ],
        'whatever the name\'s case, and an unreadable one is none rather than the body'
    );
};

attach_case "bytes of text read in full are its octets, and the mock's are none" => sub {
    my $mock = do { open( my $fh, '<', \'not-used' ); $fh };
    my @bodies = ( "caf\xc3\xa9", "caf\xe9", "caf\x{e9}\x{2603}", $mock, undef );
    my ( $st, $h ) = off_harness(
        sub {
            my ($n) = @_;
            return { status => 200, headers => {}, body => $bodies[ $n - 1 ] };
        }
    );

    fetched($h) for @bodies;
    is_deeply(
        sizes($st),
        [ [ 200, 5 ], [ 200, 4 ], [ 200, 8 ], [ 200, 0 ], [ 200, 0 ] ],
        'bytes as they are, text as its UTF-8; a filehandle no response carried, and no body'
    );
};

attach_case "the response's event goes at once, before its operation's, and close adds none" => sub {
    my ( $st, $h ) = off_harness( sub { { status => 200, headers => {}, body => 'abc' } } );
    my $opctx = $h->op;
    $h->start($opctx);

    fetched( $h, $opctx );
    is_deeply( sizes($st), [ [ 200, 3 ] ], 'at once, the body read whole' );
    $h->done( $opctx, 'note', 'load' );
    my @kinds = map { $_->{kind} } @{ $st->events };
    is_deeply( [ @kinds[ -2, -1 ] ], [qw(http op)], "the response's event goes before its operation's" );

    $st->close;
    is_deeply( sizes($st), [ [ 200, 3 ] ], 'close reports nothing more' );
};

done_testing;
