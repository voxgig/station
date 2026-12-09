# Every suite runs in a home of its own, so no proxy, token or user-level
# station.json on this machine takes part (station-attach.md 1).

import atexit
import os
import shutil
import tempfile

HOME = tempfile.mkdtemp(prefix='station-home-')
os.environ['HOME'] = HOME
os.environ.pop('VOXGIG_STATION_URL', None)
atexit.register(shutil.rmtree, HOME, True)
