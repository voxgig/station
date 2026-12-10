package StationTestIsolate;

# Every suite runs in a home of its own, so no proxy, token or user-level
# station.json on this machine takes part (station-attach.md 1). Loaded
# before any Station is built, and removed when the run ends.

use strict;
use warnings;

use File::Temp ();

our $HOME;

BEGIN {
    $HOME = File::Temp::tempdir( 'station-home-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    $ENV{HOME} = $HOME;
    delete $ENV{VOXGIG_STATION_URL};
}

1;
