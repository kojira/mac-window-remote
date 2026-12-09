import AppKit
import Hummingbird
import ServiceManagement
import SwiftUI

@main
struct MacWindowRemoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state)
        } label: {
            Image(nsImage: MenuBarIcon.image(viewing: state.isViewing, warning: !state.permissionsOK))
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppState.shared.launch() }
    }
}

// MARK: - State

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published private(set) var permissions = Permissions.status
    @Published private(set) var connection: ConnectionStatus = .idle
    @Published private(set) var serverError: String?
    /// The login allowed to connect (D32), for the menu; nil while unknown.
    @Published private(set) var allowedLogin: String?
    /// Allowed and waiting nmesh devices (D69), for the menu and Settings.
    @Published private(set) var nmeshAllowed: [NmeshDevices.Allowed] = []
    @Published private(set) var nmeshPending: [NmeshDevices.Pending] = []
    /// Set once the user asked for Screen Recording in this run; a grant applies only after relaunch.
    @Published var screenRecordingRequested = false

    private var hub: SessionHub?
    private var serverTask: Task<Void, Never>?
    /// Re-checks permissions while the Setup & Permissions window is open (D16).
    private var setupPermissionTimer: Timer?
    private var menuObserver: NSObjectProtocol?
    private var uploadCleanupTimer: Timer?
    private let windows = WindowPresenter()

    var permissionsOK: Bool { permissions.screenRecording && permissions.accessibility }
    var isViewing: Bool { if case .viewing = connection { return true } else { return false } }

    var statusLine: String {
        if let serverError { return serverError }
        if !permissionsOK { return "Permissions needed" }
        switch connection {
        case .idle: return "Idle"
        case .connected: return "Connected"
        case .viewing(let app, let title): return "Viewing: \(app) — \(title.isEmpty ? "(untitled)" : title)"
        }
    }

    /// The menu's "Allowed:" line follows every change, including a correction after a rejected
    /// request or a background refresh.
    private let owner = OwnerLogin(onChange: {
        Task { @MainActor in AppState.shared.refreshAllowedLogin() }
    })

    let nmeshDevices = NmeshDevices.standard

    func launch() {
        RTCHost.initialize()
        let backend = MacBackend(rtc: RTCHost(), onViewing: { _ in })
        nmeshDevices.onChange { Task { @MainActor in AppState.shared.refreshNmeshDevices() } }
        refreshNmeshDevices()
        hub = SessionHub(owner: owner, nmeshDevices: nmeshDevices, backend: backend, pasteboard: SystemPasteboard.shared, onStatus: { status in
            Task { @MainActor in AppState.shared.connectionChanged(status) }
        })
        startServer()
        startUploadCleanup()
        refreshAllowedLogin()
        // Permissions are checked at launch (`permissions` initial value), when a phone session
        // starts, when a menu opens, and while the Setup window is open — no constant poll (D16).
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppState.shared.refreshPermissions() }
        }
        let firstLaunchKey = "setupShown"
        if !permissionsOK || !UserDefaults.standard.bool(forKey: firstLaunchKey) {
            UserDefaults.standard.set(true, forKey: firstLaunchKey)
            showSetup()
        }
    }

    /// Deletes uploaded images older than 24 h at launch and then every hour (D12).
    private func startUploadCleanup() {
        let clean: @Sendable () -> Void = {
            DispatchQueue.global(qos: .utility).async {
                let removed = UploadStore.standard.removeExpired()
                if removed > 0 { log.info("uploads cleanup removed=\(removed, privacy: .public)") }
            }
        }
        clean()
        uploadCleanupTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { _ in clean() }
    }

    /// `.connected` is reported when a phone session starts (and when viewing stops), so the menu
    /// shows the permissions the phone just got in `hello`.
    private func connectionChanged(_ status: ConnectionStatus) {
        connection = status
        if status == .connected { refreshPermissions() }
    }

    func refreshPermissions() {
        let now = Permissions.status
        if now != permissions { permissions = now }
        refreshAllowedLogin()
    }

    /// Reads the allowed login for the menu. `OwnerLogin` asks the Tailscale CLI at most every
    /// 5 s while the login is unknown and refreshes a known one in the background (D32).
    func refreshAllowedLogin() {
        let owner = owner
        Task {
            let login = await owner.current()
            if login != allowedLogin { allowedLogin = login }
        }
    }

    func refreshNmeshDevices() {
        nmeshAllowed = nmeshDevices.allowed
        nmeshPending = nmeshDevices.pending
    }

    /// Runs one server per listener (D69): the Tailscale port and the nmesh port, both on
    /// 127.0.0.1. One failing does not stop the other.
    func startServer() {
        guard let hub else { return }
        serverTask?.cancel()
        let previous = serverTask
        let ports = AccessListener.allCases.map { ($0, AppSettings.port(for: $0)) }
        serverError = nil
        serverTask = Task.detached {
            await previous?.value
            await withTaskGroup(of: Void.self) { group in
                for (listener, port) in ports {
                    group.addTask {
                        let app = Server.makeApplication(port: port, listener: listener, webRoot: Server.webRoot(), hub: hub)
                        do {
                            try await app.run()
                        } catch {
                            log.error("server failed on port \(port, privacy: .public): \(String(describing: error), privacy: .public)")
                            await MainActor.run {
                                AppState.shared.serverError = "Server not running (port \(port) in use?)"
                            }
                        }
                    }
                }
            }
        }
    }

    func showSetup() {
        windows.show(.setup, onClose: { AppState.shared.stopSetupPermissionTimer() }) { SetupView(state: self) }
        refreshPermissions()
        if setupPermissionTimer == nil {
            setupPermissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                MainActor.assumeIsolated { AppState.shared.refreshPermissions() }
            }
        }
    }

    private func stopSetupPermissionTimer() {
        setupPermissionTimer?.invalidate()
        setupPermissionTimer = nil
    }

    func showSettings() { windows.show(.settings) { SettingsView(state: self) } }
}

