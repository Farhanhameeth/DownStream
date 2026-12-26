import Sparkle
import SwiftUI
import DownstreamCore

/// Finds, verifies and installs new versions of the app. Sparkle accepts only updates signed with the key in Info.plist.
@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var canCheck = false
    private var controller: SPUStandardUpdaterController!
    private let manager: DownloadManager
    private let resumeList: URL

    init(manager: DownloadManager, supportFolder: URL) {
        self.manager = manager
        resumeList = supportFolder.appendingPathComponent("resume-after-update.json")
        super.init()
        // Tests run against a throwaway folder and must not look for updates unless they ask to.
        let env = ProcessInfo.processInfo.environment
        let start = env["DOWNSTREAM_HOME"] == nil || env["DOWNSTREAM_UPDATES"] != nil
        controller = SPUStandardUpdaterController(startingUpdater: start, updaterDelegate: self, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() { controller.checkForUpdates(nil) }

    var automatic: Binding<Bool> {
        Binding { self.controller.updater.automaticallyChecksForUpdates } set: {
            self.objectWillChange.send()
            self.controller.updater.automaticallyChecksForUpdates = $0
        }
    }

    /// Downloads that were running when an update restarted the app carry on by themselves.
    func resumeInterrupted() {
        guard let data = try? Data(contentsOf: resumeList) else { return }
        try? FileManager.default.removeItem(at: resumeList)
        for id in (try? JSONDecoder().decode([UUID].self, from: data)) ?? [] { manager.resume(id) }
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated {
            let ids = manager.items.filter { [.running, .queued].contains($0.state) }.map(\.id)
            try? JSONEncoder().encode(ids).write(to: resumeList, options: .atomic)
        }
    }
}
