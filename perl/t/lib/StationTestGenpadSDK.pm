package StationTestGenpadSDK;

# A fixture shaped as sdkgen generates a perl SDK without the station
# feature: the class registers nothing, and its config sits in a
# `<Name>Config` package beside it, behind `shared_config`.

use strict;
use warnings;

sub new {
    my ( $class, $options ) = @_;
    return bless { options => $options }, $class;
}

{

    package StationTestGenpadConfig;

    sub shared_config {
        return {
            main => {
                name    => 'StationTestGenpad',
                slug    => 'station-test-genpad',
                version => '0.2.0',
                target  => 'perl',
            },
        };
    }
}

1;
