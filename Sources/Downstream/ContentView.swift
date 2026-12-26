import SwiftUI
import DownstreamCore

enum Filter: Hashable {
    case all, active, finished, category(DownstreamCore.Category)
    var title: String {
        switch self { case .all: "All Downloads"; case .active: "In Progress"; case .finished: "Finished"; case .category(let c): c.rawValue }
    }
    var icon: String {
        switch self {
        case .all: "tray.full"
        case .active: "arrow.down.circle"
        case .finished: "checkmark.circle"
        case .category(.video): "film"
        case .category(.audio): "music.note"
        case .category(.documents): "doc.text"
        case .category(.archives): "shippingbox"
        case .category(.other): "doc"
        }
    }
    func matches(_ i: DownloadItem) -> Bool {
        switch self {
        case .all: true
        case .active: i.state != .finished
        case .finished: i.state == .finished
        case .category(let c): (i.kind == .file ? DownstreamCore.Category.of(i.filename) : .video) == c
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var manager: DownloadManager
    @EnvironmentObject var status: AppStatus
    @EnvironmentObject var tools: ToolInstaller
    @State private var filter: Filter? = .all
    @State private var selection = Set<UUID>()
    @State private var search = ""

    private var visible: [DownloadItem] {
        manager.items.filter { (filter ?? .all).matches($0) && (search.isEmpty || $0.filename.localizedCaseInsensitiveContains(search)) }
    }
    private var chosen: [DownloadItem] { manager.items.filter { selection.contains($0.id) } }

    var body: some View {
        NavigationSplitView {
            List(selection: $filter) {
                Section("Library") { row(.all); row(.active); row(.finished) }
                Section("Type") { ForEach(DownstreamCore.Category.allCases) { row(.category($0)) } }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom) {
                Link(destination: supportPage) { Label("Support Downstream", systemImage: "heart") }
                    .font(.callout).foregroundStyle(.secondary).buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 12)
                    .help("See how to support this free app")
            }
        } detail: {
            VStack(spacing: 0) {
                if let error = status.serverError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.yellow.opacity(0.2))
                }
                if case .failed = tools.state { ToolStatus().padding(10).background(.yellow.opacity(0.15)) }
                if visible.isEmpty { empty } else { list }
            }
            .navigationTitle((filter ?? .all).title)
            .navigationSubtitle(subtitle)
        }
        .searchable(text: $search, prompt: "Search downloads")
        .toolbar {
            ToolbarItemGroup {
                Button { status.showingAdd = true } label: { Label("Add Link", systemImage: "plus") }.help("Download from a link")
                Button { chosen.forEach { manager.resume($0.id) } } label: { Label("Resume", systemImage: "play.fill") }
                    .disabled(!chosen.contains { [.paused, .failed].contains($0.state) })
                Button { chosen.forEach { manager.pause($0.id) } } label: { Label("Pause", systemImage: "pause.fill") }
                    .disabled(!chosen.contains { [.running, .queued].contains($0.state) })
                Button { remove(selection) } label: { Label("Remove", systemImage: "trash") }
                    .disabled(chosen.isEmpty).help("Remove from the list. Finished files stay on disk.")
            }
        }
        .sheet(isPresented: $status.showingAdd) { AddView().environmentObject(manager) }
        .sheet(isPresented: $status.showingSetup) { SetupView().environmentObject(status).environmentObject(tools) }
    }

    private var subtitle: String {
        let speed = manager.speeds.values.reduce(0, +)
        let n = manager.items.filter { $0.state == .running }.count
        return n == 0 ? "" : "\(n) downloading, \(Format.speed(speed))"
    }

    private func row(_ f: Filter) -> some View {
        Label(f.title, systemImage: f.icon).badge(manager.items.filter(f.matches).count).tag(f)
    }

    private var list: some View {
        List(visible, selection: $selection) { item in
            DownloadRow(item: item, speed: manager.speeds[item.id])
                .listRowSeparator(.visible)
        }
        // Rows inserted while the list is on screen keep the default height, so it has to be the real one.
        .environment(\.defaultMinListRowHeight, DownloadRow.height + 8)
        .contextMenu(forSelectionType: UUID.self) { ids in menu(ids) } primaryAction: { ids in
            for i in manager.items where ids.contains(i.id) { open(i) }
        }
        .onDeleteCommand { remove(selection) }
    }

    @ViewBuilder private func menu(_ ids: Set<UUID>) -> some View {
        let items = manager.items.filter { ids.contains($0.id) }
        if let one = items.first, items.count == 1 {
            if one.state == .finished {
                Button("Open") { open(one) }
                Button("Show in Finder") { reveal(one) }
            }
            Button("Copy Link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(one.url.absoluteString, forType: .string) }
            Divider()
        }
        if items.contains(where: { [.running, .queued].contains($0.state) }) { Button("Pause") { ids.forEach(manager.pause) } }
        if items.contains(where: { [.paused, .failed].contains($0.state) }) { Button("Resume") { ids.forEach(manager.resume) } }
        if !items.isEmpty {
            Button("Remove from List") { remove(ids) }
            if items.contains(where: { $0.state == .finished }) {
                Button("Move File to Trash", role: .destructive) { ids.forEach { manager.remove($0, trashFile: true) }; selection.subtract(ids) }
            }
        }
    }

    private func remove(_ ids: Set<UUID>) { ids.forEach { manager.remove($0) }; selection.subtract(ids) }
    private func open(_ i: DownloadItem) { if i.state == .finished, let p = i.finalPath { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }
    private func reveal(_ i: DownloadItem) { if let p = i.finalPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } }

    private var empty: some View {
        ContentUnavailableView {
            Label(manager.items.isEmpty ? "No Downloads Yet" : "Nothing Here", systemImage: "arrow.down.to.line")
        } description: {
            Text(manager.items.isEmpty ? "Play a video in your browser and click the Downstream button on it, or add a link." : "No downloads match this view.")
        } actions: {
            if manager.items.isEmpty {
                Button("Add Link…") { status.showingAdd = true }.buttonStyle(.borderedProminent)
                Button("Set Up Browser Extension…") { status.showingSetup = true }
            }
        }
    }
}