// MARK: - Menu

struct MenuContent: View {
    @ObservedObject var state: AppState

    var body: some View {
        Text(state.statusLine)
        Text(state.allowedLogin.map { "Allowed: \($0)" } ?? "Allowed: unknown (sign in to Tailscale)")
        if !state.nmeshPending.isEmpty {
            let n = state.nmeshPending.count
            Button("nmesh: \(n) device\(n == 1 ? "" : "s") waiting") { state.showSettings() }
        }
        Divider()
        Button("Setup & Permissions…") { state.showSetup() }
        Button("Settings…") { state.showSettings() }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}

enum MenuBarIcon {
    /// `rectangle.on.rectangle`, filled while a client is viewing, with a warning badge while a
    /// permission is missing (DESIGN.md D19).
    static func image(viewing: Bool, warning: Bool) -> NSImage {
        let name = viewing ? "rectangle.fill.on.rectangle.fill" : "rectangle.on.rectangle"
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "mac-window-remote") ?? NSImage()
        guard warning,
              let badge = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Permissions needed")
        else {
            base.isTemplate = true
            return base
        }
        let size = NSSize(width: base.size.width + 8, height: max(base.size.height, 16))
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(x: 0, y: (size.height - base.size.height) / 2, width: base.size.width, height: base.size.height))
            badge.draw(in: NSRect(x: size.width - 10, y: 0, width: 10, height: 10))
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Windows

@MainActor
final class WindowPresenter {
    enum Kind: String { case setup, settings }
    private var open: [Kind: NSWindow] = [:]
    private var closeObservers: [NSObjectProtocol] = []

    /// `onClose` runs each time the window closes; the window is kept and reused.
    func show<V: View>(_ kind: Kind, onClose: (@MainActor () -> Void)? = nil, @ViewBuilder content: () -> V) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = open[kind] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: content()))
        w.title = switch kind {
        case .setup: "Setup & Permissions"
        case .settings: "Settings"
        }
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        open[kind] = w
        if let onClose {
            closeObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: w, queue: .main
            ) { _ in
                MainActor.assumeIsolated { onClose() }
            })
        }
    }
}
