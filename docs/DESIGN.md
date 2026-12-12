# mac-window-remote — Design (v0.2)

Status: **Slice 1 implemented, then replaced by revision 2 (§11: WebRTC video and
trackpad-style input), which is implemented and awaits acceptance on a real iPhone.
§12 (D32) replaces pairing with the Mac owner's Tailscale identity. §13 (D33) replaces the
viewer's top bar with a bottom bar that has quick-switch slots. §14 (D34) replaces the
D13 key bar with a key panel. §15 (D35) adds resizing the Mac window to fit the phone.
§16 (D36) adds pasting the iPhone clipboard or an image; §17 (D37) adds ⌘F1 and ⌘Tab keys (§27 D48 swaps ⌘Tab for ⌘W).
§19 (D39) plays the Mac's audio on the iPhone; §20 (D40) adds an Apps launcher tab. §23 (D45) adds
a desktop browser's mouse and keyboard; §29 (D51) sends text copied on the Mac to the viewing device.** Sections marked *Superseded by §11* describe
slice 1 behavior that revision 2 removes. This file is the source of truth for the
implementation. If the implementation discovers a fact that contradicts this
document, stop the affected work, update this document first, then continue.

## 1. Goal and scope

From an iPhone, view and operate **one selected Mac window at a time** over a private
Tailscale network.

The user experience, end to end:

1. On the Mac, a menu bar app runs in the background. It needs Screen Recording and
   Accessibility permission, which a person grants once.