enum Format {
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func speed(_ n: Double) -> String { bytes(Int64(n)) + "/s" }
    static func time(_ s: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated; f.maximumUnitCount = 2
        return f.string(from: max(1, s)) ?? ""
    }
}

struct DownloadRow: View {
    @EnvironmentObject var manager: DownloadManager
    let item: DownloadItem
    let speed: Double?
    static let height: CGFloat = 58

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Filter.category(item.kind == .file ? .of(item.filename) : .video).icon)
                .font(.title2).foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.filename).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                if item.state != .finished { ProgressBar(item: item).frame(height: 6) }
                Text(detail).font(.caption).foregroundStyle(item.state == .failed ? .red : .secondary)
                    .lineLimit(1).help(detail).monospacedDigit().textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button
        }
        .frame(height: DownloadRow.height)
    }

    private var detail: String {
        let size = item.total.map { "\(Format.bytes(item.received)) of \(Format.bytes($0))" } ?? Format.bytes(item.received)
        switch item.state {
        case .queued: return "Waiting"
        case .paused: return "Paused, \(size)"
        case .failed: return item.error ?? "Failed"
        case .finished: return "\(Format.bytes(item.received)), \(item.url.host ?? "")"
        case .running:
            if item.kind != .file, item.fraction == 1 { return "\(size), joining the pieces" }
            var parts = [item.received == 0 ? "Connecting" : size]
            if let speed, speed > 0 {
                parts.append(Format.speed(speed))
                if let total = item.total { parts.append("\(Format.time(Double(total - item.received) / speed)) left") }
                else if let f = item.fraction, f > 0.02 { parts.append("\(Format.time(Double(item.received) * (1 / f - 1) / speed)) left") }
            }
            return parts.joined(separator: ", ")
        }
    }

    @ViewBuilder private var button: some View {
        switch item.state {
        case .running, .queued: icon("pause.fill", "Pause") { manager.pause(item.id) }
        case .paused: icon("play.fill", "Resume") { manager.resume(item.id) }
        case .failed: icon("arrow.clockwise", "Try again") { manager.resume(item.id) }
        case .finished: icon("magnifyingglass", "Show in Finder") { if let p = item.finalPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } }
        }
    }
    private func icon(_ name: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(width: 18, height: 18) }.buttonStyle(.bordered).help(help).accessibilityLabel(help)
    }
}

/// Shows where in the file each connection is working, not just one overall bar.
struct ProgressBar: View {
    let item: DownloadItem
    var body: some View {
        Canvas { context, size in
            let shape = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            context.fill(shape, with: .color(.primary.opacity(0.1)))
            context.clip(to: shape)
            let color = item.state == .running ? Color.accentColor : .secondary
            if let total = item.total, total > 0, !item.segments.isEmpty {
                for s in item.segments where s.pos > s.start {
                    let x = size.width * Double(s.start) / Double(total)
                    context.fill(Path(CGRect(x: x, y: 0, width: size.width * Double(s.pos - s.start) / Double(total), height: size.height)), with: .color(color))
                }
            } else if let p = item.progress {
                context.fill(Path(CGRect(x: 0, y: 0, width: size.width * p, height: size.height)), with: .color(color))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(item.progress.map { "\(Int($0 * 100)) percent" } ?? "unknown")
    }
}
