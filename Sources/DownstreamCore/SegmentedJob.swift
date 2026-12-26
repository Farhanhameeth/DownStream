import Foundation

enum JobEvent {
    case named(String)
    case progress(JobSnapshot)
    /// The URL turned out to be a stream playlist rather than a plain file.
    case isStream(MediaKind)
    case finished(URL)
    case failed(String)
}

struct JobSnapshot {
    var received: Int64
    var total: Int64?
    var fraction: Double?
    var segments: [Segment] = []
    var etag: String?
    var supportsRanges = false
}

protocol Job: AnyObject {
    func start()
    /// Stops all work and returns the final state. No events are delivered afterwards.
    func stop() -> JobSnapshot
}

/// Downloads one file over several connections. When a connection finishes its range it takes over half
/// of the largest range still in flight, so every connection stays busy until the end.
/// All state is confined to `queue`.
final class SegmentedJob: NSObject, Job, URLSessionDataDelegate {
    private let item: DownloadItem
    private let maxConnections: Int
    private let emit: (JobEvent) -> Void
    private let queue = DispatchQueue(label: "downstream.segmented")
    private var session: URLSession!
    private var fd: Int32 = -1

    private var segments: [Segment]
    private var active: [Int: Int] = [:]      // task identifier -> segment index
    private var tasks: [Int: URLSessionTask] = [:]
    private var total: Int64?
    private var etag: String?
    private var ranges: Bool
    private var name: String
    private var target: Int
    private var failures = 0
    private var resets = 0
    private var retryPending = false
    private var stopped = false
    private var timer: DispatchSourceTimer?

    static let minimumSplit: Int64 = 1 << 20
    private static let unknownEnd = Int64.max - 1

