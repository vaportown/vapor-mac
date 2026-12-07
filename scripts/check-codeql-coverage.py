"""Check the default security rules and typed extraction of both native products."""
import argparse
import json
from pathlib import Path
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
    if not run['invocations'] or not all(i.get('executionSuccessful') is True for i in run['invocations']):
        raise ValueError(f'Unsuccessful {language} security query invocation')
    rules = {rule['id'] for tool in (run['tool']['driver'], *run['tool'].get('extensions', []))
             for rule in tool.get('rules', [])}
    required = set((root / f'.github/codeql/{language}-default-rules.txt').read_text().splitlines())
    if not required or (required - rules):
        raise ValueError(f'Default {language} queries missing: {sorted(required-rules)}')
    print(f'{language}: {len(rules)} rule descriptors, {len(run["results"])} results')
    return run


def verify_swift(run, database, root):
    tracked = subprocess.check_output(['git', 'ls-files', '-z', 'Sources', 'Vendor'], cwd=root).decode().split('\0')
    expected = {name for name in tracked if name.endswith('.swift')}
    for product in ('VaporApp', 'VaporIOS'):
        if not any(name.startswith(f'Sources/{product}/') for name in expected):
            raise ValueError(f'No tracked Swift sources for {product}')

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
    for group in sorted({Path(name).parts[:2] for name in expected}):
        count = sum(Path(name).parts[:2] == group for name in extracted)
        print(f'{"/".join(group)}: {count} byte-matched, typed Swift sources')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('language', choices=['python', 'swift'])
    parser.add_argument('sarif', type=Path)
    parser.add_argument('database', type=Path, nargs='?')
    args = parser.parse_args()
    root = Path.cwd().resolve()
    run = read_results(args.language, args.sarif, root)
    if args.language == 'swift':
        if args.database is None:
            parser.error('Swift verification requires its traced database')
        verify_swift(run, args.database, root)