2. On the iPhone, the user opens a Tailscale HTTPS URL in Safari (or from a Home
   Screen icon). *(§12 D32: no pairing; the iPhone must be signed in to Tailscale as the
   Mac's owner.)*
3. The iPhone shows a list of the Mac's visible windows. The user taps one.
4. The window streams to the phone. The user pinches to zoom, pans with two fingers,
   taps to click, drags with one finger to scroll, and types with the iPhone keyboard.
   Japanese IME and dictation work because only committed text is sent to the Mac.
   *Revision 2 (§11) changes the gestures to a trackpad model: one finger moves the
   Mac cursor relatively, two fingers scroll, three fingers pan, and the video arrives
   over WebRTC so it also works well on mobile networks.*
5. Later slices add: sending iPhone clipboard text to the Mac clipboard (optionally
   pasting it), sending an image that the Mac saves as a temp file and returns as a
   path, and a key bar with modifiers and user-defined key combos.

### Honest constraints (shown to users in the README and in the web UI where relevant)

- **The Mac must be unlocked and its display awake.** macOS does not render windows
  while the screen is locked, so nothing can be captured or operated.
  While a client is viewing, the app keeps the display from sleeping due to idle time
  (see D15). The user's own auto-lock and screen saver settings still apply.
- **Only windows that are on screen in the current Space can be picked.** Minimized
  windows, hidden apps, and windows in other Spaces are not listed.
- **Viewing does not move windows, but operating does.** Viewing an occluded window works
  because ScreenCaptureKit captures the window's own content. Any click, scroll, or key
  input first brings the target window to the front, because macOS delivers synthetic
  input to whatever is on screen at that point.
- **The Mac's pointer really moves.** Input goes through real mouse and keyboard events,
  so someone using the Mac at the same time will see the pointer move and focus change.
- **macOS asks again for Screen Recording.** On recent macOS versions a person at the Mac
  must periodically confirm that the app may keep recording the screen. This cannot be
  automated.

### Non-goals (explicitly out of scope)

- ~~Audio streaming.~~ §19 (D39) adds Mac → iPhone audio. ~~Microphone audio stays out of
  scope.~~ §35 (D57) sends the viewing device's microphone to a virtual Mac input.
- Full-desktop or multi-monitor desktop view. Only one window is streamed. The window
  may be on any display.
- Operating a locked Mac, unlocking it, or waking a sleeping Mac.
- Minimized windows, other Spaces, and Mission Control or Space switching.
- Exposing the app outside the tailnet. Tailscale Funnel and port forwarding are
  explicitly unsupported.
- More than one connected client at a time.
- General file transfer or file sync. Images are sent only to get a path, and nothing is
  sent from the Mac to the iPhone.
- Sending the Mac clipboard to the iPhone.
- A native iOS app, App Store or Mac App Store distribution, and notarized binaries.
- ~~H.264, WebRTC, or adaptive bitrate in the MVP.~~ Revision 2 (§11) adds all three,
  because the user often connects over mobile networks.
- Window thumbnails and app icons in the window list.
- Non-macOS hosts.

## 2. Key decisions

### D1. One process on the Mac, one static web client
- **Mac:** a single Swift app, `MacWindowRemote.app`, running as a menu bar agent
  (`LSUIElement = YES`) with no Dock icon. It contains the HTTP/WebSocket server,
  capture, input injection, clipboard, and uploads. It has no helper processes and no
  daemons.
- **iPhone:** a static web app (HTML + CSS + vanilla ES modules, **no build step and no
  framework**) served by the Mac app. It includes a minimal `manifest.webmanifest` and
  `apple-mobile-web-app-capable` meta so it can be added to the Home Screen.
- **Why:** this is the fewest moving parts. Swift is needed for ScreenCaptureKit and
  CGEvent. A no-build web client can be edited and reloaded without extra tooling.
- **Minimum versions:** macOS 14 Sonoma or later (for `SCContentFilter.pointPixelScale`,
  `SCStreamConfiguration.ignoreShadowsSingleWindow`, and Hummingbird 2). iOS 16.4 or
  later, using Safari or a Home Screen web app.

### D2. Server stack and binding
- The server uses **Hummingbird 2** with **HummingbirdWebSocket** through SwiftPM. It
  serves static files and one WebSocket endpoint on one port.
- It binds to **`127.0.0.1` only**. The default port is `8765`, and the port can be
  changed in Settings. Changing the port restarts the listener.
- Only `tailscale serve` (D5) and local processes can reach the server. It never binds to
  `0.0.0.0` or to a tailnet or LAN interface.
- Routes:
  - `GET /`, `/app.js`, `/*.js`, `/style.css`, `/manifest.webmanifest`, `/icon-*.png`:
    static files, served without authentication. They contain no secrets.
  - `GET /ws`: WebSocket. The first message must be `auth` (D6). **All functionality
    goes over this socket**, including image upload, so only one channel needs
    authentication.
  - *Amended by §12 D32:* every request, static files included, must carry the owner's
    `Tailscale-User-Login`; there is no `auth` message.

### D3. Transport for the MVP: JPEG frames over WebSocket with ack-based flow control
> *Superseded by §11 D20–D22.* The JPEG pipeline and `frame.ack` are removed once the
> WebRTC video track works; there is no dual path.
- The server sends binary WebSocket messages with the framing in §4.1. Each message
  holds a JSON header and one **complete JPEG** of the window. There are no diff tiles.
- **Frame source:** `SCStream` with `SCContentFilter(desktopIndependentWindow:)`.
  - `showsCursor = true`, `ignoreShadowsSingleWindow = true`.
  - `minimumFrameInterval = 1/15 s`, `queueDepth = 5`, pixel format BGRA.
  - Frames whose `SCStreamFrameInfo.status` is not `.complete` are skipped. This covers
    idle frames, where the window has not changed, so a static window costs no
    bandwidth.
- **Encoding:** `VTCreateCGImageFromCVPixelBuffer` to `CGImageDestination` (JPEG, quality
  0.7) on a serial encode queue.
- **Flow control:** at most **one frame is in flight**. After sending frame N, the server
  waits for `frame.ack {frameId: N}`. While it waits, it keeps only the newest complete
  `CMSampleBuffer`, holding one reference and replacing it when a newer one arrives.
  When the ack arrives, it encodes and sends that buffer. As a result, a slow network
  lowers the frame rate rather than adding latency.
- **Why JPEG:** trivial on both ends. `createImageBitmap` decodes in Safari. The MVP is
  a single window at 15 fps or less on a tailnet, so bandwidth of about 1–5 Mbit/s
  while the window changes is acceptable. There are no codec or WebCodecs compatibility
  risks for the first slice.
- **Later path (not in this design's slices):** H.264 via VideoToolbox
  (`VTCompressionSession`, low-latency, Annex B), decoded in the browser with WebCodecs
  `VideoDecoder`. It would use the same WebSocket and the same header framing with
  `t: "video"`. The ack-based flow control would be replaced by keyframe requests.
  WebRTC is not planned, because inside a tailnet it adds signaling and ICE complexity
  with no benefit.

### D4. Capture resolution and Retina
> *Amended by §11 D21:* pixel format, output-size alignment, and the resize path change
> for the H.264 encoder. The 2560 px cap and the 500 ms bounds poll stay.
- The output size in pixels is the window size in points × `filter.pointPixelScale`.
  For example, a window on a Retina display has scale 2.
- The long edge is capped at **2560 px**, scaling both axes proportionally. This keeps
  text sharp when pinch-zoomed on a phone and bounds JPEG size.
- The window's bounds are polled every **500 ms** using `CGWindowListCopyWindowInfo`
  (`kCGWindowListOptionIncludingWindow`, window id). If the size changes by 1 pt or more,
  the server calls `stream.updateConfiguration` with the new output size. If the window
  id disappears from the list, the server sends `view.state window_gone` and stops the
  stream.

### D5. HTTPS via `tailscale serve` (secure context), with a clipboard fallback
- iOS Safari exposes `navigator.clipboard.readText()` only in a secure context, and only
  in response to a user gesture. The app therefore relies on **`tailscale serve`**, which
  terminates HTTPS with a valid `*.ts.net` certificate and proxies to
  `http://127.0.0.1:8765`. WebSocket proxying works through it.
- The user runs a command once. The app shows it with a Copy button and does not run it:
  `tailscale serve --bg http://127.0.0.1:8765`
- The page URL becomes `https://<your-mac>.<tailnet>.ts.net/`.
- The Mac app does **not** call Tailscale APIs or CLIs. The user enters the base URL once
  in Settings ("iPhone URL"). The app uses it only to build the pairing QR code.
- **Clipboard fallback:** if `readText()` rejects or is unavailable, a sheet with a
  textarea opens. The user long-presses and chooses Paste, then taps Send. This is also
  the path when the page is opened over plain HTTP.
- `tailscale serve` exposes the page to every device in the tailnet. The pairing secret
  (D6) is what restricts who can use it.
- *Amended by §12 D32:* the Mac app runs `tailscale status --json` to learn its owner's
  login, and the "iPhone URL" setting and pairing QR code are removed. The Tailscale
  identity header restricts who can use the page.

### D6. Authentication: a single pairing secret
> *Superseded by §12 D32.* There is no pairing secret, pairing code, QR code, Keychain
> item, or secret file any more; the Mac admits only its owner's Tailscale login. The
> text below records the slice 1 design.
- On first launch the Mac app generates **32 random bytes** (`SecRandomCopyBytes`),
  encoded as base64url. This is the pairing secret. It is stored in the **Keychain**
  (generic password, service `mac-window-remote`). It is never written to logs.
  *(A short-lived amendment moved it to an owner-only file before D32 removed it.)*
- **Pair iPhone… window (menu bar):**
  - A QR code of `<iPhone URL>/#pair=<secret>`.
  - The same secret as a copyable "pairing code".
  - A note if the iPhone URL is not set.
- **Web client pairing:**
  - If `location.hash` contains `pair=`, the client stores the secret in `localStorage`
    (`mwr.secret`) and removes the fragment with `history.replaceState`. The fragment is
    never sent to the server and never appears in proxy logs.
  - If no secret is stored, the client shows the Pair screen with a text field for the
    pairing code. This matters because a Home Screen web app has separate storage from
    Safari, so a user who adds the page to the Home Screen after pairing in Safari pastes
    the code once more.
- **WebSocket authentication:**
  - The first client message must be `{"t":"auth","secret":…}` within 5 s.
  - The server compares it in constant time.
  - If it matches, the server replies with `hello`.
  - Otherwise the server closes with code **4001** (`auth_failed`). The client then
    clears the stored secret and shows the Pair screen with "Pairing code was rejected.
    Pair again from the Mac menu."
- **Reset pairing** (menu bar) generates a new secret and closes any open session with
  4001.
- **Single client:** a newly authenticated connection replaces the current one. The old
  one is closed with **4002** (`replaced`) and shows "Opened on another device/tab".
- No rate limiting and no Origin checks. The secret has 256 bits, the server is reachable
  only through the tailnet, and nothing else carries authority.

### D7. Coordinate mapping (touch → image → window points → global points)
> *Superseded by §11 D24.* The server owns the cursor position; the client sends
> relative deltas, so frame headers, `frameId` lookup, and `stale_coordinates` go away.
- **Frame header** (§4.1) carries:
  - `frameId`, `windowId`
  - `width`, `height`: image size in px
  - `content: {x, y, w, h}`: the window's content rect inside the image, in px. This is
    derived from `SCStreamFrameInfo.contentRect × contentScale` and equals the full image
    except briefly during a resize.
  - `window: {x, y, w, h}`: the window's global frame in **points** at capture time. The
    origin is top-left, using the CG global display coordinates that CGEvent also uses.
- **Client:**
  1. The client draws the image on a `<canvas>` with a CSS transform for zoom and pan.
  2. For a touch, it inverts the transform to get image px `(ix, iy)`.
  3. It normalizes against the content rect: `u = (ix − content.x)/content.w`,
     `v = (iy − content.y)/content.h`.
  4. If `u` or `v` is outside [0, 1], it ignores the touch (no click).
  5. It sends `{u, v, frameId}`.
- **Server:**
  1. The server keeps the headers of the last 16 frames sent.
  2. It looks up `frameId`. If the id is unknown, it uses the latest frame.
  3. It computes `p = currentOrigin + (u × frame.window.w, v × frame.window.h)`, where
     `currentOrigin` is the window's bounds origin **queried right now**, so a moved
     window still gets the right point.
  4. The size comes from the frame the user saw, because after a resize the content is
     normally anchored top-left.
  5. If `p` is outside the current bounds, the input is rejected with error
     `stale_coordinates` and nothing is clicked.
- Retina scale never reaches the client, because normalized coordinates hide it.
- Scroll deltas are converted the same way. The client sends deltas in content-normalized
  units, `du` and `dv`, and the server multiplies them by `frame.window.w/h` to get
  points.

### D8. Focusing the target window
> *Superseded by §11 D25* (focus once per target, never wait per input). Steps 1–3 below
> are reused; the per-input 300 ms wait is removed.

Before every input (pointer, scroll, text, key, paste), the input actor does the
following:
1. **Is the window already frontmost?** It checks the first layer-0 on-screen window in
   `CGWindowListCopyWindowInfo(.optionOnScreenOnly)`. If that has the target `windowId`,
   the rest of this list is skipped.
2. **Activate the owning app:** `NSRunningApplication(processIdentifier: pid).activate()`.
3. **Raise the window through Accessibility:**
   - The app gets `AXUIElementCreateApplication(pid)` and reads `kAXWindowsAttribute`.
   - It picks the AX window whose `AXPosition` and `AXSize` equal the CG bounds (within
     1 pt). Among several matches, it prefers the one whose `AXTitle` equals the CG
     window name.
   - It performs `kAXRaiseAction` and sets `kAXMainAttribute = true`.
   - If nothing matches, activating the app is the best effort.
   - **No private APIs** (such as `_AXUIElementGetWindow`).
4. **Wait for the result:** it polls step 1 every 20 ms, up to **300 ms**, then posts the
   input anyway.

### D9. Input injection with CGEvent
- Events come from `CGEventSource(stateID: .hidSystemState)` and are posted to
  `.cghidEventTap`.
- All input is processed **in order** on one serial input actor.
  *Amended by §11 D25:* cursor moves and scrolls are coalesced (latest wins) and never
  wait behind focus.
- **Click:** `mouseMoved` to `p`, then `leftMouseDown` and `leftMouseUp` with
  `mouseEventClickState = n`. A double-click is two down/up pairs with click state 1
  and then 2.
- **Right-click:** `rightMouseDown` and `rightMouseUp`.
- **Drag:** `leftMouseDown` at the start, `leftMouseDragged` for each move, and
  `leftMouseUp` at the end. If the socket closes during a drag, the server posts
  `leftMouseUp` at the last point, so a button is never left stuck.
- **Scroll:** move the pointer to `p`, then post
  `CGEvent(scrollWheelEvent2Source:units:.pixel, wheelCount:2, …)` with the point deltas.
  The direction is "natural": content follows the finger.
- **Text (committed Unicode):**
  - Text is split into grapheme-cluster-safe chunks of **≤ 20 UTF-16 units** (the CGEvent
    Unicode string limit).
  - Each chunk is a keyDown/keyUp pair with `keyboardSetUnicodeString` and virtual key 0,
    with modifier flags cleared.
  - `\n` is sent as a Return key and `\t` as a Tab key.
  - **IME safety:** a Mac input method, such as Japanese kana mode, could reinterpret
    these events. Before typing, the injector saves `TISCopyCurrentKeyboardInputSource()`,
    selects `TISCopyCurrentASCIICapableKeyboardLayoutInputSource()`, types, and then
    restores the saved source. Text therefore never goes through the Mac IME.
- **Special keys and combos:**
  - Named keys map to `kVK_*` virtual key codes (table in §4.3), using ANSI positions for
    letters, digits, and punctuation.
  - A combo is modifier keyDowns (`kVK_Command`/`Control`/`Option`/`Shift`, with
    cumulative flags), then the key down/up with flags, then modifier keyUps in reverse.

### D10. iPhone text input: compose on the phone, send on Return
> *Amended by §31 D53:* the field is a one-row `<textarea>` that wraps and grows with its
> text; the Return and Backspace rules below are unchanged.
- The input bar has a normal `<input type="text">` field, with autocorrect and
  autocapitalize off. The user types, uses Japanese IME conversion, or dictates entirely
  **on the phone**. Nothing is sent while the text is being composed.
- **Return** (the `keydown` Enter with `isComposing == false`):
  - If the field is non-empty: send `text` with the field's value, then clear the field.
    This sends the text only, without Enter.
  - If the field is empty: send `key Enter`.
- **Backspace in an empty field** (`beforeinput` `deleteContentBackward` on an empty
  value) sends `key Backspace`.
- **Why:** it is deterministic with IME candidates, predictive text, and dictation
  revisions, which all edit the field before commit. Streaming every keystroke would
  break them.

### D11. Clipboard text (slice 2)
> *Amended by §16 D36:* 📋 Paste in the key panel always pastes into the viewed window; no
> preview or Copy to Mac. The text travels as a binary WebSocket message.
- The **Clipboard** button calls `navigator.clipboard.readText()` inside the tap handler.
  On failure it opens the fallback textarea sheet (D5).
- The sheet and preview show the first 200 characters and have two actions:
  **Copy to Mac** (`paste: false`) and **Paste into window** (`paste: true`).
- On the Mac, the app calls `NSPasteboard.general.clearContents()` and
  `setString(_, forType: .string)`. If `paste` is true, it focuses the window (D8) and
  sends ⌘V.
- The previous Mac clipboard is **not** restored, because the user asked to put the text
  there.
- The maximum is 1 MiB of UTF-8. Larger text is rejected with `too_large`.

### D12. Image → temp file → path (slice 3)
> *Amended by §16 D36:* 🖼 Image in the key panel pastes the path into the viewed window; no
> `action`. The image is sent in 256 KiB chunks; the server's frame limit stays small. No
> "Open uploads folder" menu item yet.
- The **Image** button opens `<input type="file" accept="image/*">`. iOS offers the photo
  library, the camera, and Files. iOS normally converts HEIC to JPEG for web uploads, and
  whatever arrives is stored as-is.
- The image is uploaded as one binary WebSocket message (§4.1) with header
  `{t:"image", id, action}`, where `action` is `clipboard` (the default), `type`, or
  `none`.
- **Limits:**
  - At most **25 MiB** per image. The server's maximum WebSocket frame size is 26 MiB.
  - The type is sniffed from the magic bytes. PNG, JPEG, HEIC/HEIF, GIF, and WebP are
    accepted. Anything else is rejected with `unsupported_type`.
- **Location:** `FileManager.default.temporaryDirectory/mac-window-remote/uploads/`. This
  is under the per-user `$TMPDIR` (`/var/folders/…`), which only this user can read.
  The directory is created with mode 0700.
- **Name:** `img-YYYYMMDD-HHMMSS-<4 hex>.<ext>`. The name has no spaces, so the path
  never needs quoting.
- **Action:**
  - `clipboard`: the path is put on the Mac clipboard as a string.
  - `type`: the window is focused (D8) and the path is typed (D9).
  - `none`: nothing more happens.
  In all cases the server replies with `result {path}`, and the phone shows the path
  with a toast "Saved: …/img-…png (copied on Mac)".
- **Cleanup:** at app launch and then every hour, the app deletes files in that
  directory older than **24 h**. It deletes nothing outside it. The "Open uploads
  folder" menu item reveals the directory in Finder.

### D13. Key bar and custom buttons (slice 4)
> *The key bar layout is superseded by §14 D34 (a 2×6 key panel). The one-shot and lock
> modifier rules below carry over. Custom buttons remain a later slice.*
- The key bar is a horizontally scrollable row above the text field. Defaults:
  `Esc  Tab  ←  ↑  ↓  →  ⏎  ⌫  ⌃  ⌥  ⌘  ⇧`, then the user's custom buttons, then `＋`.
- **Modifiers are one-shot:**
  - Tapping ⌃⌥⌘⇧ arms the modifier, and it is highlighted.
  - The next key-bar key, or the next committed text of **exactly one character** from
    `[a-z0-9]` or the ANSI punctuation in §4.3, is sent as `key` with the armed
    modifiers. Then the modifiers are disarmed.
  - Any other text is sent as plain `text`, and the modifiers are disarmed.
  - A long press on a modifier locks it until tapped again.
- **Custom buttons:**
  - Each button is `{label, key, mods[]}`, stored in the phone's `localStorage`
    (`mwr.buttons`). They are not synced to the Mac.
  - `＋` opens a small form: a label, a key picker (keys in §4.3), and modifier
    checkboxes.
  - Long-pressing a custom button offers Edit and Delete.
- **Pointer extras** are also in this slice: long-press and release is a right-click, and
  long-press then move is a left-button drag (D14).

### D14. Viewer gestures (the canvas uses `touch-action: none`, so all gestures are custom)
> *Superseded by §11 D23.* One-finger scroll, double-tap, absolute tap-to-point, and
> the slice 4 long-press rows are replaced by the trackpad model.
| Gesture | Effect | Slice |
|---|---|---|
| 2-finger pinch / pan | Zoom (1× = fit to screen, up to 8×) and pan the view on the phone only | 1 |
| 1-finger tap | Left click at the point | 1 |
| 2nd tap within 300 ms and 20 px | Double-click (sent as `pointer doubleClick`) | 1 |
| 1-finger drag, starting before 400 ms | Scroll the window (`scroll`, throttled to one message per animation frame) | 1 |
| 1-finger hold 400 ms, then release without moving | Right-click | 4 |
| 1-finger hold 400 ms, then move | Left-button drag (`pointer down/move/up`) | 4 |

A tap moves at most 10 px and lasts at most 400 ms. The Fit button resets zoom and pan.

### D15. Frames stop when nobody is watching

> *D66 (owner report):* after returning from the background, iOS sometimes left the `<video>` paused (black stage with a system ▶︎ that did nothing, until another window was picked). The page now resumes a paused video that has a stream on `pause`, on becoming visible, and on the next touch/click.
- Capture runs only between `view.start` and `view.stop` or disconnect, and only for the
  one selected window.
- When the page becomes hidden (`visibilitychange`), for example because the phone is
  locked or Safari is in the background, the client closes the socket. It reconnects
  when the page is visible again.
- While capture runs, the app holds an `IOPMAssertion` of type
  `PreventUserIdleDisplaySleep`, named "mac-window-remote viewing". It releases the
  assertion when capture stops.

### D16. Permissions onboarding
- **At launch**, the app checks `CGPreflightScreenCaptureAccess()` and
  `AXIsProcessTrusted()`. The menu bar icon shows a warning badge while either is
  missing.
- **Setup & Permissions window.** It opens automatically on first launch or when a
  permission is missing. It has two rows, each with a status (✅/⚠️) and two buttons:
  - **Screen Recording:**
    - "Request" calls `CGRequestScreenCaptureAccess()`.
    - "Open Settings" opens
      `x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture`.
    - After the permission is granted, the app shows "Relaunch required" with a
      **Relaunch** button, because macOS applies the grant only after a relaunch.
  - **Accessibility:**
    - "Request" calls `AXIsProcessTrustedWithOptions` with the prompt option.
    - "Open Settings" opens `…?Privacy_Accessibility`.
    - Status is re-polled every 2 s while the window is open.
  > *Amended (user decision: avoid constant polling):* permissions are checked at launch,
  > when a phone session starts, when the menu bar menu opens, and every 2 s only while
  > the Setup & Permissions window is open. There is no always-on poll.
  - The same window shows the `tailscale serve` command, the iPhone URL field, and a
    link to Pair. *(§12 D32: the allowed login field replaces the iPhone URL and Pair.)*
- **Web client:** `hello.permissions` reports both permissions.
  - Missing screen recording: the window list is replaced by "Screen Recording permission
    is missing on the Mac. Open the Mac menu bar app → Setup."
  - Missing accessibility: the viewer works, and input actions show a toast "Mac needs
    Accessibility permission to control windows."

### D17. Build, signing, and run
- **Repo layout:**
  ```
  mac/Package.swift                    SwiftPM, macOS 14, deps: hummingbird, hummingbird-websocket
  mac/Sources/MacWindowRemote/         app sources (see §5)
  mac/Tests/MacWindowRemoteTests/      unit tests (see §7)
  mac/Resources/Info.plist             LSUIElement, bundle id, usage strings
  web/                                 index.html, app.js (+ modules), style.css, manifest, icons
  scripts/build-app.sh                 swift build -c release → build/MacWindowRemote.app
  ```
- `scripts/build-app.sh` does the following:
  1. It builds in release mode.
  2. It assembles `build/MacWindowRemote.app`, copying the binary, `Info.plist`, and
     `web/` to `Contents/Resources/web`.
  3. It signs the app with `codesign --force --sign "${CODESIGN_IDENTITY:--}"`.
- **Signing and permissions:**
  - With the ad-hoc default (`-`), macOS ties the permission grants to the exact binary,
    so **each rebuild may require granting Screen Recording and Accessibility again.**
  - The README recommends setting `CODESIGN_IDENTITY` to an Apple Development certificate
    (a free Apple ID is enough) so grants survive rebuilds.
- **Run:** `open build/MacWindowRemote.app`.
- **Development:** setting the environment variable `MWR_WEB_ROOT=<repo>/web` makes the
  server read web files from disk, so client edits need only a reload.
- **Launch at login:** a toggle in Settings using `SMAppService.mainApp`.
- **No CI** in these slices. Unit tests run with `swift test` in `mac/`.

### D18. Reconnect and failure behavior
> *Amended by §11 D22/D27:* the viewer also tracks the WebRTC connection state; see D27
> for media failures. Signaling reconnect is unchanged.
The client state machine:

```
Unpaired ──code/QR──▶ Connecting ──hello──▶ WindowList ──tap──▶ Viewing
   ▲                     │  ▲                     ▲               │
   └──── close 4001 ─────┘  └── backoff ◀── socket closed/timeout ┘
                                                     (resume last window)
```
- **Reconnect:**
  - Backoff is 0.5 s, 1 s, 2 s, then 5 s maximum. It resets after `hello`.
  - While reconnecting, the viewer keeps the last frame, dimmed, with "Reconnecting…".
  - The selected `windowId` is kept in `sessionStorage`. After reconnect, the client sends
    `view.start` for it again. If the reply is `window_gone`, the client returns to the
    list with the toast "Window closed".
- **Liveness:**
  - The server sends a WebSocket ping every 10 s.
  - The client treats 15 s without any message as dead. This is safe because pings arrive
    as control frames, and during idle viewing the server sends
    `{t:"ping"}` text every 10 s too.
  - The client then closes and reconnects.
- **Server-side failures:**
  | Condition | Server behavior | Client shows |
  |---|---|---|
  | Screen Recording missing | `view.state capture_unavailable reason=permission_screen_recording` | Permission message (D16) |
  | `SCStream` stops with error (e.g. screen locked, display sleep) | `view.state capture_unavailable reason=stream_stopped`; retry `view.start` automatically every 5 s while the client stays in the viewer | "Mac screen unavailable (locked or asleep?) — retrying" |
  | Window closed / id vanished | `view.state window_gone` | Back to list + toast |
  | Accessibility missing on input | `error permission_accessibility` | Toast (D16) |
  | Input outside current window | `error stale_coordinates` | Nothing (silent) |
  | Bad or oversized message | `error bad_request` / `too_large` | Toast |
- A new `view.start` while already viewing stops the old stream first.
- A disconnect stops capture, releases a held mouse button (D9), and releases the display
  assertion (D15).

### D19. Mac menu bar UX
- **Icon:** SF Symbol `rectangle.on.rectangle`. It is filled while a client is viewing,
  so a person at the Mac can see that the screen is being watched. It shows a warning
  badge while a permission is missing.
- **Menu:** *(§12 D32 removes Pair iPhone… and Reset pairing…, adds "Allowed: <login>",
  and replaces the iPhone URL setting with the allowed login override.)*
  - Status line: "Idle", "Connected", "Viewing: <App> — <Title>", or "Permissions
    needed"
  - Pair iPhone…
  - Setup & Permissions…
  - Settings… (port, iPhone URL, launch at login)
  - Open uploads folder
  - Reset pairing…
  - Quit
- **Logs:** `os.Logger` (subsystem `mac-window-remote`). Logs contain connections, errors,
  and window ids only. They **never contain the secret, typed text, clipboard content, or
  image data.**

## 3. iPhone screens

1. **Pair.** "Scan the QR in the Mac menu bar → Pair iPhone…, or paste the pairing code."
   It has a code field and a **Pair** button, and appears only when no secret is stored.
   *(Replaced by §12 D32: a **Not allowed** screen, shown on close 4001.)*
2. **Windows.**
   - A top bar with the title "Windows", a connection dot, and a Refresh button.
   - Pull-to-refresh is not required.
   - A list of rows: the **App name** in bold and the window title below it (or
     "(untitled)"), sorted by app and then by title. There are no thumbnails.
   - The list excludes this app's own windows and windows smaller than 50×50 pt.
   - An empty state: "No windows on screen (minimized windows and other Spaces are not
     shown)."
3. **Viewer.**
   - **Top bar** (auto-hides after 3 s, and tapping the top edge shows it): ‹ Windows,
     title (App — Title), a **Fit** button, and a connection dot. *(Replaced by §13 D33:
     no top bar; ‹, quick-switch slots, and Fit are in the bottom bar.)*
   - **Canvas:** the rest of the screen, black letterbox, with the gestures in D14.
   - **Bottom bar,** always visible and moving above the keyboard using
     `visualViewport`:
     - Slice 1: ⌨︎, which focuses the text field and brings up the iOS keyboard. With the
       keyboard up, the text field is visible and Return sends (D10).
     - Slice 2: 📋 Clipboard.
     - Slice 3: 🖼 Image.
     - Slice 4: the key bar row (D13).
   - **Overlays:** "Reconnecting…", "Mac screen unavailable…", and permission messages.
4. **Sheets:** the clipboard fallback textarea (D5/D11), the custom-button form (D13), and
   toasts for results and errors.

## 4. Protocol

### 4.1 Binary framing
A binary WebSocket message contains:

`[uint32 big-endian headerLength][header: UTF-8 JSON, headerLength bytes][payload bytes]`

- Server → client: `header.t = "frame"`, and the payload is JPEG.
- Client → server: `header.t = "image"`, and the payload is image bytes.

Text WebSocket messages are single JSON objects with a `t` field. The optional `id`, a
client-chosen string, is echoed in `result` and `error`.

### 4.2 Messages
Client → server:
```jsonc
{"t":"auth","secret":"<base64url>","client":"web/0.1"}
{"t":"windows.list"}
{"t":"view.start","windowId":1234}
{"t":"view.stop"}
{"t":"frame.ack","frameId":57}
{"t":"pointer","action":"click|doubleClick|rightClick|down|move|up","u":0.42,"v":0.13,"frameId":57}
{"t":"scroll","u":0.5,"v":0.5,"du":0.0,"dv":-0.03,"frameId":57}
{"t":"text","text":"こんにちは"}
{"t":"key","key":"Enter","mods":["cmd","shift"]}
{"t":"clipboard.set","id":"c1","text":"…","paste":false}
// binary: header {"t":"image","id":"i1","action":"clipboard|type|none"} + bytes
```
Server → client:
```jsonc
{"t":"hello","server":"0.1","permissions":{"screenRecording":true,"accessibility":true}}
{"t":"windows","items":[{"id":1234,"pid":501,"app":"Safari","title":"Docs","w":1280,"h":800}]}
{"t":"view.state","windowId":1234,"state":"starting|streaming|window_gone|capture_unavailable|stopped","reason":"…"}
// binary: header {"t":"frame","frameId":57,"windowId":1234,"width":2560,"height":1600,
//                 "content":{"x":0,"y":0,"w":2560,"h":1600},
//                 "window":{"x":100,"y":80,"w":1280,"h":800}} + JPEG
{"t":"result","id":"i1","ok":true,"path":"/var/folders/…/mac-window-remote/uploads/img-….png"}
{"t":"error","id":"c1","code":"too_large","message":"…"}
{"t":"ping"}
```
Close codes: `4001` auth_failed, `4002` replaced, `4003` protocol_error (first message not
auth, or auth timeout). *(§12 D32: there is no `auth` message; `4001` is `not_allowed`,
and `4003` is no longer used.)*

Error codes: `bad_request`, `too_large`, `unsupported_type`, `window_not_found`,
`stale_coordinates`, `permission_screen_recording`, `permission_accessibility`,
`internal`.

`pointer`, `scroll`, `text`, and `key` produce no `result` on success, which keeps
latency low. They produce an `error` on failure. `clipboard.set` and `image` always
produce a `result` or an `error`.

### 4.3 Key names
- `Enter, Tab, Escape, Backspace, Delete (forward), Space, ArrowLeft, ArrowRight,
  ArrowUp, ArrowDown, Home, End, PageUp, PageDown, F1–F12`
- `a–z, 0–9`
- `` - = [ ] \ ; ' , . / ` ``, using ANSI virtual key positions
- Mods: `ctrl, opt, cmd, shift`

Unknown key names are rejected with `bad_request`.

## 5. Mac source components (`mac/Sources/MacWindowRemote/`)
| File | Responsibility |
|---|---|
| `App.swift` | `@main`, `MenuBarExtra`, windows for Pair / Setup / Settings |
| `Settings.swift` | UserDefaults (port, iPhone URL), `SMAppService` toggle |
| `TailscaleIdentity.swift` | owner login from `tailscale status --json` (cached, Settings override), header check (§12 D32) |
| `AccessControl.swift` | `AccessDecision`: the one access rule per listener (Tailscale D32, nmesh D69), `Nmesh-Peer-*` parsing, npub |
| `NmeshDevices.swift` | allowed nmesh devices (UserDefaults) and devices waiting for approval (memory) (§42 D69) |
| `Permissions.swift` | preflight/request/open-settings/relaunch |
| `Server.swift` | Hummingbird app: static files (bundle or `MWR_WEB_ROOT`), `/ws` |
| `Session.swift` | one active client, auth, message decode/dispatch, replace logic, pings |
| `Protocol.swift` | Codable messages, binary framing encode/decode |
| `WindowCatalog.swift` | `SCShareableContent` listing + filtering, CG bounds lookup |
| `CaptureSession.swift` | `SCStream`, resize polling, JPEG encode, ack flow control, frame header ring |
| `CoordinateMapper.swift` | pure mapping of (u, v, frame header, current bounds) to a global point or reject |
| `WindowFocuser.swift` | frontmost check, activate, AX raise/main |
| `InputInjector.swift` | CGEvent mouse/scroll/text/key, input-source switch, stuck-button release |
| `KeyMap.swift` | key name to `kVK_*` table |
| `Clipboard.swift` | NSPasteboard set + ⌘V |
| `UploadStore.swift` | sniff, size check, save, cleanup timer |
| `DisplayAssertion.swift` | IOPMAssertion hold/release |

The web client (`web/`) contains `index.html`, `style.css`, `app.js` (state machine,
socket), `viewer.js` (canvas, transform, gestures), `input.js` (text field, key bar,
custom buttons), and `manifest.webmanifest`.

## 6. Slices and acceptance criteria
All acceptance checks run on a real iPhone (Safari) against a real Mac through
`tailscale serve`, unless marked *unit*.

### Slice 1 — MVP: pair → pick window → view → zoom → click → type
1. After a clean install, the Setup window guides the user through granting both
   permissions, including the relaunch. The menu then shows "Idle" with no badge.
2. The pairing QR code opens the page in Safari, which lands on the Windows list. A
   wrong pairing code shows the rejection message. With a Home Screen web app, the user
   can pair by pasting the code.
3. The list shows on-screen windows as "App — Title". Minimized windows do not appear.
4. When the user taps a window, the image appears within 2 s. When the window's content
   changes on the Mac, the phone updates. A static window produces no frames: checking
   the server log shows no frames sent for 10 s of idleness.
5. Pinch zoom up to 8× shows sharp text on a Retina Mac. Two-finger pan works. Fit
   resets zoom and pan.
6. Tapping a button or link in the window (zoomed, and after the window was moved on the
   Mac) clicks exactly that element. The window comes to the front if it was behind.
   Double-tapping a word in a text editor selects it.
7. One-finger drag scrolls a web page or document in the window.
8. The user taps ⌨︎, types Japanese with the iPhone IME (for example, converting
   "にほんご" to "日本語"), and presses Return. "日本語" appears in the focused text field
   on the Mac. This holds **both with the Mac input source set to ABC and with it set to
   Japanese kana mode.** Afterwards, the Mac input source is the same as before.
9. Dictating a sentence and pressing Return inserts exactly the dictated text. Return
   with an empty field sends Enter. Backspace with an empty field deletes one character
   on the Mac.
10. Reconnect: turning Wi-Fi off and on again on the phone, or locking and unlocking it,
    returns to the same window automatically with "Reconnecting…" shown in between.
    Closing the window on the Mac returns the phone to the list with "Window closed".
11. Opening the page in a second tab or device closes the first with "Opened on another
    device/tab".
12. *Unit:*
    - `CoordinateMapper`: identity, Retina scale, content letterbox, moved window,
      resized window, out-of-bounds reject.
    - Protocol binary framing round-trip.
    - Text chunking: emoji or ZWJ sequences and combining marks are never split, and
      chunks are ≤ 20 UTF-16 units.
    - `PairingSecret` compare.
    - Auth: a wrong or late first message closes with 4001/4003.

### Slice 2 — Clipboard text
1. After copying text on the iPhone, tapping 📋 and then allowing the iOS "Paste" prompt
   shows a preview. **Copy to Mac** puts the text on the Mac clipboard, and ⌘V on the
   Mac pastes the same text, including newlines and Japanese.
2. **Paste into window** pastes it into the viewed window's focused field.
3. When `readText` is denied, the fallback textarea sheet appears, and pasting there and
   sending works the same way.
4. Text over 1 MiB shows a "too large" toast, and the Mac clipboard is unchanged.

### Slice 3 — Image → temp path
1. When the user picks a photo, the toast shows the path, and the Mac clipboard contains
   exactly that path. The file exists under `$TMPDIR/mac-window-remote/uploads/` and
   opens as an image.
2. With the action "type", the path is typed into the focused field of the viewed window.
3. A 30 MiB file is rejected with a "too large" toast. A non-image file is rejected with
   `unsupported_type`. Neither leaves a file behind.
4. *Unit:* magic-byte sniffing for each accepted type, name format, and cleanup deleting
   files older than 24 h and keeping newer ones.

### Slice 4 — Key bar, custom buttons, pointer extras
1. Esc, Tab, the arrows, ⏎, and ⌫ act on the Mac window.
2. ⌘ followed by typing "a" selects all. ⌘ ⇧ followed by "z" redoes. Modifiers disarm
   after use, and a long-press lock persists.
3. A custom button such as "⌘⇧4" or "Ctrl-C" can be created. It survives a page reload,
   works when tapped, and can be edited or deleted.
4. Long-press and release right-clicks, and a context menu appears. Long-press and drag
   selects text or moves a slider. Closing the socket during a drag leaves no stuck
   button.
5. *Unit:* the `KeyMap` table covers every name in §4.3, and the modifier event order is
   correct.

## 7. Testing approach
- **Swift unit tests** (`swift test`) cover the pure, bug-prone logic: coordinate
  mapping, framing, text chunking, key map, upload sniffing and cleanup, and the auth
  handshake with a test WebSocket client.
- Capture, CGEvent, and AX are verified by the manual device acceptance steps above,
  because mocks of those APIs would only mirror the implementation.
- No JavaScript test harness. The web client is small and is verified on a real device.

## 8. Human setup steps (documented in the README when implemented)
1. Install Tailscale on the Mac and the iPhone, signed in to the same tailnet. In the
   Tailscale admin console, enable **MagicDNS** and **HTTPS Certificates**.
2. Build and run the app (D17). Optionally set `CODESIGN_IDENTITY` so permissions survive
   rebuilds.
3. On the Mac, grant **Screen Recording** (then Relaunch) and **Accessibility** through
   the Setup window.
4. Run `tailscale serve --bg http://127.0.0.1:8765` once.
5. On an iPhone signed in to Tailscale with the **same account as the Mac** (§12 D32), open
   `https://<your-mac>.<tailnet>.ts.net/` in Safari. Optionally, use Share → **Add to
   Home Screen**. There is no pairing step.
6. Keep the Mac unlocked while using it remotely. Confirm macOS's periodic Screen
   Recording prompts when they appear.

## 9. Security summary
- The server is reachable only through loopback, so only `tailscale serve` (the tailnet)
  and local processes can reach it.
- All functionality requires the Mac owner's Tailscale identity (§12 D32), and there is
  one client at a time.
- *(§12 D32)* Access is limited to the Mac owner's Tailscale login, which `tailscale
  serve` asserts in `Tailscale-User-Login`. There is no secret to store or leak.
- Uploaded files go to the per-user temp directory with mode 0700 and are deleted after
  24 h.
- Anyone who can already run processes as the Mac user, or who controls a paired phone,
  can already control the Mac. Defending against that is out of scope.

## 10. Implementation notes (slice 1)
Facts found while implementing slice 1 that the sections above did not state. None of them
changes the UX, the protocol, or the permissions.

- **D7 content rect.** Apple documents `SCStreamFrameInfo.contentRect` as "points in
  surface", `scaleFactor` as the display's px per point, and `contentScale` as the
  original-to-surface scale. It does not document how they combine, and "`contentRect ×
  contentScale`" alone does not give image pixels on a Retina display. The server converts
  with `scaleFactor` and `contentScale`, and picks the reading that is closest to the full
  image. That is the steady state, because the output size follows the window size (D4).
  The result is clamped to the image. The chosen values are logged at debug level so the
  device check in slice 1 acceptance item 6 can confirm them.
- **D9 input source switch.** `TISSelectInputSource` does not take effect synchronously.
  The injector waits 60 ms after selecting the ASCII-capable source before it posts the
  text. It also waits 60 ms after posting, before it restores the saved source. It switches
  only when the current source is not already the ASCII-capable one. The TIS calls run on
  the main thread.
- **D6 Keychain access after a rebuild.** *(Obsolete: §12 D32 removed the Keychain.)*
  With the ad-hoc signature (D17), a rebuilt binary was a new code identity, and reading
  the Keychain item waited on a macOS "allow access" prompt.
- **D17 toolchain.** `scripts/build-app.sh` runs `xcrun swift`, so it uses the selected
  Xcode, or `DEVELOPER_DIR` when that is set, rather than whatever `swift` comes first in
  `PATH`. The current dependency graph (swift-crypto 5 through swift-nio-ssl) needs Swift
  6.3 or later to parse its manifest.
- **Slice 1 key names.** The phone sends only `Enter` and `Backspace` in slice 1, and the
  text chunker sends `Tab` for `\t`. `KeyMap` holds just those three. The server rejects
  other names and any non-empty `mods` with `bad_request`. The full §4.3 table arrives with
  the key bar in slice 4. *(§14 D34 adds the full §4.3 table and `mods`.)*
- **Slice 1 message size.** `/ws` accepts messages up to 1 MiB in slice 1. D12 raises the
  limit to 26 MiB when image upload arrives in slice 3. Binary client messages get
  `bad_request` until then.

## 11. Revision 2 — WebRTC transport and trackpad input (approved)

Why: on a real iPhone, slice 1 felt unusable. The cursor reacted late, one-finger drags
scrolled instead of moving the pointer, and the ack-gated JPEG stream updated slowly.
The user often connects from mobile networks through Tailscale, so the transport must
degrade gracefully under loss and variable bandwidth. The user approved these decisions:
trackpad-style relative input, three-finger pan, long-press drag lock, focus once per
target, and WebRTC from the start.

Scope: this revision replaces D3, D7, D8, and D14, and amends D4, D9, and D18. Pairing,
auth, the window list, text input (D10), permissions (D16), and later-slice features
(D11–D13) are unchanged, except that their messages travel over the data channel
(D22). Slices 2–4 keep their order after this revision ships.

### D20. WebRTC library for the Mac: `stasel/WebRTC` (SwiftPM binary xcframework)

- **Package:** `https://github.com/stasel/WebRTC.git`, pinned with `exact: "153.0.0"`
  (Chromium milestone M153). This is a binary target: a prebuilt, universal
  (arm64 + x86_64) `WebRTC.xcframework`, about 45 MB to download. It needs no Chromium
  build, depot_tools, or Xcode project. It has been maintained for years and its
  releases track Chromium milestones.
- **License:** the build scripts are BSD-3-Clause, and the binary is Google's WebRTC
  under its BSD-3-Clause license plus the WebRTC patent grant
  (`https://webrtc.org/support/license`). The xcframework ships its `LICENSE`; the app
  bundle copies it to `Contents/Resources/WebRTC-LICENSE`. H.264 encoding and decoding
  use Apple VideoToolbox, not a bundled codec, so no H.264 codec library is
  redistributed. The spike found no OpenH264 or FFmpeg symbols in the binary.
- **Spike on this Mac (2026-09, deleted afterwards),** built with Swift 6.3.1 through
  `xcrun swift build`:
  - The package resolves and links. Swift can import the `WebRTC` module, and the
    framework is embedded as `@rpath/WebRTC.framework`.
  - `RTCDefaultVideoEncoderFactory` offers H.264 (profiles `640c1f` and `42e01f`), VP8,
    VP9, and AV1.
  - An in-process sender and receiver negotiated with **no ICE servers**, reached ICE
    `connected` over host candidates, and moved a sendonly H.264 track and two data
    channels (one unordered with `maxRetransmits = 0`, one reliable). `outbound-rtp`
    reported `encoderImplementation = VideoToolbox`, and the receiver decoded every
    encoded frame.
  - Host candidate gathering with no STUN produced UDP and TCP candidates on every
    interface, **including the tailnet's CGNAT (100.64.0.0/10) address**.
  - **Found limitation (drives D21):** the stock H.264 encoder takes its VideoToolbox
    profile *and level* from the negotiated `profile-level-id`. With the offered levels
    (3.1), 1280×720 and 1024×768 encoded, but 1280×800, 1920×1080, and 2560×1600 failed
    with `kVTParameterErr` (-12902) and the encoder suspended. The same sizes encoded
    and decoded at level 5.2 (`640c34`). BGRA and NV12 input behaved the same.
- **App integration:**
  - `Package.swift` adds the product `WebRTC`. `scripts/build-app.sh` copies
    `WebRTC.framework` from the build products into `Contents/Frameworks/`, adds the
    `@executable_path/../Frameworks` rpath (a linker setting in `Package.swift`), and
    signs the framework before the app (`codesign --force --sign` for each, inner first).
  - `RTCInitializeSSL()` runs once at launch. One `RTCPeerConnectionFactory` lives for
    the app's lifetime.
- **Rejected alternatives:**
  - Building Chromium WebRTC from source: hours of build, a large toolchain, and no
    benefit for this app.
  - Pure-Swift or other WebRTC stacks: none on SwiftPM offer a mature SRTP, congestion
    control, and VideoToolbox H.264 path.
  - A Pion (Go) sidecar: a second process and language, which breaks D1.
  - LiveKit's `WebRTC-swift` binary: comparable, but it is tuned for the LiveKit SDK;
    stasel/WebRTC is the plain upstream build.

### D21. Video: ScreenCaptureKit → custom capturer → H.264 track
- **Capture** stays one `SCStream` with `SCContentFilter(desktopIndependentWindow:)`
  (D3/D4), with these changes:
  - `pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12). VideoToolbox
    encodes it without a BGRA → YUV conversion.
  - `minimumFrameInterval = 1/30 s` (up from 1/15). WebRTC drops frames itself when
    bandwidth is short.
  - `showsCursor = false`. The phone draws its own cursor overlay (D24), which is never
    blurred by compression and never lags behind the video.
  - `queueDepth = 5`, `ignoreShadowsSingleWindow = true`, and skipping non-`.complete`
    frames stay. An idle window therefore produces no frames and no bandwidth.
  - **Output size:** window points × `pointPixelScale`, long edge capped at 2560 px
    (D4), then **rounded down to even width and height** (a 4:2:0 requirement).
- **Capturer:** a `WindowVideoCapturer: RTCVideoCapturer` wraps each complete sample's
  `CVPixelBuffer` in `RTCCVPixelBuffer` and calls
  `source.capturer(_:didCapture:)` with `RTCVideoFrame(rotation: ._0,
  timeStampNs: <sample PTS in ns>)`. The source is
  `factory.videoSource(forScreenCast: true)`, so WebRTC treats it as screen content
  (resolution is kept, and frame rate is reduced first under pressure).
- **Encoder factory:** `ScreenH264EncoderFactory: RTCVideoEncoderFactory`.
  - `supportedCodecs()` returns only H.264, with the usual profiles Constrained Baseline
    `42e01f` and High `640c1f`, `packetization-mode=1`, and `level-asymmetry-allowed=1`.
    These match what Safari offers, so negotiation succeeds. Offering only H.264 means
    negotiation cannot silently pick a software codec.
  - `createEncoder` passes the negotiated info to `RTCVideoEncoderH264` **with the level
    byte replaced by 5.2** (`42e034` or `640c34`, profile kept). Level 5.2 covers the
    2560×1600 cap at 30 fps. The spike showed that this encodes and decodes 1280×800,
    1728×1117, and 2560×1600, which fail at the negotiated level 3.1.
  - The stream can therefore exceed the level that the phone declared. Apple's hardware
    decoder handles level 5.2, so Safari is expected to play it; acceptance 1 checks this
    on the device (see the risks at the end of this section).
- **Track:** one video track (`trackId = "window"`) on the offer's transceiver, set to
  `sendonly` (D22), with `setCodecPreferences` to the H.264 entries of
  `rtpSenderCapabilities`.
  - Sender parameters: `degradationPreference = maintainResolution` (text stays sharp;
    the frame rate drops instead), `maxBitrateBps = 8_000_000`,
    `maxFramerate = 30`.
  - Bitrate and frame rate then follow WebRTC's congestion control (transport-wide
    congestion control, NACK retransmission, and PLI/FIR keyframe requests). The app
    adds no bitrate logic of its own.
- **Resize:** when the 500 ms bounds poll (D4) sees a size change, the server calls
  `stream.updateConfiguration` with the new even-rounded size. The capturer then emits
  frames of the new size, and the encoder reconfigures and sends a keyframe by itself.
  The `<video>` element on the phone follows the intrinsic size change.
- **Window change:** `view.start` for another window stops the old `SCStream` and starts
  a new one feeding **the same capturer and track**. No renegotiation is needed.
- **Idle:** when nothing is viewed, the transceiver stays; the capturer simply delivers
  no frames.

### D22. Signaling and data channels
- **Signaling** runs over the existing authenticated `/ws` WebSocket (D2, D6), so it
  inherits pairing, auth, and the single-client rule. The **phone is the offerer**; the
  Mac answers. Each peer connection has a `pc` sequence number chosen by the client, and
  the server ignores messages whose `pc` is not the current one.
- **Order of events:**
  1. After `hello`, the client creates an `RTCPeerConnection` with
     `{iceServers: [], bundlePolicy: "max-bundle"}` and a `recvonly` video transceiver.
  2. It creates the two data channels (below), creates an offer, applies it locally,
     and sends `rtc.offer`.
  3. The server creates its peer connection and applies the offer. It then takes the
     offer's video transceiver, sets its direction to `sendonly`, attaches the track
     (D21) with `sender.track`, applies the H.264 codec preferences, answers, and sends
     `rtc.answer`.
  4. Both sides trickle ICE candidates with `rtc.ice` as they are gathered. An end of
     candidates is sent as `rtc.ice` with `candidate: null`.
  5. When the client's `connectionState` becomes `connected`, the client sends
     `windows.list` and continues as in slice 1.
- **Data channels,** created by the client before the offer, so both are in the SDP:
  | Label | Options | Carries |
  |---|---|---|
  | `motion` | `ordered: false`, `maxRetransmits: 0` | `move`, `scroll` |
  | `control` | reliable, ordered (defaults) | every other input message, and all server results for input |
  - Each data channel message is one UTF-8 JSON object with a `t` field (§4.2 style).
  - Losing a `motion` message is harmless, because each `move` carries its own delta and
    the next one continues; a lost delta only makes that one step shorter.
- **What stays on the WebSocket:** `auth`, `hello`, `windows.list`/`windows`,
  `view.start`/`view.stop`/`view.state`, `ping`, the `rtc.*` signaling messages, and
  `error` for those. Input and input results move to the data channels. Upload and
  clipboard messages (slices 2–3) use `control`; images larger than one data channel
  message are split as described when slice 3 is implemented.
- **Single client:** replacing a session (4002, D6) also closes its peer connection.

### D23. Trackpad gestures (replaces D14)
The viewer uses `touch-action: none`, so every gesture is custom. The recognizer is a
pure state machine in `web/gestures.js` that consumes touch points and time and emits
intents; `viewer.js` wires DOM events to it. Thresholds are constants at the top of the
file.

| Gesture | Effect |
|---|---|
| 1 finger move | Relative cursor move (D24). Never warps to the touch point. |
| 1 finger tap | Left click at the current cursor. While a drag lock is active, the tap releases it instead (mouse up). |
| 1 finger long-press | Starts a drag lock: left button down at the current cursor. Later 1-finger moves send drags. A **"Dragging — tap to release"** badge stays visible. |
| 2 finger tap | Right click at the current cursor. |
| 2 finger move | Scroll, both axes (natural direction: content follows the fingers). |
| 3 finger move | Pan the zoomed view on the phone only. |
| Pinch (2 fingers, distance changes) | Zoom the view on the phone only, 1× (fit) to 8×. The Fit button resets zoom and pan. |

- **Thresholds:**
  - `TAP_SLOP = 8` CSS px: a touch that moves less than this is still a tap or long-press
    candidate. Movement is the max distance of any finger from its start.
  - `TAP_MAX_MS = 250`: a tap lifts within this time.
  - `LONG_PRESS_MS = 450`: a single finger held still this long starts the drag lock,
    confirmed with a short vibration where `navigator.vibrate` exists (it does not on
    iOS; the badge is the confirmation).
  - `PINCH_START = 12` CSS px change in finger distance decides pinch over 2-finger
    scroll. Once a 2-finger gesture is classified, it stays that kind until all fingers
    lift.
    *D64 (owner request):* except that a scroll becomes a pinch once the finger distance has
    changed by `PINCH_FROM_SCROLL = 30` CSS px since the gesture began, so a pinch that started
    with a little drift (often over a scrollable area) still zooms. A pinch never turns into a
    scroll.
- **States:** `idle → one(pending) → one(moving) | tap | longPress`,
  `idle → two(pending) → two(scroll) | two(pinch) | twoTap`, and
  `three(pan)`. Adding a finger upgrades the gesture (1→2→3) and cancels a pending tap;
  removing fingers ends it when the count reaches zero. A gesture never downgrades, so a
  lifted second finger does not turn a scroll into a cursor move.
- **Tap timing:** taps are sent on lift. There is no double-tap recognition, so a single
  tap is never delayed. A double-click is two quick taps; the Mac turns them into a
  double-click by itself when they are close in time and place (D26).
- **Drag lock:** only a long-press starts it; only a tap (or disconnect) ends it. Two-
  and three-finger gestures during a drag lock work normally and keep the button held.

### D24. Relative cursor and the cursor overlay

> *D65 (owner request):* while zoomed in, moving the arrow with the trackpad past the visible area scrolls the view along, keeping the arrow 32 CSS px inside the edge (clamped to the image as usual). Only the user's own moves do this; when the Mac moves the cursor (a click elsewhere, an app warping it) the view stays put.
- **Source of truth:** the Mac owns the cursor position for the viewed window, stored
  as window-normalized coordinates `(cu, cv)` in [0, 1] × [0, 1] on the input actor.
  It starts at the window's center when viewing starts.
- **Client delta → server:** a 1-finger move sends `{t:"move", dx, dy}` in
  **window-normalized units**, computed from finger CSS px as
  `dx = fingerDx × SENSITIVITY / (videoCssWidth × zoom)` (and likewise for `dy`), where
  `videoCssWidth` is the width of the video at fit. So one finger-width of travel moves
  the cursor the same distance on the visible video at any zoom, and `SENSITIVITY = 1.5`
  makes a thumb-sized swipe cover a useful distance.
  - Moves are coalesced in the client: at most one `move` per animation frame, carrying
    the sum of deltas since the last send.
- **Server:** it adds the delta to `(cu, cv)`, **clamps to [0, 1]**, maps to global
  points with the window's current bounds (`bounds.origin + (cu × w, cv × h)`, queried
  now), and posts `mouseMoved`, or `leftMouseDragged` while the drag lock is held.
  - The cursor therefore never leaves the target window, and a window moved on the Mac
    keeps the cursor at the same place inside it.
- **Overlay:** the phone draws a cursor arrow over the `<video>` at `(cu, cv)`. It is white with a black outline, like the Mac's arrow, so it stays visible on white and dark windows.
  - The client predicts locally: it applies each sent delta immediately, with the same
    clamp, so the arrow moves with the finger at display rate.
  - The server confirms: on `control` it sends `{t:"cursor", u, v, seq}` after each
    applied move batch, at most 30 times per second, where `seq` echoes the highest
    `move.seq` it applied. The client re-bases its prediction on it and re-applies only
    the deltas sent after `seq`. The overlay is thus correct even when `motion`
    messages are lost.
  - The overlay is drawn in video coordinates, so zoom and pan move it with the image.
  - When the view is zoomed and the cursor leaves the visible area, the view does not
    follow; the user pans with three fingers (approved behavior).
- **Clicks, scrolls, and drags** act at `(cu, cv)` as confirmed by the server, never at
  a touch point.
- `stale_coordinates` is no longer produced: the clamp makes every cursor position valid.

### D25. Focus policy (replaces the per-input wait in D8)
- The input actor keeps `focusedWindowId`. Before an input that needs the window in
  front (click, drag start, scroll, text, key), it checks whether the target is the
  frontmost layer-0 window (D8 step 1, a cheap `CGWindowList` call).
  - If it is frontmost, nothing else happens.
  - If not, it runs D8 steps 2–3 (activate, AX raise) **once** and records the target
    as focused. It does **not** poll or wait.
- Focus is requested when viewing starts, when the viewed window changes, and when an
  input finds the target not frontmost. It is never requested for a plain cursor
  `move`: moving the pointer over a background window does not need focus.
- **The first click after a focus change** is posted 80 ms after the raise, which gives
  the window server time to put the window in front. This is the only delay, and it
  applies only when a raise happened for that input.
- **Coalescing:** the input actor keeps one pending `move` accumulator and one pending
  `scroll` accumulator. Arriving moves and scrolls add to them; the actor drains them
  before each discrete input and after each event loop turn. Discrete inputs (clicks,
  drag state, keys, text) are ordered and never dropped. So cursor movement never
  queues behind a slow input.

### D26. Input injection changes (amends D9)
- `move`: `mouseMoved` (or `leftMouseDragged` during a drag lock) at the new cursor
  point. The event source is still `.hidSystemState`, posted to `.cghidEventTap`.
- `click`: `leftMouseDown`/`leftMouseUp` at the cursor. The server tracks the last click
  time and position; a second click within `NSEvent.doubleClickInterval` and 4 pt of
  the first gets `mouseEventClickState = 2` (then 3), so double- and triple-clicks work
  from quick taps.
- `rightClick`: `rightMouseDown`/`rightMouseUp` at the cursor.
- `drag`: `{state:"start"}` posts `leftMouseDown` at the cursor; `{state:"end"}` posts
  `leftMouseUp` at the cursor. A disconnect, a peer connection failure, a window change,
  or `view.stop` during a drag posts `leftMouseUp`, so a button is never left stuck.
- `scroll`: `CGEvent(scrollWheelEvent2Source:units:.pixel, wheelCount:2, …)` at the
  cursor, with deltas in points: `du × window.w` and `dv × window.h`, where the client
  computes `du`/`dv` from finger movement divided by the fit-size video dimensions and
  zoom, like `move` but without the sensitivity factor.
- `text` and `key`: unchanged (D9, D10).

### D27. ICE configuration and media failure
- **ICE config:** `iceServers: []` on both sides. No STUN or TURN server is configured
  or contacted, so no third party sees the connection.
  - Candidates are host candidates only. The phone and the Mac both have a tailnet
    address, so a host candidate pair over the tailnet interface connects directly
    (or through Tailscale's own DERP relay when a direct path is impossible). The spike
    confirmed that the Mac gathers its tailnet host candidate.
  - Candidates from other interfaces (LAN, IPv6) are also offered. When the phone is on
    the same LAN, ICE may pick a faster LAN pair; that is fine, because it is still
    DTLS-SRTP between the paired devices.
  - The Mac keeps `continualGatheringPolicy = gatherContinually`, so a new interface
    (for example, the phone switching from Wi-Fi to cellular) is handled by ICE restart
    from the client (below).
  - Candidate addresses are never logged, only their type and protocol.
- **Client state handling** (`RTCPeerConnection.connectionState`):
  | State | Client behavior | User sees |
  |---|---|---|
  | `connecting` (up to 10 s) | wait | "Connecting video…" over the last image |
  | `connected` | clear overlays | video |
  | `disconnected` | wait 3 s for recovery, then send an ICE restart offer (`iceRestart: true`) | "Reconnecting…" |
  | `failed`, or `connecting` longer than 10 s | close the peer connection and start a fresh one once; if that also fails, stop and show the error | "Could not connect video over the tailnet. Check that Tailscale is on for both devices." with a **Retry** button |
  - If the WebSocket itself drops, the peer connection is closed and D18's reconnect
    runs; after `hello`, a fresh peer connection is negotiated and the last window is
    resumed.
  - **There is no fallback to JPEG.** The old pipeline is deleted (D3).
- **Server:** a peer connection that is `failed` or `closed` stops capture, releases a
  held button (D26), and releases the display assertion (D15). Only one peer connection
  exists; a new `rtc.offer` replaces the old one.

### D28. Protocol changes (amends §4)
WebSocket, client → server (new):
```jsonc
{"t":"rtc.offer","pc":1,"sdp":"v=0…"}
{"t":"rtc.ice","pc":1,"candidate":"candidate:… typ host …","sdpMid":"0","sdpMLineIndex":0}
{"t":"rtc.ice","pc":1,"candidate":null}
```
WebSocket, server → client (new):
```jsonc
{"t":"rtc.answer","pc":1,"sdp":"v=0…"}
{"t":"rtc.ice","pc":1,"candidate":"…","sdpMid":"0","sdpMLineIndex":0}
```
Removed from the WebSocket: `frame.ack`, the binary `frame` message, `pointer`,
`scroll`, `text`, and `key` (they move to the data channels).

Data channel `motion`, client → server:
```jsonc
{"t":"move","seq":812,"dx":0.0123,"dy":-0.004}
{"t":"scroll","du":0.0,"dv":-0.03}
```
Data channel `control`, client → server:
```jsonc
{"t":"click"}                       // left click at cursor; while a drag lock is held the client sends drag end instead
{"t":"rightClick"}
{"t":"drag","state":"start|end"}
{"t":"text","text":"こんにちは"}
{"t":"key","key":"Enter","mods":[]}
```
Data channel `control`, server → client:
```jsonc
{"t":"cursor","u":0.431,"v":0.227,"seq":812}
{"t":"error","code":"permission_accessibility","message":"…"}
```
- `view.state` gains nothing; the client learns the window size from the `<video>`
  element's intrinsic size, and the overlay uses normalized coordinates, so no frame
  header is needed.
- Validation: `dx`, `dy`, `du`, `dv` must be finite and within [-1, 1]; `seq` is a
  non-negative integer; `state` is one of the two values. Anything else is
  `bad_request` on `control` and silently dropped on `motion`.
- Error codes: `stale_coordinates` is removed. `rtc_failed` is added for a server-side
  failure to create an answer (sent on the WebSocket, with the client showing the D27
  error).

### D29. Source changes
| File | Change |
|---|---|
| `mac/Package.swift` | add `stasel/WebRTC` `exact: "153.0.0"`; rpath linker setting |
| `scripts/build-app.sh` | embed and sign `WebRTC.framework`; copy its LICENSE |
| `RTCHost.swift` (new) | factory, encoder factory (D21), peer connection lifecycle, signaling, data channel routing |
| `WindowVideoCapturer.swift` (new) | `RTCVideoCapturer` subclass fed from `SCStream` samples |
| `CaptureSession.swift` | NV12, even sizes, 30 fps, no cursor; deliver buffers to the capturer; remove JPEG encode, ack flow control, and the frame header ring |
| `CursorState.swift` (new, replaces `CoordinateMapper.swift`) | pure: apply delta + clamp, map to global point with current bounds, click-count tracking |
| `WindowFocuser.swift` | focus-once policy (D25), no polling wait |
| `InputInjector.swift` / `MacBackend.swift` | coalesced move/scroll, drag lock, release on teardown |
| `Protocol.swift` / `Session.swift` | `rtc.*` messages; data channel message decode; remove frame messages |
| `web/rtc.js` (new) | peer connection, signaling, data channels, D27 state handling |
| `web/gestures.js` (new) | pure gesture state machine (D23) |
| `web/viewer.js` | `<video>` instead of canvas, zoom/pan transform, cursor overlay, drag badge |
| `web/app.js` | wire rtc and viewer; remove binary frame handling |

### D30. Revision 2 acceptance criteria
All device checks run on a real iPhone (Safari) against the real Mac through
`tailscale serve`, first on the same Wi-Fi and then with the phone **on cellular with
Wi-Fi off**.
1. After pairing and picking a window, video appears within 3 s on Wi-Fi and within 5 s
   on cellular. The Mac log shows the negotiated codec H.264 and encoder VideoToolbox.
2. Typing in a Mac window shows the change on the phone within about 200 ms on Wi-Fi
   (judged by eye against the Mac screen). Scrolling a long page stays fluid rather than
   stepping frame by frame.
3. An idle window sends almost nothing: the WebRTC stats on the Mac show the outbound
   bitrate falling to near zero within 5 s of the window becoming static.
4. One-finger movement moves the Mac pointer relatively, in the finger's direction, with
   no jump to the touch point. The overlay arrow on the phone and the real Mac pointer
   end at the same place. The pointer never leaves the window.
5. A tap clicks at the overlay arrow. Two quick taps on a word select it. A two-finger
   tap opens a context menu. A two-finger move scrolls a page vertically and
   horizontally; a one-finger move never scrolls. A three-finger move pans the zoomed
   view; pinch zooms to 8× and Fit resets.
6. A long-press shows "Dragging — tap to release"; moving then drags (for example, selects
   text or moves a window's slider); a tap releases. Disconnecting Wi-Fi during a drag
   leaves no stuck button on the Mac.
7. Operating a window that is behind another brings it to the front once; later inputs
   to it have no added delay. Plain cursor movement does not bring it to the front.
8. Switching the phone from Wi-Fi to cellular while viewing recovers within 10 s with
   "Reconnecting…" shown in between. Turning Tailscale off on the phone shows the D27
   error with Retry; turning it on and tapping Retry recovers.
9. Text input (D10) still works, including Japanese IME and dictation.
10. *Unit:*
    - Gesture state machine: tap, long-press, move, drag lock and release, two-finger
      tap, scroll versus pinch classification, three-finger pan, and the finger-count
      upgrade and no-downgrade rules.
    - `CursorState`: delta application, clamping at all edges, mapping to a moved
      window, and click-count timing and distance.
    - Data channel and signaling message decoding, including rejecting non-finite or
      out-of-range deltas.

### D31. Human setup changes
- A rebuilt ad-hoc-signed app needs Screen Recording and Accessibility granted again
  (D17). The practical fix is switching the existing entry off and on in System
  Settings, which a person must do.
- No new permission is needed. WebRTC uses outgoing and incoming UDP on the tailnet
  interface; with the macOS application firewall on, macOS may ask once whether
  `MacWindowRemote` may accept incoming connections, and a person must allow it.
- `tailscale serve` is unchanged: it still carries only the page and the signaling
  WebSocket. Media does not go through it.
- The README gains a "Using it on cellular" note: Tailscale must be on for both
  devices, and no port forwarding is needed.

### Revision 2 risks (to be checked on the device)
- **H.264 level above the declared one (D21):** the encoder sends level 5.2 while
  Safari declares 3.1. If Safari refuses to decode it, the fallback in design is to cap
  the output at the largest size that level 4.2 allows in the SDP and negotiate that
  instead; this needs a design update, not a silent change.
- **Tailnet UDP path:** when Tailscale cannot make a direct path, traffic goes through
  DERP relays, which carry UDP-in-TCP and add latency. That is Tailscale's behavior, not
  something the app controls; the acceptance run on cellular shows the real result.
- **iOS Safari background:** Safari suspends the peer connection when the page is hidden;
  D15/D18 already close and rebuild the session on `visibilitychange`.
- **ICE on iOS without STUN:** Safari hides local addresses behind mDNS names for pages
  without camera permission. The Mac library resolves `.local` mDNS candidates only on
  the same LAN, so on cellular the phone's tailnet candidate must be offered as a raw
  address or the connection must be completed by the Mac's candidates (the phone then
  learns a peer-reflexive candidate). The spike did not cover a phone; acceptance 1 on
  cellular is the check. If it fails, the fix to design is a Mac-side note in D27, not a
  public STUN server.

### Revision 2 implementation notes (step 1: trackpad input on the slice 1 transport)
Step 1 ships D23–D26 and the D28 input messages before the WebRTC transport (D20–D22,
D27), so the trackpad model can be used now. None of these notes changes the UX that
§11 describes; step 2 removes the interim parts.

- **Interim transport.** Until the data channels exist, the D28 `motion` and `control`
  messages (`move`, `scroll`, `click`, `rightClick`, `drag`, `text`, `key`) and the
  server's `cursor` message travel on the authenticated WebSocket. Invalid `move` or
  `scroll` messages are dropped silently, as they will be on `motion`; the others get
  `bad_request`. The JPEG frames, `frame.ack`, and the frame header stay until D21.
- **Overlay placement.** The overlay and the D24 delta scale use the frame header's
  content rect in place of the `<video>` intrinsic size, which does not exist yet. The
  scale is the same quantity: the content's width and height in CSS px at the current
  zoom.
- **Cursor edges.** `(cu, cv) = (1, 1)` maps to 1 pt inside the right and bottom edges,
  because the point at `maxX`/`maxY` belongs to whatever is next to the window. The
  clamp itself stays [0, 1].
- **Click count distance.** "Within 4 pt" (D26) is the Euclidean distance. A right-click
  or drag start resets the count.
- **Gesture timing gaps.** A still single touch that lifts after `TAP_MAX_MS` but before
  `LONG_PRESS_MS` does nothing. If the long-press timer has not fired when a still touch
  lifts after `LONG_PRESS_MS`, the lift starts the drag lock. After a gesture upgrades
  (1→2→3 fingers), tap slop is measured from where the fingers were at the upgrade.
- **Motion ordering.** Discrete inputs post the move and scroll that arrived before them
  first; motion posts never overlap. A click is posted at the cursor as it was when the
  click arrived. If later moves were already posted, the pointer is moved back to the
  current cursor afterwards.
- **Focus.** D25's focus request "when viewing starts" happens after the capture starts.
  `drag end` does not request focus, because the button is released where the drag is.
- **JavaScript unit tests.** §7 says there is no JavaScript test harness, but D30 item 10
  requires unit tests for the gesture state machine, which is JavaScript. They use
  Node's built-in `node:test` with no dependencies and no build step
  (`node --test tests/web/*.test.mjs`). Nothing is added to the web client.

### Revision 2 implementation notes (step 2: WebRTC transport)
Step 2 replaces the JPEG stream with D20–D22 and D27 and moves input to the D28 data
channels. The interim WebSocket input and the JPEG frames of step 1 are gone.

- **Codec preferences overload.** The Objective-C `setCodecPreferences:error:` and the
  deprecated non-throwing `setCodecPreferences:` import into Swift under the same name,
  and Swift picks the deprecated one. It is used as is (it logs and ignores an error),
  so the build shows one deprecation warning. The answer's H.264-only codec list is the
  check that it took effect.
- **Even sizes.** The capture output size is rounded down to even width and height,
  because 4:2:0 NV12 and the H.264 encoder need them. The long-edge cap of 2560 px (D4)
  is applied first.
- **Motion post waiting.** A discrete input waits until no move or scroll post is in
  progress (step-1 note "Motion ordering"). A finished post is now cleared by whichever
  waiter sees it first. Before, a waiter awaited the finished post again; that returns at
  once, so it spun on the actor and every later input stopped (seen as 100 % CPU in the
  step-2 harness). `InputPipelineTests` guards it.
- **Verification without the app.** A test-only harness (not committed) ran the real
  `Server`, `SessionHub`, `RTCHost`, and data channels against headless Chrome, with
  synthetic NV12 frames in place of ScreenCaptureKit and a proxy adding
  `Tailscale-User-Login`. H.264 video decoded at 2560×1600; all input kinds reached the
  backend in order; wrong-channel and invalid messages got `bad_request` on `control`.
  Real window capture, iOS Safari, and cellular are covered only by §11's acceptance on
  the device.

## 12. Access by Tailscale identity (approved by the user; supersedes D6)

### D32. Authentication: the Mac owner's Tailscale login
- **Why (user decision):** pairing does not work for the user's real use. The pairing
  code has to be carried to the phone, and when the user connects remotely there is no
  Mac screen at hand to scan a QR code or copy a code from. Storing the secret also caused
  macOS Keychain password dialogs on every ad-hoc rebuild. `tailscale serve` already knows
  who is connecting, so the Mac uses that identity instead.
- **Rule:** the server stays bound to `127.0.0.1` (D2). For every HTTP request and the
  `/ws` upgrade, the `Tailscale-User-Login` header, which `tailscale serve` adds for a
  signed-in tailnet user, must equal the **allowed login** (compared ignoring case and
  surrounding spaces).
  - Allowed login = Settings override if set, else the owner of this Mac's Tailscale
    node: `tailscale status --json` → `Self.UserID` → `User[<id>].LoginName`.
  - The CLI is found at `/Applications/Tailscale.app/Contents/MacOS/Tailscale`, then
    `/opt/homebrew/bin/tailscale`, `/usr/local/bin/tailscale`, then `PATH`. The answer is
    cached for the process lifetime. While it is unknown (Tailscale not installed, not
    running, or logged out) the CLI is asked again at most every 30 s, and **every request
    is rejected**. *(Amended below for #56: re-query after a rejection, 5 s retry, 60 s
    refresh.)*
  - The app bundle's binary acts as the CLI only in a terminal-like environment (`TERM`,
    `SHLVL`) or with `TAILSCALE_BE_CLI` set. An app started as a login item has neither;
    there the binary tries to start a second GUI, prints "The Tailscale GUI failed to
    start" and exits 0. So the CLI always runs with `TAILSCALE_BE_CLI=1`. Text before the
    first `{` is skipped, and a failed lookup logs why (not JSON, parse error, or the
    backend state), never the login.
  - No header (direct local access, or a tagged device, which has no user login) or
    another login is rejected: HTTP **403** with the text "Not allowed: sign in to
    Tailscale as the Mac owner"; `/ws` is upgraded and then closed with **4001**
    (`not_allowed`), because a refused upgrade reaches the page only as an unexplained
    error. The phone shows a **Not allowed** screen with that sentence, a note that the
    allowed account is shown in the Mac menu, and **Try again**.
  - The header value is never logged; logs record only the reason (`missingHeader`,
    `otherUser`, `ownerUnknown`).
- **Removed:** the pairing secret and its storage (Keychain or file), `auth` message and
  `4003`, Pair iPhone… (QR and code), Reset pairing…, the iPhone URL setting, and the
  phone's Pair screen. The phone deletes a leftover `mwr.secret` from `localStorage`.
- **Kept:** single client (a new session replaces the old one with 4002), `hello` as
  the first server message, everything after it.
- **Mac UI:** the menu shows "Allowed: <login>" (or "Allowed: unknown (sign in to
  Tailscale)"). Setup and Settings show the allowed login field (empty = this Mac's
  login).
- **Threat note (user decision):** a malicious local process on the Mac can connect to
  `127.0.0.1` and send a forged `Tailscale-User-Login` header. This is out of scope: a
  malicious process running as the user is already a more serious compromise than this
  app, and it can post input events itself. Remote tailnet devices cannot forge the
  header, because `tailscale serve` sets it from the WireGuard peer identity and drops a
  client-supplied value.
- **Human setup:** no pairing step. Sign in to Tailscale on the iPhone with the same
  account as the Mac, run the `tailscale serve` command once, and open the https URL it
  prints in Safari (optionally Share → Add to Home Screen).
- *Amended (#56, after a reboot with Launch at login rejected the owner until the app was
  reopened):* the CLI answer is no longer trusted for the process lifetime.
  - A known answer is used at once: an allowed request never runs the CLI.
  - A request rejected as `otherUser` or `ownerUnknown` asks the CLI again, at most every
    **5 s**, and is checked against the new answer. While unknown, lookups retry at most
    every 5 s (was 30 s). A known answer older than **60 s** is refreshed in the background
    by the next lookup. A failed run keeps the previous answer.
  - One CLI run at a time. A run that has not answered within 10 s counts as unknown and
    the next lookup starts a new one. The CLI's output is read as it arrives; the wait for
    exit has a 5 s deadline (then the CLI is terminated), so a child that keeps the pipe
    open cannot block the read.
  - The menu's "Allowed:" line updates whenever the answer changes.
  - Lookup results and rejections are logged at `notice` so they persist; the login itself
    is logged only as private data.


## 13. Viewer bottom bar and quick-switch slots (user decision)

### D33. No top bar; back, Fit, and three quick-switch slots in the bottom bar
- **Why (user decision, after using revision 2 on the iPhone):** the auto-hiding top bar
  (§3) was undiscoverable: nothing showed that tapping the top edge brings it back, so
  the way back to the window list and Fit were effectively hidden. Switching between a
  few windows also took a trip through the list every time.
- **Layout.** The viewer has no top bar and no top-edge tap. The bottom bar is always
  visible and, left to right, holds **‹** (back to the window list, with the small
  connection dot on its corner), **slot 1–3**, **Fit**, and **⌨︎**. While typing (D10)
  the slots and Fit are hidden so the text field has room; ‹ and ⌨︎ stay. The video stage
  fills the screen above the bottom bar, inside the safe-area insets (top, left, right;
  the bar's own padding covers the bottom inset). The bar still moves above the
  keyboard. The window title is no longer shown in the viewer.
- **Slots.** Up to three, stored on the phone in `localStorage` (`mwr.slots`) as
  `{windowId, app, title}` or empty. Window ids change when an app restarts, so a slot
  is resolved against the latest window list (`windows`):
  1. a window with the same `windowId`;
  2. else a window with the same app and title (the first in list order);
  3. else the only window of the same app;
  4. else the slot is **unavailable** (greyed).
  A slot resolved to a window stores that window's current id and title, so the next
  resolution matches by id. Before the first list arrives, a slot is used as stored.
- **Slot actions.**
  - Tap an empty slot ("+"): assign the currently viewed window to it.
  - Tap an assigned slot: switch the viewer to that window at once with `view.start`
    (the same path as picking from the list). Tapping the slot of the current window
    does nothing.
  - Tap an unavailable slot, or long-press (500 ms) any slot: a small menu with
    **Assign current window** and **Clear**; tapping outside closes it.
  - The slot of the window being viewed is highlighted.
- **Switching keeps the peer connection.** The capture track is fed by one custom
  capturer (D21) and `view.start` while viewing already stops the old capture and starts
  the new one (D18), so the video track, the data channels, and the ICE path stay; there
  is no renegotiation. The phone shows the new window's first frame as in D21
  (`awaitFirstFrame`).
- **Thumbnails.** Each assigned, resolved slot shows a small image of its window. Without
  one it shows the app name.
  - Phone → Mac on the WebSocket: `{"t":"thumbs.request","windowIds":[1234,5678]}`, at
    most 3 ids (more, or a missing array, is `bad_request`).
  - Mac → phone, one message per requested id:
    `{"t":"thumb","windowId":1234,"jpeg":"<base64>"}`, or
    `{"t":"thumb","windowId":1234,"missing":true}` when the window is not on screen
    (closed, minimized, another Space), capture fails, or Screen Recording is missing.
  - The Mac takes one `SCShareableContent` snapshot per request and uses
    `SCScreenshotManager` for each id: long edge at most 160 px, no cursor, no shadow,
    JPEG quality 0.6. A newer request cancels the replies of an older one still in
    progress. Thumbnails are only for the requested slot windows, never the whole list.
  - When the phone requests: when the viewer opens, after a reconnect, every 10 s while
    the viewer is visible, and at once when a slot changes. On open, reconnect, and the
    10 s tick the phone first sends `windows.list`, resolves the slots against the reply,
    then requests thumbnails for the resolved ones, so a restarted app is re-resolved
    within 10 s. Thumbnails are kept in memory only.
- **Source changes:** `web/index.html`, `web/style.css`, `web/viewer.js` (top bar and
  top-edge tap removed), `web/app.js` (slots wiring, `thumb` handling, 10 s tick),
  `web/slots.js` (new: pure slot resolution and `thumb` decode), `web/slotbar.js` (new:
  slot buttons and menu); `Protocol.swift` (`thumbs.request`, `thumb`), `Session.swift`,
  `MacBackend.swift`, `WindowThumbnail.swift` (new: screenshot and JPEG encode).

### D33 acceptance criteria
On a real iPhone against the real Mac:
1. The viewer shows no top bar; the bottom bar shows ‹ (with the connection dot), three
   slots, Fit, and ⌨︎ in that order, with nothing under the notch or home indicator in
   portrait and landscape. The video uses the full height above the bar.
2. ‹ returns to the window list; Fit resets zoom and pan; tapping near the top of the
   video is an ordinary click.
3. Tapping an empty slot assigns the current window; its thumbnail appears within about
   a second and it is highlighted. Tapping another assigned slot switches to that window
   within about a second without "Connecting video…", and the highlight moves.
4. Long-press on a slot shows Assign current window / Clear; both work.
5. Slots survive closing and reopening Safari. After quitting and relaunching an app
   whose window is in a slot, the slot finds the new window (same title, or the app's
   only window) within 10 s; if the window is gone the slot is greyed and tapping it
   offers Clear.
6. Thumbnails refresh about every 10 s while the viewer is open, and no `thumbs.request`
   is sent while the list is shown or Safari is in the background.
7. *Unit:* slot resolution rules 1–4; `thumbs.request` decoding (including more than 3
   ids and a missing array); `thumb` encoding and the phone's `thumb` decoding.

## 14. Key panel (user decision; supersedes the D13 key bar layout)

### D34. A 2×6 key panel toggled by ⌨︎

> *D60 (owner request):* opening the key panel no longer shrinks the image to the smaller stage. The zoom stays, and the image moves up by the height the stage lost, so the panel covers the top instead of making the text smaller. Closing it gives the room back. The Fit button still fits the image to the smaller stage on request.
> *Amended by §16 D36:* the normal layer has a third row, 📋 Paste and 🖼 Image.
> *Amended by §17 D37:* that third row starts with ⌘F1 and ⌘Tab.
> *Amended by §21 D41:* that third row is ⌘F1, ⌘Tab, space, ⏎, ⋯ (Paste, Image, ⌘Q menu).
> *Amended by §32 D54:* the **text** key is gone; ⌫ (Backspace) takes its place, and ⌨︎
> itself shows the text field (without the iOS keyboard).
- **Why (user request, with a reference image):** the iOS keyboard cannot type Esc, Tab,
  arrows, F-keys, or ⌘/⌃/⌥ shortcuts such as ⌘C, ⌘V, and ⌃C. The panel gives those keys
  large targets. Custom buttons (D13) are not part of this step.
- **Entry.** ⌨︎ in the bottom bar (D33) toggles the key panel; ⌨︎ is highlighted while
  the panel is open. It no longer opens the iOS keyboard directly; the panel's **text**
  key does. Closing the panel also hides the iOS keyboard, turns every modifier off
  (including locked ones), and returns to the normal layer; leaving the viewer closes
  the panel. So modifiers only ever apply while the panel is visible.
- **Layout.** The panel sits directly above the bottom bar and moves with it above the
  iOS keyboard. Keys are large dark rounded buttons in a grid of six equal columns that
  spans the safe-area width (at most 640 px wide, centered, in landscape). While the
  panel is open the video stage ends at the panel's top edge (the stage shrinks and the
  video re-fits), so the panel never hides part of the window. With the iOS keyboard up,
  the keyboard and panel cover the lower part of the stage, as the bar already does (D33).
  - Normal layer:
    | esc | ⇧ | tab | fn | ↑ | text |
    |---|---|---|---|---|---|
    | ⌃ | ⌘ | ⌥ | ← | ↓ | → |
  - **fn layer** (fn is highlighted; tap fn again to return). Twelve F-keys and fn do not
    fit 12 slots, so this layer has a third row; the panel grows by one row while it is
    shown:
    | F1 | F2 | F3 | F4 | F5 | F6 |
    |---|---|---|---|---|---|
    | F7 | F8 | F9 | F10 | F11 | F12 |
    | fn | Home | End | PgUp | PgDn | ⌦ |
  - Modifiers are armed in the normal layer and stay armed across the switch, so ⌘ then
    fn then F5 sends ⌘F5. The layer stays until fn is tapped again.
- **Key names sent** (§4.3): esc `Escape`, tab `Tab`, arrows `ArrowUp/Down/Left/Right`,
  `F1`–`F12`, `Home`, `End`, `PageUp`, `PageDown`, ⌦ `Delete` (forward delete).
- **Modifiers ⇧ ⌃ ⌘ ⌥ (one-shot, from D13).**
  - Tap: off → armed (highlighted) → tap again → off. A long press (500 ms) locks it
    (a stronger highlight) until it is tapped again.
  - The next key — a panel key, or Return/Backspace from the text field (D10) — is sent
    as `key` with the active modifiers, in the order cmd, ctrl, opt, shift. Armed
    modifiers then disarm; locked ones stay.
  - While any modifier is active, a single committed character typed on the iOS keyboard
    that is `[a-z0-9]` or ANSI punctuation (§4.3) is not inserted into the field; it is
    sent at once as `key` with the modifiers (⌘ then "c" is ⌘C). A space is sent as
    `Space`. Anything else (an uppercase letter, IME composition, pasted or longer text)
    goes into the field as usual and is sent as plain `text` on Return; sending text
    disarms armed modifiers.
- **text key.** Focuses the existing text field so the iOS keyboard appears (IME and
  Japanese input work as in D10); tapping it again while the keyboard is up hides it.
  Panel keys do not take focus, so tapping them keeps the iOS keyboard open.
- **Auto-repeat.** ←↑↓→, ⌦, PgUp, and PgDn repeat while held: the first `key` on press,
  then after 400 ms about 15 per second (every 66 ms) until the finger lifts (or the
  touch is cancelled, or the page is hidden). A touch stays captured by the key it
  started on, so sliding off does not stop the repeat. The modifiers active at the press
  apply to every repeat. Other keys send once on press.
- **Feedback.** A pressed key shows a brief highlight (iOS Safari has no vibration API).
- **Protocol.** `key` on the `control` data channel (D28) with optional
  `mods` (default `[]`): `{"t":"key","key":"c","mods":["cmd"]}`. The Mac accepts the key
  names in §4.3 and the mods `cmd`, `ctrl`, `opt`, `shift`, each at most once; an unknown
  key or mod, or a repeated mod, is `bad_request`. Unchanged on the WebSocket.
- **Mac injection** (D9, through the D25 focus pipeline): modifier key-downs with
  cumulative flags, the key down/up with all flags, then modifier key-ups in reverse.
- **Source changes:** `KeyMap.swift` (full §4.3 table, `KeyModifier`, combo event order),
  `Protocol.swift` (`key` mods), `InputPipeline.swift`, `Session.swift`,
  `MacBackend.swift`, `InputInjector.swift`; `web/modifiers.js` (new: modifier state and
  character → key name), `web/keypanel.js` (new: the panel), `web/input.js` (modifiers
  on keys and single characters), `web/app.js`, `web/index.html`, `web/style.css`.

### D34 acceptance criteria
On a real iPhone against the real Mac:
1. ⌨︎ shows and hides the 2×6 panel above the bottom bar in portrait and landscape,
   nothing under the notch or home indicator; the video re-fits above the panel.
2. esc, tab, and the arrows act on the Mac window; holding an arrow repeats after about
   0.4 s.
3. ⌘ then typing "c" on the iOS keyboard copies; ⌘ then "v" pastes; ⌃ then "c" in
   Terminal interrupts. ⌘ disarms after use; a long-pressed ⌘ stays until tapped.
4. text opens the iOS keyboard with the panel above it; Japanese input still sends on
   Return; tapping panel keys does not close the keyboard; text again hides it.
5. fn shows F1–F12 plus Home/End/PgUp/PgDn/⌦; F-keys work; fn returns to the normal layer.
6. *Unit:* Mac `key` decoding with `mods` (valid, unknown, repeated), the `KeyMap` table
   and combo event order; the web modifier state machine (arm, one-shot, lock, disarm on
   text) and character → key mapping.

## 15. Fit the Mac window to the phone (user decision)

### D35. A toggle that resizes the viewed window to the phone's aspect ratio, with restore
- **Why (user request):** a wide Mac window shown on a portrait phone is tiny. Resizing
  the window itself to the phone's shape uses the whole screen without zooming and panning.
- **Button.** The bottom bar gets **📱** (accessible label "Fit window to phone"; while
  active "Restore window size") right after **Fit**. Order: ‹, slots, Fit, 📱, ⌨︎. It is
  hidden while typing, like the slots and Fit (D33). It is highlighted (as ⌨︎ is) while the
  viewed window is fitted.
  - Tap while not active: send `window.fitPhone` with `aspect` = the stage's
    `clientWidth / clientHeight`. The stage is the visible video area: the screen inside
    the safe area, minus the bottom bar and, when open, the key panel (D33, D34).
  - Tap while active: send `window.restore`.
  - The highlight follows the Mac's `window.fit` reply, not the tap.
- **Phone state.** A `Map` windowId → fitted, in memory only (a page reload forgets it; the
  Mac still restores correctly, see below). Switching windows with the slots or the list
  keeps each window's state, and the button shows the state of the viewed window. Phone
  rotation or opening the key panel while fitted does **not** resize again; to refit, the
  user taps twice (restore, then fit). A fit for a window the Mac already fitted (e.g.
  after a page reload lost the phone state) is accepted and keeps the original frame.
- **Protocol** (`control` data channel, D22/D28), client → server:
  ```jsonc
  {"t":"window.fitPhone","aspect":0.4615}   // width / height of the visible video area
  {"t":"window.restore"}
  ```
  Server → client:
  ```jsonc
  {"t":"window.fit","windowId":1234,"state":"fitted|restored","clamped":false}
  {"t":"error","code":"window_not_resizable|window_fullscreen|window_not_fitted|window_not_found|permission_accessibility","message":"…"}
  ```
  - `aspect` must be a finite number in [0.2, 5]; otherwise `bad_request`. Both apply to
    the window being viewed (the input target); when nothing is viewed the reply is
    `window_not_found`. Both are `bad_request` on the WebSocket (wrong channel).
  - `windowId` in the reply tells the phone which window's state to update, because the
    user may switch windows before the reply arrives.
- **Mac: fit** (Accessibility API on the target window, no private APIs):
  1. Accessibility permission is required (`permission_accessibility`).
  2. Find the AX window of the viewed window's app whose frame matches the CG bounds, as
     the focuser does (D8/D25). None found: `window_not_resizable`.
  3. `AXFullScreen` true: `window_fullscreen`; nothing is touched.
  4. `AXSize` not settable: `window_not_resizable`; nothing is touched.
  5. **Screen:** convert every `NSScreen.frame` and `visibleFrame` (AppKit, bottom-left
     origin, the primary screen at 0,0) to the AX/CG global space (top-left origin of the
     primary screen): `y' = primaryHeight − (y + height)`. The window's screen is the one
     whose frame has the largest intersection with the window's AX frame (the primary
     screen if none intersects). The target area is that screen's visible frame (no menu
     bar, no Dock).
  6. **Target rect:** the largest size with the requested aspect inside the visible frame,
     each side rounded down to whole points, centered in the visible frame (origin rounded
     down to whole points).
  7. **Saved frame:** if the window has no saved frame yet, its current AX frame is saved
     (in memory, keyed by windowId, for the process lifetime). A fit while already fitted
     (e.g. after rotation) keeps the first saved frame.
  8. Set `AXPosition` to the target origin, then `AXSize`, then read `AXSize` back. The app
     may clamp it (minimum/maximum size, fixed width). The window is then re-centered in
     the visible frame with its actual size (if it is larger than the visible frame, its
     top-left goes to the visible frame's top-left, so the title bar stays reachable).
     `clamped` is true when the actual size differs from the target by more than 1 pt in
     either dimension.
  9. If setting `AXSize` fails, the position is set back, a frame saved by this request is
     forgotten, and the reply is `window_not_resizable`.
- **Mac: restore.** No saved frame for the viewed window: `window_not_fitted`. Fullscreen:
  `window_fullscreen` (the saved frame is kept). Otherwise set `AXPosition`, `AXSize`,
  then `AXPosition` again to the saved frame (the second position covers apps that move
  the window when its size changes), read back the size, forget the saved frame, and reply
  `restored` with `clamped` as above.
- **Capture follows the new size** with no new code: the 500 ms bounds poll (D4) sees the
  size change and calls `stream.updateConfiguration`; the encoder follows (D21) and the
  `<video>` intrinsic size changes. On a `window.fit` reply for the viewed window the
  phone fits the view (zoom 1) and fits again at the next intrinsic size change, so the
  resized window fills the stage.
- **Phone toasts:** a `window.fit` with `clamped: true` shows "The app limits this
  window's size" (fitted) or "The app limited the restored size" (restored);
  `window_not_resizable` "This window can't be resized";
  `window_fullscreen` "Full-screen windows can't be resized"; `window_not_fitted` clears
  the button's state (the Mac forgot, e.g. after it restarted) and shows "Window size was
  already restored".
- **Non-goals:** persisting saved frames across Mac app restarts; auto-refit on rotation
  or key panel changes; restoring automatically when the viewer closes; windows closed
  while fitted keep a stale in-memory entry until the app quits (a few bytes).
- **Source changes:** `Protocol.swift` (`window.fitPhone`, `window.restore`, `window.fit`,
  error codes), `Session.swift`, `MacBackend.swift`, `WindowFit.swift` (new: pure rect math
  and saved-frame bookkeeping), `WindowResizer.swift` (new: AX read/write),
  `WindowFocuser.swift` (the AX window lookup is shared); `web/index.html`,
  `web/style.css`, `web/app.js`, `web/viewer.js` (fit on the next size).

### D35 acceptance criteria
On a real iPhone against the real Mac:
1. 📱 sits between Fit and ⌨︎ in portrait and landscape; it is hidden while typing.
2. In portrait, tapping 📱 on a wide window makes the Mac window tall and narrow, centered
   on its screen, inside the menu bar and Dock; the phone shows it filling the stage
   within about a second; 📱 is highlighted.
3. Tapping 📱 again puts the window back at its original size and position; the highlight
   goes away; the view re-fits.
4. With the key panel open, a fit uses the smaller area above the panel.
5. Fitted, rotate to landscape: nothing resizes. Tap (restore) then tap (fit): the window
   takes the landscape shape; restore still returns the original frame from before the
   first fit.
6. Fit window A, switch to B with a slot: 📱 is not highlighted; back to A: highlighted,
   and restore works.
7. A window on a second display is fitted on that display.
8. A non-resizable window (e.g. a fixed-size panel) shows "This window can't be resized";
   a window with a minimum size is fitted as close as possible and centered; a full-screen
   window shows "Full-screen windows can't be resized" and is not touched.
9. *Unit:* aspect-fit rect (wide and tall aspects, whole-point rounding, centering, a
   visible frame with a non-zero origin), AppKit → AX conversion and screen choice for a
   screen left of and above the primary screen, re-centering of a clamped size,
   `window.fitPhone`/`window.restore` decoding (range 0.2–5, missing aspect, wrong
   channel), `window.fit` encoding, and saved-frame bookkeeping (first fit saves, second
   keeps, restore forgets, a failed first fit forgets).

## 16. Paste the iPhone clipboard or an image into the window (user decision; amends D11, D12)

### D36. 📋 Paste and 🖼 Image in the key panel
> *Amended by §30 D52:* ⋯ → 📋 Copy to Mac sets the Mac clipboard without pasting (`clipboard.set`).
> *Amended by §22 D42:* 📎 File uploads any file the same way and pastes its path.
> *Amended by §17 D37:* the third row is ⌘F1, ⌘Tab, 📋 Paste, 🖼 Image, two columns each.
> *Amended by §21 D41:* 📋 Paste and 🖼 Image moved into the ⋯ menu; they still act on touch end.
- **Why (user request):** "paste the iPhone clipboard contents into the text" and "upload an
  image and paste its path". Slices 2 and 3 (D11, D12) are implemented in the current
  architecture (§11–§15), with one default action: the content lands in the focused field of
  the viewed window.
- **Placement (amends D34).** The key panel's normal layer gets a third row with two wide
  keys, each spanning three columns: **📋 Paste** and **🖼 Image**. The first two rows are
  unchanged; the fn layer is unchanged. Both layers now have three rows, so the panel height
  no longer changes when fn is toggled. The keys act on touch end (a user gesture, which the
  clipboard read and the file picker require) and never take focus from the text field.
- **📋 Paste (amends D11).** Inside the tap, `navigator.clipboard.readText()`; iOS shows its
  "Paste" callout, and the user taps it.
  - The text goes to the Mac, which puts it on `NSPasteboard.general` (`clearContents`,
    `setString`), focuses the viewed window through the D25 focus path (raise once if it is
    not frontmost, 80 ms before the keystroke only after a raise), and posts ⌘V. It runs in the
    ordered input pipeline, so it lands after any keys sent before it. The previous Mac
    clipboard is not restored (D11).
  - Toast on success: "Pasted N chars" (N = Unicode code points).
  - If `readText` is missing or rejects (denied, plain HTTP), the **fallback sheet** (D5)
    opens: "Long-press the box, choose Paste, then paste it into the window.", a textarea,
    **Cancel**, and **Paste into window**, which sends the textarea's text the same way.
  - At most 1 MiB of UTF-8. The phone checks first and shows "Text too large (max 1 MiB)";
    the Mac checks again and replies `too_large`. Either way the Mac clipboard is unchanged.
  - D11's preview and "Copy to Mac" (`paste: false`) are dropped: the user asked for paste.
- **🖼 Image (amends D12).** `<input type="file" accept="image/*">` opens inside the tap
  (photo library, camera, Files). The bytes are uploaded, saved as in D12 (type sniffed from
  the magic bytes: PNG, JPEG, HEIC/HEIF, GIF, WebP; at most 25 MiB; directory
  `$TMPDIR/mac-window-remote/uploads/`, mode 0700; name `img-YYYYMMDD-HHMMSS-<4 hex>.<ext>`;
  files older than 24 h deleted at launch and hourly, nothing outside the directory), and the
  **path is pasted into the viewed window** the same way as clipboard text (so the path is
  also left on the Mac clipboard). D12's `action` (`clipboard`/`type`/`none`) is dropped.
  - Toast on success: "Pasted path: …/img-20260101-030405-0a3f.png" (the file name only).
  - Images over 2 × 512 KiB show a sticky toast "Uploading… n%", then "Pasting…" until the
    reply. Input keeps working during an upload.
  - Errors: over 25 MiB "Image too large (max 25 MiB)" (the phone checks `File.size` first and
    sends nothing); not an accepted type "Not a supported image (PNG, JPEG, HEIC, GIF, WebP)".
    Neither leaves a file.
  - Taking a photo with the camera can hide the page, which closes the socket (D15). A picked
    image waits up to 10 s for the reconnect and the resumed view before it is sent.
  - A new pick while an image is still being sent cancels the older one on the phone.
- **Transport (decision).** Both requests are **binary messages on the authenticated `/ws`**
  (§4.1 framing: `[uint32 BE headerLength][header JSON][payload]`), not the `control` data
  channel (amends D22's note). Why: the WebSocket already has the owner check (D32) and a
  simple size limit, and needs no chunk reassembly across SCTP message limits; the data
  channel would need its own framing. Raising the server's max frame to 26 MiB for a single
  image message was rejected: an image would then hold up the socket's pings and signaling
  for as long as it takes to send, and the server would buffer each 26 MiB frame whole.
  Instead images are sent in **256 KiB chunks**, and the phone keeps at most 512 KiB in the
  socket's send buffer, so pings (10 s, D18) and signaling interleave. The server's max
  message and frame size is **1 MiB + 64 KiB** (clipboard text plus framing).
  - Phone → Mac:
    ```jsonc
    // binary: header {"t":"clipboard.paste","id":"c1"} + UTF-8 text (1 byte – 1 MiB)
    // binary: header {"t":"image.chunk","id":"i1","size":834512,"offset":0} + ≤ 256 KiB
    ```
  - Mac → phone on the WebSocket:
    ```jsonc
    {"t":"result","id":"c1","ok":true}
    {"t":"result","id":"i1","ok":true,"path":"/var/folders/…/T/mac-window-remote/uploads/img-20260101-030405-0a3f.png"}
    {"t":"error","id":"i1","code":"too_large|unsupported_type|window_not_found|permission_accessibility|bad_request|internal","message":"…"}
    ```
  - Validation: header ≤ 1 KiB of JSON; `id` a non-empty string of at most 64 characters;
    clipboard payload non-empty valid UTF-8 ≤ 1 MiB (over: `too_large` with the id); chunk
    `size` > 0, `offset` ≥ 0, payload 1 byte – 256 KiB, `offset + payload ≤ size`; anything
    else `bad_request`.
  - Assembly on the Mac: chunks arrive in order on the socket. Offset 0 starts an upload
    (replacing an unfinished one); it is checked at once: `size` > 25 MiB is `too_large`, and
    the first chunk's magic bytes decide the type (`unsupported_type`). A chunk whose offset
    is not the bytes received so far, or of another id, is `bad_request`. After a rejection
    the rest of that upload's chunks are ignored. When `size` bytes have arrived the file is
    written (never overwriting), then the path is pasted. An upload started while no window
    is viewed is `window_not_found`.
  - One reply per request: `result` after ⌘V was posted, or `error`. A paste for a window
    that is no longer viewed replies `window_not_found`. The socket closing drops pending
    requests; the phone shows "Upload interrupted — try again".
- **Logging:** byte counts and types only; never the text or the path.
- **"Open uploads folder" menu item (D12):** skipped. The path is pasted, so the folder is
  reachable from it; the item can be added later if wanted.
- **Source changes:** `Protocol.swift` (`BinaryClientMessage`, `result`), `Uploads.swift`
  (new: `ImageType` sniffing, `ImageUploadAssembler`, `UploadStore` save and cleanup),
  `Session.swift` (binary messages), `InputPipeline.swift` and `MacBackend.swift` (`paste`
  input: pasteboard + ⌘V with a reply), `Server.swift` (max message size), `App.swift`
  (cleanup at launch and hourly); `web/upload.js` (new: framing and limits),
  `web/keypanel.js` (third row), `web/app.js` (clipboard read, fallback sheet, image upload,
  replies, sticky progress toast), `web/index.html`, `web/style.css`.

### D36 acceptance criteria
On a real iPhone against the real Mac:
1. The key panel's normal layer shows the unchanged 2×6 keys and a third row with 📋 Paste
   and 🖼 Image; the fn layer is unchanged; the video re-fits above the panel.
2. Copy multi-line Japanese text on the iPhone, focus a text field in the viewed Mac window,
   tap 📋, and tap iOS's Paste callout: the same text (with newlines) appears in the field;
   the toast says "Pasted N chars". The Mac clipboard holds the text.
3. If the clipboard read is refused, the sheet appears; long-press → Paste, then
   **Paste into window** pastes the same way.
4. Text over 1 MiB shows "Text too large (max 1 MiB)", and the Mac clipboard is unchanged.
5. 🖼 → pick a photo: the path `/var/folders/…/mac-window-remote/uploads/img-….jpg` is pasted
   into the focused field, the toast shows "Pasted path: …/img-….jpg", and the file opens as
   an image. A photo taken with the camera works the same.
6. A large image (several MiB) shows "Uploading… n%" rising to 100 %, and the cursor and keys
   still work during the upload.
7. A non-image file from Files shows "Not a supported image …"; a file over 25 MiB shows
   "Image too large (max 25 MiB)"; neither leaves a file in the uploads directory.
8. *Unit:* magic-byte sniffing for each accepted type and rejection of others; chunk assembly
   (in order, gap, other id, ignored after a rejection, 25 MiB limit); file name format;
   save with mode 0700; cleanup (older than 24 h deleted, newer kept, nothing outside the
   directory, subdirectories and links skipped); binary message decoding (framing, header,
   id, 1 MiB clipboard limit, chunk bounds); `result` encoding; phone-side framing, 1 MiB
   UTF-8 limit, and chunk coverage.

## 17. One-tap ⌘F1 and ⌘Tab (user decision; amends D34, D36)

### D37. Combo keys ⌘F1 and ⌘Tab in the key panel's third row
> *Amended by §21 D41:* the third row is ⌘F1, ⌘Tab, space (two columns), ⏎, ⋯.
- **Why (user request):** one tap for ⌘F1 and ⌘Tab instead of ⌘ then fn then F1 or ⌘ then tab.
  This is not the general custom-button editor (D13); the two keys are fixed.
- **Placement (amends D36).** The normal layer's third row is four keys of two columns each:
  **⌘F1**, **⌘Tab**, **📋 Paste**, **🖼 Image**. Rows one and two, the fn layer, and the
  panel height are unchanged.
- **Behavior.** A combo key acts like any other panel key (D34): it sends on press, shows the
  pressed highlight, never takes focus, and does not auto-repeat. It sends the existing `key`
  message with its own modifier added to the active ones: `{"t":"key","key":"F1","mods":["cmd"]}`
  and `{"t":"key","key":"Tab","mods":["cmd"]}`. Active modifiers are merged, each once, in
  the order cmd, ctrl, opt, shift (armed ⇧ then ⌘Tab sends `["cmd","shift"]`; a locked ⌘
  does not repeat `cmd`). Armed modifiers then disarm; locked ones stay.
- **Mac side: unchanged** (*amended by §18 D38:* F-keys and navigation keys now also carry
  the Fn flag, which ⌘F1 needs to match the system shortcut). The D34 combo posting (`.hidSystemState` source, `.cghidEventTap`)
  posts ⌘ down (a `flagsChanged` with the command flag), Tab down and up with the command
  flag, then ⌘ up. Events posted at the HID tap pass through the window server like hardware
  input, so system hot keys such as ⌘Tab act. A ⌘Tab whose ⌘ is released at once is a quick
  switch: the app switcher does not stay on screen, and the most recently used other app
  comes to the front. Holding ⌘ to step through the switcher is not possible (each tap is one
  full combo).
  - The phone keeps showing the viewed window (the stream follows the window, not the front
    app), and the next input raises the viewed window again (D25). So ⌘Tab's effect is seen
    on the Mac screen, not on the phone, unless the viewed window is the one brought forward.
    *Amended by §18 D38:* the viewer now follows the window that ⌘Tab or ⌘F1 brings forward.
- **Source changes:** `web/modifiers.js` (`mergeMods`), `web/keypanel.js` (two keys and the
  merge), `web/style.css` (four keys per row).

### D37 acceptance criteria
On a real iPhone against the real Mac:
1. The normal layer's third row shows ⌘F1, ⌘Tab, 📋 Paste, 🖼 Image with legible labels in
   portrait and landscape; the fn layer is unchanged; the panel height is unchanged.
2. ⌘Tab brings the most recently used other app to the front on the Mac.
3. ⌘F1 sends ⌘F1 (e.g. with the default macOS shortcut, mirror displays toggles if a second
   display is attached, or the app's own ⌘F1 action fires).
4. ⇧ then ⌘Tab sends ⌘⇧Tab, and ⇧ disarms; a locked ⌘ stays locked after ⌘Tab.
5. Holding ⌘Tab sends it once (no repeat); the key highlights while pressed.
6. 📋 Paste and 🖼 Image still work as in D36.
7. *Unit:* merging a combo key's mods with armed and locked modifiers.

## 18. The viewer follows ⌘Tab and window cycling (user decision; amends D37)

### D38. After ⌘Tab, ⌘F1, or ⌘` the view switches to the window that came to the front
- **Why (user request, after using D37 on the iPhone):** ⌘Tab brought another app forward on
  the Mac, but the phone kept showing the old window, and the next tap raised the old window
  again (D25), undoing the switch.
- **Amendment (user QC of ⌘F1, approved):** ⌘F1 did nothing at all. The user's "Move focus to
  next window" shortcut is ⌘F1, and macOS registers such shortcuts with the Fn flag
  (`kCGEventFlagMaskSecondaryFn`), which a real Apple keyboard sets on F1–F12 and on the
  navigation keys; our events lacked it, so the shortcut never matched.
  - **Fix (all keys, D9/D34):** the key's own down and up events carry the flags a real
    keyboard sets, in addition to the modifiers: Fn on F1–F12, Home, End, PageUp, PageDown,
    forward Delete (and Help); Fn plus NumericPad on the four arrows. Modifier key events
    are unchanged (`KeyMap.hardwareFlags`).
  - ⌘F1 (and ⌘`, the macOS default for the same action) switches windows within the front
    app, so the view follows it like ⌘Tab.
- **Trigger.** A `key` message with `cmd` in `mods` whose key is `Tab`, `F1`, or `` ` ``
  (so ⌘Tab, ⌘⇧Tab, ⌘F1, ⌘⇧F1, ⌘`, ⌘⇧`, from the combo keys or from ⌘ then the key), while a
  window is viewed (`isWindowSwitch`). It is posted through the ordered input pipeline as
  before (D25, D34). Nothing else changes for other keys.
  - Before posting it, the viewed window is brought to the front once (D25) and, if a raise
    happened, the combo waits the same 80 ms as a click, so the switch starts from the viewed
    window and not from whatever was in front before.
- **Mac: find the new window** (after the combo was posted without error):
  1. Take the pickable window ids once (`WindowCatalog.shareableWindows`, the same filter as
     the window list, which also excludes the Mac app's own windows).
  2. Every 25 ms for at most 1 s: read the front app's pid
     (`NSWorkspace.shared.frontmostApplication`) and the on-screen window order
     (`CGWindowListCopyWindowInfo`, on-screen only, no desktop elements, front to back), and
     pick the front app's frontmost window: the first entry owned by that pid that is
     layer 0, at least 50 × 50 pt, and pickable. The switch is seen when that window is not
     the viewed window. This covers both cases: ⌘Tab (another app comes forward, so its
     window differs) and ⌘F1 / ⌘` (the front app stays; another of its windows comes
     forward). Comparing window ids, not app pids, is what makes the same-app case work.
  3. Timeout (e.g. Finder with only the desktop, an app whose windows are all minimized or on
     another Space, a single-window app on ⌘F1): nothing happens (the view stays).
  4. If the phone switched windows meanwhile (a slot or the list), or viewing stopped, or the
     session closed, nothing happens.
- **Mac: switch.** Send `{"t":"view.switched","windowId":…,"app":"…","title":"…"}` on the
  WebSocket, then switch the capture exactly as `view.start` does (D18, D33): the old capture
  stops, the new one starts on the same capturer and track (no renegotiation), and
  `view.state` `starting`/`streaming` follow for the new id. The input target becomes the new
  window, so the next input does not raise the old window (D25). The menu bar shows the new
  window.
- **Phone: on `view.switched`** (ignored unless the viewer is shown and a well-formed
  `windowId` differs from the viewed one): the viewed window (the `mwr.window` session
  storage entry, D33) becomes `{id, app, title}` from the message; the video is cleared and
  waits for the new window's first frame (as a slot switch does: fit on the new size, D21);
  the slot highlight and 📱 state follow the new window (D33, D35); the window list is
  refreshed, which re-resolves the slots and requests thumbnails. No toast when the view
  stays; no other UI changes. (Unchanged by the amendment.)
- **Non-goals:** following switches made on the Mac itself (keyboard or mouse there);
  reading the user's own shortcut settings (a remapped "Move focus to next window" other than
  ⌘F1/⌘` is not followed); following other shortcuts that change the front window.
- **Source changes:** `KeyMap.swift` (`hardwareFlags`, used by `strokes`), `Protocol.swift`
  (`view.switched`), `Session.swift` (follow after the combo), `MacBackend.swift` (poll for
  the switch, 80 ms after a raise), `WindowCatalog.swift` (on-screen order, switched window
  selection), `InputPipeline.swift` (`isWindowSwitch`); `web/app.js`, `web/slots.js`
  (`decodeViewSwitched`).

### D38 acceptance criteria
On a real iPhone against the real Mac:
1. Viewing window A of app X, tap ⌘Tab: the Mac brings the most recently used other app Y
   forward, and within about a second the phone shows Y's frontmost window without
   "Connecting video…"; the view fits the new window.
2. Tap on the video after that: the tap goes to Y's window; X's window is not raised.
3. ⇧ then ⌘Tab (⌘⇧Tab) behaves the same with the app the reverse switch brings forward.
4. If Y's window is in a slot, that slot becomes highlighted; 📱 shows Y's window's state;
   thumbnails refresh.
5. If Y has no pickable window (e.g. Finder with only the desktop), the phone keeps showing
   A and no error appears.
6. Viewing window A of an app with two or more windows, tap ⌘F1: the Mac brings the app's
   next window B forward (the system "Move focus to next window" shortcut now fires), and
   within about a second the phone shows B; the next tap goes to B, A is not raised.
   ⌘ then ` behaves the same. With a single-window app, ⌘F1 changes nothing on the phone.
7. F-keys, arrows, Home/End/PageUp/PageDown and forward Delete still act as before in apps
   (e.g. arrows move the cursor, ⇧+arrows select); 📋 Paste, 🖼 Image, and slot switching are
   unchanged.
8. *Unit:* the Fn/NumericPad flags per key and on a combo's events; switched window
   selection from a sample on-screen order (front to back, layer 0, minimum size, pickable
   ids, front app's pid; same-app and other-app switches; not yet switched; none);
   `isWindowSwitch`; `view.switched` encoding and the phone's decoding.

## 19. Mac audio on the iPhone (user decision; amends §1 non-goals, D21, D22, D33)

### D39. 🔊 plays the Mac's sound only on the iPhone: Off → App → All
- **Why (user request):** hear the viewed app (a video, a call, a notification sound) on the
  iPhone without it also playing out of the Mac's speakers.
- **Modes.** A 🔊 button in the bottom bar cycles **Off → App → All → Off**:
  - **Off** (🔇, default): no audio; the Mac sounds as usual.
  - **App** (🔊 App): the app that owns the viewed window, with its helper processes.
  - **All** (🔊 All): every process on the Mac except Mac Window Remote itself.
  While a phone is connected and the mode is not Off, **the tapped audio is muted on the Mac**
  and plays only on the iPhone. Off, a dropped or failed connection, the session being
  replaced (4002), the page closing or going to the background (D15), or a tap failure all
  tear the tap down, and the Mac is audible again at once.
- **Mac: capture (Core Audio process tap, macOS 14.2+).** `SystemAudioTap` owns one
  `CATapDescription` tap, a private aggregate device that contains it, and an IOProc:
  - All: `CATapDescription(stereoGlobalTapButExcludeProcesses: [own process object])`
    (empty if our process has no audio object; we never play audio).
  - App: `CATapDescription(stereoMixdownOfProcesses:)` of the viewed app's process objects:
    every Core Audio process object whose pid is the window's pid, or whose bundle ID equals
    the app's bundle ID or starts with `bundleID + "."` (Chrome's `…helper`,
    `…helper.Renderer`, Electron helpers). Never our own process. For Safari
    (`com.apple.Safari`, `com.apple.SafariTechnologyPreview`) also `com.apple.WebKit.GPU`
    (below). An app that has not used audio yet has no process object: the tap is not
    created until one appears.
  - `isPrivate = true`, `muteBehavior = .mutedWhenTapped`: the tapped processes are silent
    on the Mac only while our IOProc reads the tap. Stopping the IOProc, destroying the tap,
    or our process exiting (the tap and aggregate are private) makes the Mac audible again.
  - Aggregate: private, not stacked, the tap with drift compensation, clocked by the default
    output device as a sub-device — unless that device also has input streams (a headset),
    in which case the aggregate holds the tap alone, so no microphone is ever opened.
  - Teardown order: `AudioDeviceStop`, `AudioDeviceDestroyIOProcID`,
    `AudioHardwareDestroyAggregateDevice`, `AudioHardwareDestroyProcessTap`.
  - **App mode follows the view.** On every started capture (the list, a slot, ⌘Tab/⌘F1/⌘`
    following, D33, D38) the session sets the target to the new window's pid. Another
    window of the same app changes nothing. Another app, or new or exited helper processes
    (a listener on `kAudioHardwarePropertyProcessObjectList`), rewrite the process list of
    the existing tap through `kAudioTapPropertyDescription`, without a gap; if that fails,
    the tap is rebuilt. With no viewed window (the list), App mode has no tap: nothing is
    muted.
  - **Output device change** (a listener on `kAudioHardwarePropertyDefaultOutputDevice`,
    e.g. headphones plugged in): the tap and aggregate are rebuilt.
  - All Core Audio calls run on one serial queue; the tap is created on first use, so the
    app touches Core Audio only after the phone asks for audio.
- **Mac: conversion.** The IOProc reads the tap's Float32 buffers (the tap's streams are the
  last buffers of the aggregate's input list), averages the channels to **mono**, converts
  the aggregate's rate to **48 kHz** (`AVAudioConverter`, only if it differs), converts to
  Int16 (clipped), and cuts exact **480-frame (10 ms) chunks** (`AudioChunker`).
  Stereo is out of scope: the WebRTC capture pipeline in this build downmixes to mono anyway
  (measured in the research spike).
- **Mac: WebRTC.** The factory is created with `initWithEncoderFactory:decoderFactory:audioDevice:`
  and our `TapAudioDevice` (an `RTCAudioDevice`: 48 kHz, 1 channel, 10 ms). It never opens a
  microphone or speaker: recording is fed by the tap through `deliverRecordedData`, and
  playout does nothing, so the Mac never plays WebRTC audio (and never asks for microphone
  access). Chunks are dropped unless WebRTC is recording. Before a rebuilt tap delivers from
  its new IO thread, `notifyAudioInputInterrupted` is called.
  - `RTCAudioDevice.h` is not in the macOS slice of stasel/WebRTC 153.0.0, although the
    binary implements it. The target `WebRTCAudioDevice` vendors the header **verbatim**
    from the iOS slice of the same version, with its BSD license
    (`mac/Sources/WebRTCAudioDevice/LICENSE`). **Pinned:** re-copy it when WebRTC is bumped.
  - One audio source and track (`trackId "audio"`) with echo cancellation, gain control,
    noise suppression, and the high-pass filter off. `RTCPeer.answer` sets the phone's audio
    transceiver to `sendonly` with that track (a page without one still works). Opus, as
    negotiated by default.
- **When the tap runs** (`AudioTarget.desired`): mode ≠ Off, the peer connection is
  `connected`, and in App mode a window is viewed (capture started). The session applies it
  on every change of the mode, the peer state, or the viewed pid; `disconnected` stops the
  tap at once (the Mac is audible during a reconnect), `connected` again restarts it.
  Session teardown closes the peer, which stops it. The mode is not stored on the Mac.
- **Phone.**
  - `rtc.js` adds `addTransceiver('audio', {direction: 'recvonly'})` after the video one.
  - A separate `<audio id="audio" playsinline>` plays it; `<video>` stays `muted` (its
    autoplay must not depend on a gesture). The element has one `MediaStream` for the page's
    life; each new connection swaps the track in it instead of replacing `srcObject`, so the
    element stays unlocked after the first tap.
  - 🔊 is a tap handler: it cycles the mode, stores it (`localStorage['mwr.audio']` =
    `off|app|all`), sends `{"t":"audio","mode":…}` on `control`, and calls `play()` (or
    `pause()` for Off) inside the tap, which unlocks audio on iOS. `navigator.audioSession.type
    = 'playback'` when available.
  - After a reload with a stored mode ≠ Off (or if iOS refuses `play()` after a reconnect),
    the button shows the mode with an **orange dot** until iOS allows playback; the next touch
    anywhere (e.g. the first trackpad touch) calls `play()`. A tap on 🔊 while the dot is shown only enables sound, it does not change the
    mode.
  - Every `onReady` (a new peer connection) re-sends the mode. The Mac echoes each request
    with `audio.state`; the phone takes the echoed mode only when no newer request is
    unanswered (fast taps do not flicker).
  - Placement: after 📱, before ⌨︎; 40 pt wide, icon over a small "Off/App/All" label; blue
    while on. Hidden while typing, like the slots, Fit, and 📱.
- **Protocol** (on `control`, like other input):
  ```jsonc
  // phone → Mac
  {"t":"audio","mode":"off"|"app"|"all"}            // other or missing mode: bad_request
  // Mac → phone
  {"t":"audio.state","mode":"off"|"app"|"all"}      // echo; "off" after audio_unavailable
  {"t":"error","code":"audio_unavailable","message":"Mac audio is not available on this Mac"}
  {"t":"error","code":"permission_audio_capture","message":"No audio: allow audio capture in System Settings › Privacy & Security"}
  ```
  The phone shows both errors as a toast.
- **Permission (TCC).** `NSAudioCaptureUsageDescription` is in `Info.plist`. macOS asks the
  first time the tap is read ("System Audio Recording"); it is separate from Screen
  Recording and is listed in System Settings › Privacy & Security › Screen & System Audio
  Recording. There is no public preflight API. When denied, the tap still works but yields
  silence. **Silence detection:** once a second the Mac checks whether any tapped process
  reports `kAudioProcessPropertyIsRunningOutput`; if the tap delivered only exact zeros
  since it started while a tapped process was playing, for 4 checks in a row, it sends
  `permission_audio_capture` once per tap. Real audio seen once disables the check for that
  tap. An ad-hoc re-signed build loses the grant like Screen Recording (D17).
- **Failures.** macOS before 14.2, or a tap/aggregate/IOProc that cannot be created:
  everything built is torn down, the mode becomes Off, and the phone gets
  `audio_unavailable` and `audio.state off`.
- **Known limitations.**
  - **Safari and WebKit apps:** web audio plays in the shared `com.apple.WebKit.GPU`
    process, which has no Safari bundle-ID prefix. App mode on Safari therefore also taps
    (and mutes) WebKit.GPU, which carries the audio of other WebKit-based apps (e.g. Mail,
    other WKWebView apps) too. Other WKWebView apps are not given WebKit.GPU and may be
    silent in App mode; All mode always works.
  - Mono only; stereo is not sent.
  - With an output device that also has inputs (a Bluetooth or USB headset), the aggregate
    holds only the tap, so the headset's microphone is not opened. That tap-only aggregate is
    to be confirmed on the device (acceptance 8); if it yields no callbacks, the design comes
    back here.
  - Audio is not lip-synced to the video explicitly; both paths are low-latency.
  - Sounds the Mac makes itself (system alerts from other processes) follow the mode like
    any process: All mode taps them, App mode does not.
- **Non-goals:** microphone or phone → Mac audio (*added later by §35 D57*); audio while the page is in the background
  (the connection closes, D15); per-app volume.
- **Source changes:** `Package.swift` (target `WebRTCAudioDevice`), `WebRTCAudioDevice/`
  (vendored header, license), `TapAudioDevice.swift`, `SystemAudioTap.swift`,
  `AudioChunker.swift`, `AudioProcessSelection.swift` (new), `RTCHost.swift` (factory with
  the device, audio track, audio transceiver), `Protocol.swift` (`audio`, `audio.state`,
  error codes), `Session.swift` (mode, target, events), `MacBackend.swift` (`setAudio`),
  `Resources/Info.plist`; `web/audio.js` (new), `web/rtc.js`, `web/app.js`,
  `web/index.html`, `web/style.css`.

### D39 acceptance criteria
On a real iPhone against the real Mac (build signed with the development identity):
1. The bottom bar shows 🔇 Off after 📱. Video, input, slots, and the key panel work as before
   with audio Off, and the Mac never asks for microphone access.
2. Viewing a window of an app that plays sound (e.g. a YouTube tab in Chrome), tap 🔊 once
   (App): the first time, macOS asks to allow Mac Window Remote to record system audio;
   after Allow, the sound plays on the iPhone within about a second and **not** from the
   Mac's speakers. Other apps still sound on the Mac.
3. Tap again (All): every Mac sound (another app, a notification) plays on the iPhone and
   none on the Mac. Tap again (Off): the Mac's speakers play again at once; the phone is
   silent.
4. In App mode, switching the view to another app (slot, list, ⌘Tab) moves the audio to the
   new app: the old app is audible on the Mac again, the new one only on the phone. ⌘F1 to
   another window of the same app changes nothing audible.
5. With audio on, going to the window list (App mode: the app is audible on the Mac again),
   locking the phone or switching to another iPhone app, losing the network, or opening the
   page on another device (4002) returns the Mac's sound; coming back resumes the mode
   without another tap (after a reload: the first touch anywhere).
6. Reloading the page keeps the mode (🔊 App/All with an orange dot until the first touch).
7. With System Audio Recording denied, the phone shows "No audio: allow audio capture in
   System Settings › Privacy & Security" within about 5 s of sound playing.
8. Plugging in or switching the Mac's output device while listening keeps the sound on the
   phone (after a short gap) and the Mac silent.
9. Quitting or force-quitting the Mac app while listening makes the Mac audible again.
10. *Unit:* downmix, 48 kHz resampling, Int16 clipping, and 480-frame chunking; process
    selection by pid, bundle ID and prefix, Safari's WebKit.GPU, never our own process; when
    the tap runs (mode, connection, viewed window); `audio` decoding and channel,
    `audio.state` encoding; the phone's stored mode, cycle, labels, and reply handling.

## 20. App launcher with the Dock's apps (user decision)

### D40. An Apps tab on the window list launches or activates an app and views its window
- **Why (user request):** opening an app that has no window yet (or is not running) needed the
  Mac itself; the window list only shows windows that already exist.
- **Phone.** The window list screen (‹) gets a segmented switch at the top: **Windows | Apps**.
  Windows is the existing list, unchanged. Apps is a grid of app icons with the name under
  each (4 columns on an iPhone in portrait, more when wider; large tap targets): the Dock's
  persistent apps in Dock order, then the running regular apps (`activationPolicy ==
  .regular`) that are not in the Dock, in launch order. A running app has a small dot under
  its name, like the Dock. The chosen tab is kept in `sessionStorage` (`mwr.listTab`).
  - Tapping an icon sends `app.open` and shows "Opening <name>…" over the grid (further taps
    replace the pending one). When the Mac answers `view.switched`, the viewer opens on that
    window exactly as after a slot or list pick (D33, D38). When the Mac answers the error
    `app_no_window` (no window within 10 s, e.g. an app that starts without windows, or whose
    windows are all minimized or on another Space), the phone shows the toast "<name> has no
    window" and stays on the grid. The phone also gives up after 12 s on its own.
  - Refresh on the Apps tab re-requests the app list; switching to the tab requests it too.
- **Mac: the app list** (`apps.list` → `apps`). Dock apps come from
  `CFPreferencesCopyAppValue("persistent-apps", "com.apple.dock")`: each tile's
  `tile-data.file-data._CFURLString` (a `file://` URL) is the app bundle. Tiles without that URL,
  non-file URLs, and bundles that do not exist are skipped; duplicates keep the first. Running
  regular apps with a bundle URL follow, minus those already listed and minus this app. Each
  item is `{"id":"…","name":"…","running":true|false}`; `name` is the bundle's display name
  without `.app`.
  - `id` is an opaque, stable token derived from the bundle path (64-bit FNV-1a, hex). The Mac
    keeps the id → bundle URL map of the list it produced last. **Only ids in that map are
    launched or have icons served**; the phone never sends a path. An unknown id gets
    `app_not_found`.
- **Mac: icons.** `GET /apps/icon/<id>.png` (behind the same Tailscale identity middleware as
  every other route, D32) returns the bundle icon (`NSWorkspace.icon(forFile:)`) drawn at
  128 × 128 px as PNG, cached in memory, with `Cache-Control: private, max-age=86400`. Unknown
  id: 404.
- **Mac: open** (`{"t":"app.open","id":"…"}` on the WebSocket). `NSWorkspace.openApplication(at:
  configuration:)` with `activates = true` launches the app, or activates a running one (which,
  like a Dock click, asks it to reopen a window). Then every 250 ms for at most 10 s the Mac
  looks for that pid's frontmost pickable window (the D38 selection:
  `WindowCatalog.frontWindowId` over the on-screen order and `shareableWindows`). Found: the Mac
  sends `view.switched` and starts viewing it as `view.start` does (the D38 switch). Not found:
  `{"t":"error","id":"<app id>","code":"app_no_window",…}`; launch failure: `app_launch_failed`.
  A newer `app.open` cancels the older wait; a `view.start`/`view.stop` meanwhile, or the
  session closing, makes the result be dropped.
- **Non-goals:** Finder/Trash/folder/recent-app Dock tiles; quitting or hiding apps; choosing
  among an app's windows (the list does that); watching the Dock for changes (the list is
  read when requested).
- **Source changes:** `AppCatalog.swift` (new: Dock parsing, merge, ids, allowlist, icons),
  `Protocol.swift` (`apps.list`, `app.open`, `apps`, error codes), `Session.swift`,
  `MacBackend.swift` (`listApps`, `appIcon`, `openApp`), `Server.swift` (icon route);
  `web/apps.js` (new: `apps` decoding), `web/app.js`, `web/index.html`, `web/style.css`.

### D40 acceptance criteria
On a real iPhone against the real Mac:
1. ‹ shows Windows | Apps; Windows is the old list. Apps shows the Dock's apps in Dock order
   with their icons and names, then other running apps; running apps have a dot.
2. Tapping a running app with a window: "Opening <name>…", then within about a second the
   viewer shows that app's front window, and input goes to it.
3. Tapping an app that is not running launches it on the Mac and the viewer shows its first
   window once it appears.
4. An app that opens no window (or whose windows are all minimized) gives "<name> has no
   window" after about 10 s and the grid stays.
5. *Unit:* Dock plist parsing into the ordered, de-duplicated list (missing bundles and
   malformed tiles skipped), running apps appended without duplicates; an unknown or stale id
   is rejected (no URL); `apps.list`/`app.open` decoding and `apps` encoding; the phone's
   `apps` decoding.

## 21. space, ⏎, and a ⋯ menu in the key panel's third row (user decision; amends D36, D37)

### D41. Third row ⌘F1 | ⌘Tab | space | ⏎ | ⋯, with 📋 Paste, 🖼 Image, and ⌘Q in ⋯
> *Amended by §22 D42:* the menu is 📋 Paste, 🖼 Image, 📎 File, ⌘Q.
- **Why (user request):** space and Return with panel modifiers (⇧⏎, ⌘⏎) without opening the
  iOS keyboard, and ⌘Q in one tap.
- **Layout (amends D36, D37).** The normal layer's third row, in six columns: **⌘F1**, **⌘Tab**,
  **space** (two columns), **⏎**, **⋯**. Rows one and two, the fn layer, and the panel height
  are unchanged.
- **space and ⏎** are normal panel keys (D34): they send `Space` and `Enter` (the Mac's
  existing `kVK_Space` and `kVK_Return`, not keypad Enter) on press with the active modifiers
  (armed ones disarm, locked ones stay), never take focus, and auto-repeat like the arrows.
- **⋯** opens a small menu anchored above the panel's right edge, with, top to bottom:
  **📋 Paste**, **🖼 Image** (the D36 actions), and **⌘Q**. ⋯ is highlighted while it is open.
  - Menu items act on touch end, the user gesture that the clipboard read and the file picker
    require (D36), then the menu closes. ⌘Q is a combo key like ⌘F1 (D37): `{"t":"key",
    "key":"q","mods":["cmd"]}` merged with the active modifiers; it does not repeat. It is in
    the menu rather than the row so that a stray tap cannot quit the viewed app.
  - Tapping ⋯ again, touching anywhere outside the menu, closing the panel, toggling fn, or the
    page being hidden closes the menu without running anything. A touch outside also still does
    what it was aimed at (the trackpad is not blocked).
- **Mac side: unchanged** (`Space`, `Enter`, and `q` are already in §4.3).
- **Source changes:** `web/keypanel.js` (row, menu), `web/style.css` (menu popover).

### D41 acceptance criteria
On a real iPhone against the real Mac:
1. The third row shows ⌘F1, ⌘Tab, a wide space, ⏎, ⋯ with legible labels in portrait and
   landscape; the panel height and the fn layer are unchanged.
2. space types a space and ⏎ a Return in the focused field; ⇧ then ⏎ sends ⇧Return and ⇧
   disarms; ⌘ then ⏎ sends ⌘Return. Holding space or ⏎ repeats after about 0.4 s.
3. ⋯ shows 📋 Paste, 🖼 Image, ⌘Q above the panel. 📋 Paste and 🖼 Image work as in D36
   (the iOS Paste callout and the photo picker appear); the menu closes after choosing.
4. ⌘Q quits the viewed app on the Mac.
5. ⋯ again, or a touch on the video, closes the menu without an action; the trackpad still
   works; closing the panel with the menu open leaves no menu on the next open.
6. *Unit:* the third row's keys; space and ⏎ with modifiers and repeat; Paste and Image fire
   from the menu items' touch end (not touch start, not the row); ⌘Q's merged mods; outside
   touch and panel close close the menu.

## 22. Attach any file and paste its path (user decision; amends D36, D41)

### D42. 📎 File in the ⋯ menu
> *Amended by §36 D58:* the limit is **2 GB** (2 × 1024³ bytes; "File too large (max 2 GB)"). The page reads the file one 256 KiB chunk at a time and the Mac streams the chunks into a hidden `.mwr-upload-<UUID>.part` in the `<UUID>` folder, renamed to `<name>` when complete, so neither side holds the file in memory. A failed or interrupted upload leaves no part file.
- **Why (user request):** attach any file, not only images, and paste its Mac path.
- **Entry.** The ⋯ menu (D41) is 📋 Paste, 🖼 Image, **📎 File**, ⌘Q. 📎 File opens an
  `<input type="file">` **without** an `accept` filter (iOS offers Files, Photo Library, and
  Take Photo), inside the item's touch end like 🖼 (D36).
- **Transport.** The D36 chunked upload on `/ws`, with `"t":"file.chunk"`; the chunk at offset 0
  also carries `"name"` (the phone's file name, its last 200 code points so the header stays
  under 1 KiB). Same 256 KiB chunks, send-buffer cap, progress toast, reconnect wait, "a newer
  pick cancels the older one", and one `result`/`error` reply as images.
- **Mac.** Any bytes are accepted; nothing is sniffed, opened, or interpreted, only written.
  At most **100 MiB** (the phone checks `File.size` first: "File too large (max 100 MiB)";
  the Mac replies `too_large` too). The file is saved as
  `$TMPDIR/mac-window-remote/uploads/<UUID>/<name>`, the `<UUID>` subdirectory mode 0700, so
  names never collide and the path ends with the real name. `<name>` is sanitized: last
  path component only (`/` and `\` split), control characters removed, leading dots and
  surrounding spaces removed, at most 200 UTF-8 bytes (the extension kept), else `file`.
- **Paste.** Identical to 🖼: the **raw path, unquoted** is pasted (and left on the Mac
  clipboard). A name with spaces therefore needs quoting by the user in a shell; images never
  have spaces, files may. Kept identical on purpose so the two items do not differ.
- **Cleanup (D12).** The hourly/launch cleanup also deletes `<UUID>` subdirectories (whole)
  whose modification time is older than 24 h. Other subdirectories and links stay skipped.
- 🖼 Image is unchanged (sniffed, 25 MiB, `img-…` names).
- **Source changes:** `Uploads.swift` (`maxFileBytes`, `completeFile`, `sanitizedFileName`,
  `saveFile`, cleanup), `Protocol.swift` (`fileChunk`), `Session.swift`; `web/upload.js`
  (`fileChunkMessages`), `web/keypanel.js` (menu item), `web/app.js`, `web/index.html`,
  `web/style.css`.

### D42 acceptance criteria
On a real iPhone against the real Mac:
1. ⋯ shows 📋 Paste, 🖼 Image, 📎 File, ⌘Q; 📎 File opens the iOS picker with Files, Photo
   Library, and Take Photo.
2. Picking `My Report.pdf` from Files pastes
   `/var/folders/…/mac-window-remote/uploads/<UUID>/My Report.pdf` into the focused field; the
   toast says "Pasted path: …/My Report.pdf"; the file has the same bytes.
3. A file over 100 MiB shows "File too large (max 100 MiB)" and sends nothing.
4. 🖼 Image still works as in D36.
5. *Unit:* file name sanitizing; unique `<UUID>` subdirectory per upload; file chunks not
   sniffed, 100 MiB limit; cleanup of old subdirectories; `file.chunk` decoding and the
   name only on the first chunk; 📎 File fires on the menu item's touch end.

### D43. ☰ the viewed app's menu bar
- **Why (user request, Issue #15):** run a menu command of the viewed app (e.g. Format → Font)
  without reaching the Mac's menu bar, which is outside the captured window.
- **Entry.** ☰ in the viewer's bottom bar (between 🔊 and ⌨︎; hidden while typing like 🔊). It
  opens a full-height sheet titled with the app's name, "Loading…" until the Mac replies.
- **Protocol (`/ws`).** Phone → `{"t":"menu.list"}`; Mac → `{"t":"menu","gen","windowId",
  "menus","truncated"}`. Rows are `{"sep":true}` or `{"id","title","enabled","mark"?,
  "shortcut"?,"items"?}`; `mark` is `check`/`mixed`, `id` is the index path (`"3.1.2"`), `gen`
  numbers the listing. Phone → `{"t":"menu.press","id","gen"}`; Mac → `{"t":"menu.pressed","id"}`
  or `error` with that `id`: `menu_stale` (not in the last listing of the still-viewed window,
  or the titles along the path changed), `menu_disabled`, `menu_failed`,
  `permission_accessibility`, `window_not_found`. A failing list is an `error` without `id`:
  `menu_unavailable`, `permission_accessibility`, `window_not_found`.
- **Mac.** Reads the app's `AXMenuBar` (Accessibility) within 3 s, the Apple menu omitted;
  consecutive/leading/trailing separators dropped; submenus followed 4 levels below a
  top-level menu, 500 rows at most, else `truncated`. A press re-walks the live menu bar by
  the path, checks every title along it and that the item is enabled, raises the window as
  before a click (D25), and `AXPress`es it through the input pipeline.
- **Sheet.** One level at a time: ‹ back with the parent's title, ✕ and a tap outside close.
  Rows show ✓/– marks, the title, and the shortcut right-aligned (› for submenus); disabled
  rows are grey and do nothing; separators are gaps. Tapping an enabled leaf closes the sheet
  and sends `menu.press`; an error shows the toast "Couldn't run <title>". Leaving the viewer
  or switching windows closes the sheet; a late listing for another window is ignored.
- **Limits.** Menus the app fills only when opened (e.g. Open Recent, Window lists in some
  apps) arrive empty: "Empty (this menu fills in only when opened on the Mac)". Depth and row
  caps and the 3 s budget cut large menus ("Some items are not shown"). The Apple menu is not
  offered. Only the menu bar; no context menus or status items.
- **Source changes:** `AppMenu.swift`, `AXMenuSource.swift`, `Protocol.swift`, `Session.swift`,
  `MacBackend.swift`, `InputPipeline.swift`; `web/appmenu.js`, `web/app.js`, `web/index.html`,
  `web/style.css`.

### D43 acceptance criteria
On a real iPhone against the real Mac:
1. Viewing TextEdit, ☰ fits in the portrait bottom bar and opens a sheet titled "TextEdit"
   listing File, Edit, Format, View, Window, Help (no Apple menu).
2. Format → Font shows submenus with ›, shortcuts right-aligned, disabled items grey,
   separators, and ✓ on checked items; ‹ goes back a level; ✕ and a tap outside close.
3. Tapping an enabled item (e.g. Format → Make Plain Text) closes the sheet and runs it in
   TextEdit; a failing press shows "Couldn't run <title>".
4. Without Accessibility permission the sheet shows the permission message.
5. *Unit:* tree building (Apple menu omitted, separators, caps, truncation, shortcuts, marks),
   title-verified press, `menu.list`/`menu.press` decoding, stale gen/window rejected; web
   decoding, drill-down, disabled rows, press with `gen`, closing.

## 23. The viewed app's floating and newly opened windows (user decision, Issue #16; amends D4, D25)

### D44. Child windows are shown with the viewed window
- **Why (user request, Issue #16):** plug-in editors and palettes (e.g. Melodyne in Logic Pro)
  and windows the app opens while viewed (Settings, dialogs) are separate windows, so a plain
  window capture never shows them.
- **What is included.** While viewing window W of app P: W; P's on-screen windows at a
  floating layer (0 < layer < 25) at least 60 × 60 pt; and P's normal (layer 0) windows whose
  id did not exist when viewing W started. Those adopted windows stay included while open, even
  behind W. P's other windows that already existed are not included. Children must touch W's
  display.
  Overlays: P's windows at layer 0..<25, at least 8 × 8 pt, in front of W or an included
  window with ≥ 80 % of their area inside its frame and at most half its area, are included at
  any size (Logic Pro draws title-bar buttons as separate 66 × 20 windows over each window).
- **Capture.** With children, the stream uses `SCContentFilter(display:including:)` with W and
  the children, `sourceRect` = union of W and the children's frames clamped to W's display.
  The window list is polled every 0.5 s; a changed child set or area rebuilds the filter
  (`updateContentFilter` + `updateConfiguration`). Without children, the stream is the plain
  window capture exactly as before (D4).
- **Input.** The phone's normalized cursor maps across the composite area, so a tap on a child
  lands at its real screen position. When the frontmost window at the point (layers 0..<20,
  all apps) is P's, the click is posted with no AX raise or re-ordering; P is only activated
  (without raising windows) if it is not frontmost, so the click itself makes its window key
  and front, and an overlay stays clickable. When another app's window covers the point, the
  click focuses the included window under it: the first
  of W and the children containing the point in the front-to-back on-screen window list
  (`CGWindowListCopyWindowInfo(.optionOnScreenOnly)`), skipping every other window (other apps,
  the Dock's and Notification Center's transparent full-screen windows). A click on a child
  never raises W over it. A normal target is left alone when it is already the front normal
  window; a floating one when its app is frontmost and it is the focused window; otherwise it
  is activated and AX-raised (D8). Each click logs the target id and focus outcome. Keys go to
  an adopted child while it is the front normal window, else W (D25).
  `menu.press` never switches the view; a window it opens appears in the composite.
- **Limits.** Children on another display and a W spanning displays are not composited. The
  composite shows whatever of P's included windows covers W as on screen (other apps' windows
  are left out). D35 fit resizes W only; with children the video aspect is the composite's.
  A child appears up to about 0.5 s after it opens. Windows P opened before viewing W (except
  floating ones) never join.
- **Source changes:** `ChildWindows.swift`, `CaptureSession.swift`, `MacBackend.swift`,
  `WindowFocuser.swift`.

### D44 acceptance criteria
On the real Mac and iPhone:
1. Viewing a Logic Pro project, opening Melodyne shows its window in the video; a tap on it
   reaches Melodyne at that spot.
2. Viewing TextEdit, ☰ → TextEdit → Settings… shows the Settings window in the video next to
   the document; tapping the document keeps Settings shown; closing Settings returns the video
   to the document alone.
3. Another TextEdit document that was already open is not shown.
4. A window with no floating or new windows streams exactly as before.
5. *Unit:* floating selection (layer range, same pid, 60 pt minimum), overlays (in front,
   80 % containment, half-area cap, 8 pt minimum), no raise when P's window is topmost, adoption of new layer-0
   windows, kept until closed, pre-existing excluded, union and display clamping, no children
   ⇒ plain window, change detection, click/key focus targets, click hit test in front-to-back
   order past other apps' and system overlay windows (`ChildWindowsTests`).

## 24. Desktop browser with a mouse and a physical keyboard (user decision, Issue #19)

### D45. Mouse and keyboard on a PC browser; the iPhone is unchanged

> *D63 (owner request):* ⌥/Alt + wheel (or a two-finger trackpad scroll) pans the zoomed view instead of scrolling the Mac window, the desktop counterpart of the phone's two-finger pan. Plain wheel still scrolls the Mac; Ctrl+wheel (pinch) still zooms. Three-finger trackpad gestures never reach the page (the OS takes them).
- **Why (user request):** operate the Mac window from a desktop browser as directly as sitting
  at the Mac. Touch input (D23, D24) and the iPhone text field (D10, D34) do not change.
- **Mouse (`pointerType === 'mouse'`).** Absolute mapping: the point under the mouse on the
  video is the window point. Moves go at most once per animation frame on `motion` as
  `{"t":"point","seq","u","v"}` (u, v in [0, 1]; `seq` shares the `move` counter and a point
  older than the last applied `seq` is dropped, since `motion` is unordered). Buttons go on
  `control` as `{"t":"mouse","button":"left|right|middle","state":"down|up","clicks":1–3,
  "seq","u","v"}`: the Mac moves the cursor there and posts the button's down or up with
  `clicks` as the click state (a double-click is the browser's `detail` 2, so the Mac sees
  clickCount 2). While a button is held the Mac posts the button's dragged events, and the
  point is clamped to the window edge. One button at a time; a held button is released on
  disconnect or window change as before (D26). The wheel sends the existing `scroll`
  (pixel deltas; line mode ×16 px, page mode × the stage height; both axes; ctrl+wheel, a
  trackpad pinch, is swallowed). The context menu is suppressed. The phone's arrow overlay
  is not drawn for a mouse; the browser's own cursor stays visible because the stream does
  not render the Mac cursor (`showsCursor = false`). No pointer lock.
- **Keyboard.** Active when the viewer is shown on a desktop (a mouse was pressed on the
  stage, or `(pointer: fine)` matches) and no sheet, ⋯ menu, slot menu, or text field is in
  use. Keys arrive in a hidden, focused textarea (`#key-sink`) so an IME can compose. A
  keydown with no modifier but shift (or with AltGr) whose `key` is one printable character is
  sent as `text` (the user's layout is respected); otherwise `KeyboardEvent.code` is mapped by
  US position to a §4.3 key name and sent as `key` with `mods` from metaKey→cmd, ctrlKey→ctrl,
  altKey→opt, shiftKey→shift (D38 Fn/NumPad flags apply on the Mac as for the key panel).
  Forwarded keys, and their keyups, are `preventDefault`ed. Modifier keys alone, unmapped
  keys, dead keys, and anything during IME composition are not forwarded; `compositionend`
  sends the committed text through `text`. Clicking a bottom-bar or panel button returns focus
  to the key sink.
- **Limits.** Keys the browser or OS keeps are never seen by the page (e.g. ⌘Tab, ⌘Q, ⌘W, ⌘T,
  ⌘N and ⌘L in most browsers, Ctrl+Alt+Del, the Windows key); use the key panel's ⌘Tab / ⌘F1 /
  ⌘Q for those. Option+letter goes as ⌥+key (the Mac's own layout decides the character), and
  keys beyond §4.3 (F13+, media keys, Intl keys) are ignored. Keys do not repeat faster than the
  browser's auto-repeat, and each is one combo (down and up) on the Mac, so holding a key on
  the Mac (e.g. a game) is not possible.
- **Source changes:** `Protocol.swift` (`point`, `mouse`), `Session.swift`,
  `InputPipeline.swift` (`submitPoint`, `submitMouse`), `InputInjector.swift` (held button of
  any kind), `MacBackend.swift`; `web/desktop.js`, `web/viewer.js`, `web/app.js`, `web/rtc.js`,
  `web/index.html`, `web/style.css`.

### D45 acceptance criteria
On a desktop browser (Chrome or Safari on a PC or another Mac) against the real Mac:
1. Moving the mouse over the video moves the Mac cursor to the same spot in the window;
   no arrow overlay is drawn.
2. Click, double-click (selects a word in TextEdit), right-click (opens the context menu,
   not the browser's), and drag (selects text or moves a window item) work where the mouse is.
3. The wheel scrolls the window in both directions and axes.
4. Typing letters, digits, and symbols (on the user's layout), Enter, Backspace, Tab, Esc,
   arrows, Home/End/PageUp/PageDown, F1–F12 goes to the window; ⌘C/⌘V/⌘Z and ⌃/⌥ combos work.
5. With a Japanese IME, composing shows candidates in the browser and only the committed text
   arrives on the Mac.
6. The ⋯ menu, ☰ sheet, paste sheet, and the text field receive keys themselves; nothing is
   forwarded while they are in use. The bottom bar and key panel work with the mouse.
7. On the iPhone, the trackpad, overlay arrow, text field, and key panel behave as before.
8. *Unit:* `point`/`mouse` decoding and channels; absolute cursor and stale points in the
   pipeline; web code→key mapping, text-vs-combo decision, IME composition, mouse button,
   click count, wheel, and stage→window translation.

## 25. 🔊 on a desktop browser (Issue #21; amends D39)

### D46. The audio element re-loads its stream on a new track, and a pending play() after a user gesture counts as unlocked

Desktop Chrome left 🔊 on "tap to enable": a track added to the stream that is already the `<audio>` source was not picked up, and `play()` stayed pending, so the click only tried to unlock and never cycled. `setTrack` now re-assigns `srcObject`, and if `play()` has not settled after 0.8 s while the page has sticky user activation (`navigator.userActivation.hasBeenActive`), the element counts as unlocked. iOS is unchanged (its play() settles).

Acceptance: in a desktop browser a click on 🔊 cycles Off → App → All and the Mac's sound plays; the iPhone behaves as before.

## 26. Download files from the Mac (user decision, Issue #23)

### D47. ⬇︎ Download in the ⋯ menu: a file browser, name search, and one-time download links
> *Amended by §33 D55:* the rows can be sorted by Name, Modified, or Size; the default is Modified, newest first.
- **Entry.** ⋯ → ⬇︎ Download (after 📎 File) opens a full-height sheet (touch and mouse). It starts
  at the home folder (then where it was last). Quick places: Home, Desktop, Documents,
  Downloads, Computer (`/`), and each `/Volumes/*` except the boot-disk link. A breadcrumb
  header and ‹ go up. Rows: icon, name, size, date; folders first, then name (localized,
  case-insensitive). A Hidden toggle shows dot-files. An unreadable folder shows "No access".
- **Listing and search over the socket.** `{"t":"files.list","id","path","hidden"}` →
  `{"t":"files","id","path","entries","total","truncated","places"}`; at most 5,000 entries,
  with "Showing the first N of M". `{"t":"files.search","id","base","q","hidden"}` →
  `{"t":"files.found","id","base","entries","truncated","timedOut"}`: a file-NAME
  case-insensitive substring match. "Search in:" defaults to the current folder, is editable
  (`~` expands), and has quick picks "current folder" and "/". The walk skips package contents,
  hidden entries unless shown, and, from `/`, `/System`, `/private`, and `/dev`. It stops at 500
  matches or about 5 s, and a newer search cancels it. Results show their parent path and can
  be selected.
- **Download.** A checkbox per row (a tap on a file row toggles it too) and a sticky bar
  "N selected · size" with Download. `{"t":"download.request","id","paths"}` checks each path on
  the Mac (absolute, standardized, must exist and be readable; `/` itself is refused) and
  pre-scans folders. Over 2 GB (file sizes before compression) or 100,000 files → `too_large`
  with a clear message, before anything is sent. Otherwise → `{"t":"download.ready","id","url",
  "name","size"}` with `url` = `/download/<token>`: 48 hex characters, valid once, for 60 s,
  for exactly that path set. The page navigates a hidden `<a download>` to it, so iOS Safari
  and desktop browsers save the file. The GET goes through the owner check (D32).
- **Response.** One file → as is (`application/octet-stream`, `Content-Length`). Several items or
  any folder → one zip streamed while it is built: relative paths under each selected item's
  name, ZIP64 when sizes or offsets need it, STORE for already-compressed types, DEFLATE
  otherwise. Name: `<folder>.zip`, `<shared parent>.zip`, or `download-<yyyyMMdd-HHmmss>.zip`.
  `Content-Disposition: attachment; filename="<ASCII fallback>"; filename*=UTF-8''<name>`.
- **Read only.** Nothing is created, changed, or deleted on the Mac.
- **Limits.** Folders are zipped with hidden files; symlinked folders inside are not entered;
  unreadable items inside a folder are left out. Privacy-protected folders (TCC) show "No
  access" unless the app has been given access. A file that changes during the download is sent
  as read.

### D47 acceptance criteria
- ⋯ shows ⬇︎ Download after 📎 File; it opens at home with the quick places.
- Folders open on tap; ‹ and the breadcrumbs go up; Hidden shows dot-files.
- Checking one file and Download saves it with its name; checking a folder or several items
  saves one zip that `unzip -t` accepts.
- A selection over 2 GB shows the limit message and downloads nothing.
- Search finds names under the current folder, `/`, or a typed `~/…` path within about 5 s.
- A used or expired `/download/…` link answers 404.

## 27. ⌘W instead of ⌘Tab in the key panel (user decision; amends D37)

### D48. The third row's second key is ⌘W

The user closes windows far more often than switching with ⌘Tab, and some apps' title-bar close buttons ignore a synthetic click (Issue #26). The key panel's third row is now ⌘F1, **⌘W**, space, ⏎, ⋯. ⌘W is an ordinary combo (`w` with `cmd`) sent to the viewed window's app; when that closes the viewed window, the existing window-closed handling applies. ⌘Tab is still available as ⌘ then tab.

Acceptance: ⌘W in the key panel closes the Mac's front window of the viewed app (for example Logic Pro's Settings panel); ⌘ then tab still switches apps.

## 28. Pinch zoom in a desktop browser (user decision; amends D45)

### D49. Ctrl+wheel zooms the view at the pointer

A trackpad pinch in desktop browsers arrives as a `wheel` event with `ctrlKey` set, which D45 only swallowed. It now zooms the phone-style view (the same `zoomBy` as a two-finger pinch, clamped to Fit … 8×) around the pointer, by `exp(-deltaY × 0.01)` per event with deltaY capped at ±100 px. Ctrl + mouse wheel zooms the same way. Fit resets. Nothing is sent to the Mac.

Acceptance: in a desktop browser, a trackpad pinch-out zooms in at the pointer and pinch-in zooms out down to Fit; the page itself does not zoom; plain wheel still scrolls the Mac window.

## 29. Text copied on the Mac reaches this device (user decision, Issue #35; the reverse of D36)

### D51. The Mac's clipboard text goes to the viewing device's clipboard

The viewer may be an iPhone or a PC browser; both are supported and the UI says "this device".

- **Mac.** Only while a session is connected, a background task reads `NSPasteboard.general.changeCount` every 0.5 s. The count at connect is the baseline, so whatever was on the clipboard before is never sent. On a change it reads only the `.string` type; it skips the change if there is no text, if the item carries `org.nspasteboard.ConcealedType` or `org.nspasteboard.TransientType` (password managers), or if the change is our own D36 paste (the paste records the change count it produced). Text over 1 MiB of UTF-8 (the D11 limit) is not sent; the message says `truncated` instead. The policy is `MacClipboardWatch` (`MacClipboard.swift`) with the pasteboard behind `PasteboardReading`, so tests use a fake.
- **Wire.** `{"t":"clipboard.mac","seq":n,"text":"…"}` or `{"t":"clipboard.mac","seq":n,"truncated":true}` on the WebSocket (`seq` counts sent copies per session).
- **Web (`web/macclip.js`).** On `clipboard.mac` the page calls `navigator.clipboard.writeText` at once. A focused desktop browser usually allows it: toast "📋 Copied from the Mac". If it is refused (iOS Safari needs a user gesture; any browser while the page is not focused), a banner floats just above the dock (key panel or bottom bar), not over their buttons: "📋 Copied on the Mac: “<first 40 chars>…” — Tap to copy here" with ✕. Tapping or clicking it calls `writeText` inside the gesture (falling back to a selected textarea and `execCommand('copy')`), toasts "Copied", and hides it. A newer copy replaces the banner; ✕ dismisses it. `truncated` toasts that the copy was too large.
- **Limits.** Text only (no images, files, or rich text). At most 1 MiB. Concealed/transient items are never sent. Copies made while no device is connected are not sent later. macOS may show a paste-permission prompt on the Mac the first time the app reads the pasteboard; the app reads only after a change, while a viewer is connected.

### D51 acceptance criteria
1. *iPhone (Safari or Home Screen):* while viewing, copy text on the Mac (⌘C, or ⌘C from the key panel); within about a second the banner appears above the bottom bar (above the key panel when it is open) without covering its buttons. Tapping it puts the text on the iPhone clipboard ("Copied"); pasting in another iPhone app gives the same text, including Japanese and line breaks. ✕ dismisses it; a second copy on the Mac replaces the first.
2. *PC browser (Chrome or Safari, page focused):* copying on the Mac shows "📋 Copied from the Mac" and the text pastes in another app on the PC. With the page unfocused, the banner appears and a mouse click on it copies.
3. The clipboard content from before connecting is not sent; pasting from the device (📋 Paste, D36) does not come back as a banner; a password copied from a password manager that marks it concealed is not sent; copying an image sends nothing; text over 1 MiB shows "too large".
4. *Unit:* `MacClipboardWatch` with a fake pasteboard (baseline, change, own paste, concealed/transient, 1 MiB cap) and `clipboard.mac` encoding; web toast vs banner, tap to copy with fallback, newer replaces, ✕.

## 30. Copy to Mac without pasting (user decision, Issue #37; amends D36, D51)

### D52. ⋯ → 📋 Copy to Mac puts this device's clipboard text on the Mac clipboard

The viewer may be an iPhone or a PC browser; the UI says "this device", never "iPhone". D36 dropped D11's "Copy to Mac"; this brings it back as its own ⋯ menu item, for text the user wants to paste on the Mac later.

- **Web.** The ⋯ menu lists 📋 Paste, **📋 Copy to Mac**, 🖼 Image, 📎 File, ⬇︎ Download, ⌘Q. Copy to Mac runs like 📋 Paste: `navigator.clipboard.readText()` inside the item's touchend (or click); if it is missing or refused, the D36 paste sheet opens with the same instructions ending "then copy it to the Mac." and its button reads **Copy to Mac**. Success toasts "📋 Copied to the Mac clipboard". The same 1 MiB UTF-8 limit and messages as D36 ("Text too large (max 1 MiB)").
- **Wire.** A binary message with the D36 framing and validation: header `{"t":"clipboard.set","id":"c1"}` + UTF-8 text (1 byte – 1 MiB; over: `too_large` with the id). The reply is the existing `{"t":"result","id":…,"ok":true}` or `error`.
- **Mac.** Only `NSPasteboard.general` changes (`clearContents`, `setString` of `.string`): no ⌘V, no window raise or focus, no input event, and it does not go through the input pipeline. The write records its change count as our own (the D51 mechanism, `MacPasteboard.writeOwnText`), so it is not sent back to the device as a D51 banner. Logs byte counts only.

### D52 acceptance criteria
1. *iPhone and PC browser:* copy text (Japanese with line breaks) on the device, open ⋯ → 📋 Copy to Mac (on iPhone tap iOS's Paste callout): the toast says "📋 Copied to the Mac clipboard", nothing is typed into the viewed window and it is not raised, and ⌘V in any Mac app later pastes the same text.
2. No D51 banner or "Copied from the Mac" toast appears for that copy; a later ⌘C on the Mac still reaches the device.
3. If the clipboard read is refused, the sheet appears with the button **Copy to Mac**; long-press → Paste, then Copy to Mac does the same.
4. Text over 1 MiB shows "Text too large (max 1 MiB)", and the Mac clipboard is unchanged.
5. *Unit:* `clipboard.set` decoding and its 1 MiB limit; through the real server, `clipboard.set` writes a fake pasteboard, posts no input, replies `result`, and is not echoed as `clipboard.mac`; web menu item, `clipboard.set` message and limit, success toast, and the fallback sheet mode.

## 31. The text field wraps and grows (user decision, Issue #39; amends D10)

### D53. The text field is a one-row textarea that grows with its text
> *Amended by §32 D54:* the **text** key is gone; ⌨︎ shows the field and a tap on the field focuses it.

A one-line `<input>` hid text past its width, so after moving the caret to the start of a long text the user could not see it until typing.

- **Field.** `<textarea id="text" rows="1">` with the D10 attributes (`enterkeyhint="send"`, autocorrect, autocapitalize and spellcheck off, the same placeholder). The text wraps; there is no horizontal scroll.
- **Height.** On input, focus, and visual-viewport resize, `TextInput.fitHeight` sets the height to the wrapped content, capped at 8 lines or 40% of the visual viewport height, whichever is smaller. Past the cap it scrolls vertically; typing at the end keeps the last line in view, and elsewhere the browser keeps the caret line visible. Empty (after a send, clearing by hand) or not typing, it is one line high again.
- **Keys.** Exactly D10: Return (not composing) sends the text and clears the field, Return on an empty field sends `key Enter`, Backspace on an empty field sends `key Backspace`, nothing is sent while composing; every send calls `preventDefault`, so Return never inserts a newline. A pasted line break is dropped, as the one-line field did.
- **Layout.** The bottom bar's height becomes a minimum; it grows upward and its buttons (‹, ⌨︎) stay on its bottom row. The dock stays pinned above the iOS keyboard (D34); the taller bar overlaps the bottom of the stage, as the iOS keyboard does. The stage and the 📱 fit aspect (D35) do not change: the slots and 📱 are hidden while typing (D33).
- **PC browser.** The field still opens from the key panel's **text** key (D34); while it has focus, physical keys stay in it and the key sink does not forward them (`focusedHere`), as before.

### D53 acceptance criteria
1. *iPhone:* type a text longer than the field: it wraps and the field grows upward; ‹ and ⌨︎ stay at the bottom and tappable. Move the caret to the start: it is visible.
2. Past 8 lines (or 40% of the visible height with the keyboard up) the field stops growing and scrolls, with the caret line visible.
3. Return sends the text without a newline and the field shrinks to one line; empty + Return sends Enter; empty + Backspace sends Backspace; Japanese IME conversion and dictation still work and send nothing while composing.
4. *PC browser:* ⌨︎ → text → type a long text: it wraps and grows; Return sends as before; after leaving the field, physical keys go to the Mac again.
5. *Unit:* `tests/web/textinput.test.mjs`: growth, the 8-line and 40% caps, shrink after send and clear, and the Enter/Backspace/composing rules with a textarea.

## 32. ⌫ in the key panel; ⌨︎ shows the text field (user decision, Issue #41; amends D34, D53)

### D54. ⌫ replaces the text key, and ⌨︎ opens the text-entry layout

- **Panel.** The normal layer's top-right key **text** becomes **⌫**, which sends `key Backspace`. It repeats while held like the arrows (D34 timing) and takes the one-shot modifiers, so ⌥⌫ and ⌘⌫ work. Normal layer: esc ⇧ tab fn ↑ ⌫ / ⌃ ⌘ ⌥ ← ↓ → / ⌘F1 ⌘W space ⏎ ⋯. The fn layer is unchanged.
- **⌨︎.** Opening the panel also puts the bottom bar in the typing layout (‹, ⌨︎, and the text field; the slots, Fit, 📱, 🔊 and ☰ hidden) **without focusing the field**, so the iOS keyboard stays down. Tapping the field focuses it and the keyboard appears; D10 send rules and D53 growth apply. The layout follows the panel: blurring the field (the keyboard's hide) keeps it. ⌨︎ again, or leaving the viewer, closes the panel, blurs the field, and restores the normal bar. `TextInput.show()`/`hide()` set "field visible" apart from focus.
- **PC browser (D45).** The same; opening the panel does not focus the field, so physical keys still go to the Mac through the key sink. Clicking the field focuses it (keys stay in it); leaving it returns forwarding.

### D54 acceptance criteria
1. *iPhone:* ⌨︎ opens the panel with ⌫ at the top right and the text field in the bar; no iOS keyboard appears. Tapping the field brings up the keyboard; hiding the keyboard keeps the field and panel; ⌨︎ again restores ‹, slots, Fit, 📱, 🔊, ☰.
2. ⌫ deletes a character on the Mac; holding it repeats after about 0.4 s; ⌥ then ⌫ deletes a word, ⌘ then ⌫ deletes to line start.
3. *PC browser:* ⌨︎ shows the field; typing on the physical keyboard still goes to the Mac until the field is clicked; leaving the field forwards again.
4. *Unit:* `tests/web/keypanel.test.mjs` (layout, ⌫ repeat and modifiers, show/hide, desktop forwarding with the field unfocused) and `tests/web/textinput.test.mjs` (show without focus, blur keeps the layout, hide restores it).

## 33. Sort the Download list (user decision, Issue #43; amends D47)

### D55. Name, Modified, or Size, remembered on the device

- **Control.** Under the quick places: "Sort:" **Name**, **Modified**, **Size** (touch and mouse). The active one is highlighted and shows ↑ or ↓; tapping it again reverses the order. A newly chosen key starts A→Z (Name), newest first (Modified), or largest first (Size). Default: Modified ↓.
- **Order.** Folders always come first, sorted by the same key among themselves. Under Size, folders have no size, so they are sorted by name. A missing date or size (a broken link) goes last in both directions. Ties fall back to the D47 name order (localized, case-insensitive).
- **Where.** The page sorts the rows it received (`sortEntries` in `web/files.js`). The choice is stored in `localStorage` (`mwr.fileSort`) and applies to every folder, later openings, and search results.
- **Listing cap.** `files.list` carries `"sort":"name"|"mtime"|"size"` and `"desc":bool` (omitted: name ascending, as in D47). The Mac sorts the whole folder in that order before it cuts the list at 5,000 rows, so in a larger folder "newest first" shows the newest. Changing the sort of a capped listing asks the Mac again; a complete listing is only re-sorted on the device.
- **Search.** Results are still found in walk order and stop at 500 (or about 5 s). The page sorts the results it received, so with more than 500 matches, the sorted results may not be the 500 newest or largest.

### D55 acceptance criteria
1. *iPhone and PC browser:* ⬇︎ Download opens with "Modified ↓" active and the newest files first, below the folders. Tapping Modified shows ↑ and the oldest first. Name gives A→Z, and Size gives the largest first, with folders on top by name.
2. Close and reopen the sheet, open another folder, or reload the page: the chosen sort stays. Search results appear in the same order.
3. In a folder with more than 5,000 items, Modified ↓ shows the newest items in the folder, and Size ↓ shows the largest.
4. *Unit:* `tests/web/files.test.mjs` covers the comparator (all keys and both directions, folders on top, ties, and missing values last), toggling, persistence, and the default. It also checks that a capped listing is requested again. `FileBrowserTests` covers sorting before the cap in a temporary folder with set modification dates, and `ProtocolTests` covers decoding `sort`/`desc`.

## 34. View and operate a whole display (user decision D56, Issue #48; wake from #49 part 1)

### D56. A Displays tab views one whole Mac display, with every display of the Mac offered

- **Entry.** The list screen has a third tab, **Windows | Apps | Displays** (stored like D40's tab). Displays sends `displays.list`; the Mac answers with one item per connected display (`SCShareableContent.displays`): a 160 px JPEG thumbnail (`SCScreenshotManager`, as `WindowThumbnail`, no cursor), the name (`NSScreen.localizedName`, matched by `CGDirectDisplayID` through `NSScreenNumber`), and the size in points. Each row shows the thumbnail, the name, and "W × H"; tapping or clicking it opens the viewer and sends `view.start {displayId}`.
- **Wire.** `{"t":"displays.list"}` → `{"t":"displays","items":[{"id":69733378,"name":"Studio Display","w":2560,"h":1440,"jpeg":"…"}]}` (`jpeg` omitted when the screenshot fails). `{"t":"view.start","displayId":n}` views a display; `view.start` with `windowId` is unchanged. View states for a display are `{"t":"view.state","displayId":n,"state":…}` with the same states; `window_gone` means the display was removed. All on the WebSocket.
- **Model.** The viewed target is `ViewTarget.window(id) | .display(id)` in `InputAction` and `InputPipeline`; window mode keeps its code paths (raise, D44 children, D38 follow, ☰, 📱). The session keeps `viewingDisplayId` beside `viewingWindowId`; a view of one clears the other. On the web the stored viewed target carries `display: true` (`web/displays.js`); a window and a display with the same id are different targets.
- **Streaming.** `DisplayCaptureSession` captures `SCContentFilter(display:excludingWindows: [])` with `showsCursor = false` at the display's pixel size, long edge capped at 2560 px like a window (D4), into the same WebRTC capturer and track; nothing else in the RTC pipeline changes. A resolution change updates the output size. Because a whole display's text is small, the video bitrate floor is **3 Mbps** while a display is viewed (`RTCPeer.minBitrateBps`, 1.5 Mbps for windows, D50); it switches on the live sender without renegotiation.
- **Input.** The same gestures, desktop mouse, keyboard, key panel, text, 📋 Paste, 🖼 Image and 📎 File work. The cursor (u, v) is normalized to the display's frame in global CG points (`CGDisplayBounds`; other displays can have negative or offset origins and other scales, and points need no scale). **Nothing is ever raised or activated**: events are posted at the point (`DisplayInput` over `InjectorPoster`), and keys, text and ⌘V go to whatever has focus. ⌘Tab/⌘F1 are plain keys (D38's view follow is for windows).
- **Cursor overlay.** It starts where the Mac pointer is and, while no input is pending, follows the Mac pointer every 250 ms (a mouse moved at the Mac). If the pointer is on another display, the overlay is **clamped** to the nearest edge of the viewed display (simpler than hiding it, and the next move brings the pointer back onto it).
- **Hidden.** ☰ (D43, there is no app) and 📱 (D35, there is no window) are hidden while a display is viewed. 🔊 keeps Off → App → All; **App plays the whole Mac** in display mode (there is no app to tap), so App and All sound the same there.
- **Slots.** A slot can hold a display (`{"windowId":id,"app":"Display","title":name,"display":true}`). It resolves by display id, then by name, against the latest display list (fetched with the window list while a display is in a slot), and shows the list's thumbnail; tapping it switches like a window. An unplugged display's slot is unavailable (dimmed, tap opens the menu).
- **Removed display.** The capture polls the display every 0.5 s; when it is gone the Mac sends `window_gone` for the display, and the phone returns to the list with the toast "Display disconnected" (the D18 closed-window path).
- **Wake (#49 part 1).** When a viewer starts viewing (a window or a display) the Mac calls `IOPMAssertionDeclareUserActivity(kIOPMUserActiveLocal)`, so a sleeping display turns on; the existing D15 assertion still keeps it from idle sleep while viewing. Nothing is done about the lock screen (#49 part 2).
- **Limits.** One display at a time. The phone's arrow is the Mac pointer only on the viewed display. A large display on a phone needs zoom to read. The menu bar, Dock, and Notification Center are in the picture, and other people's windows on that display are visible to the viewer.
- **Source changes:** `DisplayCapture.swift` (`DisplayCatalog`, `DisplayCaptureSession`), `DisplayInput.swift` (`ViewTarget`, `DisplayGeometry`, `DisplayInput`), `DisplayAssertion.swift`, `Protocol.swift`, `Session.swift`, `InputPipeline.swift`, `MacBackend.swift`, `RTCHost.swift`; `web/displays.js`, `web/slots.js`, `web/slotbar.js`, `web/apps.js`, `web/app.js`, `web/index.html`, `web/style.css`.

### D56 acceptance criteria
1. *iPhone:* list → **Displays** shows every connected display with its thumbnail, name, and size. Tapping one shows the whole display; the arrow overlay sits where the Mac pointer is.
2. One-finger move, tap, two-finger tap, scroll, long-press drag, pinch zoom, typing (with Japanese IME), the key panel, 📋 Paste and 📎 File work on whatever is under the pointer or focused; **no window is raised** by a tap on a background window's content beyond what macOS itself does for a click.
3. With two displays at different scales and arrangements (one left of or above the main display), the pointer lands where the overlay is on both. Moving the mouse at the Mac moves the overlay within a second; with the pointer on the other display, the overlay sits at the viewed display's edge.
4. ☰ and 📱 are not shown for a display and come back for a window; 🔊 App plays the whole Mac.
5. Assign a display to a slot, switch to a window and back with the slots. Unplug the viewed display: the phone returns to the list with "Display disconnected"; its slot is dimmed.
6. *PC browser:* the Displays tab with the mouse; mouse moves, clicks, double-click, right-click, drag, wheel and the physical keyboard operate the display at the pointer; no window is raised.
7. With the Mac display asleep (not locked), starting a view (window or display) turns it on; the lock screen is untouched.
8. Text on a full display is readable once still (the 3 Mbps floor); window mode keeps 1.5 Mbps.
9. *Unit:* `DisplayModeTests` (target model, `view.start {displayId}` and `displays.list` decoding, `displays` and display `view.state` encoding, coordinates with several displays and the clamp, display input posts with a fake poster, no focus for a display target, the bitrate floor, and through the real server: list, view, wake, removed display); `tests/web/displays.test.mjs` (Displays tab rendering and click path, view-state matching, ☰/📱 hidden, a display in the slots).

## 35. The viewing device's microphone as a Mac input (user decision D57, Issue #47; amends D39)

### D57. 🎤 sends this device's microphone into BlackHole, which meeting apps on the Mac use as their microphone

- **Why (user request):** join a web meeting running on the Mac (Zoom, Teams, Meet in a browser) with the viewing device (iPhone or PC browser) as the microphone, together with 🔊 for the other side. No meeting app on the device.
- **Virtual device.** The Mac needs the open-source **BlackHole** driver, installed once by the user (`brew install blackhole-2ch` or the installer). Any Core Audio device with output channels whose name starts with `BlackHole` is accepted (2ch, 16ch, …); with several, the first 2-channel one wins, otherwise the first. The meeting app picks "BlackHole 2ch" (or the installed variant) as its microphone. Building our own driver is out of scope.
- **Web.**
  - A **🎤** button in the bottom bar right after 🔊, 40 pt wide, blue while on, dimmed while the permission prompt is up. Hidden while typing, like 🔊.
  - Tap on: `getUserMedia({audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true}})` is called inside the tap (iOS needs the gesture). The track goes on the **existing audio transceiver**, which the page now creates as `sendrecv` instead of `recvonly`, through `sender.replaceTrack`: no renegotiation. Then `{"t":"mic","on":true}` on `control`.
  - Tap off: the track is stopped (the browser's microphone indicator goes off), `replaceTrack(null)`, and `{"t":"mic","on":false}`.
  - A denied permission: toast "Microphone access was denied. Allow it for this site in the browser settings"; the button stays off. A browser without `getUserMedia` (not a secure page): "This browser cannot use the microphone here".
  - Every new peer connection (`onReady`) puts the live track on the new transceiver and sends `mic on` again. The page going to the background (D15 closes the connection) stops the track; the user taps 🎤 again.
  - While the mic is on, `navigator.audioSession.type` is `play-and-record` (iOS keeps 🔊 playing while recording), `playback` otherwise.
  - The mic state is not stored; a reload starts with 🎤 off.
- **Mac.**
  - `RTCPeer.answer` sets the audio transceiver to `sendrecv` (it was `sendonly`). A page that still offers `recvonly` gets `sendonly` as before.
  - `TapAudioDevice` keeps ignoring playout until asked: `pullPlayout` calls the delegate's `getPlayoutData` for 10 ms frames (480 frames, mono, 48 kHz Int16), or returns silence unless WebRTC is playing.
  - `MicPlayout` (on `mic on`) lists the Core Audio devices with output streams, picks BlackHole as above, and opens a `BlackHoleSink`: a **HAL output AudioUnit bound to that device ID** (`kAudioOutputUnitProperty_CurrentDevice`), input format 48 kHz Int16 interleaved stereo; the unit converts to the device's rate and format. `PlayoutPump` pulls exact 480-frame chunks, splits them over the unit's buffer sizes, and copies the mono sample to both channels. Input on the unit stays disabled. **Nothing ever plays on the system default output or the speakers**; if no BlackHole device exists, nothing is opened.
  - The capture side (the D39 tap, `deliver`) is unchanged; the playout and the tap use separate devices and threads.
  - `mic off`, the peer closing or failing, or the session ending (closing the peer) stops and disposes the unit. Core Audio is first touched by `mic on`.
- **Protocol** (on `control`):
  ```jsonc
  // device → Mac
  {"t":"mic","on":true|false}                         // missing or non-bool on: bad_request
  // Mac → device
  {"t":"mic.state","on":true,"device":"BlackHole 2ch"}
  {"t":"mic.state","on":false}                        // after off
  {"t":"mic.state","on":false,"error":"no-device"}    // device: toast "Install BlackHole on the Mac to use the mic (see README)", 🎤 off
  {"t":"mic.state","on":false,"error":"failed"}       // the device could not be opened: toast, 🎤 off
  ```
- **Echo.** BlackHole loops the device's microphone into the meeting app only; the Mac's speakers never play it. With 🔊 on, the meeting's sound plays on the device and can reach its microphone; the browser's echo cancellation is on, and **earphones are recommended**.
- **Limits.**
  - Latency about 0.1–0.3 s: fine for calls, not for recording in time with music.
  - iOS Safari stops audio when the screen locks or the page goes to the background (the connection closes, D15); a native app would be needed for that.
  - Mono; the meeting app gets the same signal on both BlackHole channels.
  - The meeting app must be set to BlackHole by the user; nothing switches the Mac's default input.
- **Source changes:** `MicPlayout.swift` (new: `BlackHoleSelection`, `MicPlayout`, `PlayoutPump`, `BlackHoleSink`, `CoreAudioDevices`), `TapAudioDevice.swift` (`pullPlayout`, `outputThreadWillChange`), `RTCHost.swift` (sendrecv), `Protocol.swift` (`mic`, `mic.state`), `Session.swift` (`setMic`, stop with the peer), `MacBackend.swift`; `web/mic.js` (new), `web/rtc.js` (sendrecv transceiver, `setMicTrack`), `web/audio.js` (session type), `web/app.js`, `web/index.html`, `web/style.css`.

### D57 acceptance criteria
Setup: BlackHole installed on the Mac; a meeting test page (or any app with a microphone level meter, such as a web meeting's audio settings) open on the Mac with "BlackHole 2ch" as its microphone.
1. *iPhone (Safari or Home Screen):* the bottom bar shows 🎤 after 🔊; it is hidden while typing. Tap 🎤: iOS asks for the microphone (first time); after Allow the button turns blue and speaking into the iPhone moves the meeting app's microphone meter within about 0.3 s. Nothing is heard from the Mac's speakers.
2. Tap 🎤 again: the button turns off, the iPhone's microphone indicator goes away, and the meter stops.
3. With 🔊 on as well, the other side's voice plays on the iPhone and the meeting still hears the iPhone's microphone; with earphones there is no echo.
4. Denying the microphone permission shows the toast and leaves 🎤 off.
5. On a Mac without BlackHole, 🎤 shows "Install BlackHole on the Mac to use the mic (see README)" and turns off.
6. Locking the iPhone or leaving the page stops the microphone; coming back, 🎤 is off.
7. *PC browser (Chrome or Safari):* the same with a click; the browser asks for the microphone, its indicator shows while on and goes away when off.
8. Viewing, input, and 🔊 (D39) work as before with 🎤 off; the Mac never asks for its own microphone.
9. *Unit:* `MicPlayoutTests` (BlackHole selection from fake device lists: prefix, 2ch preferred, none → no-device; on/off with a fake sink; 480-frame pulls into a fake sink; silence without WebRTC; `mic` / `mic.state`), `RTCAudioAnswerTests` (a sendrecv audio offer is answered sendrecv), `tests/web/mic.test.mjs` (toggle states, denied toast, no-device toast, re-attach on a new connection, hidden while typing).

## 36. Upload files into a Mac folder (user decision D58, Issue #52; amends D42, D47)

### D58. ⬆︎ Upload here in the ⬇︎ Download sheet

> *Menu label:* the ⋯ item is **⬇︎⬆︎ Files** (was ⬇︎ Download), since the sheet both downloads and uploads (owner request).

- **Entry.** The ⬇︎ Download sheet (D47) has **⬆︎ Upload here** at the right of the Sort row (touch and mouse). It uploads into the folder being shown. It is disabled while a folder is loading, after a listing error ("No access", "Not found"), on `/` (the Computer quick place, the root), and while search results are shown. The tap opens `<input type="file" multiple>` with no `accept` filter (iOS offers Files, Photo Library, and Take Photo). On a desktop browser, files dropped onto the list upload into that folder too; the list is outlined while files are dragged over it. No path is pasted.
- **Sending.** Files go one after another, each over the D36 chunked transport on the authenticated `/ws` (256 KiB chunks, at most 512 KiB in the send buffer), read from the `File` one chunk at a time. A sticky toast shows "Uploading 2/3 · name · 45%". While uploading, the button reads **Cancel upload**; Cancel stops after the current chunk and sends `files.put.cancel`. When the batch ends the toast says "Uploaded N files to <folder name>" (or "Uploaded k of N files to … · <first problem>", "Upload cancelled — …", "Upload interrupted — …"), and if any file arrived the folder is listed again in the current sort (D55), so the new files appear. A file over 2 GB or empty is skipped on the device with its reason. The socket closing ends the batch as interrupted; it is not resumed.
- **Wire.** A new binary kind (a separate type keeps the D42 paste path unchanged): header `{"t":"files.put","id":"p1","size":n,"offset":0,"name":"photo.jpg","dest":"/abs/folder"}` + ≤ 256 KiB; later chunks omit `name` and `dest`. `size` is the declared total. The binary header limit is raised to 8 KiB for long folder paths. `{"t":"files.put.cancel","id":"p1"}` (text). Replies: `{"t":"result","id","ok":true,"path":"<final path>"}` or `{"t":"error","id","code":"not_found|not_a_directory|not_writable|too_large|disk_full|bad_request|internal","message"}`. No viewed window is needed.
- **Mac.**
  - `dest` must be absolute; it is resolved with `realpath` (symlinks followed) and must be an existing directory: otherwise `not_found` / `not_a_directory`.
  - The declared `size` over 2 GB is `too_large` before anything is created; the bytes written are capped too.
  - The chunks stream straight into a hidden `.mwr-upload-<UUID>.part` created in the destination (`O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0644). Writability is what this open says: `EACCES`/`EPERM`/`EROFS` → `not_writable`, `ENOSPC`/`EDQUOT` → `disk_full`, `ENOENT` → `not_found`.
  - When `size` bytes have arrived, the part is renamed with `renamex_np(RENAME_EXCL)` to the sanitized name (D42 rules: last path component, no control characters, no leading dots, ≤ 200 UTF-8 bytes, else `file`), or on a collision Finder-style "name 2.ext", "name 3.ext", …. An existing file is never overwritten.
  - An error, a gap or another id (`bad_request`), a cancel, a newer `files.put`, the socket closing, or the session ending deletes the part file. After a failure or a cancel, the rest of that upload's chunks are ignored.
  - Logs carry byte counts and codes, never names or paths.
- **📎 File (D42)** shares the streaming writer (into its `<UUID>` folder) and the 2 GB limit. 🖼 Image (25 MiB, sniffed, in memory) is unchanged.
- **Limits.** One upload at a time; no resume after a disconnect. The page needs to stay open (iOS closes the socket in the background, D15). A privacy-protected folder (TCC) the app has no access to is `not_writable`.
- **Source changes:** `Uploads.swift` (`FileUploadReceiver`, `PartFile`, `UploadDestination`, `UploadFailure`, `UploadStore.makeFileFolder`; the in-memory file path is gone), `Protocol.swift` (`filesPut`, `filesPutCancel`, `not_writable`, `disk_full`, 8 KiB header), `Session.swift`; `web/upload.js` (`filesPutMessages`, Blob chunks, `sendChunks`, `FolderUploader`, 2 GB), `web/files.js` (button, picker, drop, refresh), `web/app.js`, `web/style.css`.

### D58 acceptance criteria
1. *iPhone (Safari or Home Screen):* ⋯ → ⬇︎ Download → open a folder (e.g. Downloads) → ⬆︎ Upload here → pick three photos: the toast counts "Uploading 1/3 · … · n%" to 3/3, then "Uploaded 3 files to Downloads"; the list refreshes with the three files on top (Modified ↓). The bytes match the originals.
2. Uploading a file whose name already exists in the folder adds "name 2.ext" and leaves the original untouched; a third one gets "name 3.ext".
3. On Computer (`/`), while a folder loads, after "No access", and on search results, ⬆︎ Upload here is disabled.
4. *PC browser:* the button with a mouse picks several files the same way. Dragging files from the desktop over the list outlines it; dropping uploads them into the folder shown.
5. Cancel during a large upload stops it; the folder has no `.mwr-upload-*.part` file and no partial file. Closing the tab or locking the phone mid-upload leaves no part file either.
6. A read-only folder shows "… This folder is not writable"; a file over 2 GB is skipped with "Too large (max 2 GB)".
7. 📎 File accepts a file up to 2 GB (over: "File too large (max 2 GB)") and still pastes its `/var/folders/…/uploads/<UUID>/<name>` path; 🖼 Image is unchanged.
8. *Unit:* `FileUploadTests` (Finder collision names, the sanitizer, destination checks: missing, not a folder, symlink to a folder, file link; streaming into a hidden part and atomic rename without overwrite; part removed on a gap, cancel, newer upload, abort; the size cap up front and while writing with a small injected cap; read-only folder; errno mapping; `files.put`/`files.put.cancel` decoding), `SessionFilesPutTests` through the real server (save with collision, injected cap, missing folder, part removed on disconnect and on cancel), `UploadsTests` (📎 streamed into its `<UUID>` folder); `tests/web/files.test.mjs` (button states, picker, drop and highlight, refresh in the current sort) and `tests/web/upload.test.mjs` (2 GB limit, Blob chunks, the send-buffer cap, sequential files with progress, errors, cancel, interrupt).

## 37. View the front window from display mode (user decision D59, Issue #54; amends D56)

### D59. ⧉ in display mode switches to the window in front on the viewed display

- **Entry.** While a display is viewed, the bottom bar shows **⧉** ("View the front window") where 📱 and ☰ are for a window; it is not shown for a window and is hidden while typing like the others.
- **Wire.** Tap → `{"t":"view.front","displayId":n}` (WebSocket). The Mac answers `{"t":"view.front.result","displayId":n,"windowId":w,"app":"…","title":"…"}`, or without `windowId`/`app`/`title` when there is none. The Mac does not change the view itself.
- **Page.** A result for the viewed display opens the window through the Windows list's pick path (`openWindow`: stored target, `view.start {windowId}`, slots, ☰/📱 back, ⧉ hidden), so the raise, input, D38 follow and slots behave as for a picked window. A result without a window shows the toast "No window in front on this display". A result for another display is ignored.
- **Choice (Mac, `WindowCatalog.frontWindowId(onDisplay:…)`, pure over the front-to-back on-screen list).** A window is on the display when its frame centre is inside the display's frame (`CGDisplayBounds`). First the frontmost app's (`NSWorkspace.frontmostApplication`) frontmost pickable window, if it is on the display; otherwise the topmost layer-0 pickable window on the display; otherwise none. Pickable means in the Windows list (`WindowCatalog.shareableWindows`: on screen, layer 0, at least 50 × 50, not ours).
- **Source changes:** `WindowCatalog.swift`, `Protocol.swift`, `Session.swift`, `MacBackend.swift`; `web/displays.js`, `web/app.js`, `web/index.html`, `web/style.css`.

### D59 acceptance criteria
1. *iPhone:* view a display with a window of the front app on it → ⧉ → that window is viewed as if picked from the Windows list: its title, ☰ and 📱 shown, ⧉ gone, ‹ returns to the list, the slots highlight it, and it is raised on the first input.
2. With the front app's window on another display, ⧉ views the topmost window on the viewed display. On a display with no window (only the desktop), ⧉ shows "No window in front on this display" and the display stays viewed.
3. ⧉ is not shown for a window and is hidden while typing.
4. *PC browser:* the same with the mouse.
5. *Unit:* `FrontWindowTests` (front app's window on the display, front app elsewhere → topmost here, centre rule, none, layer and size filtering, our own window excluded, `view.front` decoding and `view.front.result` encoding), `SessionDisplayTests` (`view.front` through the real server leaves the display view as is); `tests/web/displays.test.mjs` (⧉ only for a display and hidden while typing, the message, the result to the pick path, the no-window toast).

## 38. Rename a file or folder in the Files sheet (user decision D61, Issue #60; amends D47, D58)

### D61. ✏️ Rename for one selected item

- **Entry.** In the ⬇︎⬆︎ Files sheet, with exactly one item checked (a file or a folder; folders are selected with their checkbox, D47), the bottom bar shows **✏️ Rename** next to Download. It works on listing and search results alike.
- **Editor.** The tap replaces the bar's row with a text field holding the current name, **Cancel** and **Rename**. The field is focused inside the tap (so iOS shows the keyboard) and the stem before the last "." is selected; for a folder, or a name without an extension (".zshrc", "README"), the whole name. Return (outside IME composition) renames, Esc cancels. Changing the extension is allowed without a prompt.
- **Device checks.** Empty, containing "/", "." or ".." → "Invalid name" under the field; nothing is sent. An unchanged name just closes the editor.
- **Wire.** `{"t":"files.rename","id":"r1","path":"/abs/old","name":"new"}` on the authenticated `/ws`. Reply `{"t":"files.rename.result","id","path","newPath"}` or `{"t":"error","id","code":"exists|not_writable|not_found|invalid_name|bad_request|failed","message"}`.
- **Page after the reply.** Success: toast "Renamed to <name>", the selection is cleared, and the folder is listed again in the current sort (D55) — or, on search results, the search runs again. Failure: the editor stays open with "That name is already used" (exists), "Can't rename here" (not_writable), "It no longer exists" (not_found), or "Invalid name" (invalid_name, bad_request).
- **Mac (`FileRename`).**
  - The source is an absolute path (standardized, not `/`) that `lstat` finds; a symlink itself is renamed, not its target.
  - The name is one path component: no "/", no NUL, not "." or "..", 1–255 UTF-8 bytes. Leading dots are kept (renaming to a dotfile is allowed); no D42 sanitizing.
  - The destination is the same folder + name, renamed with `renamex_np(RENAME_EXCL)`, so an existing item is never replaced (`exists`). A case-only change on a case-insensitive volume ("a.txt" → "A.txt") fails `EEXIST` there; when the destination is the same inode (same `st_dev`/`st_ino`) and the names differ only in case, a plain `rename` is done.
  - errno: `EACCES`/`EPERM`/`EROFS` → `not_writable`, `ENOENT` → `not_found`, `EEXIST`/`ENOTEMPTY` → `exists`, else `failed`. Logs carry the code, never names or paths.
- **Source changes:** `FileRename.swift`, `Protocol.swift` (`filesRename`, `filesRenameResult`, `exists`, `invalid_name`, `failed`), `Session.swift`; `web/files.js` (button, editor, `renameSelectionEnd`, `renameNameError`, `onRenamed`), `web/app.js`, `web/style.css`.

### D61 acceptance criteria
1. *iPhone (Safari or Home Screen):* ⋯ → ⬇︎⬆︎ Files → check one file → ✏️ Rename: the keyboard appears with the name's stem selected; type a new name → Return (or Rename): toast "Renamed to <name>", the bar closes, and the list shows the new name in the current sort.
2. Checking two items hides ✏️ Rename; one folder shows it and selects the whole name.
3. Renaming to the name of another item in the folder shows "That name is already used" and changes nothing. "a.txt" → "A.txt" works.
4. An empty name, "/", "." or ".." shows "Invalid name" without asking the Mac; an unchanged name just closes the editor; Cancel closes it.
5. In a read-only folder (e.g. `/System`) the editor shows "Can't rename here". An item deleted on the Mac meanwhile shows "It no longer exists".
6. From search results, the renamed item shows its new name after the search runs again.
7. *PC browser:* the same with the mouse and keyboard; Return renames and Esc cancels.
8. *Unit:* `FileRenameTests` (file, folder with contents, exists → no overwrite of a file or a folder, case-only rename, a hard link or another case variant is still exists, invalid names, dotfile allowed, not found, bad path, symlink itself renamed (also broken), read-only folder via chmod 0555, errno mapping, `files.rename` decoding and `files.rename.result` encoding); `tests/web/files.test.mjs` (button only with one selection, stem pre-selection, focus in the tap, Esc/Cancel, device validation, unchanged name, the message, success toast and refresh in the current sort, re-run search, error texts, not connected).

## 39. Create and edit text files in the Files sheet (user decision D62, Issue #62; amends D47, D58, D61)

### D62. ＋ New file and ✏️ Edit, a simple plain-text editor

This is a simple plain-text editor: one UTF-8 file at a time, no syntax colours, no search, no undo history beyond the browser's own.

- **＋ New file.** Next to ⬆︎ Upload here, enabled under the same conditions (a listed folder, not `/`, not search results, D58). The tap opens the D61 name editor in the bar in create mode: "untitled.txt" with "untitled" selected, **Cancel** / **Create**, the same device checks. `{"t":"files.create","id","dir","name"}` → `{"t":"files.create.result","id","path"}`. The Mac validates the name with the D61 rules (`FileRename.isValidName`) and creates an empty file with `O_CREAT|O_EXCL|O_NOFOLLOW` (mode 0644 less the umask), so an existing item — also a broken symlink — is `exists` ("That name is already used") and nothing is overwritten. On success the folder is listed again and the new file opens in the editor.
- **✏️ Edit.** With exactly one non-folder item checked, the bar shows **✏️ Edit** next to ✏️ Rename (Download stays). The tap sends `{"t":"files.read","id","path"}` → `{"t":"files.read.result","id","path","text","mtime","size","eol"}` (`mtime` in ms with its sub-millisecond part, `eol` `lf`|`crlf`). The Mac refuses a non-regular file (folder, FIFO, device) and a file with a NUL byte or invalid UTF-8 as `not_text`, and over 1 MiB as `too_large`. A symlink to a regular file is followed for reading and saving (saving replaces the target; the link stays).
- **Editor.** A full-sheet overlay over the Files panel: the file name with **•** while there are unsaved changes, **Close** and **Save**, and a monospace `<textarea>` (autocorrect, autocapitalize and spellcheck off; 16 px so iOS does not zoom). Its top and height follow `visualViewport`, so the iOS keyboard does not hide the line being typed. Close, Esc, or a tap on the backdrop with unsaved changes asks "Discard changes?". ⌘S / Ctrl+S saves (the browser's Save Page is suppressed).
- **Save.** `files.write` is a D36 **binary** message: header `{"t":"files.write","id","path","baseMtime","baseSize","eol","force"?}` (≤ 8 KiB) + the raw UTF-8 text (≤ 1 MiB). JSON escaping could make 1 MiB of text larger than the 1 MiB + 64 KiB WebSocket frame limit, which stays unchanged. Reply `{"t":"files.write.result","id","path","mtime","size"}`: the page takes these as the new base, clears •, and toasts "Saved". Closing after a save lists the folder (or the search) again.
- **Mac save (`FileEdit.write`).** Unless `force`, the file's current mtime and size must equal the base, else `conflict` → the page asks "Changed on the Mac. Overwrite?"; OK resends with `force:true`. A read-only file or folder is `not_writable`. The page's `\n` become `\r\n` when the file was CRLF (CRLF when most of its line endings are CRLF, else LF), and a UTF-8 BOM is kept if the file starts with one. Over 1 MiB after that → `too_large` (the page checks first, too). The bytes go to a hidden `.mwr-edit-<UUID>.tmp` in the same folder, which gets the original's permission bits (mode), extended attributes and ACL (`fcopyfile`, best effort), is `fsync`ed, and is renamed over the original; any failure deletes it. Not kept: the owner/group when another user owns the file (it becomes the app user's), hard links (the name points at the new file), and the creation date.
- **Errors.** `too_large` "Too large to edit (over 1 MB)", `not_text` "Can't edit this file (not text)", `not_writable` "Can't save here", `not_found` "It no longer exists", `exists` "That name is already used". A failed read closes the editor with the toast; a failed save keeps the text. A save in flight when the socket drops reports "Not saved — connection lost". Logs carry the operation, byte counts and codes, never names, paths or text.
- **Limits.** UTF-8 text up to 1 MiB; one file at a time; no merge on conflict (overwrite or keep editing); old-Mac CR-only line endings are kept as they are (not converted).
- **Source changes:** `FileEdit.swift`, `Protocol.swift` (`filesCreate`, `filesRead`, binary `filesWrite`, the results, `not_text`, `conflict`), `Session.swift`; `web/fileeditor.js`, `web/files.js` (New file, the shared name editor's create mode, Edit), `web/app.js`, `web/style.css`.

### D62 acceptance criteria
1. *iPhone (Safari or Home Screen):* ⋯ → ⬇︎⬆︎ Files → a folder → ＋ New file: the keyboard appears with "untitled" selected; type "notes" → Create: the list shows notes.txt and the editor opens on it. Type a few lines; • appears; Save → "Saved", • goes. With the keyboard up, the line being typed stays visible while typing at the end of a long file.
2. Check one text file → ✏️ Edit: the text loads. Close without changes closes at once; with changes it asks "Discard changes?" (Cancel keeps editing).
3. Check two items or a folder: no ✏️ Edit. A photo or a binary shows "Can't edit this file (not text)"; a file over 1 MB "Too large to edit (over 1 MB)".
4. Change the file on the Mac while it is open, then Save: "Changed on the Mac. Overwrite?"; Cancel keeps the Mac's version, OK saves this text.
5. A CRLF file (and one with a BOM) saved from the editor keeps CRLF (and the BOM); a script with mode 0755 stays 0755; no `.mwr-edit-*.tmp` is left.
6. ＋ New file with the name of an existing item shows "That name is already used" and changes nothing. On `/`, search results, or while loading, ＋ New file is disabled.
7. *PC browser:* the same with mouse and keyboard; ⌘S / Ctrl+S saves and Esc closes (with the same confirm).
8. *Unit:* `FileEditTests` (create: OK, exists also for a broken link, invalid names, read-only folder; read: OK, empty, too large with a small injected cap, NUL, invalid UTF-8, folder and FIFO, symlink, BOM, CRLF majority; write: atomic with no temp left, mode and xattr kept, conflict on size and mtime, force, CRLF/BOM round trip, cap counting CRLF, read-only file and folder, through a symlink; errno mapping; `files.create`/`files.read` decoding, results encoding with an exact mtime, binary `files.write` decoding and the frame limit), `SessionFileEditTests` (create, exists, read, a 1 MiB save and a conflict through the real server); `tests/web/files.test.mjs` (New file state and placement, the shared name editor in create mode, Edit only for one file, the • marker, the close confirm, Save sends the base and takes the reply as the next base, conflict → confirm → force, ⌘S/Ctrl+S, error texts, the 1 MiB device check, a lost connection, the visual viewport).

## 40. Terminal text view (user decision D67, Issue #68)

### D67. 📄 shows the viewed Terminal window's text instead of the video

- **Entry.** When the viewed window belongs to Terminal.app (bundle id `com.apple.Terminal`), the bottom bar shows **📄** ("Text view") next to ☰. Other apps and display mode do not show it; it is hidden while typing like the others. The Mac decides: `view.state` `streaming` carries `"termText":true` for such a window (`TerminalText.supportedBundleIds`, one place to add iTerm2 later). The state is per page session only; switching windows (list, slot, ⌘Tab follow, ⧉), leaving the viewer, or a `streaming` without `termText` turns it off. Turning it off shows the video with the zoom unchanged.
- **Wire (WebSocket).** `{"t":"term.start","windowId":n}` / `{"t":"term.stop"}`. The Mac answers `{"t":"term.text","windowId":n,"text":"…","rev":r}` (`rev` rises per sent text; the page drops a lower one) or `{"t":"term.error","windowId":n,"code":"not_terminal|no_text|ax_denied"}`. A Terminal window that closed ends the view through the existing `view.state` `window_gone`.
- **Mac (`TerminalText.swift`, `AXTerminalTextSource.swift`).** While started, `TerminalTextPoller` reads at once, then every 1 s, and 150 ms after the latest `key` or `text` input (a newer input moves it later). A read finds the AX window by WindowFocuser's frame-and-title match for the CG window, then the first `AXTextArea` (breadth first, at most 8 levels / 400 elements) whose parent is an `AXScrollArea` — in Terminal.app the selected tab's text view — and reads its `AXValue` string, which includes the scrollback. Attribute reads only, with the D43 1 s messaging timeout: no input is posted, and no selection or focus is changed. The text is capped to its last 2000 lines, then its last 512 KiB of UTF-8 (cut at a line start), and sent only when its FNV-1a hash changed; the full text is resent. An error stops polling until the next `term.start`. Reading is behind `TerminalTextSource` (and the tree search behind `TerminalTextTree`), so tests use fakes and an injected clock.
- **Page (`web/termview.js`).** A layer over the stage, a sibling of `#stage`, so the stage's touch and mouse handlers never see its events: taps do not click on the Mac, and iOS long-press selection, the copy menu, and scrolling work natively. A `<pre>` with `white-space: pre-wrap` and `overflow-wrap: anywhere` fits the device width; `user-select: text`. A toolbar has a font select (Menlo, SF Mono / ui-monospace, Courier, the system monospace), A− / A+ (10–28 px, step 1), **Copy all**, and **⇣** (to the bottom); font and size are remembered in `localStorage` (`mwr.termFont`, `mwr.termSize`). New text keeps the bottom when the view was within 40 px of it; otherwise the scroll position stays and **⇣ New output** appears. While text is selected in the layer, newer text waits until the selection is gone. `term.error` shows a message and **Back to video**.
- **Input.** The key panel, the text field, and the desktop key sink keep sending to the Mac window. On a desktop browser the mouse selects text in the layer; ⌘C / Ctrl+C with a selection in the layer copies it locally and is not forwarded; every other key is forwarded as before.
- **Limits.** Terminal.app only; the selected tab only; plain text without colours or attributes; about 1 s latency; full-screen TUIs (vim, htop) show their current screen text; at most the last 2000 lines / 512 KiB.

### D67 acceptance criteria
1. *iPhone (Safari or Home Screen):* view a Terminal window → 📄 appears; tap it → the text of the selected tab, wrapped to the screen width, scrolled to the bottom. Run `ls` with the key panel or the text field: the output appears within about a second while the view stays at the bottom. Scroll up: new output keeps the position and shows "⇣ New output"; tapping it (or ⇣) jumps to the bottom.
2. Long-press selects text and shows the iOS copy menu; copying and pasting into another app gives that text. Taps and scrolling on the text never click or scroll the Mac. Copy all copies the whole text.
3. A−/A+ and the font select change the text at once and are kept after a reload; the size stops at 10 and 28 px.
4. Tap 📄 again → the video with the same zoom. Switching to another window (slot, list, ⌘Tab) turns the text view off. A TextEdit window and a display show no 📄. Without Accessibility the layer says so with "Back to video". Closing the Terminal window returns to the list ("Window closed").
5. *PC browser:* the same with the mouse; drag-selecting text and ⌘C / Ctrl+C copies it on the PC (the Mac gets no ⌘C); with nothing selected, ⌘C and typing go to the Mac.
6. *Unit:* `TerminalTextTests` (bundle-id gate, cap by lines and bytes at a character boundary, change detection and `rev`, error codes, text-area search on a fake tree, schedule, poller start/stop/debounce/error with a manual clock, protocol), `SessionTerminalTextTests` (`termText` on `streaming`, `term.text`, resend after restart, `not_terminal`, `ax_denied`, window gone through the real server); `tests/web/termview.test.mjs` (📄 visibility, toggle, font prefs, clamp, auto-scroll, waiting while selected, Copy all, errors, the layer outside the stage, ⌘C kept local only with a selection, switching windows turns it off).

## 41. Paste an image as an image (user decision D68, Issue #70; amends D36, D45, D51, D53)

### D68. A pasted image goes to the viewed window as image data

- **Why (user request):** pasting a picture from the device should paste the picture, as ⌘V does on the Mac, not upload a file and paste its path (🖼 Image and 📎 File stay as they are).
- **Which content wins (`pickPasteKind`, `web/imagepaste.js`).** A paste whose clipboard has an image (`items` of kind `file`, type `image/*`) and no text is an image. Image plus text: when the trimmed text is one URL (`https?://…`, `data:…`, `blob:…`, one line), as a browser adds when an image is copied, the image wins; otherwise the text wins as before D68 (Office cells and rich text also carry a picture of the text).
- **Text field (D53).** A `paste` event on `#text` with an image: `preventDefault` and the image is sent; a text paste goes into the field as before. iPhone: long-press → Paste; desktop: ⌘V / Ctrl+V in the field.
- **Desktop key sink (D45).** ⌘V / Ctrl+V (no other modifier) is not prevented, so the browser fires `paste` with this device's clipboard (no permission prompt). An image is sent as an image; anything else (or no `paste` within 200 ms, or another key first) sends the same `key v` as before, and the clipboard text is never inserted into the key sink. ⌘V on the Mac then pastes the Mac clipboard, as today.
- **Types.** PNG, JPEG, GIF, and WebP are sent as they are (a GIF stays animated). HEIC, HEIF, and others are decoded by the browser (`createImageBitmap`, else `<img>`) and sent as PNG. The 🖼 Image limit applies (25 MiB, before and after converting): "Image too large (max 25 MiB)". Progress uses the upload toast; success toasts "Pasted image".
- **Wire.** Binary `/ws` messages with the D36 chunk framing and validation: header `{"t":"image.paste","id":"p1","size":n,"offset":o}` + ≤ 256 KiB. One reply: `{"t":"result","id":"p1","ok":true}` (no `path`) or `error` (`too_large`, `unsupported_type`, `window_not_found`, `permission_accessibility`, `bad_request`).
- **Mac.** Assembled in memory by its own `ImageUploadAssembler` (25 MiB, magic-byte sniffing as D12); nothing is written to disk. Then a `pasteImage` input in the ordered input pipeline (after keys sent before it): the D25 focus (80 ms after a raise), `NSPasteboard.general` `clearContents` and one item with the original bytes under their type (`public.png`, `public.jpeg`, `com.compuserve.gif`, `org.webmproject.webp`, `public.heic`, `public.heif`) plus `public.tiff` from `NSImage` (`ImagePasteboardContent`), then ⌘V. The write records its change count as our own (`MacPasteboard.writeOwnImage`), so D51 does not send it back (D51 sends text only anyway). In display mode (D56) the same without focus. Logs type and byte count only.

### D68 acceptance criteria
1. *iPhone (Safari or Home Screen):* copy a photo in Photos (HEIC), focus a text field in the viewed Mac window (e.g. a TextEdit rich-text document or a chat app), tap ⌨︎ and the text box, long-press → Paste: the photo appears in the Mac window as an image (converted to PNG), the toast says "Pasted image", and the text box stays empty. Copying text and pasting it into the text box still puts the text in the box.
2. Copy an image in Safari (long-press → Copy) and paste it in the text box: the image is pasted, not its URL.
3. *PC browser (Chrome or Safari):* copy an image (screenshot to clipboard, or Copy Image in a browser); with the video focused, ⌘V / Ctrl+V pastes the image into the Mac window. Copying text on the PC and pressing ⌘V on the video does exactly what it did before (⌘V on the Mac). Pasting an image in the text box works the same.
4. A GIF pasted into an app that shows GIFs stays animated; an image over 25 MiB shows "Image too large (max 25 MiB)" and nothing is pasted. No file is left in the uploads directory.
5. No D51 banner or "Copied from the Mac" toast follows an image paste. 🖼 Image and 📎 File still paste the path.
6. *Unit:* `image.paste` decoding; `ImagePasteboardContent` types for PNG/JPEG/GIF/WebP/HEIC; the paste in the pipeline after earlier keys; through the real server: pasted after assembly, `result` without a path, `too_large`, `unsupported_type`, `window_not_found`, nothing saved; own image write not echoed; web `pickPasteKind`, field image paste vs text paste, desktop ⌘V with an image, with text, and without a paste event, HEIC → PNG conversion call, the too-large toast, `image.paste` framing.

## 42. Allow selected nmesh devices (user decision D69, Issue #72; amends D2, D32)

### D69. Devices reaching the Mac through `nmesh serve` can be allowed one by one

- **Why (user request):** the owner also reaches the Mac over nmesh, a mesh VPN whose `nmesh serve` reverse proxy terminates HTTPS on the mesh, answers 403 to non-members itself, and forwards members to a local port. It drops client-sent `Nmesh-*`, `Forwarded`, and `X-Forwarded-*` headers and sets `Nmesh-Peer-Pubkey` (the device's Nostr pubkey, 64 lowercase hex: the identity), `Nmesh-Peer-Npub`, `Nmesh-Peer-Name` (roster name, percent-encoded UTF-8, `+` is a plus; display only), `Nmesh-Peer-Ip`, `Nmesh-Network`, and `X-Forwarded-*`.
- **Two listeners, both on `127.0.0.1` only.** The Tailscale port (Settings port, unchanged) and an **nmesh port** (Settings, default **8781**). `nmesh serve` forwards to `http://127.0.0.1:8781`. Each listener trusts only its own proxy's headers:
  - Tailscale port: exactly D32; every `Nmesh-*` header is ignored.
  - nmesh port: `Tailscale-User-Login` is ignored; allowed when `Nmesh-Peer-Pubkey` is exactly 64 lowercase hex digits and in the allowed nmesh devices list.
- **Threat this split closes:** `tailscale serve` strips and sets only `Tailscale-*` headers and passes others through, so on a shared port another tailnet user (or a tagged device) could send a forged `Nmesh-Peer-Pubkey` of an allowed device (pubkeys are public). The listener a request arrived on is passed into the one decision function (`AccessDecision.decide`, used by `SessionHub.admit` for HTTP and `/ws`), not inferred from headers.
- **Residual risk (as D32's threat note):** a local process on the Mac can connect to either port and forge either header. Out of scope for the same reason.
- **Waiting for approval.** A valid pubkey that is not allowed is remembered in memory (pubkey, decoded name, network id, last seen; at most 8, the least recently seen goes). HTTP gets 403 with "Not allowed" and "Waiting for approval on the Mac (device: <name>)"; `/ws` closes with 4001 and reason `pending:<name>` (≤ 123 bytes), and the page's Not allowed screen adds that line. A missing or malformed pubkey is rejected without a waiting entry.
- **Mac UI.** The menu shows "nmesh: N device(s) waiting" while any wait; it opens Settings. Settings → **nmesh devices**: the nmesh port, the waiting list (name, short npub, **Allow** / **Ignore**), and the allowed list (name, short npub, **Remove**). Ignore drops the entry; the device's next request adds it again. The allowed list (pubkey and the last name it sent) is kept in UserDefaults (`nmeshAllowedDevices`); no Keychain.
- **Logs.** Reasons only; a pubkey appears as its first 8 hex digits; names and logins are not logged.
- **Unchanged:** D32 on the Tailscale port, single client, everything after `hello`. Video still goes peer to peer over WebRTC (D20); whether ICE finds a path over the mesh is not covered by this decision.

### D69 acceptance criteria
1. *iPhone over nmesh:* run `nmesh serve` to `http://127.0.0.1:8781` on the Mac and open `https://<mac>.<domain>/` on an iPhone in the mesh: the page shows "Not allowed" (HTTP 403 text with "Waiting for approval on the Mac (device: <name>)"). The Mac menu shows "nmesh: 1 device waiting"; clicking it opens Settings with the device under waiting. **Allow** → reload on the iPhone: the window list opens. **Remove** → the next request is rejected again and the device waits again. **Ignore** removes it from the waiting list until its next request.
2. The allowed list survives a relaunch of the app.
3. *Tailscale unchanged:* the owner's iPhone over `tailscale serve` works as before; another tailnet user still gets "Not allowed", also when sending a forged `Nmesh-Peer-Pubkey` of an allowed device.
4. `lsof -iTCP -sTCP:LISTEN` shows both ports on `127.0.0.1` only.
5. *Unit:* `NmeshAccessTests` (decision matrix per listener: Tailscale ok, nmesh allowed, nmesh pending, invalid hex, both missing; name percent-decoding; npub; waiting texts and close reason; pending cap; allow/remove persistence with a UserDefaults suite; both listeners bind 127.0.0.1), `NmeshServerTests` (through the real server: HTTP and `/ws` on the nmesh listener, pending then allowed; a forged `Nmesh-Peer-Pubkey` on the Tailscale listener rejected); `tests/web/access.test.mjs` (waiting line from the close reason).
