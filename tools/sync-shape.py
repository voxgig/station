#!/usr/bin/env python3
"""Mirror spec/config-shape.json into the shipped copies of the ports that
install outside a checkout: the two npm packages and the python, ruby and
php packages.

None of them carries `spec/`, so a runtime read of it works in the repo and
breaks in a consumer - and validateConfig runs at open(), not just under
test. The python, ruby and php copies are the file itself, byte for byte,
read as package data. typescript/test/shape.test.ts,
javascript/test/shape.test.js, python's test_station.py, ruby's
station_test.rb and php's run.php fail on drift.
"""
import json
import os
import shutil

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, 'spec', 'config-shape.json')
OUT = os.path.join(ROOT, 'typescript', 'src', 'config-shape.ts')
JS_OUT = os.path.join(ROOT, 'javascript', 'src', 'config-shape.js')
PY_OUT = os.path.join(ROOT, 'python', 'voxgig_station', 'config-shape.json')
RB_OUT = os.path.join(ROOT, 'ruby', 'lib', 'voxgig_station', 'config-shape.json')
PHP_OUT = os.path.join(ROOT, 'php', 'src', 'config-shape.json')

HEADER = '''
export const CONFIG_SHAPE: any = '''

JS_HEADER = '''
module.exports.CONFIG_SHAPE = '''


def main() -> None:
    with open(SRC) as f:
        shape = json.load(f)
    for out, header in ((OUT, HEADER), (JS_OUT, JS_HEADER)):
        with open(out, 'w') as f:
            f.write(header + json.dumps(shape, indent=2) + '\n')
        print('sync-shape: wrote ' + os.path.relpath(out, ROOT))
    for out in (PY_OUT, RB_OUT, PHP_OUT):
        shutil.copyfile(SRC, out)
        print('sync-shape: wrote ' + os.path.relpath(out, ROOT))


if __name__ == '__main__':
    main()
