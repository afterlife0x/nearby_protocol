#!/usr/bin/env python3
"""Check this checkout, including the actual completion of asynchronous tests."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
NAME = 'nearby_protocol'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--offline', action='store_true', help='Require pre-populated caches')
    args = parser.parse_args()
    env = dict(os.environ, DART_SUPPRESS_ANALYTICS='true')
    env.pop('FLUTTER_ROOT', None)
    offline = ['--offline'] if args.offline else []

    def run(*cmd, cwd=ROOT, expect=None, timeout=600):
        print('+', *cmd, flush=True)
        result = subprocess.run(cmd, check=True, env=env, cwd=cwd,
                                stdout=subprocess.PIPE if expect else None,
                                timeout=timeout, text=True)
        if expect:
            print(result.stdout, end='', flush=True)
            if expect not in result.stdout.splitlines():
                raise SystemExit('Missing completion marker: ' + expect)

    run('dart', 'pub', 'get', '--enforce-lockfile', *offline)
    config = json.loads((ROOT / '.dart_tool/package_config.json').read_text())
    packages = {p['name'] for p in config['packages']}
    if NAME not in packages or 'flutter' in packages:
        raise SystemExit('Expected a standalone Dart SDK')
    run('dart', 'analyze', '--fatal-infos')
    run('dart', 'format', '--output=none', '--set-exit-if-changed', 'lib', 'example', 'test')
    run('dart', 'example/exchange.dart')
    with tempfile.TemporaryDirectory(prefix=NAME + '-') as folder:
        work = Path(folder)
        suite = 'test/sdk_test.dart'
        marker = 'PASS nearby protocol contracts'
        run('dart', suite, expect=marker)
        binary = work / ('contracts.exe' if os.name == 'nt' else 'contracts')
        run('dart', 'compile', 'exe', suite, '-o', binary)
        run(binary, expect=marker)
        output = work / 'contracts.js'
        run('dart', 'compile', 'js', '-O2', suite, '-o', output)
        # Node exposes Web Crypto but has no DOM. Supply only the test globals
        # needed by the Dart browser runtime. Run physical-device tests separately.
        shim = ('globalThis.self=globalThis;'
                'if(!globalThis.crypto?.subtle)throw Error("Web Crypto required");'
                'globalThis.window={isSecureContext:true,crypto:globalThis.crypto};'
                'require(process.argv[1])')
        run('node', '-e', shim, output, expect=marker)
        peer = work / 'peer.js'
        run('dart', 'compile', 'js', '-O2', 'test/interop_web.dart', '-o', peer)
        run('dart', 'test/interop_vm.dart', peer,
            expect='PASS 300 Dart VM and Web Crypto round trips')
    print('PASS', NAME, 'standalone checks')


if __name__ == '__main__':
    main()
