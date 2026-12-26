import Foundation
import Combine

public struct AddRequest: Codable {
    public var url: URL
    public var title: String?
    public var filename: String?
    public var referer: String?
    public var userAgent: String?
    public var cookies: String?
    public var audioURL: URL?
    public var variantID: String?
    /// "file", "hls" or "dash"; worked out from the URL when absent.
    public var kind: MediaKind?
    public init(url: URL) { self.url = url }
}

@MainActor
public final class DownloadManager: ObservableObject {
    @Published public private(set) var items: [DownloadItem] = []
    @Published public private(set) var speeds: [UUID: Double] = [:]
    public var onFinish: ((DownloadItem) -> Void)?

    public struct Preferences: Codable {
        public var folder: URL
        public var connections = 8
        public var maxActive = 3
    }
    @Published public var preferences: Preferences { didSet { save(); pump() } }

    /// Whether anyone can see the window. Progress is published far less often when nobody can.
    public var displaying = true { didSet { if displaying && !oldValue { flush() } } }

    private var jobs: [UUID: (token: UUID, job: Job)] = [:] { didSet { keepAwake(!jobs.isEmpty) } }
    private var activity: NSObjectProtocol?
    /// Latest progress of each job, waiting to be published.
    private var pending: [UUID: JobSnapshot] = [:]
    private var lastFlush = Date.distantPast
    private var samples: [UUID: [(time: Date, bytes: Int64)]] = [:]
    private let store: URL
    private var saveDue: Date?

    private struct Saved: Codable { var items: [DownloadItem]; var preferences: Preferences }

