import Foundation

/// The loopback listener a request arrived on (DESIGN.md D69). Each reverse proxy has its
/// own port, and each listener trusts only its own proxy's identity headers: `tailscale serve`
/// passes unknown headers such as `Nmesh-*` through, and `nmesh serve` might do the same with
/// `Tailscale-*`.
enum AccessListener: String, CaseIterable, Sendable {
    /// `tailscale serve` → `AppSettings.port`; trusts `Tailscale-User-Login` (D32).
    case tailscale
    /// `nmesh serve` → `AppSettings.nmeshPort`; trusts `Nmesh-Peer-*` (D69).
    case nmesh
}

/// The raw identity headers of one request. `AccessDecision.decide` reads only the ones the
/// listener trusts.
struct AccessHeaders: Sendable, Equatable {
    static let nmeshPubkeyHeader = "Nmesh-Peer-Pubkey"
    static let nmeshNameHeader = "Nmesh-Peer-Name"
    static let nmeshNetworkHeader = "Nmesh-Network"

    var tailscaleLogin: String?
    var nmeshPubkey: String?
    var nmeshName: String?
    var nmeshNetwork: String?

    init(tailscaleLogin: String? = nil, nmeshPubkey: String? = nil, nmeshName: String? = nil, nmeshNetwork: String? = nil) {
        self.tailscaleLogin = tailscaleLogin
        self.nmeshPubkey = nmeshPubkey
        self.nmeshName = nmeshName
        self.nmeshNetwork = nmeshNetwork
    }
}

/// A device reaching the app through `nmesh serve` (D69): its Nostr pubkey (the identity) and
/// the roster name and network id (display only).
struct NmeshPeer: Sendable, Equatable {
    let pubkey: String
    let name: String
    let network: String

    /// Nil unless `Nmesh-Peer-Pubkey` is exactly 64 lowercase hex digits.
    init?(headers: AccessHeaders) {
        guard let pubkey = headers.nmeshPubkey, Self.isValidPubkey(pubkey) else { return nil }
        self.pubkey = pubkey
        self.name = Self.decodeName(headers.nmeshName) ?? Self.shortNpub(pubkey)
        let network = headers.nmeshNetwork ?? ""
        self.network = network.count <= 128 && network.allSatisfy(\.isHexDigit) ? network : ""
    }

    init(pubkey: String, name: String, network: String) {
        self.pubkey = pubkey
        self.name = name
        self.network = network
    }

    static func isValidPubkey(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static let maxNameLength = 64

    /// `Nmesh-Peer-Name` is percent-encoded UTF-8 (`+` is a literal plus). Control characters
    /// are dropped and the result is cut to `maxNameLength`; nil when empty or malformed.
    static func decodeName(_ raw: String?) -> String? {
        guard let raw, let decoded = raw.removingPercentEncoding else { return nil }
        let cleaned = String(decoded.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maxNameLength))
    }

    /// A pubkey prefix for logs: enough to tell devices apart, not the whole key.
    static func logPrefix(_ pubkey: String) -> String { String(pubkey.prefix(8)) }

    /// `npub1…` (NIP-19) of a valid hex pubkey.
    static func npub(_ pubkey: String) -> String {
        var bytes: [UInt8] = []
        var index = pubkey.startIndex
        while index < pubkey.endIndex {
            let next = pubkey.index(index, offsetBy: 2)
            bytes.append(UInt8(pubkey[index..<next], radix: 16) ?? 0)
            index = next
        }
        return Bech32.encode(hrp: "npub", data: bytes)
    }

    /// `npub1abcdefg…uvwxyz`, for lists on the Mac.
    static func shortNpub(_ pubkey: String) -> String {
        let full = npub(pubkey)
        return "\(full.prefix(12))…\(full.suffix(6))"
    }
}

