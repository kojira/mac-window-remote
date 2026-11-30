// Unit tests for pasting an image as an image (DESIGN.md D68): which clipboard content wins,
// the PNG conversion of HEIC and other types, the 25 MiB limit, `image.paste` chunks, the text
// field's paste, and ⌘V on the desktop key sink. Run: node --test tests/web
import test from 'node:test';
import assert from 'node:assert/strict';
import { IMAGE_TOO_LARGE, pastedImage, pickPasteKind, preparePastedImage } from '../../web/imagepaste.js';
import { IMAGE_MAX_BYTES, imagePasteMessages } from '../../web/upload.js';
import { DesktopKeyboard, PASTE_WAIT_MS, isPasteShortcut } from '../../web/desktop.js';

const img = (type = 'image/png') => ({ kind: 'file', type });
const str = { kind: 'string', type: 'text/plain' };

/// A paste event's clipboardData with optional image file and text.
function clipboard({ file = null, text = '' } = {}) {
  const items = [];
  if (file) items.push({ kind: 'file', type: file.type, getAsFile: () => file });
  if (text) items.push({ kind: 'string', type: 'text/plain', getAsFile: () => null });
  return { items, files: file ? [file] : [], getData: (t) => (t === 'text/plain' ? text : '') };
}
const fakeFile = (type, size = 10) => ({ type, size, name: 'image' });

test('pickPasteKind: image only is an image; text wins unless it is only a URL', () => {
  assert.equal(pickPasteKind([img()], ''), 'image');
  assert.equal(pickPasteKind([img('image/heic')], undefined), 'image');
  assert.equal(pickPasteKind([img(), str], 'https://example.com/cat.png'), 'image');
  assert.equal(pickPasteKind([img(), str], '  http://example.com/a?b=c  \n'), 'image');
  assert.equal(pickPasteKind([img(), str], 'data:image/png;base64,AAAA'), 'image');
  assert.equal(pickPasteKind([img(), str], 'blob:https://example.com/1234'), 'image');
  // Office cells and rich text carry a picture of the text: the text wins, as before D68.
  assert.equal(pickPasteKind([img(), str], 'A1\tB1\nA2\tB2'), 'text');
  assert.equal(pickPasteKind([img(), str], 'see https://example.com'), 'text');
  assert.equal(pickPasteKind([img(), str], 'https://a.example\nhttps://b.example'), 'text');
  assert.equal(pickPasteKind([str], 'hello'), 'text');
  assert.equal(pickPasteKind([{ kind: 'file', type: 'application/pdf' }], ''), 'none');
  assert.equal(pickPasteKind([], ''), 'none');
});

test('pastedImage returns the image file only when the image wins', () => {
  const png = fakeFile('image/png');
  assert.equal(pastedImage(clipboard({ file: png })), png);
  assert.equal(pastedImage(clipboard({ file: png, text: 'https://example.com/x.png' })), png);
  assert.equal(pastedImage(clipboard({ file: png, text: 'cells' })), null);
  assert.equal(pastedImage(clipboard({ text: 'hello' })), null);
  assert.equal(pastedImage(null), null);
  // Only `files` (some browsers): still found.
  assert.equal(pastedImage({ items: [], files: [png], getData: () => '' }), png);
});

test('PNG, JPEG, GIF, and WebP pass through; HEIC and others are converted to PNG', async () => {
  const converted = [];
  const convertToPng = async (f) => { converted.push(f.type); return fakeFile('image/png', 20); };
  const toasts = [];
  for (const type of ['image/png', 'image/jpeg', 'image/gif', 'image/webp']) {
    const f = fakeFile(type);
    assert.equal(await preparePastedImage(f, { convertToPng, toast: (t) => toasts.push(t) }), f);
  }
  assert.deepEqual(converted, []);
  for (const type of ['image/heic', 'image/heif', 'image/tiff', 'image/bmp']) {
    const out = await preparePastedImage(fakeFile(type), { convertToPng, toast: (t) => toasts.push(t) });
    assert.equal(out.type, 'image/png');
  }
  assert.deepEqual(converted, ['image/heic', 'image/heif', 'image/tiff', 'image/bmp']);
  assert.deepEqual(toasts, []);
  const failed = await preparePastedImage(fakeFile('image/heic'), { convertToPng: async () => { throw new Error('x'); }, toast: (t) => toasts.push(t) });
  assert.equal(failed, null);
  assert.deepEqual(toasts, ['Could not read the image']);
});

test('over 25 MiB shows the 🖼 Image "too large" toast and sends nothing', async () => {
  const toasts = [];
  const toast = (t) => toasts.push(t);
  assert.equal(await preparePastedImage(fakeFile('image/png', IMAGE_MAX_BYTES + 1), { toast }), null);
  assert.equal(await preparePastedImage(fakeFile('image/heic', 100), { convertToPng: async () => fakeFile('image/png', IMAGE_MAX_BYTES + 1), toast }), null);
  assert.deepEqual(toasts, [IMAGE_TOO_LARGE, IMAGE_TOO_LARGE]);
  assert.equal(IMAGE_TOO_LARGE, 'Image too large (max 25 MiB)');
  assert.ok(await preparePastedImage(fakeFile('image/png', IMAGE_MAX_BYTES), { toast }));
});

