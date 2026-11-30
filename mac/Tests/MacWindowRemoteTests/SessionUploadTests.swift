import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWSTesting
import HummingbirdWebSocket
import WSClient
import Testing
@testable import MacWindowRemote

private final class NoCapture: CaptureHandle { func stop() {} }

/// Views window 7 and records pastes instead of touching the pasteboard.
private final class PasteRecordingBackend: SessionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var order: [String] = []
    private var images: [(Data, ImageType)] = []
    var pasted: [String] { lock.withLock { texts } }
    /// Every discrete input in the order it was performed (log names).
    var performed: [String] { lock.withLock { order } }
    var pastedImages: [(Data, ImageType)] { lock.withLock { images } }

    func permissions() -> PermissionsStatus { PermissionsStatus(screenRecording: true, accessibility: true) }
    func listWindows() async throws -> [WindowItem] { [] }
    func startCapture(windowId: UInt32, events: @escaping @Sendable (CaptureEvent) -> Void) async -> CaptureStart {
        .started(NoCapture(), WindowItem(id: windowId, pid: 1, app: "Editor", title: "Notes", w: 800, h: 600))
    }
    func perform(_ action: InputAction) async -> ErrorCode? {
        if case .paste(let text) = action.kind { lock.withLock { texts.append(text) } }
        if case .pasteImage(let data, let type) = action.kind { lock.withLock { images.append((data, type)) } }
        if case .move = action.kind { return nil }
        lock.withLock { order.append(action.kind.logName) }
        return nil
    }
    func focus(windowId: UInt32) async {}
    func releaseButton() async {}
    func thumbnails(windowIds: [UInt32]) async -> [(windowId: UInt32, jpeg: Data?)] { [] }
    func viewingChanged(_ window: WindowItem?) {}
    func fitWindow(windowId: UInt32, aspect: Double) async -> WindowFitOutcome { .failed(.windowNotFound) }
    func restoreWindow(windowId: UInt32) async -> WindowFitOutcome { .failed(.windowNotFound) }
    func windowAfterSwitch(from windowId: UInt32) async -> WindowItem? { nil }
    func makePeer() -> RTCPeer? { nil }
    func setAudio(_ target: AudioTarget?, events: @escaping @Sendable (AudioEvent) -> Void) -> Bool { true }
    func listApps() async -> [AppItem] { [] }
    func appIcon(id: String) async -> Data? { nil }
    func openApp(id: String) async -> AppOpenOutcome { .failed(.appNotFound) }
    func listMenu(windowId: UInt32) async -> MenuListOutcome { .failed(.menuUnavailable) }
}

/// D36 through the real server and session: chunks are assembled, saved in the uploads
/// directory, and the path is pasted into the viewed window before `result`.
@Suite(.serialized) struct SessionUploadTests {
    static let owner = "owner@example.com"

    static func frame(_ header: String, _ payload: Data) -> ByteBuffer {
        let h = Data(header.utf8)
        let n = UInt32(h.count)
        return ByteBuffer(bytes: [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] + h + payload)
    }

