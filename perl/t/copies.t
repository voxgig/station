# RUN: prove -Ilib -It t/copies.t
#
# One station and one struct per process. A generated Perl SDK loads
# both by file path and an application loads them by name, in either
# order, and each case below runs in a fresh process.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Spec;
use File::Temp ();
use Test::More;

use Voxgig::Station;
use Voxgig::Station::Struct qw(struct_home);

my $HERE    = dirname( File::Spec->rel2abs(__FILE__) );
my $LIB     = File::Spec->catdir( dirname($HERE), 'lib' );
my $STATION = File::Spec->catfile( $LIB, 'Voxgig', 'Station.pm' );
my $STRUCTLIB = File::Spec->catdir( struct_home(), 'perl', 'lib' );
my $STRUCT    = File::Spec->catfile( $STRUCTLIB, 'Voxgig', 'Struct.pm' );
my $TM = File::Spec->catdir( dirname( dirname($HERE) ),
    'sdkgen-station', '.sdk', 'tm', 'perl', 'feature' );

# The payload carries no voxgig/plugin, so its station finds the one
# this process found.
$ENV{PLUGIN_HOME} //=
  dirname( dirname( dirname( dirname( $INC{'Voxgig/Plugin.pm'} ) ) ) );

# A feature folder as a generated SDK has it: the adapter, a base
# feature, and the vendored payload beside them.
my $SDK = File::Temp->newdir;
{
    open( my $in, '<', File::Spec->catfile( $TM, 'station_feature.pm' ) ) or die $!;
    my $src = do { local $/; <$in> };
    $src =~ s/ProjectName/Copies/g;
    open( my $out, '>', "$SDK/station_feature.pm" ) or die $!;
    print {$out} $src;
    close $out;
    open( my $base, '>', "$SDK/base_feature.pm" ) or die $!;
    print {$base} "package CopiesBaseFeature;\nsub new { return bless {}, \$_[0] }\n1;\n";
    close $base;
    symlink( File::Spec->catdir( $TM, 'station' ), "$SDK/station" ) or die $!;
}
my $FEATURE = "$SDK/station_feature.pm";

# Runs $code in a fresh perl and returns what it printed, with the
# number of "redefined" warnings it raised.
sub fresh {
    my ($code) = @_;
    my $prelude = 'my @W; BEGIN { $SIG{__WARN__} = sub { push @W, $_[0] } }'
      . ' END { print "|", scalar grep { /redefined/ } @W }';
    open( my $fh, '-|', $^X, '-e', "$prelude\n$code" ) or die "perl: $!";
    my $out = do { local $/; <$fh> };
    close $fh;
    is( $?, 0, 'the process exits cleanly' );
    my ( $said, $redefined ) = $out =~ /\A(.*)\|(\d+)\z/s;
    return ( $said, $redefined );
}

subtest 'station loaded by path, then by name, compiles once' => sub {
    my ( $said, $redefined ) = fresh(qq{
        require '$STATION';
        require Voxgig::Station;
        print \$INC{'Voxgig/Station.pm'};
    });
    is( $redefined, 0, 'nothing is redefined' );
    is( $said, $STATION, 'the name points at the copy loaded by path' );
};

subtest 'a struct an SDK loaded by path is the one station takes' => sub {
    my ( $said, $redefined ) = fresh(qq{
        require '$STRUCT';
        unshift \@INC, '$STRUCTLIB';
        require '$STATION';
        Voxgig::Station::Struct::structmod();
        print exists \$INC{'Voxgig/Struct.pm'} ? 'again' : 'once';
    });
    is( $redefined, 0, 'nothing is redefined' );
    is( $said, 'once', 'struct is not required again by name' );
};

subtest 'a struct station loaded by name is the one an SDK takes' => sub {
    my ( $said, $redefined ) = fresh(qq{
        unshift \@INC, '$STRUCTLIB';
        require '$STATION';
        Voxgig::Station::Struct::structmod();
        require Cwd;
        require( Cwd::abs_path('$STRUCT') );
        print \$INC{'Voxgig/Struct.pm'};
    });
    is( $redefined, 0, 'nothing is redefined' );
    is( $said, "$STRUCTLIB/Voxgig/Struct.pm", 'station took it by name' );
};

subtest 'an SDK keeps the station its application loaded' => sub {
    my ( $said, $redefined ) = fresh(qq{
        use lib '$LIB';
        require Voxgig::Station;
        require '$FEATURE';
        print \$INC{'Voxgig/Station.pm'};
    });
    is( $redefined, 0, 'nothing is redefined' );
    is( $said, $STATION, "the application's station is the one loaded" );
};

subtest 'an SDK alone loads its own copy, under the name too' => sub {
    my ( $said, $redefined ) = fresh(qq{
        require '$FEATURE';
        require Voxgig::Station;
        print \$INC{'Voxgig/Station.pm'}, ' ',
          ( CopiesStationFeature->new->{name} );
    });
    is( $redefined, 0, 'nothing is redefined' );
    like( $said, qr{\Q$TM\E.*Voxgig/Station\.pm station\z}, 'the vendored copy answers to its name' );
};

done_testing;
