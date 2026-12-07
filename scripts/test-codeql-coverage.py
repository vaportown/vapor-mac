"""Exercise admission of typed Swift files and rejection of ambiguous extraction results."""
import contextlib
import io
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from zipfile import ZipFile


verify = runpy.run_path(str(Path(__file__).with_name('check-codeql-coverage.py')))['verify_swift']


class AppleCoverageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        self.sources = ['Sources/VaporApp/View.swift', 'Sources/VaporIOS/View.swift']
        for name in self.sources:
            path = self.root / name
            path.parent.mkdir(parents=True)
            path.write_text('import Foundation\n')
        subprocess.run(['git', 'add', 'Sources'], cwd=self.root, check=True)
        with ZipFile(self.root / 'src.zip', 'w') as archive:
            for name in self.sources:
                archive.write(self.root / name, (self.root / name).as_posix().lstrip('/'))
        self.locations = [{'physicalLocation': {'artifactLocation': {'uri': name}}} for name in self.sources]
        self.notes = [{'descriptor': {'id': 'swift/diagnostics/successfully-extracted-files'},
                       'locations': self.locations}]
        self.run_data = {'invocations': [{'executionSuccessful': True, 'toolExecutionNotifications': self.notes}]}

    def test_exact_typed_sources_for_both_products(self):
        with contextlib.redirect_stdout(io.StringIO()):
            verify(self.run_data, self.root, self.root)

    def test_error_without_location_or_with_an_unknown_location(self):
        for locations in ([], [{'physicalLocation': {'artifactLocation': {'uri': '<invalid loc>'}}}]):
            with self.subTest(locations=locations):
                self.notes.append({'descriptor': {'id': 'swift/diagnostics/extraction-errors'}, 'locations': locations})
                with self.assertRaisesRegex(ValueError, 'Swift extraction error'):
                    verify(self.run_data, self.root, self.root)
                self.notes.pop()

    def test_dependency_with_same_suffix_cannot_supply_a_missing_file(self):
        self.locations[-1]['physicalLocation']['artifactLocation']['uri'] = '/external/' + self.sources[-1]
        with self.assertRaisesRegex(ValueError, 'missing typed extraction'):
            verify(self.run_data, self.root, self.root)

    def test_archived_source_must_equal_checkout(self):
        (self.root / self.sources[-1]).write_text('import Foundation\n// changed\n')
        with self.assertRaisesRegex(ValueError, 'differs from checkout'):
            verify(self.run_data, self.root, self.root)


class MacDriverTests(unittest.TestCase):
    driver = 'builtin-SwiftDriver -- /usr/bin/swiftc -module-name VaporApp -target arm64-apple-macos14.0'

    def check(self, text):
        verify_driver = runpy.run_path(str(Path(__file__).with_name('check-codeql-mac-driver.py')))['check']
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / 'build.log'
            log.write_text(text)
            with contextlib.redirect_stdout(io.StringIO()):
                verify_driver(log, 'VaporApp')

    def test_mac_compiler_and_implicit_modules(self):
        self.check(self.driver)

    def test_wrong_product_target_and_explicit_module_work(self):
        for text in (self.driver.replace('arm64', 'x86_64'), self.driver.replace('VaporApp', 'Helper'),
                     self.driver + ' -explicit-module-build', self.driver + '\nPrecompileModule Foundation'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.check(text)


if __name__ == '__main__':
    unittest.main()
