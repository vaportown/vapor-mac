# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Verify the compiler target and source inputs for the shipping Mac executable."""
import argparse
from pathlib import Path
import shlex
import subprocess


def tracked_swift_sources(directory):
    files = subprocess.check_output(['git', 'ls-files', '-z', '--', str(directory)]).decode().split('\0')
    sources = {Path(name).resolve() for name in files if name.endswith('.swift')}
    if not sources:
        raise ValueError(f'No tracked Swift sources under {directory}')
    return sources


def check(log, expected):
    explicit_flags = {'-explicit-module-build', '-explicit-swift-module-map-file', '-emit-pcm'}
    modules = set()
    matched = []
    with log.open(errors='replace') as lines:
        for line in lines:
            if (line.lstrip().startswith(('PrecompileModule ', 'SwiftExplicitDependency'))
                    or any(' ' + flag in line for flag in explicit_flags)):
                raise ValueError(f'Found explicit module work: {line.strip()[:500]}')
            if 'builtin-SwiftDriver -- ' not in line or ' -module-name ' not in line:
                continue
            arguments = shlex.split(line)
            module = arguments[arguments.index('-module-name') + 1]
            modules.add(module)
            if '-target' not in arguments or not arguments[arguments.index('-target') + 1].startswith('arm64-apple-macos'):
                raise ValueError(f'Swift driver for {module} did not target arm64 macOS')
            lists = [Path(arg[1:]) for arg in arguments if arg.startswith('@') and arg.endswith('.SwiftFileList')]
            inputs = set()
            for path in lists:
                inputs.update(Path(name.strip('"')).resolve() for name in path.read_text().splitlines() if name)
            if overlap := expected & inputs:
                matched.append(overlap)
                paths = ', '.join(str(path) for path in lists)
                print(f'{module}: {len(overlap)}/{len(expected)} tracked inputs in {paths}')

    if expected not in matched:
        closest = max(matched, key=len, default=set())
        missing = sorted(str(path) for path in expected - closest)
        raise ValueError(f'No Mac driver compiled every shipping source; missing {missing}. Modules: {sorted(modules)}')
    print(f'Verified {len(modules)} arm64 macOS modules and one driver with all {len(expected)} shipping Swift sources')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('source_directory', type=Path)
    args = parser.parse_args()
    check(args.log, tracked_swift_sources(args.source_directory))
