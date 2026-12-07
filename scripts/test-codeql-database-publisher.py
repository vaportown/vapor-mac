"""Exercise the main-only CodeQL database publisher without contacting GitHub."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from zipfile import ZipFile


class DatabasePublicationTests(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        binary = self.root / 'bin'
        binary.mkdir()
        commands = {
            'gh': '''case "$*" in
              *commits/main*) echo "$CURRENT_MAIN" ;;
              *application/zip*) cat "$RUNNER_TEMP/remote.zip" ;;
              *) if [[ -f "$RUNNER_TEMP/remote.zip" ]]; then
                     printf '%s %s\\n' "$GITHUB_SHA" "$(wc -c < "$RUNNER_TEMP/remote.zip" | tr -d '[:space:]')"
                 else echo unavailable; fi ;;
            esac''',
            'curl': '''echo posted >> "$RUNNER_TEMP/posts"
              case "$MODE" in
                success|lost) cp "$RUNNER_TEMP/verified-database/swift-database.zip" "$RUNNER_TEMP/remote.zip" ;;
                corrupt) cp "$RUNNER_TEMP/verified-database/swift-database.zip" "$RUNNER_TEMP/remote.zip"
                         printf x | dd of="$RUNNER_TEMP/remote.zip" conv=notrunc 2>/dev/null ;;
              esac
              [[ "$MODE" != lost ]]''',
            'sleep': 'exit 0',
        }
        for command, body in commands.items():
            file = binary / command
            file.write_text('#!/bin/bash\nset -eu\n' + body + '\n')
            file.chmod(0o700)
        directory = self.root / 'verified-database'
        directory.mkdir()
        self.archive = directory / 'swift-database.zip'
        self.sha = 'a' * 40
        self.write_archive('swift', self.sha)
        self.environment = dict(os.environ, GITHUB_REPOSITORY='vaportown/vapor-mac', GITHUB_REF='refs/heads/main',
                                CURRENT_MAIN=self.sha, GITHUB_SHA=self.sha, GH_TOKEN='fixture-token', LANGUAGE='swift',
                                RUNNER_TEMP=str(self.root), PATH=str(binary) + os.pathsep + os.environ['PATH'])

    def write_archive(self, actual_language, actual_sha):
        with ZipFile(self.archive, 'w') as archive:
            archive.writestr('swift/codeql-database.yml', 'metadata')
            archive.writestr('swift/src.zip', b'source archive')
            archive.writestr('swift/.dbinfo', '<db><primaryLanguage>' + actual_language + '</primaryLanguage>'
                             + '<creationMetadata><sha>' + actual_sha + '</sha></creationMetadata></db>')

    def test_wrong_internal_language_or_stale_source_is_never_published(self):
        for language, sha in [('python', self.sha), ('swift', 'b' * 40)]:
            with self.subTest(language=language, sha=sha):
                self.write_archive(language, sha)
                self.assertNotEqual(self.publish('success'), 0)
                self.assertFalse((self.root / 'posts').exists())

    def publish(self, mode):
        script = Path(__file__).with_name('publish-codeql-database.sh')
        return subprocess.run(['bash', script], env=dict(self.environment, MODE=mode), capture_output=True).returncode

    def test_lost_post_response_reconciles_and_replay_keeps_the_existing_bytes(self):
        self.assertEqual(self.publish('lost'), 0)
        self.assertEqual(self.publish('success'), 0)
        self.assertEqual((self.root / 'posts').read_text().splitlines(), ['posted'])

    def test_corrupted_same_length_database_fails_verification(self):
        self.assertNotEqual(self.publish('corrupt'), 0)
        self.assertEqual((self.root / 'posts').read_text().splitlines(), ['posted'])

    def test_newer_main_only_publishes_its_own_result(self):
        self.environment['CURRENT_MAIN'] = 'b' * 40
        self.assertEqual(self.publish('success'), 0)
        self.assertFalse((self.root / 'posts').exists())


if __name__ == '__main__':
    unittest.main()
