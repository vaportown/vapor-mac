# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check the default security rules and typed extraction of both native products."""
import argparse
import json
from pathlib import Path
import shlex
import subprocess
from urllib.parse import unquote, urlsplit
from zipfile import ZipFile


def source_path(value, root, expected):
    parsed = urlsplit(value)
    if parsed.scheme not in ('', 'file') or parsed.netloc not in ('', 'localhost'):
        return None
    path = Path(unquote(parsed.path))
    if path.is_absolute():
        return path.relative_to(root).as_posix() if path.is_relative_to(root) else None
    if path.as_posix() in expected:
        return path.as_posix()
    # CodeQL stores POSIX absolute paths without the leading slash in src.zip.
    archived_path = Path('/') / path
    if archived_path.is_relative_to(root):
        return archived_path.relative_to(root).as_posix()
    return None


def read_results(language, sarif, root):
    [sarif_path] = sarif.glob('*.sarif')
    [run] = json.loads(sarif_path.read_text())['runs']
    if run['tool']['driver']['name'] != 'CodeQL':
        raise ValueError('Expected CodeQL results')
    if 'incrementalMode' in run.get('properties', {}):
        raise ValueError(f'Expected a full {language} security analysis')
    if not run['invocations'] or not all(i.get('executionSuccessful') is True for i in run['invocations']):
        raise ValueError(f'Unsuccessful {language} security query invocation')
    rules = {rule['id'] for tool in (run['tool']['driver'], *run['tool'].get('extensions', []))
             for rule in tool.get('rules', [])}
    required = set((root / f'.github/codeql/{language}-default-rules.txt').read_text().splitlines())
    if not required or (required - rules):
        raise ValueError(f'Default {language} queries missing: {sorted(required-rules)}')
    print(f'{language}: {len(rules)} rule descriptors, {len(run["results"])} results')
    return run


def compiled_package_sources(root, build):
    files = set()
    for file_list in (build / 'Build/Intermediates.noindex').rglob('*.SwiftFileList'):
        for line in file_list.read_text().splitlines():
            if line:
                [argument] = shlex.split(line)
                files.add(Path(argument))
    return locked_package_inputs(root, files, build)


def locked_package_inputs(root, files, build):
    pins = {pin['identity']: pin['state']['revision'] for pin in json.loads((root / 'Package.resolved').read_text())['pins']}
    checkouts = root / '.build/checkouts'
    packages = {}
    sources = set()
    for file in files:
        path = file.resolve()
        if 'checkouts' not in path.parts or path.suffix != '.swift':
            continue
        if not path.is_relative_to(checkouts):
            raise ValueError(f'Compiled dependency outside the scanned checkout: {path}')
        package = path.relative_to(checkouts).parts[0]
        packages.setdefault(package, set()).add(path.relative_to(checkouts / package).as_posix())
        sources.add(path.relative_to(root).as_posix())
    if not sources:
        raise ValueError(f'No compiled package Swift inputs in {build}')
    for package, files in sorted(packages.items()):
        checkout = checkouts / package
        revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=checkout, text=True).strip()
        if revision != pins.get(package.lower()):
            raise ValueError(f'Compiled package differs from Package.resolved: {package} at {revision}')
        tracked = subprocess.check_output(['git', 'ls-tree', '-r', '-z', '--name-only', 'HEAD'], cwd=checkout).decode().split('\0')
        if untracked := files - set(tracked):
            raise ValueError(f'Compiled package inputs absent from its locked tree: {package}: {sorted(untracked)}')
        subprocess.run(['git', 'diff', '--quiet', 'HEAD', '--'], cwd=checkout, check=True)
    return sources


def swiftpm_package_sources(root, build):
    # SwiftPM also plans test products. A module's output exists only when
    # this invocation actually built it in the clean compatibility directory.
    build = build.resolve()
    commands = json.loads((build / 'description.json').read_text())['swiftCommands']
    inputs = set()
    for command in commands.values():
        module = Path(command['moduleOutputPath']).resolve()
        if not module.is_relative_to(build):
            raise ValueError(f'SwiftPM module outside the compiled graph: {module}')
        if not module.is_file():
            continue
        args = command['otherArguments']
        if '-target' not in args or not args[args.index('-target') + 1].startswith('x86_64-apple-macos'):
            raise ValueError(f'SwiftPM compiled an unexpected target: {command["moduleName"]}')
        inputs.update(Path(path) for path in command['sources'])
    return locked_package_inputs(root, inputs, build)


