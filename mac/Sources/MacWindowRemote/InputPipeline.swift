import Foundation

/// One input as posted by the backend (D26). `cursor` is the Mac-owned cursor (D24) at the
/// time the input was submitted, so a click lands where the user saw the overlay arrow.
struct InputAction: Sendable {
    enum Kind: Sendable {
        /// Pointer to `cursor`; a drag while the button is held (D26).
        case move
        /// Scroll at `cursor`, in window-normalized units (D26).
        case scroll(du: Double, dv: Double)
        case click
        case rightClick
        case dragStart
        case dragEnd
        /// A desktop mouse button down or up at `cursor`, with its click count (D45).
        case mouseButton(MouseButton, down: Bool, clicks: Int)
        case text(String)
        case key(String, mods: [KeyModifier])
        /// Put the text on the Mac clipboard, then ⌘V into the window (D36).
        case paste(String)
        /// Put the image on the Mac clipboard as image data, then ⌘V into the window (D68).
        case pasteImage(Data, ImageType)
        /// Press the app's menu item at `path` if the titles along it still match (D43).
        case menuPress(path: [Int], titles: [String])
    }
    /// The viewed window or display (D56).
    let target: ViewTarget
    let cursor: CursorState
    let kind: Kind
    /// When the message arrived, to log queueing plus posting latency.
    var received = ContinuousClock.now
    /// Receives the outcome instead of the pipeline's `onError` (a paste's reply, D36).
    var reply: (@Sendable (ErrorCode?) async -> Void)?
}

/// Discrete inputs that `InputPipeline.submit` accepts.
enum DiscreteInput: Sendable {
    case click, rightClick, dragStart, dragEnd
    case mouseButton(MouseButton, down: Bool, clicks: Int)
    case text(String)
    case key(String, mods: [KeyModifier])
    case paste(String)
    case pasteImage(Data, ImageType)
    case menuPress(path: [Int], titles: [String])
}