    @Test func imageIsSavedAndItsPathPasted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mwr-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UploadStore(directory: root.appendingPathComponent("uploads"))
        let backend = PasteRecordingBackend()
        let hub = SessionHub(owner: OwnerLogin(override: { "" }, query: { Self.owner }), backend: backend, uploads: store)
        let app = Server.makeApplication(port: 0, webRoot: nil, hub: hub)
        let image = UploadsTests.jpeg + Data(repeating: 9, count: 300_000)
        try await app.test(.live) { client in
            var fields = HTTPFields()
            fields[HTTPField.Name(TailscaleIdentity.loginHeader)!] = Self.owner
            try await client.ws("/ws", configuration: WebSocketClientConfiguration(additionalHeaders: fields)) { inbound, outbound, _ in
                var it = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                func nextText() async throws -> String? {
                    guard case .text(let t)? = try await it.next() else { return nil }
                    return t
                }
                _ = try await nextText() // hello
                try await outbound.write(.text(#"{"t":"view.start","windowId":7}"#))
                _ = try await nextText() // starting
                _ = try await nextText() // streaming
                let chunk = BinaryClientMessage.maxChunkBytes
                for offset in stride(from: 0, to: image.count, by: chunk) {
                    let part = image[offset..<min(offset + chunk, image.count)]
                    try await outbound.write(.binary(Self.frame(
                        #"{"t":"image.chunk","id":"i1","size":\#(image.count),"offset":\#(offset)}"#, Data(part))))
                }
                guard let reply = try await nextText() else { Issue.record("no reply"); return }
                #expect(reply.contains(#""t":"result""#) && reply.contains(#""id":"i1""#))
                let saved = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
                #expect(saved.count == 1)
                #expect(saved.first?.pathExtension == "jpg")
                if let url = saved.first {
                    #expect(try Data(contentsOf: url) == image)
                    // The pasted path is the saved file under the store directory ($TMPDIR is
                    // reached through /var → /private/var, so compare after resolving).
                    #expect(backend.pasted.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                            == [url.resolvingSymlinksInPath().path])
                }

                try await outbound.write(.binary(Self.frame(#"{"t":"clipboard.paste","id":"c1"}"#, Data("行1\n行2".utf8))))
                guard let r2 = try await nextText() else { Issue.record("no reply"); return }
                #expect(r2.contains(#""t":"result""#) && r2.contains(#""id":"c1""#))
                #expect(backend.pasted.last == "行1\n行2")

                // Any file (D42): saved as <UUID>/<name> and its path pasted.
                let pdf = Data("%PDF-1.7\n".utf8)
                try await outbound.write(.binary(Self.frame(
                    #"{"t":"file.chunk","id":"f1","size":\#(pdf.count),"offset":0,"name":"My Report.pdf"}"#, pdf)))
                guard let r3 = try await nextText() else { Issue.record("no reply"); return }
                #expect(r3.contains(#""t":"result""#) && r3.contains(#""id":"f1""#))
                let pasted = URL(fileURLWithPath: backend.pasted.last ?? "")
                #expect(pasted.lastPathComponent == "My Report.pdf")
                #expect(UUID(uuidString: pasted.deletingLastPathComponent().lastPathComponent) != nil)
                #expect(try Data(contentsOf: pasted) == pdf)
                try await outbound.close(.normalClosure, reason: nil)
            }
        }
    }
}

/// A pasteboard in memory that records our own writes the way `SystemPasteboard` does.
private final class FakeMacPasteboard: MacPasteboard, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 10
    private var own: Int?
    private var current: String? = "before connect"
    var changeCount: Int { lock.withLock { count } }
    var ownWriteChangeCount: Int? { lock.withLock { own } }
    var types: [String] { ["public.utf8-plain-text"] }
    func string() -> String? { lock.withLock { current } }
    var text: String? { string() }

    func writeOwnText(_ text: String) {
        lock.withLock { count += 1; current = text; own = count }
    }

    func writeOwnImage(_ data: Data, type: ImageType) {
        lock.withLock { count += 1; current = nil; own = count }
    }

    /// Another app copying on the Mac.
    func copy(_ text: String) {
        lock.withLock { count += 1; current = text }
    }
}

/// D52 Copy to Mac through the real server and session: the text lands on the Mac clipboard,
/// nothing is pasted, and D51 does not send it back to the device.
@Suite(.serialized) struct SessionCopyToMacTests {
    static let owner = "owner@example.com"

    @Test func clipboardSetWritesThePasteboardOnlyAndIsNotEchoed() async throws {
        let backend = PasteRecordingBackend()
        let pasteboard = FakeMacPasteboard()
        let hub = SessionHub(owner: OwnerLogin(override: { "" }, query: { Self.owner }), backend: backend, pasteboard: pasteboard)
        let app = Server.makeApplication(port: 0, webRoot: nil, hub: hub)
        try await app.test(.live) { client in
            var fields = HTTPFields()
            fields[HTTPField.Name(TailscaleIdentity.loginHeader)!] = Self.owner
            try await client.ws("/ws", configuration: WebSocketClientConfiguration(additionalHeaders: fields)) { inbound, outbound, _ in
                var it = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                func nextText() async throws -> String? {
                    guard case .text(let t)? = try await it.next() else { return nil }
                    return t
                }
                _ = try await nextText() // hello
                try await outbound.write(.binary(SessionUploadTests.frame(#"{"t":"clipboard.set","id":"s1"}"#, Data("行1\n行2".utf8))))
                guard let reply = try await nextText() else { Issue.record("no reply"); return }
                #expect(reply.contains(#""t":"result""#) && reply.contains(#""id":"s1""#))
                #expect(pasteboard.text == "行1\n行2")
                #expect(backend.pasted.isEmpty, "no ⌘V, no input event")
                // A later copy on the Mac is the first clipboard.mac: our own write was skipped.
                pasteboard.copy("copied on the Mac")
                guard let next = try await nextText() else { Issue.record("no clipboard.mac"); return }
                #expect(next.contains(#""t":"clipboard.mac""#) && next.contains(#""seq":1"#))
                #expect(next.contains("copied on the Mac"))
                try await outbound.close(.normalClosure, reason: nil)
            }
        }
    }
}

/// D68 through the real server and session: `image.paste` chunks are assembled in memory and
/// pasted as image data through the input pipeline; nothing is saved in the uploads directory.
@Suite(.serialized) struct SessionImagePasteTests {
    static let owner = "owner@example.com"

    @Test func pastedImageGoesThroughThePipelineAfterEarlierKeysAndSavesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mwr-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UploadStore(directory: root.appendingPathComponent("uploads"))
        let backend = PasteRecordingBackend()
        let hub = SessionHub(owner: OwnerLogin(override: { "" }, query: { Self.owner }), backend: backend, uploads: store)
        let app = Server.makeApplication(port: 0, webRoot: nil, hub: hub)
        let image = UploadsTests.png + Data(repeating: 7, count: 300_000)
        try await app.test(.live) { client in
            var fields = HTTPFields()
            fields[HTTPField.Name(TailscaleIdentity.loginHeader)!] = Self.owner
            try await client.ws("/ws", configuration: WebSocketClientConfiguration(additionalHeaders: fields)) { inbound, outbound, _ in
                var it = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                func nextText() async throws -> String? {
                    guard case .text(let t)? = try await it.next() else { return nil }
                    return t
                }
                _ = try await nextText() // hello
                try await outbound.write(.text(#"{"t":"view.start","windowId":7}"#))
                _ = try await nextText() // starting
                _ = try await nextText() // streaming
                let chunk = BinaryClientMessage.maxChunkBytes
                for offset in stride(from: 0, to: image.count, by: chunk) {
                    let part = image[offset..<min(offset + chunk, image.count)]
                    try await outbound.write(.binary(SessionUploadTests.frame(
                        #"{"t":"image.paste","id":"p1","size":\#(image.count),"offset":\#(offset)}"#, Data(part))))
                }
                guard let reply = try await nextText() else { Issue.record("no reply"); return }
                #expect(reply.contains(#""t":"result""#) && reply.contains(#""id":"p1""#))
                #expect(!reply.contains(#""path""#))
                #expect(backend.performed == ["paste.image"])
                #expect(backend.pastedImages.count == 1)
                #expect(backend.pastedImages.first?.0 == image)
                #expect(backend.pastedImages.first?.1 == .png)
                #expect(backend.pasted.isEmpty, "no path is pasted")
                let saved = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
                #expect(saved.isEmpty, "nothing is saved")

                // Over 25 MiB: too_large at the first chunk, and nothing is pasted.
                try await outbound.write(.binary(SessionUploadTests.frame(
                    #"{"t":"image.paste","id":"p2","size":\#(ImageUploadAssembler.maxImageBytes + 1),"offset":0}"#, UploadsTests.png)))
                guard let r2 = try await nextText() else { Issue.record("no reply"); return }
                #expect(r2.contains(#""t":"error""#) && r2.contains(#""id":"p2""#) && r2.contains("too_large"))
                // Not an image: unsupported_type.
                try await outbound.write(.binary(SessionUploadTests.frame(
                    #"{"t":"image.paste","id":"p3","size":4,"offset":0}"#, Data("%PDF".utf8))))
                guard let r3 = try await nextText() else { Issue.record("no reply"); return }
                #expect(r3.contains(#""id":"p3""#) && r3.contains("unsupported_type"))
                #expect(backend.pastedImages.count == 1)
                try await outbound.close(.normalClosure, reason: nil)
            }
        }
    }

    @Test func imagePasteWithoutAViewedWindowIsWindowNotFound() async throws {
        let backend = PasteRecordingBackend()
        let hub = SessionHub(owner: OwnerLogin(override: { "" }, query: { Self.owner }), backend: backend)
        let app = Server.makeApplication(port: 0, webRoot: nil, hub: hub)
        try await app.test(.live) { client in
            var fields = HTTPFields()
            fields[HTTPField.Name(TailscaleIdentity.loginHeader)!] = Self.owner
            try await client.ws("/ws", configuration: WebSocketClientConfiguration(additionalHeaders: fields)) { inbound, outbound, _ in
                var it = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                func nextText() async throws -> String? {
                    guard case .text(let t)? = try await it.next() else { return nil }
                    return t
                }
                _ = try await nextText() // hello
                try await outbound.write(.binary(SessionUploadTests.frame(
                    #"{"t":"image.paste","id":"p1","size":12,"offset":0}"#, UploadsTests.png)))
                guard let reply = try await nextText() else { Issue.record("no reply"); return }
                #expect(reply.contains(#""id":"p1""#) && reply.contains("window_not_found"))
                #expect(backend.pastedImages.isEmpty)
                try await outbound.close(.normalClosure, reason: nil)
            }
        }
    }
}
