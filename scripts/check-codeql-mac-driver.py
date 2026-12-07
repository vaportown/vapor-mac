"""Verify that Xcode actually compiled the shipping Mac target without prebuilt Clang modules."""
import argparse
from pathlib import Path


def check(log, module):
    flags = (' -explicit-module-build', ' -explicit-swift-module-map-file', ' -emit-pcm')
    drivers = set()
    with log.open(errors='replace') as lines:
        for line in lines:
            if any(flag in line for flag in flags) or line.lstrip().startswith(('PrecompileModule ', 'SwiftExplicitDependency')):
                raise ValueError(f'Found explicit module work in the security build: {line.strip()[:500]}')
            if 'builtin-SwiftDriver -- ' in line and ' -module-name ' in line:
                target = line.split(' -module-name ', 1)[1].split()[0]
                if ' -target arm64-apple-macos' not in line:
                    raise ValueError(f'Swift driver for {target} did not target arm64 macOS')
                drivers.add(target)
    if module not in drivers:
        raise ValueError(f'No Swift driver for {module} in the build log. Observed modules: {sorted(drivers)}')
    print(f'Verified {len(drivers)} arm64 macOS Swift modules, including {module}, without explicit module work')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('module')
    args = parser.parse_args()
    check(args.log, args.module)
