#!/usr/bin/env python3
"""Print the package cache key inputs for one Apple device build."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

LOCK = Path('iosApp/Silo.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')
DEVICE_SDKS = {'Silo-device': 'iphoneos', 'SiloTV-device': 'appletvos', 'SiloMac-device': 'macosx'}

COMMAND_TIMEOUT = 60
COMMAND_ATTEMPTS = 3


def command(*args):
    # Every command here is a read-only query, and xcrun and xcodebuild can stall
    # past the bound, so retry a timed-out query before treating it as a failure.
    for _ in range(COMMAND_ATTEMPTS):
        try:
            return subprocess.check_output(args, text=True, timeout=COMMAND_TIMEOUT).strip()
        except subprocess.TimeoutExpired:
            continue
        except (subprocess.CalledProcessError, OSError):
            # The exception would print the full command line.
            raise RuntimeError('Build metadata command failed: ' + args[0]) from None
    raise RuntimeError('Build metadata command timed out: ' + args[0])


def parse_xcode(text):
    match = re.fullmatch(r'Xcode ([0-9]+(?:\.[0-9]+)*)\nBuild version ([A-Za-z0-9]+)', text.strip())
    if not match:
        raise ValueError('Unexpected xcodebuild version output')
    return {'xcode_version': match[1], 'xcode_build': match[2]}


def device_toolchain(scheme):
    sdk = DEVICE_SDKS[scheme]
    result = {**parse_xcode(command('xcodebuild', '-version')),
              'architecture': command('uname', '-m'), 'sdk': sdk,
              'sdk_version': command('xcrun', '--sdk', sdk, '--show-sdk-version'),
              'sdk_build': command('xcrun', '--sdk', sdk, '--show-sdk-build-version')}
    if result['architecture'] not in ('arm64', 'x86_64') or not re.fullmatch(
            r'[0-9]+(?:\.[0-9]+)*', result['sdk_version']) or not re.fullmatch(
            r'[A-Za-z0-9]+', result['sdk_build']):
        raise ValueError('Device SDK or architecture metadata is unavailable')
    return result


def metadata(root, device_scheme):
    cache_inputs = {'profile': device_scheme, **device_toolchain(device_scheme)}
    return {'lock_sha256': hashlib.sha256((root / LOCK).read_bytes()).hexdigest(),
            'toolchain_key': hashlib.sha256(json.dumps(cache_inputs, sort_keys=True).encode()).hexdigest()[:24]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path('.'))
    parser.add_argument('--device-scheme', choices=DEVICE_SDKS, required=True)
    parser.add_argument('--outputs', action='store_true', help='append to $GITHUB_OUTPUT instead of printing JSON')
    args = parser.parse_args()
    result = metadata(args.root.resolve(), args.device_scheme)
    if args.outputs:
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.writelines(f'{key}={value}\n' for key, value in result.items())
    else:
        print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
