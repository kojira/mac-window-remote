import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWSTesting
import HummingbirdWebSocket
import WSClient
import Testing
@testable import MacWindowRemote

private final class NmeshFakeBackend: SessionBackend {
    func permissions() -> PermissionsStatus { PermissionsStatus(screenRecording: true, accessibility: true) }
    func listWindows() async throws -> [WindowItem] { [] }
    func startCapture(windowId: UInt32, events: @escaping @Sendable (CaptureEvent) -> Void) async -> CaptureStart { .windowGone }
    func perform(_ action: InputAction) async -> ErrorCode? { nil }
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

/// A UserDefaults suite of its own, removed afterwards.
private final class TestDefaults: @unchecked Sendable {
    let name = "mwr-nmesh-test-\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

private final class ChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class TestNow: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_000_000)
    lazy var now: @Sendable () -> Date = { [unowned self] in self.date }
}

enum NmeshFixture {
    /// NIP-19's example key.
    static let pubkey = "3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d"
    static let npub = "npub180cvv07tjdrrgpa0j7j7tmnyl2yr6yr7l8j4s3evf6u64th6gkwsyjh6w6"
    static let other = String(repeating: "ab", count: 32)
    static let owner = "owner@example.com"

    static func headers(_ pubkey: String?, name: String? = "Test%20Phone", login: String? = nil) -> AccessHeaders {
        AccessHeaders(tailscaleLogin: login, nmeshPubkey: pubkey, nmeshName: name, nmeshNetwork: "00ff")
    }
}

/// D69: the access rule per listener, nmesh device lists, and the real server.
@Suite struct NmeshAccessTests {
    typealias F = NmeshFixture

    @Test func decisionMatrix() {
        let allowed: (String) -> Bool = { $0 == F.pubkey }
        func decide(_ listener: AccessListener, _ headers: AccessHeaders) -> AccessDecision {
            AccessDecision.decide(listener: listener, headers: headers, owner: F.owner, nmeshAllowed: allowed)
        }
        // Tailscale listener: unchanged D32, nmesh headers ignored.
        #expect(decide(.tailscale, F.headers(nil, login: F.owner)) == .allowed)
        #expect(decide(.tailscale, F.headers(F.pubkey)) == .tailscale(.missingHeader))
        #expect(decide(.tailscale, F.headers(F.pubkey, login: "someone@example.com")) == .tailscale(.otherUser))
        // nmesh listener: Tailscale login ignored.
        #expect(decide(.nmesh, F.headers(F.pubkey)) == .allowed)
        #expect(decide(.nmesh, F.headers(nil, login: F.owner)) == .nmeshNoPeer)
        #expect(decide(.nmesh, F.headers(F.other)) == .nmeshPending(NmeshPeer(pubkey: F.other, name: "Test Phone", network: "00ff")))
        // Invalid hex: uppercase, short, long, non-hex, spaces.
        for bad in [F.pubkey.uppercased(), String(F.pubkey.dropLast()), F.pubkey + "0",
                    String(F.pubkey.dropLast()) + "g", " " + F.pubkey, "npub1xyz"] {
            #expect(decide(.nmesh, F.headers(bad)) == .nmeshNoPeer)
        }
        // Both missing.
        #expect(decide(.tailscale, AccessHeaders()) == .tailscale(.missingHeader))
        #expect(decide(.nmesh, AccessHeaders()) == .nmeshNoPeer)
    }

    @Test func nameDecoding() {
        #expect(NmeshPeer.decodeName("Kojira%27s%20iPhone") == "Kojira's iPhone")
        #expect(NmeshPeer.decodeName("%E3%81%93%E3%82%93") == "こん")
        #expect(NmeshPeer.decodeName("a+b") == "a+b")
        #expect(NmeshPeer.decodeName("bad%zz") == nil)
        #expect(NmeshPeer.decodeName("%0A%09") == nil)
        #expect(NmeshPeer.decodeName(nil) == nil)
        #expect(NmeshPeer.decodeName(String(repeating: "x", count: 200))?.count == NmeshPeer.maxNameLength)
        // No usable name: the short npub stands in.
        #expect(NmeshPeer(headers: F.headers(F.pubkey, name: nil))?.name == NmeshPeer.shortNpub(F.pubkey))
    }

