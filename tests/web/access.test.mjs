// Unit tests for the Not allowed screen's waiting line (DESIGN.md D69): the Mac closes a
// rejected nmesh device with 4001 and the reason `pending:<name>`. Run: node --test tests/web
import test from 'node:test';
import assert from 'node:assert/strict';
import { showWaiting, waitingText } from '../../web/access.js';

test('a pending close reason gives the waiting line with the device name', () => {
  assert.equal(waitingText('pending:iPhone 15'), 'Waiting for approval on the Mac (device: iPhone 15)');
  assert.equal(waitingText('pending:'), 'Waiting for approval on the Mac');
});

test('other close reasons give no waiting line', () => {
  assert.equal(waitingText('not_allowed'), '');
  assert.equal(waitingText(''), '');
  assert.equal(waitingText(undefined), '');
});

test('the waiting line is shown only when the Mac is waiting, and as text', () => {
  const el = { textContent: '', hidden: true };
  showWaiting(el, 'pending:<b>Pad</b>');
  assert.equal(el.hidden, false);
  assert.equal(el.textContent, 'Waiting for approval on the Mac (device: <b>Pad</b>)');
  showWaiting(el, 'not_allowed');
  assert.equal(el.hidden, true);
  assert.equal(el.textContent, '');
});
