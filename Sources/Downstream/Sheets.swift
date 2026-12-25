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
            VStack(alignment: .leading, spacing: 8) {
                tool("ffmpeg", "for streaming video")
                tool("yt-dlp", "for sites with their own video format")
                if !missing.isEmpty {
                    HStack {
                        Text("Install with Homebrew:").foregroundStyle(.secondary)
                        Text("brew install \(missing.joined(separator: " "))").font(.body.monospaced()).textSelection(.enabled)
                        Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("brew install \(missing.joined(separator: " "))", forType: .string) }
                    }
                }
            }
            HStack {
                Button("Copy Address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("chrome://extensions", forType: .string) }
                Button("Show Extension Folder") { if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) } }.disabled(folder == nil)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(22).frame(width: 520)
        .onAppear(perform: check)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
    }

    @State private var missing: [String] = []
    private func check() { missing = ["ffmpeg", "yt-dlp"].filter { !HelperTools.isInstalled($0) } }

    private func tool(_ name: String, _ purpose: String) -> some View {
        let found = !missing.contains(name)
        return Label {
            Text("**\(name)** \(purpose)\(found ? "" : ", not installed")")
        } icon: {
            Image(systemName: found ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(found ? .green : .secondary)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var manager: DownloadManager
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
        }
        .formStyle(.grouped).frame(width: 480)
    }
}
