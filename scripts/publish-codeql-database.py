# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Advance one public CodeQL database while holding its Actions concurrency group."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time


REPOSITORY = 'vaportown/vapor-mac'
API = f'repos/{REPOSITORY}'
DATABASES = f'{API}/code-scanning/codeql/databases'
GH = ['gh', 'api', '--hostname', 'github.com', '-H', 'X-GitHub-Api-Version: 2026-03-10']


def commit(value):
    if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{40}', value):
        raise ValueError('Missing or invalid Git commit identity')
    return value


def get(path):
    return json.loads(subprocess.check_output([*GH, path]))


def relationship(base, head):
    """Return head's order relative to base, rejecting divergent or unknown histories."""
    if base == head:
        return 'identical'
    comparison = get(f'{API}/compare/{base}...{head}?per_page=1')
    status = comparison['status']
    common = {'ahead': base, 'behind': head}.get(status)
    if not common or comparison['base_commit']['sha'] != base or comparison['merge_base_commit']['sha'] != common:
        raise ValueError(f'Cannot order commits {base} and {head}')
    return status


def current_main():
    ref = get(f'{API}/git/ref/heads/main')
    if ref['ref'] != 'refs/heads/main' or ref['object']['type'] != 'commit':
        raise ValueError('Unexpected main ref')
    return commit(ref['object']['sha'])


def published(language):
    # A successful authenticated collection read can prove first initialization.
    # A 404 on the individual URL can also mean insufficient access.
    records = get(DATABASES)
    if not isinstance(records, list):
        raise ValueError('Invalid database collection')
    matches = [item for item in records if item['language'] == language]
    if not matches:
        return None
    if len(matches) != 1:
        raise ValueError(f'Ambiguous published {language} database')
    entry = matches[0]
    if type(entry['size']) is not int or entry['size'] <= 0:
        raise ValueError('Missing public database size')
    return commit(entry['commit_oid']), entry['size']


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(chunk)
    return checksum.hexdigest()


def verify_identity(path, language, sha):
    checker = Path(__file__).with_name('check-codeql-database.py')
    subprocess.run([sys.executable, checker, path, language, sha], check=True, capture_output=True, text=True)


def download_archive(language, file):
    with file.open('wb') as stream:
        subprocess.run([*GH, '-H', 'Accept: application/zip', f'{DATABASES}/{language}'], stdout=stream, check=True)


def downloaded_digest(language, metadata, file):
    sha, size = metadata
    download_archive(language, file)
    if file.stat().st_size != size:
        raise ValueError('Public archive size differs from its metadata')
    verify_identity(file, language, sha)
    return digest(file)


def upload(archive, language, sha):
    url = f'https://uploads.github.com/{DATABASES}/{language}?name={language}-database&commit_oid={sha}'
    # The upload server can commit a request even if its response is lost.
    # Pass the credential on stdin so process arguments and errors omit it.
    response = subprocess.run(
        ['curl', '--fail', '--silent', '--show-error', '--connect-timeout', '10', '--max-time', '240',
         '--header', '@-', '--header', 'Content-Type: application/zip', '--data-binary', f'@{archive}',
         '--output', os.devnull, url],
        input=f"Authorization: Bearer {os.environ['GH_TOKEN']}\n", text=True,
    )
    if response.returncode:
        print('Upload response unavailable. Checking the public database before any retry.')


def publish(archive, language, sha, download):
    verify_identity(archive, language, sha)
    expected = digest(archive)
    tip = current_main()
    if relationship(sha, tip) == 'behind':
        raise ValueError(f'Candidate {sha} is outside current main {tip}')
    prior = published(language)
    if prior:
        prior_sha, _ = prior
        order = relationship(prior_sha, sha)
        if order == 'behind' and relationship(prior_sha, tip) == 'behind':
            raise ValueError(f'Published database {prior_sha} is outside current main {tip}')
        prior_digest = downloaded_digest(language, prior, download)
        if order == 'behind':
            print(f'Kept newer {language} database {prior_sha} ({prior_digest}); candidate {sha}, main {tip}.')
            return
        if order == 'identical' and prior_digest == expected:
            print(f'Confirmed existing {language} archive {sha} ({expected}); main {tip}.')
            return

    upload(archive, language, sha)
    last_error = 'candidate metadata not visible'
    for delay in (0, 2, 5, 10, 20):
        if delay:
            time.sleep(delay)
        try:
            after = published(language)
            if after == (sha, archive.stat().st_size):
                if downloaded_digest(language, after, download) == expected:
                    print(f'Confirmed published {language} archive {sha} ({expected}); main observed at {tip}.')
                    return
                last_error = 'downloaded bytes differ from the producer archive'
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            last_error = str(error)
    raise RuntimeError(f'Could not confirm the public {language} archive {sha}: {last_error}')


def main():
    language = os.environ['LANGUAGE']
    if (os.environ['GITHUB_REPOSITORY'] != REPOSITORY or os.environ['GITHUB_REPOSITORY_ID'] != '1483997059'
            or os.environ['GITHUB_REF'] != 'refs/heads/main' or language not in ('python', 'swift')
            or os.environ['GITHUB_EVENT_NAME'] not in ('push', 'schedule', 'workflow_dispatch') or not os.environ['GH_TOKEN']):
        raise ValueError('Publication requires an authenticated default-branch analysis of Vapor for Mac')
    temp = Path(os.environ['RUNNER_TEMP'])
    publish(temp / 'verified-database' / f'{language}-database.zip', language,
            commit(os.environ['GITHUB_SHA']), temp / 'published.zip')


if __name__ == '__main__':
    main()
