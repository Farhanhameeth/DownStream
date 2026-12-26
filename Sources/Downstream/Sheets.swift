import SwiftUI
import DownstreamCore

struct AddView: View {
    @EnvironmentObject var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Link").font(.headline)
            Text("Paste a direct link to a file or video stream. For several, put each on its own line.").font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body.monospaced()).frame(height: 100).border(.separator)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download", action: add).keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 520)
        .onAppear {
            if let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               s.count < 4000, !s.contains(where: \.isWhitespace), s.hasPrefix("http://") || s.hasPrefix("https://") { text = s }
        }
    }

    private func add() {
        var rejected: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            do {
                guard let url = URL(string: line) else { throw DownloadError("") }
                try manager.add(AddRequest(url: url))
            } catch { rejected.append(line) }
        }
        if rejected.isEmpty { dismiss() } else {
            text = rejected.joined(separator: "\n")
            error = "These aren't web links. They need to start with http:// or https://."
        }
    }
}

struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var status: AppStatus
    private var folder: URL? { status.extensionFolder }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set Up the Browser Extension").font(.title3.bold())
            Text("The extension finds videos on the pages you visit and sends them here. It works in Chrome, Edge, Brave, Arc and other Chromium browsers.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text("1. In your browser, open **chrome://extensions**.")
                Text("2. Turn on **Developer mode** (top right).")
                Text("3. Drag the **extension** folder from Finder onto that page.")
            }
            Divider()
            ToolStatus()
            HStack {
                Button("Copy Address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("chrome://extensions", forType: .string) }
                Button("Show Extension Folder") { if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) } }.disabled(folder == nil)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(22).frame(width: 520)
    }
}

/// Shows how the automatic setup of video support is going.
struct ToolStatus: View {
    @EnvironmentObject var tools: ToolInstaller
    var body: some View {
        switch tools.state {
        case .checking: Label("Checking video support", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .ready: Label { Text("Video support is ready") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        case .installing(let part):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: part) { Text("Setting up video support") }
                Text("A one-time download of about 100 MB. You can close this window.").font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let message):
            HStack {
                Label { Text(message) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Spacer()
                Button("Try Again") { Task { await tools.prepare() } }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var manager: DownloadManager
    @EnvironmentObject var updates: Updates
    var body: some View {
        Form {
            LabeledContent("Save to") {
                HStack {
                    Text(manager.preferences.folder.path(percentEncoded: false)).lineLimit(1).truncationMode(.middle)
                    Button("Choose…") {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                        if p.runModal() == .OK, let u = p.url { manager.preferences.folder = u }
                    }
                }
            }
            Stepper("Connections per download: \(manager.preferences.connections)", value: $manager.preferences.connections, in: 1...16)
            Stepper("Downloads at the same time: \(manager.preferences.maxActive)", value: $manager.preferences.maxActive, in: 1...10)
            Text("New settings apply to downloads you start from now on.").font(.caption).foregroundStyle(.secondary)
            Toggle("Check for new versions of Downstream every day", isOn: updates.automatic)
        }
        .formStyle(.grouped).frame(width: 480)
    }
}