/// Who may use the app, for every HTTP request and the `/ws` upgrade (D32, D69).
enum AccessDecision: Sendable, Equatable {
    case allowed
    /// Rejected on the Tailscale listener.
    case tailscale(TailscaleIdentity.Decision)
    /// Rejected on the nmesh listener: a valid pubkey that is not allowed; kept as pending.
    case nmeshPending(NmeshPeer)
    /// Rejected on the nmesh listener: no or malformed `Nmesh-Peer-Pubkey`.
    case nmeshNoPeer

    /// The one rule. `owner` is the allowed Tailscale login; `nmeshAllowed` tells whether a
    /// pubkey is in the allowed nmesh devices list.
    static func decide(listener: AccessListener, headers: AccessHeaders, owner: String?,
                       nmeshAllowed: (String) -> Bool) -> AccessDecision {
        switch listener {
        case .tailscale:
            let check = TailscaleIdentity.check(header: headers.tailscaleLogin, owner: owner)
            return check == .allowed ? .allowed : .tailscale(check)
        case .nmesh:
            guard let peer = NmeshPeer(headers: headers) else { return .nmeshNoPeer }
            return nmeshAllowed(peer.pubkey) ? .allowed : .nmeshPending(peer)
        }
    }

    /// For logs: the reason only; a pubkey appears as a short prefix.
    var logReason: String {
        switch self {
        case .allowed: "allowed"
        case .tailscale(let check): "tailscale.\(check)"
        case .nmeshPending(let peer): "nmesh.pending peer=\(NmeshPeer.logPrefix(peer.pubkey))"
        case .nmeshNoPeer: "nmesh.noPeer"
        }
    }

    static let waitingPrefix = "Waiting for approval on the Mac"

    /// The 403 body of a rejected HTTP request.
    var notAllowedText: String {
        switch self {
        case .allowed: ""
        case .tailscale: TailscaleIdentity.notAllowedMessage + "\n"
        case .nmeshPending(let peer): "Not allowed\n\(Self.waitingPrefix) (device: \(peer.name))\n"
        case .nmeshNoPeer: "Not allowed\n"
        }
    }

    /// The reason of the 4001 close: `pending:<name>` lets the page show the waiting line.
    /// Close reasons are limited to 123 bytes.
    var closeReason: String {
        guard case .nmeshPending(let peer) = self else { return "not_allowed" }
        var reason = "pending:" + peer.name
        while reason.utf8.count > 123 { reason.removeLast() }
        return reason
    }
}

/// Bech32 (BIP-173) encoding, for `npub` (NIP-19).
enum Bech32 {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let generator: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]

    static func encode(hrp: String, data: [UInt8]) -> String {
        let values = convertBits(data, from: 8, to: 5)
        let checksum = createChecksum(hrp: hrp, values: values)
        return hrp + "1" + String((values + checksum).map { charset[Int($0)] })
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = (chk & 0x1ffffff) << 5 ^ UInt32(v)
            for i in 0..<5 where (top >> i) & 1 == 1 { chk ^= generator[i] }
        }
        return chk
    }

    private static func hrpExpand(_ hrp: String) -> [UInt8] {
        let bytes = Array(hrp.utf8)
        return bytes.map { $0 >> 5 } + [0] + bytes.map { $0 & 31 }
    }

    private static func createChecksum(hrp: String, values: [UInt8]) -> [UInt8] {
        let mod = polymod(hrpExpand(hrp) + values + [0, 0, 0, 0, 0, 0]) ^ 1
        return (0..<6).map { UInt8((mod >> (5 * (5 - $0))) & 31) }
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int) -> [UInt8] {
        var acc = 0, bits = 0
        var out: [UInt8] = []
        let maxv = (1 << to) - 1
        for value in data {
            acc = (acc << from) | Int(value)
            bits += from
            while bits >= to {
                bits -= to
                out.append(UInt8((acc >> bits) & maxv))
            }
        }
        if bits > 0 { out.append(UInt8((acc << (to - bits)) & maxv)) }
        return out
    }
}