    init(item: DownloadItem, connections: Int, emit: @escaping (JobEvent) -> Void) {
        self.item = item
        self.maxConnections = max(1, connections)
        self.emit = emit
        self.target = max(1, connections)
        self.segments = item.segments
        self.total = item.total
        self.etag = item.etag
        self.ranges = item.supportsRanges
        self.name = item.filename
        super.init()
        let ops = OperationQueue()
        ops.maxConcurrentOperationCount = 1
        ops.underlyingQueue = queue
        session = URLSession(configuration: HTTPContext.sessionConfiguration(connections: maxConnections), delegate: self, delegateQueue: ops)
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            let part = Files.partURL(item)
            let hadPart = FileManager.default.fileExists(atPath: part.path)
            if !hadPart || !ranges || segments.isEmpty { segments = [Segment(start: 0, pos: 0, end: Self.unknownEnd)]; total = nil; etag = nil; ranges = false }
            fd = open(part.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard fd >= 0 else { return fail("Can't write to \(item.folder.path): \(String(cString: strerror(errno)))") }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.5, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in guard let self, !self.stopped else { return }; self.emit(.progress(self.snapshot())) }
            t.resume()
            timer = t
            schedule()
        }
    }

    func stop() -> JobSnapshot {
        queue.sync {
            let s = snapshot()
            shutdown()
            return s
        }
    }

    private func snapshot() -> JobSnapshot {
        JobSnapshot(received: segments.reduce(0) { $0 + ($1.pos - $1.start) }, total: total, fraction: nil,
                    segments: segments.sorted { $0.start < $1.start }, etag: etag, supportsRanges: ranges)
    }

    private func shutdown() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        active.removeAll(); tasks.removeAll()
        session.invalidateAndCancel()
        if fd >= 0 { close(fd); fd = -1 }
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        emit(.progress(snapshot()))
        shutdown()
        emit(.failed(message))
    }

    // MARK: Scheduling

    private func schedule() {
        guard !stopped, !retryPending else { return }
        if segments.allSatisfy(\.isComplete) { return complete() }
        // Until the first response arrives we do not know the size or whether ranges work.
        let limit = ranges && total != nil ? target : 1
        while active.count < limit {
            let busy = Set(active.values)
            if let idle = segments.indices.first(where: { !busy.contains($0) && !segments[$0].isComplete }) {
                launch(idle)
            } else if let big = busy.max(by: { segments[$0].remaining < segments[$1].remaining }),
                      segments[big].remaining >= 2 * Self.minimumSplit {
                let middle = segments[big].pos + segments[big].remaining / 2
                segments.append(Segment(start: middle, pos: middle, end: segments[big].end))
                segments[big].end = middle - 1
                launch(segments.count - 1)
            } else { break }
        }
    }

    private func launch(_ index: Int) {
        let s = segments[index]
        let upper = s.end == Self.unknownEnd ? "" : String(s.end)
        let task = session.dataTask(with: item.context.request(item.url, range: "bytes=\(s.pos)-\(upper)"))
        active[task.taskIdentifier] = index
        tasks[task.taskIdentifier] = task
        task.resume()
    }

    private func drop(_ task: URLSessionTask) {
        active[task.taskIdentifier] = nil
        tasks[task.taskIdentifier] = nil
    }

    /// Start over because the file changed, or because the server stopped honouring ranges.
    private func reset() {
        resets += 1
        guard resets <= 2 else { return fail("The file keeps changing on the server, so it can't be downloaded reliably.") }
        let old = Array(tasks.values)
        active.removeAll(); tasks.removeAll()
        old.forEach { $0.cancel() }
        ftruncate(fd, 0)
        segments = [Segment(start: 0, pos: 0, end: Self.unknownEnd)]
        total = nil; etag = nil; ranges = false
        schedule()
    }

    private func connectionFailed(_ message: String, permanent: Bool) {
        if !active.isEmpty {
            // Other connections still work, so the server is probably limiting how many we may open.
            target = max(1, active.count)
            return
        }
        failures += 1
        if failures > (permanent ? 1 : 7) { return fail(message) }
        retryPending = true
        queue.asyncAfter(deadline: .now() + min(15, 0.5 * pow(2, Double(failures - 1)))) { [weak self] in
            self?.retryPending = false
            self?.schedule()
        }
    }

    private func complete() {
        fsync(fd)
        emit(.progress(snapshot()))
        let destination = Files.uniqueURL(folder: item.folder, name: name)
        shutdown()
        do {
            try FileManager.default.moveItem(at: Files.partURL(item), to: destination)
            emit(.finished(destination))
        } catch { emit(.failed("Couldn't save the finished file: \(error.localizedDescription)")) }
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(item.context.redirected(request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !stopped, let index = active[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        let status = http.statusCode
        guard status == 200 || status == 206 else {
            completionHandler(.cancel)
            drop(dataTask)
            if status == 416, total == nil { return emptyFile() }
            return connectionFailed(HTTPContext.describe(status: status), permanent: [400, 401, 403, 404, 410].contains(status))
        }
        let newTag = http.value(forHTTPHeaderField: "ETag")
        let isFirst = total == nil && segments.count == 1 && segments[0].pos == 0

        if isFirst {
            let mime = http.mimeType?.lowercased()
            if let kind = StreamDetector.kind(url: http.url ?? item.url, mime: mime) {
                completionHandler(.cancel)
                shutdown()
                try? FileManager.default.removeItem(at: Files.partURL(item))
                return emit(.isStream(kind))
            }
            if mime == "text/html", !["html", "htm"].contains(item.url.pathExtension.lowercased()) {
                completionHandler(.cancel)
                shutdown()
                try? FileManager.default.removeItem(at: Files.partURL(item))
                return emit(.isStream(.page))
            }
            if status == 206, let parsed = Self.contentRange(http), parsed.start == 0, let size = parsed.total {
                total = size
                ranges = true
                segments[0].end = size - 1
            } else if http.expectedContentLength >= 0 {
                total = http.expectedContentLength
                segments[0].end = http.expectedContentLength - 1
            }
            etag = newTag
            let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("filename") ?? false
            name = Files.resolveName(current: name, provisional: item.nameIsProvisional, suggested: http.suggestedFilename,
                                     disposition: disposition, mime: mime, url: http.url ?? item.url)
            emit(.named(name))
            if let total {
                if total == 0 { completionHandler(.cancel); drop(dataTask); return complete() }
                let free = (try? item.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
                if let free, free > 0, free < total {
                    completionHandler(.cancel)
                    let f = ByteCountFormatter()
                    return fail("Not enough disk space: this file needs \(f.string(fromByteCount: total)) and \(f.string(fromByteCount: free)) is free.")
                }
            }
            completionHandler(.allow)
            return schedule()
        }

        // A resumed or additional range must continue exactly the file we already have.
        let parsed = Self.contentRange(http)
        guard status == 206, let parsed, parsed.start == segments[index].pos else {
            completionHandler(.cancel)
            drop(dataTask)
            return reset()
        }
        if (parsed.total != nil && parsed.total != total) || (etag != nil && newTag != nil && newTag != etag) {
            completionHandler(.cancel)
            drop(dataTask)
            return reset()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !stopped, let index = active[dataTask.taskIdentifier] else { return }
        let length = Int(min(Int64(data.count), segments[index].remaining))
        var written = 0
        let error: Int32 = data.withUnsafeBytes { raw in
            while written < length {
                let n = pwrite(fd, raw.baseAddress! + written, length - written, off_t(segments[index].pos) + off_t(written))
                if n < 0 { if errno == EINTR { continue }; return errno }
                written += n
            }
            return 0
        }
        segments[index].pos += Int64(written)
        if error != 0 { return fail(error == ENOSPC ? "The disk is full." : "Couldn't write the file: \(String(cString: strerror(error)))") }
        failures = 0
        if segments[index].isComplete {
            drop(dataTask)
            dataTask.cancel()   // the range may have been shortened by a split
            schedule()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !stopped, let index = active[task.taskIdentifier] else { return }
        drop(task)
        if error == nil, segments[index].end == Self.unknownEnd {
            total = segments[index].pos
            segments[index].end = segments[index].pos - 1
            return schedule()
        }
        if !ranges, segments[index].pos > 0 {
            // This server can't resume, so a retry has to start from the first byte.
            segments = [Segment(start: 0, pos: 0, end: Self.unknownEnd)]
            total = nil
            ftruncate(fd, 0)
        }
        connectionFailed(error?.localizedDescription ?? "The server closed the connection early.", permanent: false)
        schedule()
    }

    private func emptyFile() {
        total = 0
        segments[0].end = -1
        name = Files.sanitize(name)
        complete()
    }

    static func contentRange(_ http: HTTPURLResponse) -> (start: Int64, total: Int64?)? {
        guard let v = http.value(forHTTPHeaderField: "Content-Range"), v.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = v.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let start = Int64(parts[0].split(separator: "-").first ?? "") else { return nil }
        return (start, Int64(parts[1]))
    }
}