test('image.paste chunks have the image chunk framing', () => {
  const chunks = [...imagePasteMessages('p1', new Uint8Array(10), 4)];
  assert.deepEqual(chunks.map((c) => [c.offset, c.end]), [[0, 4], [4, 8], [8, 10]]);
  const b = chunks[1].data;
  const n = new DataView(b.buffer, b.byteOffset).getUint32(0);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(b.subarray(4, 4 + n))), { t: 'image.paste', id: 'p1', size: 10, offset: 4 });
});

// ---------- desktop ⌘V (D45 key sink) ----------

const key = (code, k, mods = {}) => ({ code, key: k, metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, ...mods });
const ev = (e) => ({ ...e, prevented: false, preventDefault() { this.prevented = true; } });

function desktop() {
  const sent = [];
  const pasted = [];
  const timers = [];
  const kb = new DesktopKeyboard({
    sink: null, isActive: () => true, send: (m) => sent.push(m), onPasteImage: (f) => pasted.push(f),
    setTimer: (fn, ms) => { const t = { fn, ms, cleared: false }; timers.push(t); return t; },
    clearTimer: (t) => { t.cleared = true; },
  });
  return { kb, sent, pasted, timers };
}

test('⌘V / Ctrl+V are the paste shortcut; other combos are not', () => {
  assert.equal(isPasteShortcut({ t: 'key', key: 'v', mods: ['cmd'] }), true);
  assert.equal(isPasteShortcut({ t: 'key', key: 'v', mods: ['ctrl'] }), true);
  assert.equal(isPasteShortcut({ t: 'key', key: 'v', mods: ['cmd', 'shift'] }), false);
  assert.equal(isPasteShortcut({ t: 'key', key: 'c', mods: ['cmd'] }), false);
  assert.equal(isPasteShortcut({ t: 'text', text: 'v' }), false);
});

test('desktop ⌘V with an image on the clipboard pastes it as an image, not the key', () => {
  const { kb, sent, pasted } = desktop();
  const down = ev(key('KeyV', 'v', { metaKey: true }));
  kb.onKeyDown(down);
  assert.equal(down.prevented, false, 'the browser must fire paste');
  assert.deepEqual(sent, []);
  const png = fakeFile('image/png');
  const paste = ev({ clipboardData: clipboard({ file: png }) });
  kb.onPaste(paste);
  assert.equal(paste.prevented, true);
  assert.deepEqual(pasted, [png]);
  assert.deepEqual(sent, []);
  const up = ev(key('KeyV', 'v'));
  kb.onKeyUp(up);
  assert.equal(up.prevented, true);
});

test('desktop ⌘V with text sends ⌘V to the Mac exactly as before', () => {
  const { kb, sent, pasted } = desktop();
  kb.onKeyDown(ev(key('KeyV', 'v', { metaKey: true })));
  const paste = ev({ clipboardData: clipboard({ text: 'hello' }) });
  kb.onPaste(paste);
  assert.equal(paste.prevented, true, 'the text is not inserted in the key sink');
  assert.deepEqual(sent, [{ t: 'key', key: 'v', mods: ['cmd'] }]);
  assert.deepEqual(pasted, []);
  // Ctrl+V (Windows) is the same.
  kb.onKeyDown(ev(key('KeyV', 'v', { ctrlKey: true })));
  kb.onPaste(ev({ clipboardData: clipboard({ text: 'x' }) }));
  assert.deepEqual(sent.at(-1), { t: 'key', key: 'v', mods: ['ctrl'] });
});

test('desktop ⌘V without a paste event still sends ⌘V after the wait, and a late paste is dropped', () => {
  const { kb, sent, timers } = desktop();
  kb.onKeyDown(ev(key('KeyV', 'v', { metaKey: true })));
  assert.equal(timers[0].ms, PASTE_WAIT_MS);
  timers[0].fn();
  assert.deepEqual(sent, [{ t: 'key', key: 'v', mods: ['cmd'] }]);
  const late = ev({ target: null, clipboardData: clipboard({ text: 'x' }) });
  kb.onPaste(late);
  assert.deepEqual(sent.length, 1);
  // A key typed before the paste event sends the ⌘V first, in order.
  kb.onKeyDown(ev(key('KeyV', 'v', { metaKey: true })));
  kb.onKeyDown(ev(key('KeyA', 'a')));
  assert.deepEqual(sent.slice(1), [{ t: 'key', key: 'v', mods: ['cmd'] }, { t: 'text', text: 'a' }]);
  assert.equal(timers[1].cleared, true);
});

test('without onPasteImage, ⌘V is sent at once as before', () => {
  const sent = [];
  const kb = new DesktopKeyboard({ sink: null, isActive: () => true, send: (m) => sent.push(m) });
  const down = ev(key('KeyV', 'v', { metaKey: true }));
  kb.onKeyDown(down);
  assert.equal(down.prevented, true);
  assert.deepEqual(sent, [{ t: 'key', key: 'v', mods: ['cmd'] }]);
});
