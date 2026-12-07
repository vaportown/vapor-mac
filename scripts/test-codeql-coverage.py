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
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.log = self.root / 'build.log'
        self.file_list = self.root / 'Vapor.SwiftFileList'
        self.sources = {self.root / 'Sources/VaporApp/Main.swift', self.root / 'Sources/VaporApp/View.swift'}
        self.file_list.write_text('\n'.join(str(path) for path in self.sources))
        self.driver = f'builtin-SwiftDriver -- /usr/bin/swiftc -module-name Vapor -target arm64-apple-macos14.0 @"{self.file_list}"'
        self.verify = runpy.run_path(str(Path(__file__).with_name('check-codeql-mac-driver.py')))['check']

    def check(self, text):
        self.log.write_text(text)
        with contextlib.redirect_stdout(io.StringIO()):
            self.verify(self.log, self.sources)

    def test_product_and_target_module_names_compile_the_same_files(self):
        for module in ('Vapor', 'VaporApp'):
            self.check(self.driver.replace('-module-name Vapor ', f'-module-name {module} '))

    def test_wrong_target_and_explicit_module_work(self):
        for text in (self.driver.replace('arm64', 'x86_64'), self.driver + ' -explicit-module-build',
                     self.driver + '\nPrecompileModule Foundation', self.driver + '\nclang -cc1 -emit-pcm'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.check(text)

    def test_missing_or_substituted_entry_point(self):
        view = self.root / 'Sources/VaporApp/View.swift'
        other = self.root / 'Sources/Other/Main.swift'
        for files in ([view], [view, other]):
            with self.subTest(files=files), self.assertRaisesRegex(ValueError, 'No Mac driver compiled every shipping source'):
                self.file_list.write_text('\n'.join(str(path) for path in files))
                self.check(self.driver)

    def test_partial_repeat_of_a_complete_invocation(self):
        partial = self.root / 'partial.SwiftFileList'
        partial.write_text(str(next(iter(self.sources))))
        repeat = self.driver.replace(str(self.file_list), str(partial))
        self.check(self.driver + '\n' + repeat)

    def test_two_partial_drivers_cannot_substitute_for_the_shipping_target(self):
        main, view = sorted(self.sources)
        second = self.root / 'Helper.SwiftFileList'
        self.file_list.write_text(str(main))
        second.write_text(str(view))
        for name in ('Helper', 'Vapor'):
            helper = self.driver.replace('-module-name Vapor ', f'-module-name {name} ').replace(str(self.file_list), str(second))
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'No Mac driver compiled every shipping source'):
                self.check(self.driver + '\n' + helper)


if __name__ == '__main__':
    unittest.main()
