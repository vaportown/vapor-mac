// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Run SessionTableTests with VAPOR_TEST_IMAGES set, then give this check its emitted batch.
const [checkout, receipt] = process.argv.slice(2);
if (!checkout || !receipt) {
  throw new Error('Usage: node scripts/check-session-table-interop.mjs VAPOR_UI_CHECKOUT SESSION_TABLE_EDITS_JSON');
}
const { applyViewEdits } = await import(pathToFileURL(resolve(checkout, 'web/view-document.mjs')).href);
const base = JSON.parse(await readFile(resolve(checkout, 'fixtures/session-view.json'), 'utf8'));
const batch = JSON.parse(await readFile(receipt, 'utf8'));
const { columns } = applyViewEdits(base, batch);
assert.deepEqual(columns, [
  { id: 'session-name', field: 'name', label: 'Conversation' },
  { id: 'session-status', field: 'status', label: 'Status' },
]);
console.log('Vapor UI applied the native Sessions edit batch at revision ' + batch.baseRevision);
