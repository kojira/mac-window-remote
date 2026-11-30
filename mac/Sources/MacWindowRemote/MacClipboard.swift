import AppKit

// Text copied on the Mac goes to the viewing device (DESIGN.md D51). While a session is
// connected it polls the pasteboard's change count; only a change is read, and only as text.

/// The Mac pasteboard as the clipboard watch sees it. `SystemPasteboard` is the real one;
/// tests use a fake, so no test reads or writes the real clipboard.
protocol PasteboardReading: Sendable {
    /// Changes whenever any app (or our own D36 paste) sets the pasteboard. Reading it does not
    /// read the contents.
    var changeCount: Int { get }
    /// The change count our own D36 paste or D52 copy produced last, or nil; that change is not
    /// sent back.
    var ownWriteChangeCount: Int? { get }
    /// The current item's types, e.g. `public.utf8-plain-text`, `org.nspasteboard.ConcealedType`.
    var types: [String] { get }
    /// The current item as `.string`, or nil if it has no text.
    func string() -> String?
}

/// Decides what a pasteboard change sends (D51): nothing before the first change after
/// connect, nothing for our own paste or for concealed/transient items (password managers),
/// text up to 1 MiB of UTF-8, and a `truncated` flag without text above that.
struct MacClipboardWatch {
    /// The D11 limit for clipboard text.
    static let maxBytes = BinaryClientMessage.maxClipboardBytes
    /// Marker types from nspasteboard.org that password managers set on secrets.
    static let skippedTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
    static let pollInterval: Duration = .milliseconds(500)

    private var lastChangeCount: Int
    private var seq = 0

    /// The clipboard as it is at connect is the baseline and is never sent.
    init(baseline pasteboard: any PasteboardReading) {
        lastChangeCount = pasteboard.changeCount
    }

    /// One poll: the `clipboard.mac` message for a new copy, or nil.
    mutating func poll(_ pasteboard: any PasteboardReading) -> ServerMessage? {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return nil }
        lastChangeCount = count
        if pasteboard.ownWriteChangeCount == count { return nil }
        if !Self.skippedTypes.isDisjoint(with: pasteboard.types) { return nil }
        guard let text = pasteboard.string(), !text.isEmpty else { return nil }
        // Changed again while reading: the next poll reads the newer item.
        guard pasteboard.changeCount == count else { return nil }
        seq += 1
        if text.utf8.count > Self.maxBytes { return .clipboardMac(seq: seq, text: nil) }
        return .clipboardMac(seq: seq, text: text)
    }
}

/// The Mac pasteboard the device's text (D36 paste, D52 Copy to Mac) or image (D68) is
/// written to. A write records its change count as `ownWriteChangeCount`, so D51 does not send
/// it back.
protocol MacPasteboard: PasteboardReading {
    /// Replaces the pasteboard with `text` (string only) and remembers the change as ours.
    func writeOwnText(_ text: String)
    /// D68: replaces the pasteboard with the image (`ImagePasteboardContent`) and remembers the
    /// change as ours.
    func writeOwnImage(_ data: Data, type: ImageType)
}

/// D68: what an image pasted from the device puts on the Mac pasteboard, as one item: the
/// original bytes under their own type (a GIF keeps its animation), then TIFF for apps that
/// read only `NSImage`/TIFF. PNG, JPEG, GIF, and TIFF are what most Mac apps paste.
enum ImagePasteboardContent {
    /// The pasteboard type of the original bytes.
    static func originalType(_ type: ImageType) -> String {
        switch type {
        case .png: return "public.png"
        case .jpeg: return "public.jpeg"
        case .gif: return "com.compuserve.gif"
        case .heic: return "public.heic"
        case .heif: return "public.heif"
        case .webp: return "org.webmproject.webp"
        }
    }

    static let tiffType = "public.tiff"

    /// The (type, bytes) pairs in the order they are written. `tiff` renders the image as
    /// TIFF (NSImage in the app, a stub in tests); nil when it cannot be decoded.
    static func representations(_ data: Data, type: ImageType, tiff: (Data) -> Data?) -> [(type: String, data: Data)] {
        var out: [(type: String, data: Data)] = [(originalType(type), data)]
        if let t = tiff(data) { out.append((tiffType, t)) }
        return out
    }

    /// TIFF through `NSImage`, as AppKit apps read pasted images.
    static func systemTIFF(_ data: Data) -> Data? { NSImage(data: data)?.tiffRepresentation }
}

/// `NSPasteboard.general`. `writeOwnText` records the resulting change count under the same
/// lock the change count is read with, so the watch never sees our write without also seeing
/// that it is ours.
final class SystemPasteboard: MacPasteboard, @unchecked Sendable {
    static let shared = SystemPasteboard()

    private let lock = NSLock()
    private var ownWrite: Int?

    var changeCount: Int { lock.withLock { NSPasteboard.general.changeCount } }
    var ownWriteChangeCount: Int? { lock.withLock { ownWrite } }
    var types: [String] { (NSPasteboard.general.types ?? []).map(\.rawValue) }
    func string() -> String? { NSPasteboard.general.string(forType: .string) }

    func writeOwnText(_ text: String) {
        lock.withLock {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            ownWrite = pasteboard.changeCount
        }
    }

    func writeOwnImage(_ data: Data, type: ImageType) {
        let representations = ImagePasteboardContent.representations(data, type: type, tiff: ImagePasteboardContent.systemTIFF)
        lock.withLock {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            for r in representations { item.setData(r.data, forType: NSPasteboard.PasteboardType(r.type)) }
            pasteboard.writeObjects([item])
            ownWrite = pasteboard.changeCount
        }
    }
}