    @Test func npubEncoding() {
        #expect(NmeshPeer.npub(F.pubkey) == F.npub)
        #expect(NmeshPeer.shortNpub(F.pubkey) == "npub180cvv07…yjh6w6")
    }

    @Test func notAllowedTexts() {
        let peer = NmeshPeer(pubkey: F.other, name: "Pad", network: "")
        #expect(AccessDecision.nmeshPending(peer).notAllowedText.contains("Waiting for approval on the Mac (device: Pad)"))
        #expect(AccessDecision.nmeshPending(peer).closeReason == "pending:Pad")
        #expect(AccessDecision.nmeshNoPeer.closeReason == "not_allowed")
        let long = NmeshPeer(pubkey: F.other, name: String(repeating: "あ", count: 64), network: "")
        #expect(AccessDecision.nmeshPending(long).closeReason.utf8.count <= 123)
        // Logs carry a short prefix, never the whole key.
        #expect(!AccessDecision.nmeshPending(peer).logReason.contains(F.other))
    }

    @Test func pendingIsCappedMostRecentFirst() {
        let store = TestDefaults()
        let clock = TestNow()
        let devices = NmeshDevices(defaults: store.defaults, now: clock.now)
        for i in 0..<(NmeshDevices.maxPending + 3) {
            clock.date += 1
            devices.recordPending(NmeshPeer(pubkey: String(format: "%064x", i), name: "d\(i)", network: ""))
        }
        #expect(devices.pending.count == NmeshDevices.maxPending)
        #expect(devices.pending.first?.peer.name == "d\(NmeshDevices.maxPending + 2)")
        #expect(!devices.pending.contains { $0.peer.name == "d0" })
        // Seen again: updated in place, not duplicated.
        clock.date += 1
        devices.recordPending(NmeshPeer(pubkey: String(format: "%064x", 5), name: "renamed", network: ""))
        #expect(devices.pending.count == NmeshDevices.maxPending)
        #expect(devices.pending.first?.peer.name == "renamed")
        devices.ignore(String(format: "%064x", 5))
        #expect(!devices.pending.contains { $0.peer.name == "renamed" })
    }

    @Test func allowAndRemovePersist() {
        let store = TestDefaults()
        let devices = NmeshDevices(defaults: store.defaults)
        let changes = ChangeCounter()
        devices.onChange { changes.add() }
        devices.recordPending(NmeshPeer(pubkey: F.pubkey, name: "Phone", network: "00ff"))
        devices.allow(F.pubkey)
        #expect(devices.pending.isEmpty)
        #expect(devices.isAllowed(F.pubkey))
        // A new instance on the same defaults reads the list back.
        let reloaded = NmeshDevices(defaults: store.defaults)
        #expect(reloaded.allowed == [NmeshDevices.Allowed(pubkey: F.pubkey, name: "Phone")])
        // The last known name follows the device.
        reloaded.seen(NmeshPeer(pubkey: F.pubkey, name: "Phone 2", network: ""))
        #expect(NmeshDevices(defaults: store.defaults).allowed.first?.name == "Phone 2")
        reloaded.remove(F.pubkey)
        #expect(!NmeshDevices(defaults: store.defaults).isAllowed(F.pubkey))
        #expect(changes.count == 2)
        // An allowed device is never pending.
        let again = NmeshDevices(defaults: store.defaults)
        again.recordPending(NmeshPeer(pubkey: F.other, name: "x", network: ""))
        again.allow(F.other)
        again.recordPending(NmeshPeer(pubkey: F.other, name: "x", network: ""))
        #expect(again.pending.isEmpty)
    }

    /// D2, D69: every listener binds to 127.0.0.1 only.
    @Test func listenersBindLoopbackOnly() async {
        let hub = SessionHub(owner: OwnerLogin(override: { F.owner }), nmeshDevices: NmeshDevices(defaults: TestDefaults().defaults),
                             backend: NmeshFakeBackend())
        for listener in AccessListener.allCases {
            let app = Server.makeApplication(port: 18780, listener: listener, webRoot: nil, hub: hub)
            #expect(app.configuration.address == .hostname("127.0.0.1", port: 18780))
        }
    }
}

/// D69 through the real server: one hub, one application per listener.
@Suite(.serialized) struct NmeshServerTests {
    typealias F = NmeshFixture

