# RUN: prove -Ilib -It t/payload.t
#
# The payload sdkgen-station vendors into a generated Perl SDK, copied
# away from every checkout and loaded by path as an SDK loads it. Each
# case runs in a fresh process with no *_HOME variable and perl's own
# @INC.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path qw(make_path remove_tree);
use File::Spec;
use File::Temp ();
use IPC::Open3 ();
use Test::More;

use Voxgig::Station::Struct qw(struct_home);

my $HERE    = dirname( File::Spec->rel2abs(__FILE__) );
my $PAYLOAD = File::Spec->catdir( dirname( dirname($HERE) ),
    'sdkgen-station', '.sdk', 'tm', 'perl', 'feature', 'station' );

# A generated SDK loads its own copy of struct by path before station.
my $STRUCT =
  File::Spec->catfile( struct_home(), 'perl', 'lib', 'Voxgig', 'Struct.pm' );

# Two levels down, so the bootstrap's sibling lookups land inside it.
sub copy_payload {
    my $top = File::Temp->newdir;
    my $dir = "$top/a/b";
    make_path($dir);
    system( 'cp', '-R', $PAYLOAD, "$dir/station" ) == 0 or die "cp: $?";
    return ( $top, "$dir/station" );
}

sub fresh {
    my ($code) = @_;
    local %ENV = %ENV;
    delete @ENV{qw(PLUGIN_HOME SEKRETO_HOME STRUCT_HOME PERL5LIB PERL5OPT)};
    my $pid = IPC::Open3::open3( my $in, my $out, undef, $^X, '-e', $code );
    close $in;
    my $said = do { local $/; <$out> };
    waitpid( $pid, 0 );
    return ( $? >> 8, $said );
}

sub load_station {
    my ($station) = @_;
    return fresh(qq{
        require '$STRUCT';
        require '$station/lib/Voxgig/Station.pm';
        \$ENV{PAYLOAD_TOKEN} = 'payload-token-value';
        my \$broker = Voxgig::Station::SecretBroker->new( [ { kind => 'env' } ] );
        my \$order = Voxgig::Station::Feature::resolveorder(
            { cache => {}, log => { order => { before => 'cache' } } } );
        my \$profile = Voxgig::Station::Profile::resolve_profile(
            {
                station  => 1,
                profiles => {
                    default => {
                        api => { pad => { options => { a => 1 } } },
                        sdk => { pad => { options => { b => 2 } } },
                    }
                }
            },
            'default'
        );
        print join( "\\n", \$INC{'Voxgig/Plugin.pm'}, \$INC{'Voxgig/Sekreto.pm'},
            \$broker->value( 'payload', 'payload.token' ),
            join( ' ', map { \$_->{name} } \@\$order ),
            join( ' ', sort keys %{ \$profile->{sdk}{pad}{options} } ) ), "\\n";
    });
}

# The bootstrap also looks on fixed paths, where a checkout would answer
# for a module the copy lacks.
sub fallbacks {
    my ($name) = @_;
    return grep { -e } map { "$_/$name/perl/lib/Voxgig/" . ucfirst($name) . '.pm' }
      qw(/workspace /workspace/voxgig);
}

subtest 'the payload loads with no checkout in reach' => sub {
    my ( $top, $station ) = copy_payload();
    my ( $exit, $said ) = load_station($station);
    is( $exit, 0, 'it loads' ) or diag $said;
    my ( $plugin, $sekreto, $value, $order, $options ) = split /\n/, $said;
    is( $plugin,  "$station/lib/Voxgig/Plugin.pm",  'plugin is the copy beside it' );
    is( $sekreto, "$station/lib/Voxgig/Sekreto.pm", 'sekreto is the copy beside it' );
    is( $value, 'payload-token-value', 'a secret resolves through them' );
    is( $order,   'log cache', 'a feature order runs on that plugin' );
    is( $options, 'b',         'and so does the option ladder' );
};

SKIP: {
    my @found = fallbacks('plugin');
    skip "a plugin checkout is on the bootstrap's fixed path: @found", 2 if @found;

    subtest 'a payload without plugin names plugin' => sub {
        my ( $top, $station ) = copy_payload();
        unlink "$station/lib/Voxgig/Plugin.pm" or die $!;
        remove_tree("$station/lib/Voxgig/Plugin");
        my ( $exit, $said ) = load_station($station);
        isnt( $exit, 0, 'it does not load' );
        like( $said, qr/^Voxgig::Station: Voxgig::Plugin not found - vendor it beside/m,
            'the message names plugin' );
        unlike( $said, qr/Voxgig::Sekreto not found/, 'and not sekreto' );
    };

    subtest 'a plugin that fails to load says why' => sub {
        my ( $top, $station ) = copy_payload();
        my $types = "$station/lib/Voxgig/Plugin/Types.pm";
        open( my $fh, '>', $types ) or die $!;
        print {$fh} qq{die "types will not load\\n";\n};
        close $fh;
        my ( $exit, $said ) = load_station($station);
        isnt( $exit, 0, 'it does not load' );
        like( $said, qr/^Voxgig::Station: Voxgig::Plugin did not load: types will not load/m,
            'the message gives plugin and its reason' );
    };
}

SKIP: {
    my @found = fallbacks('sekreto');
    skip "a sekreto checkout is on the bootstrap's fixed path: @found", 1 if @found;

    subtest 'a payload without sekreto names sekreto' => sub {
        my ( $top, $station ) = copy_payload();
        unlink "$station/lib/Voxgig/Sekreto.pm" or die $!;
        remove_tree("$station/lib/Voxgig/Sekreto");
        my ( $exit, $said ) = load_station($station);
        isnt( $exit, 0, 'it does not load' );
        like( $said, qr/^Voxgig::Station: Voxgig::Sekreto not found/m,
            'the message names sekreto' );
    };
}

done_testing;
