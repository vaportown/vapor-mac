# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise admission of typed Swift files and rejection of ambiguous extraction results."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from zipfile import ZipFile


coverage = runpy.run_path(str(Path(__file__).with_name('check-codeql-coverage.py')))
verify = coverage['verify_swift']


class AppleCoverageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        self.sources = ['Sources/VaporApp/View.swift', 'Sources/VaporIOS/View.swift', 'Sources/VaporSpeechXPC/Service.swift', 'Sources/VaporSpeech/main.swift',
                        'Sources/VaporPDFWire/PDFPage.swift', 'Sources/VaporPDFRenderer/main.swift', 'Sources/VaporMacCore/Shared.swift']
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

    def test_exact_typed_sources_for_each_platform_and_shared_code(self):
        for platform, excluded in [('macos', ('VaporIOS',)), ('iphoneos', ('VaporApp', 'VaporSpeechXPC', 'VaporSpeech/', 'VaporPDFWire', 'VaporPDFRenderer'))]:
            with self.subTest(platform=platform), contextlib.redirect_stdout(io.StringIO()):
                self.notes[0]['locations'] = [loc for name, loc in zip(self.sources, self.locations) if not any(e in name for e in excluded)]
                verify(self.run_data, self.root, self.root, platform)
                self.notes[0]['locations'].pop()  # The shared source is required on both platforms.
                with self.assertRaisesRegex(ValueError, 'Shared.swift'):
                    verify(self.run_data, self.root, self.root, platform)

    def test_error_without_location_or_with_an_unknown_location(self):
        for locations in ([], [{'physicalLocation': {'artifactLocation': {'uri': '<invalid loc>'}}}]):
            with self.subTest(locations=locations):
                self.notes.append({'descriptor': {'id': 'swift/diagnostics/extraction-errors'}, 'locations': locations})
                with self.assertRaisesRegex(ValueError, 'Swift extraction error'):
                    verify(self.run_data, self.root, self.root, 'macos')
                self.notes.pop()

    def test_dependency_with_same_suffix_cannot_supply_a_missing_file(self):
        self.locations[-1]['physicalLocation']['artifactLocation']['uri'] = '/external/' + self.sources[-1]
        with self.assertRaisesRegex(ValueError, 'missing typed extraction'):
            verify(self.run_data, self.root, self.root, 'macos')

    def test_pull_requests_use_full_security_analyses_for_both_languages(self):
        workflow = (Path(__file__).resolve().parents[1] / '.github/workflows/code-security.yml').read_text()
        for job in ('python', 'swift', 'swiftpm'):
            header = workflow.split(f'\n  {job}:\n', 1)[1].split('\n    steps:\n', 1)[0]
            self.assertIn('\n      CODEQL_ACTION_DIFF_INFORMED_QUERIES: "false"\n', header + '\n')
        report = {'runs': [{'tool': {'driver': {'name': 'CodeQL'}}, 'properties': {'incrementalMode': 'diff-informed'}}]}
        (self.root / 'results.sarif').write_text(json.dumps(report))
        for language in ('python', 'swift'):
            with self.subTest(language=language), self.assertRaisesRegex(ValueError, 'full .* security analysis'):
                coverage['read_results'](language, self.root, self.root)

    def test_archived_source_must_equal_checkout(self):
        (self.root / self.sources[-1]).write_text('import Foundation\n// changed\n')
        with self.assertRaisesRegex(ValueError, 'differs from checkout'):
            verify(self.run_data, self.root, self.root, 'macos')

    def test_both_products_compile_the_scanned_locked_dependency(self):
        package = self.root / '.build/checkouts/Library'
        package.mkdir(parents=True)
        source = package / 'Hub cache.swift'
        source.write_text('struct Hub {}\n')
        subprocess.run(['git', 'init', '-q'], cwd=package, check=True)
        subprocess.run(['git', 'add', source.name], cwd=package, check=True)
        subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                        'commit', '-qm', 'Fixture'], cwd=package, check=True)
        revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=package, text=True).strip()
        pin = {'identity': 'library', 'state': {'revision': revision}}
        lock = self.root / 'Package.resolved'
        lock.write_text(json.dumps({'pins': [pin]}))
        builds = [self.root / 'mac', self.root / 'iphone']
        for build in builds:
            directory = build / 'Build/Intermediates.noindex'
            directory.mkdir(parents=True)
            file_list = directory / 'Library.SwiftFileList'
            file_list.write_text(str(source).replace(' ', '\\ ') + '\n')
        packages = coverage['compiled_package_sources'](self.root, builds[1])
        self.assertEqual(coverage['compiled_package_sources'](self.root, builds[0]), packages)
        self.assertEqual(packages, {'.build/checkouts/Library/Hub cache.swift'})
        swiftpm = self.root / 'swiftpm'
        swiftpm.mkdir()
        module = swiftpm / 'Library.swiftmodule'
        module.touch()
        command = {'moduleName': 'Library', 'moduleOutputPath': str(module), 'sources': [str(source)],
                   'otherArguments': ['-target', 'x86_64-apple-macosx13.0']}
        unbuilt = dict(command, moduleOutputPath=str(swiftpm / 'Unused.swiftmodule'), sources=['/elsewhere/checkouts/Unused.swift'])
        description = swiftpm / 'description.json'
        def write_plan(compiled):
            description.write_text(json.dumps({'swiftCommands': {'Library': compiled, 'Unused': unbuilt}}))

        write_plan(command)
        self.assertEqual(coverage['swiftpm_package_sources'](self.root, swiftpm), packages)
        write_plan(dict(command, otherArguments=['-target', 'arm64-apple-macosx13.0']))
        with self.assertRaisesRegex(ValueError, 'unexpected target'):
            coverage['swiftpm_package_sources'](self.root, swiftpm)
        write_plan(dict(command, moduleOutputPath=str(self.root / 'external.swiftmodule')))
        with self.assertRaisesRegex(ValueError, 'outside the compiled graph'):
            coverage['swiftpm_package_sources'](self.root, swiftpm)
        with self.assertRaisesRegex(ValueError, 'missing from database'):
            verify(self.run_data, self.root, self.root, 'macos', packages)
        with ZipFile(self.root / 'src.zip', 'a') as archive:
            archive.write(source, source.as_posix().lstrip('/'))
        with self.assertRaisesRegex(ValueError, 'missing typed extraction'):
            verify(self.run_data, self.root, self.root, 'macos', packages)
        self.locations.append({'physicalLocation': {'artifactLocation': {'uri': next(iter(packages))}}})
        with contextlib.redirect_stdout(io.StringIO()):
            verify(self.run_data, self.root, self.root, 'macos', packages)
        untracked = package / 'Unexpected.swift'
        untracked.write_text('struct Unexpected {}\n')
        original_list = file_list.read_text()
        file_list.write_text(original_list + str(untracked) + '\n')
        with self.assertRaisesRegex(ValueError, 'absent from its locked tree'):
            coverage['compiled_package_sources'](self.root, builds[1])
        file_list.write_text(original_list)
        lock.write_text(json.dumps({'pins': []}))
        with self.assertRaisesRegex(ValueError, 'differs from Package.resolved'):
            coverage['compiled_package_sources'](self.root, builds[1])
        lock.write_text(json.dumps({'pins': [pin]}))
        file_list.write_text('/runner/_temp/SourcePackages/checkouts/Library/Hub.swift\n')
        with self.assertRaisesRegex(ValueError, 'outside the scanned checkout'):
            coverage['compiled_package_sources'](self.root, builds[1])
        file_list.write_text('')
        with self.assertRaisesRegex(ValueError, 'No compiled package'):
            coverage['compiled_package_sources'](self.root, builds[1])


class MergedResultsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        script = runpy.run_path(str(Path(__file__).with_name('check-codeql-merge.py')))
        self.verify = script['verify']
        self.rules = sorted(script['BASELINE'].read_text().splitlines())
        self.graphs = [self.write(name, [name], alerts) for name, alerts in
                       [('mac', ['shared']), ('phone', ['shared', 'device']), ('package', []), ('ui', [])]]
        self.merged = self.write('merged', ['phone', 'mac', 'ui', 'package'], ['shared', 'shared', 'device'])

    def write(self, filename, invocations, alerts):
        component = {'name': 'codeql/swift-queries', 'semanticVersion': 'test-pack',
                     'rules': [{'id': rule} for rule in self.rules]}
        run = {'tool': {'driver': {'name': 'CodeQL', 'semanticVersion': '2.27.6'}, 'extensions': [component]},
               'automationDetails': {'id': '/language:swift/'},
               'columnKind': 'utf16CodeUnits',
               'artifacts': [{'location': {'uri': 'Sources/Shared.swift', 'uriBaseId': '%SRCROOT%'}}],
               'invocations': [{'executionSuccessful': True, 'workingDirectory': {'uri': graph}}
                               for graph in invocations],
               'results': [{'ruleId': self.rules[0], 'rule': {'id': self.rules[0], 'index': 0, 'toolComponent': {'index': 0}},
                            'message': {'text': alert}, 'locations': [{'physicalLocation': {
                                'artifactLocation': {'index': 0}, 'region': {'startLine': 2, 'startColumn': 4}}}],
                            'partialFingerprints': {'primaryLocationLineHash': alert}} for alert in alerts]}
        path = self.root / filename
        self.save(path, run)
        return path

    @staticmethod
    def save(path, run):
        path.write_text(json.dumps({'runs': [run]}))

    def test_arbitrary_inputs_and_overlapping_findings(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.verify(self.merged, self.graphs)
            merged_three = self.write('three', ['mac', 'package', 'phone'], ['shared', 'shared', 'device'])
            self.verify(merged_three, self.graphs[:3])

    def test_column_units_apply_to_text_results_and_may_be_omitted_for_empty_inputs(self):
        for path in [*self.graphs, self.merged]:
            run = json.loads(path.read_text())['runs'][0]
            if run['results']:
                run['columnKind'] = 'unicodeCodePoints'
            else:
                del run['columnKind']
            self.save(path, run)
        with contextlib.redirect_stdout(io.StringIO()):
            self.verify(self.merged, self.graphs)
        for kind in ['utf16CodeUnits', 'invalid', None]:
            run = json.loads(self.merged.read_text())['runs'][0]
            if kind is None:
                del run['columnKind']
            else:
                run['columnKind'] = kind
            self.save(self.merged, run)
            with self.subTest(kind=kind), self.assertRaisesRegex(ValueError, 'columnKind'):
                self.verify(self.merged, self.graphs)

    def test_nested_uri_bases_remain_bound_to_their_original_workspace(self):
        roots = {'%SRCROOT%': {'uri': 'src/', 'uriBaseId': 'PROJECT'}, 'PROJECT': {'uri': 'file:///workspace/'}}
        for path in [*self.graphs, self.merged]:
            run = json.loads(path.read_text())['runs'][0]
            run['originalUriBaseIds'] = dict(roots)
            # Compatible graphs may also carry their own disjoint named directories.
            if path in (self.graphs[0], self.merged):
                run['originalUriBaseIds']['EXTRA'] = {'uri': 'tools/', 'uriBaseId': 'PROJECT'}
            self.save(path, run)
        with contextlib.redirect_stdout(io.StringIO()):
            self.verify(self.merged, self.graphs)
        for binding in [{'uri': 'file:///different-workspace/'}, None]:
            run = json.loads(self.graphs[0].read_text())['runs'][0]
            if binding is None:
                del run['originalUriBaseIds']['PROJECT']
            else:
                run['originalUriBaseIds']['PROJECT'] = binding
            self.save(self.graphs[0], run)
            with self.subTest(binding=binding), self.assertRaisesRegex(ValueError, 'uri_bases'):
                self.verify(self.merged, self.graphs)

    def test_missing_extra_or_substituted_graph_and_alert(self):
        for ids, alerts in [(['mac', 'phone', 'package'], ['shared', 'shared', 'device']),
                            (['mac', 'phone', 'package', 'package'], ['shared', 'shared', 'device']),
                            (['mac', 'phone', 'package', 'ui', 'extra'], ['shared', 'shared', 'device']),
                            (['mac', 'phone', 'package', 'ui'], ['shared', 'shared', 'shared']),
                            (['mac', 'phone', 'package', 'ui'], ['shared', 'device'])]:
            with self.subTest(ids=ids, alerts=alerts), self.assertRaises(ValueError):
                self.verify(self.write('wrong', ids, alerts), self.graphs)

    def test_failed_analysis_altered_fingerprint_or_location(self):
        for change in ['failed', 'fingerprint', 'location', 'descriptor-index', 'artifact-index', 'extra-metric']:
            run = json.loads(self.merged.read_text())['runs'][0]
            row = run['results'][0]
            if change == 'failed':
                run['invocations'][0]['executionSuccessful'] = False
            elif change == 'fingerprint':
                row['partialFingerprints']['primaryLocationLineHash'] = 'different'
            elif change == 'location':
                row['locations'][0]['physicalLocation']['region'] = {'startLine': 3}
            elif change == 'descriptor-index':
                row['rule']['index'] = 1
            elif change == 'artifact-index':
                row['locations'][0]['physicalLocation']['artifactLocation']['index'] = -1
            else:
                run['properties'] = {'metricResults': [{'value': 17}]}
            altered = self.root / 'altered'
            self.save(altered, run)
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.verify(altered, self.graphs)

    def test_each_input_needs_the_same_full_default_suite(self):
        file = self.graphs[-1]
        original = file.read_text()
        for change in ['missing', 'renamed descriptor', 'different pack', 'wrong driver', 'failed', 'incremental']:
            run = json.loads(original)['runs'][0]
            component = run['tool']['extensions'][0]
            if change == 'missing':
                component['rules'].pop()
            elif change == 'renamed descriptor':
                component['rules'][0]['name'] = 'wrong'
            elif change == 'different pack':
                component['semanticVersion'] = 'different-pack-release'
            elif change == 'wrong driver':
                run['tool']['driver']['semanticVersion'] = 'different-version'
            elif change == 'failed':
                run['invocations'][0]['executionSuccessful'] = False
            else:
                run['properties'] = {'incrementalMode': 'diff-informed'}
            self.save(file, run)
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.verify(self.merged, self.graphs)

    def test_duplicate_paths_and_reusing_output_are_rejected(self):
        alias = self.root / 'graph-alias'
        alias.symlink_to(self.graphs[0])
        for inputs in [self.graphs[:2], [*self.graphs, self.graphs[0]], [*self.graphs, alias], [*self.graphs, self.merged]]:
            with self.subTest(inputs=inputs), self.assertRaises(ValueError):
                self.verify(self.merged, inputs)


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
