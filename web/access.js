// The Not allowed screen (DESIGN.md D32, D69). The Mac closes a rejected socket with 4001;
// for an nmesh device it is waiting to approve, the close reason is `pending:<device name>`.

export const PENDING_PREFIX = 'pending:';

/// The waiting line for a 4001 close reason, or '' when the Mac is not waiting for approval.
export function waitingText(reason) {
  if (typeof reason !== 'string' || !reason.startsWith(PENDING_PREFIX)) return '';
  const name = reason.slice(PENDING_PREFIX.length).trim();
  return name ? `Waiting for approval on the Mac (device: ${name})` : 'Waiting for approval on the Mac';
}

/// Shows or hides the waiting line under the Not allowed text.
export function showWaiting(el, reason) {
  const text = waitingText(reason);
  el.textContent = text;
  el.hidden = !text;
}