    public init(stateFolder: URL, defaultDownloads: URL) {
        store = stateFolder.appendingPathComponent("downloads.json")
        preferences = Preferences(folder: defaultDownloads)
        try? FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: store) {
            if let saved = try? JSONDecoder().decode(Saved.self, from: data) {
                preferences = saved.preferences
                items = saved.items.map { var i = $0; if i.state == .running || i.state == .queued { i.state = .paused }; return i }
            } else {
                try? FileManager.default.moveItem(at: store, to: stateFolder.appendingPathComponent("downloads-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            }
        }
    }

    // MARK: Actions

    @discardableResult
    public func add(_ r: AddRequest) throws -> UUID {
        guard ["http", "https"].contains(r.url.scheme?.lowercased() ?? ""), r.url.host != nil else { throw DownloadError("Only http and https links can be downloaded.") }
        let kind = r.kind ?? StreamDetector.kind(url: r.url, mime: nil) ?? .file
        let given = [r.filename, r.title].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let last = r.url.lastPathComponent
        let name = given ?? (last.isEmpty || last == "/" ? "download" : last)
        var item = DownloadItem(url: r.url, kind: kind, filename: Files.sanitize(name), nameIsProvisional: given == nil, folder: preferences.folder)
        item.referer = r.referer; item.userAgent = r.userAgent; item.cookies = r.cookies
        item.audioURL = r.audioURL; item.variantID = r.variantID
        items.insert(item, at: 0)
        save(); pump()
        return item.id
    }

    public func pause(_ id: UUID) {
        guard let i = index(id), [.running, .queued].contains(items[i].state) else { return }
        halt(id)
        items[i].state = .paused
        save(); pump()
    }

    /// Resumes a paused download, or tries a failed one again.
    public func resume(_ id: UUID) {
        guard let i = index(id), [.paused, .failed].contains(items[i].state) else { return }
        items[i].state = .queued
        items[i].error = nil
        save(); pump()
    }

    public func remove(_ id: UUID, trashFile: Bool = false) {
        guard let i = index(id) else { return }
        halt(id)
        let item = items.remove(at: i)
        Files.removePartials(item)
        if trashFile, let path = item.finalPath { try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
        save(); pump()
    }

    public func pauseAll() {
        for item in items where item.state == .queued { items[index(item.id)!].state = .paused }
        for item in items where item.state == .running { pause(item.id) }
    }
    public func resumeAll() { for item in items.reversed() where item.state == .paused { resume(item.id) } }
    public func clearFinished() { items.removeAll { $0.state == .finished }; save() }

    public func shutdown() {
        for id in jobs.keys { halt(id); if let i = index(id) { items[i].state = .paused } }
        writeNow()
    }

    public func inspect(_ r: AddRequest) async throws -> StreamInfo {
        if (r.kind ?? StreamDetector.kind(url: r.url, mime: nil)) == .page { return try await PageVideo.inspect(r.url) }
        return try await StreamInspector.inspect(url: r.url, context: HTTPContext(referer: r.referer, userAgent: r.userAgent, cookies: r.cookies, cookieHost: r.url.host))
    }

    // MARK: Running

    public var isKeepingAwake: Bool { activity != nil }

    /// Holds off idle sleep while something is downloading. The display can still turn off.
    private func keepAwake(_ on: Bool) {
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Downloading files")
        } else if !on, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    /// Publishes all waiting progress in one go, so the window redraws once however many downloads are running.
    private func flush() {
        guard !pending.isEmpty else { return }
        lastFlush = Date()
        var newItems = items, newSpeeds = speeds
        for (id, s) in pending {
            guard let i = newItems.firstIndex(where: { $0.id == id }) else { continue }
            Self.apply(s, to: &newItems[i])
            if let first = samples[id]?.first, let last = samples[id]?.last, last.time.timeIntervalSince(first.time) > 0.3 {
                newSpeeds[id] = max(0, Double(last.bytes - first.bytes) / last.time.timeIntervalSince(first.time))
            }
        }
        pending = [:]
        items = newItems
        speeds = newSpeeds
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func halt(_ id: UUID) {
        guard let running = jobs.removeValue(forKey: id) else { return }
        let snapshot = running.job.stop()
        speeds[id] = nil; samples[id] = nil; pending[id] = nil
        if let i = index(id) { Self.apply(snapshot, to: &items[i]) }
    }

    private static func apply(_ s: JobSnapshot, to item: inout DownloadItem) {
        item.received = s.received
        item.total = s.total
        item.fraction = s.fraction
        item.segments = s.segments
        item.etag = s.etag
        item.supportsRanges = s.supportsRanges
    }

    private func pump() {
        while jobs.count < preferences.maxActive, let i = items.lastIndex(where: { $0.state == .queued }) {
            items[i].state = .running
            let item = items[i], token = UUID()
            let emit: (JobEvent) -> Void = { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event, id: item.id, token: token) } }
            }
            let job: Job
            switch item.kind {
            case .file: job = SegmentedJob(item: item, connections: preferences.connections, emit: emit)
            case .hls: job = HLSJob(item: item, connections: preferences.connections, emit: emit)
            case .page: job = PageJob(item: item, connections: preferences.connections, emit: emit)
            case .dash: job = DASHJob(item: item, connections: preferences.connections, emit: emit)
            }
            jobs[item.id] = (token, job)
            job.start()
        }
    }

    private func handle(_ event: JobEvent, id: UUID, token: UUID) {
        guard jobs[id]?.token == token, let i = index(id) else { return }
        switch event {
        case .named(let name):
            items[i].filename = name
            items[i].nameIsProvisional = false
        case .progress(let s):
            pending[id] = s
            var list = samples[id] ?? []
            let now = Date()
            list.append((now, s.received))
            list.removeAll { now.timeIntervalSince($0.time) > 3 }
            samples[id] = list
            guard now.timeIntervalSince(lastFlush) >= (displaying ? 0.45 : 5) else { return }
            flush()
            save(after: 5)
            return
        case .isStream(let kind):
            halt(id)
            items[i].kind = kind
            items[i].state = .queued
            items[i].segments = []
            pump()
        case .finished(let url):
            end(id)
            items[i].state = .finished
            items[i].filename = url.lastPathComponent
            items[i].finalPath = url.path
            items[i].segments = []
            items[i].fraction = nil
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 { items[i].received = size; items[i].total = size }
            items[i].cookies = nil
            onFinish?(items[i])
            pump()
        case .failed(let message):
            flush()
            end(id)
            items[i].state = .failed
            items[i].error = message
            pump()
        }
        save()
    }

    private func end(_ id: UUID) { jobs[id] = nil; speeds[id] = nil; samples[id] = nil; pending[id] = nil }

    // MARK: Persistence

    /// Progress alone can wait a few seconds: after a crash, a download only repeats what wasn't saved.
    private func save(after delay: TimeInterval = 1) {
        let due = Date().addingTimeInterval(delay)
        guard saveDue.map({ due < $0 }) ?? true else { return }
        saveDue = due
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { if self.saveDue == due { self.saveDue = nil; self.writeNow() } }
        }
    }

    private func writeNow() {
        guard let data = try? JSONEncoder().encode(Saved(items: items, preferences: preferences)) else { return }
        try? data.write(to: store, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
    }
}