    func withServer(_ listener: AccessListener, devices: NmeshDevices,
                    _ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void) async throws {
        let hub = SessionHub(owner: OwnerLogin(override: { F.owner }), nmeshDevices: devices, backend: NmeshFakeBackend())
        let app = Server.makeApplication(port: 0, listener: listener, webRoot: nil, hub: hub)
        try await app.test(.live) { client in try await body(client) }
    }

    static func fields(_ pubkey: String?, login: String? = nil) -> HTTPFields {
        var fields = HTTPFields()
        if let pubkey { fields[HTTPField.Name(AccessHeaders.nmeshPubkeyHeader)!] = pubkey }
        fields[HTTPField.Name(AccessHeaders.nmeshNameHeader)!] = "Test%20Phone"
        if let login { fields[HTTPField.Name(TailscaleIdentity.loginHeader)!] = login }
        return fields
    }

    @Test func httpOnNmeshListener() async throws {
        let store = TestDefaults()
        let devices = NmeshDevices(defaults: store.defaults)
        try await withServer(.nmesh, devices: devices) { client in
            // Not allowed yet: 403 with the waiting line, and the device waits for approval.
            try await client.execute(uri: "/", method: .get, headers: Self.fields(F.pubkey)) { response in
                #expect(response.status == .forbidden)
                #expect(String(buffer: response.body).contains("Waiting for approval on the Mac (device: Test Phone)"))
            }
            #expect(devices.pending.map(\.peer.pubkey) == [F.pubkey])
            devices.allow(F.pubkey)
            // Allowed: passes the check (404 without a web root).
            try await client.execute(uri: "/", method: .get, headers: Self.fields(F.pubkey)) { response in
                #expect(response.status == .notFound)
            }
            // The owner's Tailscale login is not trusted on this listener.
            try await client.execute(uri: "/", method: .get, headers: Self.fields(nil, login: F.owner)) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    /// A tailnet user cannot get in with a forged `Nmesh-Peer-Pubkey` of an allowed device.
    @Test func forgedNmeshHeaderOnTailscaleListenerIsRejected() async throws {
        let store = TestDefaults()
        let devices = NmeshDevices(defaults: store.defaults)
        devices.recordPending(NmeshPeer(pubkey: F.pubkey, name: "Phone", network: ""))
        devices.allow(F.pubkey)
        try await withServer(.tailscale, devices: devices) { client in
            try await client.execute(uri: "/", method: .get, headers: Self.fields(F.pubkey)) { response in
                #expect(response.status == .forbidden)
            }
            try await client.execute(uri: "/", method: .get, headers: Self.fields(F.pubkey, login: "someone@example.com")) { response in
                #expect(response.status == .forbidden)
            }
            let close = try await client.ws("/ws", configuration: .init(additionalHeaders: Self.fields(F.pubkey))) { inbound, _, _ in
                for try await _ in inbound {}
            }
            #expect(close?.closeCode == .unknown(4001))
            #expect(close?.reason == "not_allowed")
            // The owner still gets in on this listener.
            try await client.execute(uri: "/", method: .get, headers: Self.fields(nil, login: F.owner)) { response in
                #expect(response.status == .notFound)
            }
        }
        #expect(devices.pending.isEmpty)
    }

    @Test func wsOnNmeshListener() async throws {
        let store = TestDefaults()
        let devices = NmeshDevices(defaults: store.defaults)
        try await withServer(.nmesh, devices: devices) { client in
            let close = try await client.ws("/ws", configuration: .init(additionalHeaders: Self.fields(F.pubkey))) { inbound, _, _ in
                for try await _ in inbound {}
            }
            #expect(close?.closeCode == .unknown(4001))
            #expect(close?.reason == "pending:Test Phone")
            devices.allow(F.pubkey)
            try await client.ws("/ws", configuration: .init(additionalHeaders: Self.fields(F.pubkey))) { inbound, outbound, _ in
                var it = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                guard case .text(let h)? = try await it.next() else { Issue.record("no hello"); return }
                #expect(h.contains(#""t":"hello""#))
                try await outbound.close(.normalClosure, reason: nil)
            }
            // Invalid hex: closed without a waiting line, nothing pending.
            let bad = try await client.ws("/ws", configuration: .init(additionalHeaders: Self.fields(F.other.uppercased()))) { inbound, _, _ in
                for try await _ in inbound {}
            }
            #expect(bad?.closeCode == .unknown(4001))
            #expect(bad?.reason == "not_allowed")
        }
        #expect(devices.pending.isEmpty)
    }
}
