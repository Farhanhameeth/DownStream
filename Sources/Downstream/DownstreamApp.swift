import SwiftUI
import UserNotifications
import DownstreamCore

/// A page on the website, so the ways to give can change without a new version of the app.
let supportPage = URL(string: "https://farhanhameeth.tech/support/")!

@main
struct DownstreamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Downstream", id: "main") {
            ContentView()
                .environmentObject(delegate.manager)
                .environmentObject(delegate.status)
                .environmentObject(delegate.tools)
                .frame(minWidth: 760, minHeight: 420)
        }
        .defaultSize(width: 980, height: 600)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdates(updates: delegate.updates)
                Link("Support Downstream…", destination: supportPage)
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Link…") { delegate.status.showingAdd = true }.keyboardShortcut("n")
            }
            CommandMenu("Downloads") {
                Button("Pause All") { delegate.manager.pauseAll() }
                Button("Resume All") { delegate.manager.resumeAll() }
                Divider()
                Button("Clear Finished") { delegate.manager.clearFinished() }
                Divider()
                Button("Set Up Browser Extension…") { delegate.status.showingSetup = true }
            }
        }
        Settings { SettingsView().environmentObject(delegate.manager).environmentObject(delegate.updates) }
    }
}

private struct CheckForUpdates: View {
    @ObservedObject var updates: Updates
    var body: some View { Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck) }
}

@MainActor
final class AppStatus: ObservableObject {
    @Published var showingAdd = false
    @Published var showingSetup = false
    @Published var serverError: String?
    @Published var extensionFolder: URL?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let manager: DownloadManager
    let status = AppStatus()
    let tools: ToolInstaller
    let updates: Updates
    private var server: LocalServer?
    private let supportFolder: URL

    override init() {
        let fm = FileManager.default
        // DOWNSTREAM_HOME lets the end-to-end test run against a throwaway folder and port.
        if let home = ProcessInfo.processInfo.environment["DOWNSTREAM_HOME"] {
            let root = URL(fileURLWithPath: home)
            supportFolder = root.appendingPathComponent("state")
            manager = DownloadManager(stateFolder: supportFolder, defaultDownloads: root.appendingPathComponent("files"))
        } else {
            supportFolder = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downstream")
            manager = DownloadManager(stateFolder: supportFolder,
                                      defaultDownloads: fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
        }
        tools = ToolInstaller(supportFolder: supportFolder)
        updates = Updates(manager: manager, supportFolder: supportFolder)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let port = ProcessInfo.processInfo.environment["DOWNSTREAM_PORT"].flatMap { UInt16($0) } ?? LocalServer.port
        let server = LocalServer(manager: manager, port: port)
        server.onState = { [status] e in DispatchQueue.main.async { status.serverError = e } }
        server.start()
        self.server = server

        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowsChanged), name: name, object: nil)
        }

        installExtension()
        updates.resumeInterrupted()
        tools.removeOldVersions()
        if ProcessInfo.processInfo.environment["DOWNSTREAM_YTDLP"] == nil { Task { await tools.prepare() } }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        manager.onFinish = { item in
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                let content = UNMutableNotificationContent()
                content.title = "Download finished"
                content.body = item.filename
                content.userInfo = ["path": item.finalPath ?? ""]
                center.add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil))
            }
        }
        if !UserDefaults.standard.bool(forKey: "sawSetup"), ProcessInfo.processInfo.environment["DOWNSTREAM_HOME"] == nil {
            UserDefaults.standard.set(true, forKey: "sawSetup")
            status.showingSetup = true
        }
    }

    /// Browsers remember an unpacked extension by its path, so keep a copy that survives the app being moved.
    private func installExtension() {
        guard let source = Bundle.main.url(forResource: "extension", withExtension: nil) else { return }
        let copy = supportFolder.appendingPathComponent("extension")
        try? FileManager.default.removeItem(at: copy)
        do { try FileManager.default.copyItem(at: source, to: copy); status.extensionFolder = copy } catch { status.extensionFolder = source }
    }

    @objc private func windowsChanged() {
        // A closing window still counts as visible until the current event is over.
        DispatchQueue.main.async { [manager] in
            manager.displaying = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && $0.occlusionState.contains(.visible) }
        }
    }

    // Keep listening for the browser while the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { manager.shutdown() }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String, !path.isEmpty {
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        done()
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner]) }
}
