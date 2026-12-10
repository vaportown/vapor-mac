# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check that GitHub's CodeQL merger preserves the verified Swift reports."""
from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
import json
from pathlib import Path


BASELINE = Path(__file__).resolve().parents[1] / '.github/codeql/swift-default-rules.txt'


def signature(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'))


def indexed(items, index):
    if type(index) is not int or not 0 <= index < len(items):
        raise ValueError('Invalid SARIF reference index')
    return items[index]


class References:
    """Resolve references whose table positions can legitimately change in a merge."""

    def __init__(self, run):
        self.artifacts = run.get('artifacts', [])
        self.driver = run['tool']['driver']
        self.extensions = run['tool'].get('extensions', [])

    def normalize(self, value):
        if isinstance(value, list):
            return [self.normalize(child) for child in value]
        if not isinstance(value, dict):
            return value
        out = {}
        for key, child in value.items():
            if key == 'artifactLocation' and 'index' in child:
                location = dict(indexed(self.artifacts, child['index'])['location'])
                location.pop('index', None)
                for name, item in child.items():
                    if name != 'index' and name in location and location[name] != item:
                        raise ValueError('Conflicting SARIF artifact location')
                out[key] = location | {k: v for k, v in child.items() if k != 'index'}
            elif key in ('rule', 'associatedRule', 'descriptor') and 'index' in child:
                table = 'notifications' if key == 'descriptor' else 'rules'
                component = self.driver
                if 'toolComponent' in child:
                    component = indexed(self.extensions, child['toolComponent']['index'])
                descriptor = indexed(component[table], child['index'])
                if 'id' in child and descriptor['id'] != child['id']:
                    raise ValueError('Conflicting SARIF descriptor reference')
                out[key] = {k: v for k, v in child.items() if k not in ('index', 'toolComponent')}
                out[key]['id'] = descriptor['id']
                out[key]['toolComponent'] = [component['name'], component.get('semanticVersion')]
            else:
                out[key] = self.normalize(child)
        return out


@dataclass
class Report:
    version: str
    column_kind: str | None
    uri_bases: set
    descriptors: set
    suite: set
    invocations: Counter
    findings: Counter
    metrics: Counter


def report(path, required):
    referenced_bases = set()

    def collect_uri_base(obj):
        if 'uriBaseId' in obj:
            referenced_bases.add(obj['uriBaseId'])
        return obj

    [run] = json.loads(path.read_text(), object_hook=collect_uri_base)['runs']
    refs = References(run)
    if (refs.driver['name'] != 'CodeQL' or run['automationDetails']['id'] != '/language:swift/'
            or 'incrementalMode' in run.get('properties', {})):
        raise ValueError(f'Expected a full CodeQL Swift report in {path}')
    invocations = run['invocations']
    if not invocations or not all(i.get('executionSuccessful') is True for i in invocations):
        raise ValueError(f'Unsuccessful Swift analysis in {path}')

    column_kind = run.get('columnKind')
    if ('columnKind' in run or run['results']) and column_kind not in ('utf16CodeUnits', 'unicodeCodePoints'):
        raise ValueError(f'Missing or invalid Swift columnKind in {path}')
    # An originally unbound base must remain unbound. A definition from another
    # input would otherwise redirect its relative locations, including nested bases.
    uri_bases = {base: None for base in referenced_bases}
    for base, location in run.get('originalUriBaseIds', {}).items():
        uri_bases[base] = signature(refs.normalize({'artifactLocation': location})['artifactLocation'])

    descriptors = set()
    rule_ids = set()
    suite = set()
    for component in [refs.driver, *refs.extensions]:
        for table in ('rules', 'notifications'):
            for descriptor in component.get(table, []):
                identity = (component['name'], component.get('semanticVersion'), table, signature(descriptor))
                descriptors.add(identity)
                if table == 'rules':
                    rule_ids.add(descriptor['id'])
                    if component['name'] == 'codeql/swift-queries' and descriptor['id'] in required:
                        suite.add((descriptor['id'], identity))
    missing = required - {rule for rule, _ in suite}
    if missing:
        raise ValueError(f'Default Swift rule descriptors missing in {path}: {sorted(missing)}')
    for row in run['results']:
        if row['ruleId'] not in rule_ids or row.get('rule', {}).get('id', row['ruleId']) != row['ruleId']:
            raise ValueError(f'Undeclared or conflicting Swift result rule in {path}')

    def records(rows):
        return Counter(signature(refs.normalize(row)) for row in rows)

    return Report(refs.driver['semanticVersion'], column_kind, set(uri_bases.items()), descriptors, suite,
                  records(invocations), records(run['results']),
                  records(run.get('properties', {}).get('metricResults', [])))


def verify(merged, inputs):
    if len(inputs) < 3:
        raise ValueError('At least three isolated Swift reports are required')
    files = [path.stat() for path in [merged, *inputs]]
    if len({(file.st_dev, file.st_ino) for file in files}) != len(files):
        raise ValueError('The merged report and each Swift input must be distinct files')
    required = set(BASELINE.read_text().splitlines())
    if not required:
        raise ValueError('The default Swift rule baseline is empty')
    actual = report(merged, required)
    expected = Report(actual.version, actual.column_kind, set(), set(), actual.suite, Counter(), Counter(), Counter())
    for path in inputs:
        source = report(path, required)
        if source.version != expected.version or source.suite != expected.suite:
            raise ValueError(f'CodeQL version or Swift default suite differs in {path}')
        if source.column_kind is not None and source.column_kind != actual.column_kind:
            raise ValueError(f'Merged Swift columnKind differs from {path}')
        expected.uri_bases.update(source.uri_bases)
        expected.descriptors.update(source.descriptors)
        expected.invocations.update(source.invocations)
        expected.findings.update(source.findings)
        expected.metrics.update(source.metrics)
    for field in ('uri_bases', 'descriptors', 'invocations', 'findings', 'metrics'):
        if getattr(actual, field) != getattr(expected, field):
            raise ValueError(f'Merged Swift {field} differ from the verified inputs')
    print(f'Verified {len(inputs)} Swift reports, {sum(actual.invocations.values())} invocations, '
          f'{len(actual.findings)} distinct result records and {sum(actual.findings.values())} result rows')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('merged', type=Path)
    parser.add_argument('inputs', type=Path, nargs='+')
    args = parser.parse_args()
    verify(args.merged, args.inputs)
