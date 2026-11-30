// Paste an image as an image (DESIGN.md D68): which clipboard content a paste event carries,
// the conversion of types the Mac may not paste well to PNG, and the 25 MiB limit. The text
// field (input.js) and the desktop key sink (desktop.js) call these; app.js sends the bytes.
import { IMAGE_MAX_BYTES } from './upload.js';

/// Image types sent as they are; GIF keeps its animation. Anything else (HEIC, HEIF, TIFF,
/// BMP, …) is converted to PNG first.
export const PASSTHROUGH_IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);

/// One line that is only a URL: what a browser adds as text when an image is copied.
const URL_ONLY = /^(?:https?:\/\/\S+|data:\S+|blob:\S+)$/i;

/// What a paste carries. `items`: [{kind, type}] of the clipboard; `text`: its text/plain.
/// 'image' when there is an image and no text, or the text is just the image's URL; 'text'
/// when there is other text (Office cells and rich text also carry a picture: text wins, as
/// before D68); 'none' otherwise.
export function pickPasteKind(items, text) {
  const hasImage = [...(items ?? [])].some((i) => i?.kind === 'file' && /^image\//.test(i.type ?? ''));
  const t = (text ?? '').trim();
  if (hasImage && (t === '' || URL_ONLY.test(t))) return 'image';
  return text ? 'text' : 'none';
}

/// The image File of a paste event's clipboardData when pickPasteKind says 'image', or null
/// (the paste is left to the browser or the existing text path).
export function pastedImage(clipboardData) {
  if (!clipboardData) return null;
  const items = [...(clipboardData.items ?? [])];
  const files = [...(clipboardData.files ?? [])];
  const list = items.length > 0 ? items : files.map((f) => ({ kind: 'file', type: f.type, getAsFile: () => f }));
  let text = '';
  try { text = clipboardData.getData?.('text/plain') ?? ''; } catch { text = ''; }
  if (pickPasteKind(list, text) !== 'image') return null;
  const item = list.find((i) => i.kind === 'file' && /^image\//.test(i.type ?? ''));
  return item?.getAsFile?.() ?? null;
}

export const IMAGE_TOO_LARGE = 'Image too large (max 25 MiB)';

/// The bytes to send for a pasted image: the file itself for PNG/JPEG/GIF/WebP, otherwise
/// `convertToPng(file)` (a Blob). Over 25 MiB (before or after converting) toasts the 🖼 Image
/// "too large" message and returns null; a failed conversion toasts and returns null.
export async function preparePastedImage(file, { convertToPng = imageToPng, toast }) {
  if (file.size > IMAGE_MAX_BYTES) { toast(IMAGE_TOO_LARGE); return null; }
  let out = file;
  if (!PASSTHROUGH_IMAGE_TYPES.has(file.type)) {
    try { out = await convertToPng(file); } catch { out = null; }
    if (!out) { toast('Could not read the image'); return null; }
  }
  if (out.size > IMAGE_MAX_BYTES) { toast(IMAGE_TOO_LARGE); return null; }
  if (out.size === 0) { toast('The image is empty'); return null; }
  return out;
}

/// Decodes the image in the browser (Safari reads HEIC) and encodes it as PNG.
export async function imageToPng(file) {
  let source;
  let width;
  let height;
  let url = null;
  if (typeof createImageBitmap === 'function') {
    try { source = await createImageBitmap(file); width = source.width; height = source.height; } catch { source = null; }
  }
  if (!source) {
    url = URL.createObjectURL(file);
    source = new Image();
    source.src = url;
    try { await source.decode(); } finally { URL.revokeObjectURL(url); }
    width = source.naturalWidth;
    height = source.naturalHeight;
  }
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  canvas.getContext('2d').drawImage(source, 0, 0);
  source.close?.();
  return new Promise((resolve, reject) => canvas.toBlob((b) => (b ? resolve(b) : reject(new Error('png'))), 'image/png'));
}