/// The input actor (D24, D25). It owns the cursor for the viewed window, coalesces moves and
/// scrolls (latest wins, deltas summed), and runs discrete inputs in order. Motion is posted
/// independently of discrete inputs, so the cursor never queues behind a slow input such as
/// typing; motion that arrived before a discrete input is posted before it.
actor InputPipeline {
    /// At most 30 cursor confirmations per second (D24).
    static let cursorReportInterval: Duration = .milliseconds(33)

    private let backend: any SessionBackend
    private let onError: @Sendable (ErrorCode) async -> Void
    private let onCursor: @Sendable (CursorState, Int) async -> Void

    private var target: ViewTarget?
    private var cursor = CursorState()
    private var appliedSeq = 0

    // Motion accumulators.
    private var motionDirty = false
    private var pendingScroll: (du: Double, dv: Double)?
    private var motionTask: Task<Void, Never>?
    /// The one motion post in progress; motion posts never overlap, so they land in order.
    private var motionPost: Task<Void, Never>?

    // Discrete inputs, in order.
    private var discrete: [InputAction] = []
    private var discreteTask: Task<Void, Never>?

    // Cursor confirmation throttle.
    private var lastCursorReport: ContinuousClock.Instant?
    private var cursorReportScheduled = false

    private var closed = false

    init(backend: any SessionBackend,
         onError: @escaping @Sendable (ErrorCode) async -> Void,
         onCursor: @escaping @Sendable (CursorState, Int) async -> Void) {
        self.backend = backend
        self.onError = onError
        self.onCursor = onCursor
    }

    /// How often display mode reads the Mac pointer, so the overlay follows a mouse moved at
    /// the Mac (D56).
    static let pointerPollInterval: Duration = .milliseconds(250)
    private var pointerTask: Task<Void, Never>?

    /// Viewing started (a window or display) or stopped (nil). Releases a held button (D26). A
    /// new window puts the cursor at its center and brings it to the front once (D25). A display
    /// is never raised or activated; the cursor starts where the Mac pointer is (D56).
    func setTarget(_ newTarget: ViewTarget?) async {
        if newTarget != target {
            pointerTask?.cancel()
            pointerTask = nil
            for action in discrete { if let reply = action.reply { Task { await reply(.windowNotFound) } } }
            discrete.removeAll()
            pendingScroll = nil
            motionDirty = false
            await backend.releaseButton()
            cursor = CursorState()
        }
        let changed = newTarget != target
        target = newTarget
        guard let newTarget, !closed else { return }
        switch newTarget {
        case .window(let windowId):
            await backend.focus(windowId: windowId)
        case .display(let displayId):
            if changed, let c = await backend.displayCursor(displayId: displayId), target == newTarget { cursor = c }
            if pointerTask == nil { startPointerPoll(displayId) }
        }
        await onCursor(cursor, appliedSeq)
    }

    /// D56: while idle, a pointer moved at the Mac (or onto another display, clamped to this
    /// one's edge) moves the overlay. Pending or in-flight input wins over the reading.
    private func startPointerPoll(_ displayId: UInt32) {
        pointerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pointerPollInterval)
                guard !Task.isCancelled, let self else { return }
                await self.adoptMacPointer(displayId)
            }
        }
    }

    private func adoptMacPointer(_ displayId: UInt32) async {
        guard isIdle(on: displayId), let c = await backend.displayCursor(displayId: displayId),
              isIdle(on: displayId), abs(c.u - cursor.u) > 0.002 || abs(c.v - cursor.v) > 0.002 else { return }
        cursor = c
        await onCursor(cursor, appliedSeq)
    }

    private func isIdle(on displayId: UInt32) -> Bool {
        target == .display(displayId) && !closed && !motionDirty && pendingScroll == nil && motionPost == nil
            && motionTask == nil && discrete.isEmpty && discreteTask == nil
    }

    func submitMove(seq: Int, dx: Double, dy: Double) {
        guard target != nil, !closed else { return }
        cursor.apply(dx: dx, dy: dy)
        appliedSeq = max(appliedSeq, seq)
        motionDirty = true
        scheduleMotion()
    }

    /// Desktop mouse position (D45): the cursor jumps to (u, v). A point that arrives after a
    /// newer move, point, or button (the motion channel is unordered) is dropped.
    func submitPoint(seq: Int, u: Double, v: Double) {
        guard target != nil, !closed, seq > appliedSeq else { return }
        cursor = CursorState(u: u, v: v)
        appliedSeq = seq
        motionDirty = true
        scheduleMotion()
    }

    /// Desktop mouse button (D45): the button goes down or up where the mouse is.
    func submitMouse(_ button: MouseButton, down: Bool, clicks: Int, seq: Int, u: Double, v: Double) {
        guard target != nil, !closed else { return }
        if seq > appliedSeq {
            cursor = CursorState(u: u, v: v)
            appliedSeq = seq
        }
        submit(.mouseButton(button, down: down, clicks: clicks))
    }

    func submitScroll(du: Double, dv: Double) {
        guard target != nil, !closed else { return }
        let s = pendingScroll ?? (0, 0)
        pendingScroll = (s.du + du, s.dv + dv)
        scheduleMotion()
    }

    /// `reply`, if given, receives the outcome of this input instead of `onError`.
    func submit(_ input: DiscreteInput, reply: (@Sendable (ErrorCode?) async -> Void)? = nil) {
        guard let target, !closed else {
            log.info("input dropped kind=\(input.logName, privacy: .public) reason=not_viewing")
            if let reply { Task { await reply(.windowNotFound) } }
            return
        }
        let kind: InputAction.Kind
        switch input {
        case .click: kind = .click
        case .rightClick: kind = .rightClick
        case .dragStart: kind = .dragStart
        case .dragEnd: kind = .dragEnd
        case .mouseButton(let button, let down, let clicks): kind = .mouseButton(button, down: down, clicks: clicks)
        case .text(let text): kind = .text(text)
        case .key(let name, let mods): kind = .key(name, mods: mods)
        case .paste(let text): kind = .paste(text)
        case .pasteImage(let data, let type): kind = .pasteImage(data, type)
        case .menuPress(let path, let titles): kind = .menuPress(path: path, titles: titles)
        }
        discrete.append(InputAction(target: target, cursor: cursor, kind: kind, reply: reply))
        guard discreteTask == nil else { return }
        discreteTask = Task { await self.runDiscrete() }
    }

    /// Disconnect: release a held button and drop pending input (D26).
    func shutdown() async {
        closed = true
        await setTarget(nil)
    }

    // MARK: Draining

    private func scheduleMotion() {
        guard motionTask == nil else { return }
        motionTask = Task { await self.runMotion() }
    }

    private func runMotion() async {
        while motionDirty || pendingScroll != nil {
            guard await drainMotionOnce() else { break }
        }
        motionTask = nil
    }

    /// Posts the accumulated move and scroll once. Returns false when there is no target.
    private func drainMotionOnce() async -> Bool {
        // Wait until no post is in progress, so posts never overlap. A post that has finished
        // is cleared here too: its own caller may not have resumed yet, and awaiting a
        // finished task again returns at once, which would spin on the actor forever.
        while let post = motionPost {
            await post.value
            if motionPost == post { motionPost = nil }
        }
        guard let target, !closed else { return false }
        guard motionDirty || pendingScroll != nil else { return true }
        let moved = motionDirty
        let scroll = pendingScroll
        motionDirty = false
        pendingScroll = nil
        let at = cursor
        let backend = backend
        let onError = onError
        let post = Task {
            if moved {
                _ = await backend.perform(InputAction(target: target, cursor: at, kind: .move))
            }
            if let scroll, let code = await backend.perform(
                InputAction(target: target, cursor: at, kind: .scroll(du: scroll.du, dv: scroll.dv))) {
                await onError(code)
            }
        }
        motionPost = post
        await post.value
        // Only the post this call started is cleared. A waiter that resumes first must not
        // see a finished post as still in progress; `await` on a finished task returns
        // without suspending, so that would spin on the actor and starve every other input.
        if motionPost == post { motionPost = nil }
        if moved { reportCursorSoon() }
        return true
    }

    private func runDiscrete() async {
        while !discrete.isEmpty, !closed {
            let action = discrete.removeFirst()
            // Motion that arrived earlier is posted first. It is drained here rather than
            // awaited, so continuous finger movement cannot hold a click back.
            if motionDirty || pendingScroll != nil { _ = await drainMotionOnce() }
            let code = await backend.perform(action)
            if let reply = action.reply {
                await reply(code)
            } else if let code {
                await onError(code)
            }
            // A click posted at an older cursor leaves the pointer there; move it back to the
            // cursor the phone shows.
            if action.cursor != cursor, target != nil {
                motionDirty = true
                scheduleMotion()
            }
        }
        discreteTask = nil
    }

    private func reportCursorSoon() {
        guard !cursorReportScheduled else { return }
        let now = ContinuousClock.now
        if let last = lastCursorReport, now - last < Self.cursorReportInterval {
            cursorReportScheduled = true
            let delay = Self.cursorReportInterval - (now - last)
            Task {
                try? await Task.sleep(for: delay)
                await self.sendCursorReport()
            }
            return
        }
        lastCursorReport = now
        let (c, seq) = (cursor, appliedSeq)
        Task { await onCursor(c, seq) }
    }

    private func sendCursorReport() async {
        cursorReportScheduled = false
        guard !closed else { return }
        lastCursorReport = ContinuousClock.now
        await onCursor(cursor, appliedSeq)
    }
}

