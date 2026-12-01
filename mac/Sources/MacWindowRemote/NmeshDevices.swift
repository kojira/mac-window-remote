import Foundation

/// The nmesh devices the owner allowed, kept in UserDefaults, and the devices waiting for
/// approval, kept in memory (DESIGN.md D69). Used from the server (any thread) and the Mac UI.
final class NmeshDevices: @unchecked Sendable {
    struct Allowed: Codable, Equatable, Sendable {
        let pubkey: String
        /// The last name the device sent.
        var name: String
    }

    struct Pending: Equatable, Sendable {
        let peer: NmeshPeer
        var lastSeen: Date
    }

    /// The app's devices, kept in `UserDefaults.standard`.
    static let standard = NmeshDevices(defaults: .standard)
    static let allowedKey = "nmeshAllowedDevices"
    /// Waiting devices kept at most; the least recently seen goes first.
    static let maxPending = 8

    private let lock = NSLock()
    /// Nil keeps the allowed list in memory only (a hub made without the app's store).
    private let defaults: UserDefaults?
    private let now: @Sendable () -> Date
    private var allowedList: [Allowed]
    private var pendingList: [Pending] = []
    private var changeHandler: (@Sendable () -> Void)?

    init(defaults: UserDefaults?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
        let stored = defaults?.data(forKey: Self.allowedKey).flatMap { try? JSONDecoder().decode([Allowed].self, from: $0) } ?? []
        allowedList = stored.filter { NmeshPeer.isValidPubkey($0.pubkey) }
    }

    /// Called after every change of either list (from any thread).
    func onChange(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { changeHandler = handler }
    }

    var allowed: [Allowed] { lock.withLock { allowedList } }
    /// Most recently seen first.
    var pending: [Pending] { lock.withLock { pendingList.sorted { $0.lastSeen > $1.lastSeen } } }

    func isAllowed(_ pubkey: String) -> Bool {
        lock.withLock { allowedList.contains { $0.pubkey == pubkey } }
    }

    /// An allowed device connected: keeps its last known name.
    func seen(_ peer: NmeshPeer) {
        update {
            guard let i = allowedList.firstIndex(where: { $0.pubkey == peer.pubkey }), allowedList[i].name != peer.name else { return false }
            allowedList[i].name = peer.name
            save()
            return true
        }
    }

    /// A device that is not allowed asked: it waits for approval.
    func recordPending(_ peer: NmeshPeer) {
        update {
            guard !allowedList.contains(where: { $0.pubkey == peer.pubkey }) else { return false }
            if let i = pendingList.firstIndex(where: { $0.peer.pubkey == peer.pubkey }) {
                let changed = pendingList[i].peer != peer
                pendingList[i] = Pending(peer: peer, lastSeen: now())
                return changed
            }
            pendingList.append(Pending(peer: peer, lastSeen: now()))
            if pendingList.count > Self.maxPending {
                pendingList.sort { $0.lastSeen > $1.lastSeen }
                pendingList.removeLast(pendingList.count - Self.maxPending)
            }
            log.notice("nmesh device waiting for approval peer=\(NmeshPeer.logPrefix(peer.pubkey), privacy: .public)")
            return true
        }
    }

    /// Allow a waiting device.
    func allow(_ pubkey: String) {
        update {
            guard let i = pendingList.firstIndex(where: { $0.peer.pubkey == pubkey }) else { return false }
            let peer = pendingList.remove(at: i).peer
            if !allowedList.contains(where: { $0.pubkey == pubkey }) {
                allowedList.append(Allowed(pubkey: pubkey, name: peer.name))
                save()
            }
            log.notice("nmesh device allowed peer=\(NmeshPeer.logPrefix(pubkey), privacy: .public)")
            return true
        }
    }

    /// Ignore a waiting device: it leaves the list and comes back with its next request.
    func ignore(_ pubkey: String) {
        update {
            let before = pendingList.count
            pendingList.removeAll { $0.peer.pubkey == pubkey }
            return pendingList.count != before
        }
    }

    /// Remove an allowed device; its next request makes it wait again.
    func remove(_ pubkey: String) {
        update {
            let before = allowedList.count
            allowedList.removeAll { $0.pubkey == pubkey }
            guard allowedList.count != before else { return false }
            save()
            log.notice("nmesh device removed peer=\(NmeshPeer.logPrefix(pubkey), privacy: .public)")
            return true
        }
    }

    /// Runs `change` under the lock; notifies after it if it returned true.
    private func update(_ change: () -> Bool) {
        let handler: (@Sendable () -> Void)? = lock.withLock { change() ? changeHandler : nil }
        handler?()
    }

    /// Called with the lock held.
    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(allowedList) else { return }
        defaults.set(data, forKey: Self.allowedKey)
    }
}
