import Foundation

enum FFmpeg {
    static var path: String? {
        if let p = ProcessInfo.processInfo.environment["DOWNSTREAM_FFMPEG"] { return p }   // used by the tests
        let bundled = Bundle.main.url(forAuxiliaryExecutable: "ffmpeg")?.path
        return ([bundled].compactMap { $0 } + ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"])
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static let missing = "This copy of Downstream is missing ffmpeg. Download the app again."
}

/// Base for jobs built on Swift concurrency. Events stop the moment `stop()` returns.
class AsyncJob: Job {
    let item: DownloadItem
    let connections: Int
    private let sink: (JobEvent) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var task: Task<Void, Never>?
    private var process: Process?
    private var latest: JobSnapshot

    init(item: DownloadItem, connections: Int, emit: @escaping (JobEvent) -> Void) {
        self.item = item
        self.connections = max(1, connections)
        self.sink = emit
        self.latest = JobSnapshot(received: item.received, total: item.total, fraction: item.fraction)
    }

    func run() async throws -> URL { fatalError("subclass") }

    func start() {
        let t = Task.detached { [self] in
            do {
                let url = try await run()
                emit(.finished(url))
            } catch { emit(.failed(error.localizedDescription)) }
        }
        lock.withLock { task = t; if stopped { t.cancel() } }
    }

    func stop() -> JobSnapshot {
        lock.withLock {
            stopped = true
            task?.cancel()
            if let process, process.isRunning { process.terminate() }
            return latest
        }
    }

    func emit(_ event: JobEvent) {
        lock.withLock {
            guard !stopped else { return }
            if case .progress(let s) = event { latest = s }
            sink(event)
        }
    }

    /// Starts a helper process that `stop()` will end.
    func launch(_ p: Process) throws {
        try lock.withLock {
            if stopped { throw CancellationError() }
            try p.run()
            process = p
        }
    }

    /// Runs ffmpeg and throws its last error line if it fails.
    func ffmpeg(_ arguments: [String], onTime: ((Double) -> Void)? = nil) async throws {
        guard let path = FFmpeg.path else { throw DownloadError(FFmpeg.missing) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-progress", "pipe:1"] + arguments
        let out = Pipe()
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("downstream-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        p.standardOutput = out
        p.standardError = try FileHandle(forWritingTo: log)
        out.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("out_time_us=") {
                if let us = Double(line.dropFirst(12)) { onTime?(us / 1e6) }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            p.terminationHandler = { _ in c.resume() }
            lock.withLock {
                if stopped { p.terminationHandler = nil; c.resume(throwing: CancellationError()); return }
                do { try p.run(); process = p } catch { p.terminationHandler = nil; c.resume(throwing: error) }
            }
        }
        try Task.checkCancellation()
        guard p.terminationStatus == 0 else {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw DownloadError("Couldn't put the video together: \(text.split(separator: "\n").last.map(String.init) ?? "ffmpeg failed")")
        }
    }

    func fetch(_ jobs: [(HLSMedia.Resource, URL)], _ fetcher: Fetcher) async throws {
        var done = 0, bytes: Int64 = 0, pending: [(HLSMedia.Resource, URL)] = []
        for job in jobs {   // pieces kept from an earlier, paused run
            if let size = (try? FileManager.default.attributesOfItem(atPath: job.1.path))?[.size] as? Int64 { done += 1; bytes += size }
            else { pending.append(job) }
        }
        func report() { emit(.progress(JobSnapshot(received: bytes, total: nil, fraction: Double(done) / Double(jobs.count)))) }
        report()
        try await withThrowingTaskGroup(of: Int64.self) { group in
            var next = pending.makeIterator()
            func add() {
                guard let (resource, file) = next.next() else { return }
                group.addTask {
                    let (data, _) = try await fetcher.data(resource.url, range: resource.range)
                    try data.write(to: file, options: .atomic)
                    return Int64(data.count)
                }
            }
            for _ in 0..<connections { add() }
            while let size = try await group.next() {
                done += 1; bytes += size
                report()
                add()
            }
        }
    }

    static func join(_ files: [URL], into output: URL) throws {
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        for file in files { try autoreleasepool { try handle.write(contentsOf: Data(contentsOf: file)) } }
    }

    func save(_ temporary: URL, extension ext: String) throws -> URL {
        var stem = item.filename
        if Files.looksLikeExtension((stem as NSString).pathExtension) { stem = (stem as NSString).deletingPathExtension }
        let destination = Files.uniqueURL(folder: item.folder, name: Files.sanitize(stem + "." + ext))
        try FileManager.default.moveItem(at: temporary, to: destination)
        Files.removePartials(item)
        return destination
    }
}

/// Downloads every piece of an HLS stream, then joins them without re-encoding.
final class HLSJob: AsyncJob {
    override func run() async throws -> URL {
        let fetcher = Fetcher(context: item.context, connections: connections)
        defer { fetcher.invalidate() }

        var audioURL = item.audioURL
        var (video, master) = try await load(item.url, fetcher)
        if let best = master?.first {
            audioURL = best.audioURL
            (video, _) = try await load(best.url, fetcher)
        }
        guard let video else { throw DownloadError("The video playlist is damaged.") }
        var tracks = [("video", video)]
        if let audioURL, let audio = try await load(audioURL, fetcher).0 { tracks.append(("audio", audio)) }

        let simple = tracks.count == 1 && !video.isEncrypted
        guard simple || FFmpeg.path != nil else { throw DownloadError(FFmpeg.missing) }

        let work = Files.workFolder(item)
        var jobs: [(HLSMedia.Resource, URL)] = []
        for (name, media) in tracks {
            let folder = work.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try media.localLines.joined(separator: "\n").write(to: folder.appendingPathComponent("index.m3u8"), atomically: true, encoding: .utf8)
            jobs += media.resources.map { ($0, folder.appendingPathComponent($0.localName)) }
        }
        try await fetch(jobs, fetcher)

        let folder = work.appendingPathComponent("video", isDirectory: true)
        if FFmpeg.path != nil {
            let output = work.appendingPathComponent("output.mp4")
            var arguments: [String] = []
            for (name, _) in tracks {
                // Only local files: nothing in a playlist can make ffmpeg touch the network.
                arguments += ["-protocol_whitelist", "file,crypto", "-allowed_extensions", "ALL", "-i", work.appendingPathComponent("\(name)/index.m3u8").path]
            }
            arguments += tracks.count == 2 ? ["-map", "0:v:0", "-map", "1:a:0"] : ["-map", "0:v:0?", "-map", "0:a:0?"]
            try await ffmpeg(arguments + ["-c", "copy", "-movflags", "+faststart", output.path])
            return try save(output, extension: "mp4")
        }
        let output = work.appendingPathComponent("output.\(video.segmentExtension)")
        try Self.join(video.resources.map { folder.appendingPathComponent($0.localName) }, into: output)
        return try save(output, extension: video.segmentExtension)
    }

    private func load(_ url: URL, _ fetcher: Fetcher) async throws -> (HLSMedia?, [HLSVariant]?) {
        let (data, final) = try await fetcher.data(url)
        switch try HLSPlaylist.parse(String(decoding: data, as: UTF8.self), base: final) {
        case .master(let v): return (nil, v)
        case .media(let m): return (m, nil)
        }
    }
}

/// Downloads the chosen DASH video track and the best audio track, then joins them without re-encoding.
final class DASHJob: AsyncJob {
    override func run() async throws -> URL {
        guard FFmpeg.path != nil else { throw DownloadError(FFmpeg.missing) }
        let fetcher = Fetcher(context: item.context, connections: connections)
        defer { fetcher.invalidate() }
        let (data, final) = try await fetcher.data(item.url)
        let manifest = try DASHManifest(data: data, base: final)
        let video = manifest.video.first { $0.id == item.variantID } ?? manifest.video.first
        let tracks = [video, manifest.bestAudio].compactMap { $0 }

        let work = Files.workFolder(item)
        var jobs: [(HLSMedia.Resource, URL)] = [], inputs: [(URL, [URL])] = []
        for (i, track) in tracks.enumerated() {
            let folder = work.appendingPathComponent("track\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let resources = track.isSingleFile ? try await fetcher.split(track.resources[0]) : track.resources
            let files = resources.map { folder.appendingPathComponent($0.localName) }
            jobs += zip(resources, files)
            inputs.append((work.appendingPathComponent("track\(i).mp4"), files))
        }
        try await fetch(jobs, fetcher)
        // Fragments of one track are, joined end to end, a complete file.
        for (output, files) in inputs { try Self.join(files, into: output) }

        let arguments = inputs.flatMap { ["-protocol_whitelist", "file", "-i", $0.0.path] }
            + inputs.indices.flatMap { ["-map", "\($0)"] } + ["-c", "copy"]
        do {
            let output = work.appendingPathComponent("output.mp4")
            try await ffmpeg(arguments + ["-movflags", "+faststart", output.path])
            return try save(output, extension: "mp4")
        } catch is CancellationError { throw CancellationError() } catch {
            // MP4 can't hold every codec; Matroska can.
            let output = work.appendingPathComponent("output.mkv")
            try await ffmpeg(arguments + [output.path])
            return try save(output, extension: "mkv")
        }
    }
}

enum StreamInspector {
    static func inspect(url: URL, context: HTTPContext) async throws -> StreamInfo {
        let fetcher = Fetcher(context: context)
        defer { fetcher.invalidate() }
        let (data, final) = try await fetcher.data(url, attempts: 2)
        if String(decoding: data.prefix(4096), as: UTF8.self).contains("<MPD") {
            let variants = try DASHManifest(data: data, base: final).video.map { HLSVariant(url: url, bandwidth: $0.bandwidth, height: $0.height, id: $0.id) }
            return StreamInfo(isMaster: true, variants: variants)
        }
        switch try HLSPlaylist.parse(String(decoding: data, as: UTF8.self), base: final) {
        case .master(let v): return StreamInfo(isMaster: true, variants: v)
        case .media: return StreamInfo(isMaster: false, variants: [])
        }
    }
}