extension DiscreteInput {
    /// Log label; never includes typed text.
    var logName: String {
        switch self {
        case .click: return "click"
        case .rightClick: return "rightClick"
        case .dragStart: return "drag.start"
        case .dragEnd: return "drag.end"
        case .mouseButton(let button, let down, _): return "mouse.\(button.rawValue).\(down ? "down" : "up")"
        case .text: return "text"
        case .key: return "key"
        case .paste: return "paste"
        case .pasteImage: return "paste.image"
        case .menuPress: return "menu.press"
        }
    }
}

extension InputAction.Kind {
    /// ⌘Tab / ⌘⇧Tab (app switcher) or ⌘F1 / ⌘` with or without ⇧ (next window of the
    /// front app): the view follows the window that comes forward (D37, D38).
    static func isWindowSwitch(_ name: String, _ mods: [KeyModifier]) -> Bool {
        ["Tab", "F1", "`"].contains(name) && mods.contains(.cmd)
    }

    /// Log label; never includes typed text.
    var logName: String {
        switch self {
        case .move: return "move"
        case .scroll: return "scroll"
        case .click: return "click"
        case .rightClick: return "rightClick"
        case .dragStart: return "drag.start"
        case .dragEnd: return "drag.end"
        case .mouseButton(let button, let down, _): return "mouse.\(button.rawValue).\(down ? "down" : "up")"
        case .text: return "text"
        case .key: return "key"
        case .paste: return "paste"
        case .pasteImage: return "paste.image"
        case .menuPress: return "menu.press"
        }
    }
}
