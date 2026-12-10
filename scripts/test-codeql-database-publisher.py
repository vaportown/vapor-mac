# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise the main-only CodeQL database publisher without contacting GitHub."""
from contextlib import ExitStack
from importlib import import_module
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

publisher = import_module('publish-codeql-database')

# A-B-C-D-main is linear. E shares an ancestor with it, but was never merged.
A, B, C, D, E = (x * 40 for x in 'abcde')


class DatabasePublicationTests(unittest.TestCase):
    def setUp(self):
        resources = ExitStack()
        self.addCleanup(resources.close)
        self.temp = Path(resources.enter_context(tempfile.TemporaryDirectory()))
        self.archive = self.temp / 'verified-database/swift-database.zip'
        self.archive.parent.mkdir()
        self.remote = self.temp / 'service.zip'
        self.tip = D
        self.metadata = []
        self.posts = []
        self.response = 'success'
        self.queries = []
        self.make_archive(self.archive, B)
        self.real_upload = publisher.upload
        self.env = resources.enter_context(patch.dict(os.environ, dict(
            GITHUB_REPOSITORY='vaportown/vapor-mac', GITHUB_REPOSITORY_ID='1483997059',
            GITHUB_REF='refs/heads/main', GITHUB_EVENT_NAME='schedule', GITHUB_SHA=B, GH_TOKEN='fixture',
            RUNNER_TEMP=str(self.temp), LANGUAGE='swift'), clear=True))
        resources.enter_context(patch.object(publisher, 'get', self.get))
        resources.enter_context(patch.object(publisher, 'upload', self.post))
        resources.enter_context(patch.object(publisher, 'download_archive', self.download))
        resources.enter_context(patch.object(publisher.time, 'sleep'))

    def make_archive(self, path, sha, language='swift', payload='project source'):
        with ZipFile(path, 'w') as archive:
            archive.writestr('swift/codeql-database.yml', 'database metadata')
            archive.writestr('swift/src.zip', payload)
            archive.writestr('swift/.dbinfo', f'<db><primaryLanguage>{language}</primaryLanguage>'
                             f'<creationMetadata><sha>{sha}</sha></creationMetadata></db>')

    def stage_remote(self, sha, payload='project source'):
        self.make_archive(self.remote, sha, payload=payload)
        self.metadata = [dict(language='swift', commit_oid=sha, size=self.remote.stat().st_size)]

    def get(self, path):
        self.queries.append(path)
        if path == publisher.DATABASES:
            if isinstance(self.metadata, Exception):
                raise self.metadata
            return self.metadata
        if path == publisher.API + '/git/ref/heads/main':
            return {'ref': 'refs/heads/main', 'object': {'sha': self.tip, 'type': 'commit'}}
        comparison = re.fullmatch(re.escape(publisher.API) + r'/compare/([a-f0-9]{40})\.\.\.([a-f0-9]{40})\?per_page=1', path)
        self.assertIsNotNone(comparison, path)
        base, head = comparison.groups()
        linear = [A, B, C, D]
        if E in (base, head):
            status, common = 'diverged', A
        elif linear.index(base) < linear.index(head):
            status, common = 'ahead', base
        else:
            status, common = 'behind', head
        return {'status': status, 'base_commit': {'sha': base}, 'merge_base_commit': {'sha': common}}

    def download(self, language, destination):
        self.assertEqual(language, 'swift')
        destination.write_bytes(self.remote.read_bytes())

    def post(self, artifact, language, sha):
        self.assertEqual(language, 'swift')
        self.posts.append(sha)
        if self.response == 'no write':
            return
        self.remote.write_bytes(artifact.read_bytes())
        if self.response == 'different bytes':
            self.make_archive(self.remote, sha, payload='altered source')
        self.metadata = [dict(language=language, commit_oid=sha, size=self.remote.stat().st_size)]

    def run_for(self, sha):
        self.env['GITHUB_SHA'] = sha
        self.make_archive(self.archive, sha)
        publisher.main()

    def test_finished_ancestor_advances_even_if_the_branch_moved(self):
        self.stage_remote(A)
        self.run_for(B)
        self.assertEqual(self.posts, [B])
        self.assertEqual(self.remote.read_bytes(), self.archive.read_bytes())

    def test_late_older_writer_cannot_replace_a_newer_analyzed_main_ancestor(self):
        self.run_for(C)
        expected = self.remote.read_bytes()
        self.run_for(B)
        self.assertEqual(self.posts, [C])
        self.assertEqual(self.remote.read_bytes(), expected)

    def test_same_commit_confirms_identical_bytes_and_refreshes_different_bytes(self):
        self.run_for(B)
        publisher.main()
        self.make_archive(self.archive, B, payload='another valid analysis')
        publisher.main()
        self.assertEqual(self.posts, [B, B])
        self.assertEqual(self.remote.read_bytes(), self.archive.read_bytes())

    def test_unrelated_future_and_inaccessible_histories_fail_before_post(self):
        for current, candidate, prior in [(D, E, A), (D, B, E), (B, C, A), (C, B, D)]:
            with self.subTest(current=current, candidate=candidate, prior=prior):
                self.tip = current
                self.stage_remote(prior)
                with self.assertRaises(ValueError):
                    self.run_for(candidate)
        self.tip = D
        self.stage_remote(A)
        with patch.object(publisher, 'relationship', side_effect=subprocess.CalledProcessError(1, 'compare')):
            with self.assertRaises(subprocess.CalledProcessError):
                self.run_for(B)
        self.assertEqual(self.posts, [])

    def test_absent_language_in_successful_collection_allows_initialization(self):
        self.metadata = [dict(language='python', commit_oid=C, size=555)]
        self.run_for(B)
        self.assertEqual(self.posts, [B])

    def test_missing_access_invalid_or_duplicate_metadata_never_means_empty(self):
        row = dict(language='swift', commit_oid=B, size=256)
        for bad in [subprocess.CalledProcessError(1, '404'), {'message': 'Not Found'},
                    [{}], [dict(row, commit_oid=None)], [dict(row, size=0)], [row, row]]:
            with self.subTest(bad=bad):
                self.metadata = bad
                with self.assertRaises((subprocess.CalledProcessError, ValueError, KeyError)):
                    publisher.main()
        self.assertEqual(self.posts, [])

    def test_wrong_producer_or_downloaded_database_identity_blocks_all_writes(self):
        for language, sha in [('python', B), ('swift', C)]:
            with self.subTest(language=language, sha=sha):
                self.make_archive(self.archive, sha, language)
                with self.assertRaises(subprocess.CalledProcessError):
                    publisher.main()
        self.stage_remote(C)
        self.make_archive(self.remote, A)
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_for(B)
        self.assertEqual(self.posts, [])

    def test_unconfirmed_failed_post_and_same_size_corruption_never_resend(self):
        for response in ['no write', 'different bytes']:
            with self.subTest(response=response):
                self.metadata = []
                self.response = response
                with self.assertRaises(RuntimeError):
                    publisher.main()
                self.assertEqual(self.posts.pop(), B)
                self.assertEqual(self.posts, [])

    def test_lost_upload_response_and_transient_read_reconcile_the_exact_bytes(self):
        # A nonzero curl exit is deliberately followed by the same readback.
        real_get = self.get
        real_run = subprocess.run
        reads = 0

        def lost_response(argv, **options):
            if argv[0] != 'curl':
                return real_run(argv, **options)
            self.assertEqual(argv[-1], f'https://uploads.github.com/{publisher.DATABASES}/swift?name=swift-database&commit_oid={B}')
            self.assertIn('Authorization: Bearer fixture', options['input'])
            self.assertNotIn('fixture', ' '.join(argv))
            self.post(self.archive, 'swift', B)
            return subprocess.CompletedProcess(argv, 28)

        def delayed_visibility(path):
            nonlocal reads
            if self.posts and path == publisher.DATABASES:
                reads += 1
                if reads == 1:
                    raise subprocess.CalledProcessError(1, 'temporary read failure')
                if reads == 2:
                    return []
            return real_get(path)
        with (patch.object(publisher, 'get', delayed_visibility),
              patch.object(publisher, 'upload', self.real_upload),
              patch.object(subprocess, 'run', lost_response)):
            self.run_for(B)
        self.assertEqual(self.posts, [B])
        self.assertEqual(reads, 3)

    def test_only_the_short_main_database_job_waits_on_the_language_lock(self):
        workflow = Path(__file__).resolve().parents[1] / '.github/workflows/publish-security-results.yml'
        ingest, writer = workflow.read_text().split('\n  database:\n')
        self.assertIn('\n  publish:\n', ingest)
        self.assertIn('wait-for-processing: true', ingest)
        self.assertNotIn('concurrency:', ingest)
        self.assertIn("if: github.ref == 'refs/heads/main' && github.repository == 'vaportown/vapor-mac'", writer)
        self.assertIn('needs: publish', writer)
        self.assertIn('group: codeql-public-database-${{ github.repository_id }}-${{ inputs.language }}', writer)
        self.assertIn('queue: max', writer)
        self.assertNotIn('cancel-in-progress: true', writer)

    def test_branch_pull_request_foreign_repository_and_empty_token_cannot_publish(self):
        for key, value in [('GITHUB_REF', 'refs/heads/local'), ('GITHUB_EVENT_NAME', 'pull_request'),
                           ('GITHUB_REPOSITORY_ID', '123'), ('GITHUB_REPOSITORY', 'elsewhere/vapor-mac'),
                           ('GH_TOKEN', ''), ('LANGUAGE', 'javascript')]:
            with self.subTest(key=key), patch.dict(self.env, {key: value}):
                with self.assertRaises(ValueError):
                    publisher.main()
        self.assertEqual(self.queries, [])
        self.assertEqual(self.posts, [])


if __name__ == '__main__':
    unittest.main()