def verify_swift(run, database, root, platform, packages=()):
    tracked = subprocess.check_output(['git', 'ls-files', '-z', 'Sources', 'Vendor'], cwd=root).decode().split('\0')
    expected = {name for name in tracked if name.endswith('.swift')}
    # Only the Mac builds the speech service and PDF renderer, including their shared modules.
    mac_only = ('VaporApp', 'VaporSpeechXPC', 'VaporSpeech', 'VaporPDFWire', 'VaporPDFRenderer')
    product, others = {'macos': ('VaporApp', ('VaporIOS',)), 'iphoneos': ('VaporIOS', mac_only)}[platform]
    expected = {name for name in expected if not name.startswith(tuple(f'Sources/{other}/' for other in others))}
    if not any(name.startswith(f'Sources/{product}/') for name in expected):
        raise ValueError(f'No tracked Swift sources for {product}')
    expected.update(packages)

    [archive_path] = database.rglob('src.zip')
    archived = set()
    with ZipFile(archive_path) as archive:
        for entry in archive.infolist():
            name = source_path(entry.filename, root, expected)
            if name in expected:
                if archive.read(entry) != (root / name).read_bytes():
                    raise ValueError(f'Archived source differs from checkout: {name}')
                archived.add(name)
    if missing := expected - archived:
        raise ValueError(f'Swift sources missing from database: {sorted(missing)}')

    extracted = set()
    extraction_errors = []
    for invocation in run['invocations']:
        for note in invocation.get('toolExecutionNotifications', []):
            diagnostic = note.get('descriptor', {}).get('id')
            if diagnostic == 'swift/diagnostics/extraction-errors':
                # A file can be marked extracted even if its compiler reported an
                # error without a location. Reject these before admitting results.
                extraction_errors.append({'message': note.get('message'), 'locations': note.get('locations', [])})
            if diagnostic == 'swift/diagnostics/successfully-extracted-files':
                for location in note.get('locations', []):
                    artifact = location['physicalLocation']['artifactLocation']
                    name = source_path(artifact.get('uri', ''), root, expected)
                    if name in expected:
                        extracted.add(name)
    if extraction_errors:
        raise ValueError(f'{len(extraction_errors)} Swift extraction error(s): {json.dumps(extraction_errors[:8])}')
    if missing := expected - extracted:
        raise ValueError(f'Swift sources missing typed extraction: {sorted(missing)}')
    def group_for(name):
        parts = Path(name).parts
        return parts[:3] if parts[0] == '.build' else parts[:2]

    for group in sorted({group_for(name) for name in expected}):
        count = sum(group_for(name) == group for name in extracted)
        print(f'{"/".join(group)}: {count} byte-matched, typed Swift sources')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('language', choices=['python', 'swift'])
    parser.add_argument('sarif', type=Path)
    parser.add_argument('database', type=Path, nargs='?')
    parser.add_argument('--platform', choices=['macos', 'iphoneos'])
    builds = parser.add_mutually_exclusive_group()
    builds.add_argument('--swiftpm-build', type=Path, metavar='X86_SWIFTPM_BUILD')
    builds.add_argument('--package-build', type=Path)
    args = parser.parse_args()
    root = Path.cwd().resolve()
    run = read_results(args.language, args.sarif, root)
    if args.language == 'swift':
        if args.database is None or not (args.package_build or args.swiftpm_build):
            parser.error('Swift verification requires its traced database and build graph')
        if args.platform is None or (args.swiftpm_build and args.platform != 'macos'):
            parser.error('Select the platform for this Swift database (macos for the Intel package)')
        packages = (swiftpm_package_sources(root, args.swiftpm_build) if args.swiftpm_build
                    else compiled_package_sources(root, args.package_build))
        verify_swift(run, args.database, root, args.platform, packages)
