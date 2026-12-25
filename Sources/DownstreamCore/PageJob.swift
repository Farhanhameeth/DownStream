import Foundation

/// Runs a command-line tool, handing over its output line by line.
enum Tool {
    private static let lock = NSLock()
    private static var folders: [String: URL] = [:]
    /// Off in tests that need to behave like a Mac without Homebrew.
    static var searchesSystem = true
    /// Tools the app installed for itself: name to folder.
    static var managed: [String: URL] {
        get { lock.withLock { folders } }
        set { lock.withLock { folders = newValue } }
    }

    static func find(_ name: String) -> String? {
        if name == "yt-dlp", let p = ProcessInfo.processInfo.environment["DOWNSTREAM_YTDLP"] { return p }   // used by the tests
        let own = managed[name].map { [$0.appendingPathComponent(name).path] } ?? []
        return (own + (!searchesSystem ? [] : ["/opt/homebrew/bin/", "/usr/local/bin/", "/opt/local/bin/"]).map { $0 + name }).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `launch` starts the process, so that callers can hold on to it or refuse.
    static func run(_ path: String, _ arguments: [String], launch: @escaping (Process) throws -> Void, onLine: @escaping (String) -> Void) async throws -> (status: Int32, errors: String) {
        let p = Process(), out = Pipe()
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("downstream-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        // Apps opened from Finder get a bare PATH, which would hide the tools yt-dlp relies on.
        p.environment = ProcessInfo.processInfo.environment.merging(["PATH": managed.values.map { $0.path + ":" }.joined() + (searchesSystem ? "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:" : "") + "/usr/bin:/bin", "PYTHONUNBUFFERED": "1"]) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = try FileHandle(forWritingTo: log)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                do { try launch(p) } catch { return c.resume(throwing: error) }
                var buffer = Data()
                while case let data = out.fileHandleForReading.availableData, !data.isEmpty {
                    buffer.append(data)
                    guard buffer.last == 10 || data.contains(10) else { continue }
                    var lines = buffer.split(separator: 10, omittingEmptySubsequences: false)
                    buffer = Data(lines.removeLast())
                    for line in lines { onLine(String(decoding: line, as: UTF8.self)) }
                }
                if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
                p.waitUntilExit()
                c.resume()
            }
        }
        return (p.terminationStatus, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }
}

/// Sites such as YouTube that never expose a plain file or playlist are handled by yt-dlp, which knows each site's format.
enum PageVideo {
    static let missing = "Downstream is still setting up support for this site. Try again in a minute."
    static let common = ["--ignore-config", "--no-playlist", "--no-warnings"]

    static func isKnownSite(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["youtube.com", "youtu.be", "youtube-nocookie.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func inspect(_ url: URL) async throws -> StreamInfo {
        guard let path = Tool.find("yt-dlp") else { throw DownloadError(missing) }
        var json = ""
        let process = Holder()
        let result = try await Tool.run(path, common + ["--flat-playlist", "-J", "--", url.absoluteString], launch: { p in
            try p.run()
            process.value = p
            DispatchQueue.global().asyncAfter(deadline: .now() + 40) { if process.value?.isRunning == true { process.value?.terminate() } }
        }, onLine: { json += $0 })
        guard result.status == 0, let info = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { throw DownloadError(explain(result.errors)) }
        return StreamInfo(isMaster: true, variants: try variants(info, url: url))
    }

    private final class Holder: @unchecked Sendable { var value: Process? }

    static func variants(_ info: [String: Any], url: URL) throws -> [HLSVariant] {
        var info = info
        if info["_type"] as? String == "playlist" {
            let entries = info["entries"] as? [[String: Any]] ?? []
            guard entries.count == 1 else {
                throw DownloadError(entries.isEmpty ? "No downloadable video was found on that page." : "That page holds several videos. Open the one you want and try again.")
            }
            info = entries[0]
        }
        if info["is_live"] as? Bool == true { throw DownloadError("This is a live stream that hasn't ended. Only finished videos can be downloaded.") }
        let formats = info["formats"] as? [[String: Any]] ?? []
        // Sites describe quality by the shorter side, so a portrait 1080x1920 video is "1080p".
        let heights = Set(formats.compactMap { f -> Int? in
            guard f["vcodec"] as? String != "none", let h = f["height"] as? Int else { return nil }
            return min(h, f["width"] as? Int ?? h)
        }).filter { $0 >= 100 }
        var result = heights.sorted(by: >).map { HLSVariant(url: url, bandwidth: 0, height: $0, id: String($0)) }
        if result.isEmpty { result = [HLSVariant(url: url, bandwidth: 0, id: "best")] }
        if formats.contains(where: { ($0["acodec"] as? String).map { $0 != "none" } ?? false }) { result.append(HLSVariant(url: url, bandwidth: 0, id: "audio")) }
        return result
    }

    static func selection(_ variant: String?) -> [String] {
        if variant == "audio" { return ["-f", "ba[ext=m4a]/ba/b", "-x", "--audio-format", "m4a"] }
        let resolution = variant.flatMap { Int($0) }.map { "res:\($0)" } ?? "res"
        // At equal quality, prefer the codecs every Mac app can play.
        return ["-f", "bv*+ba/b", "-S", "\(resolution),vcodec:h264,acodec:aac", "--merge-output-format", "mp4/mkv"]
    }

    static func explain(_ errors: String) -> String {
        let line = errors.split(separator: "\n").last { $0.hasPrefix("ERROR:") }.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) } ?? ""
        let lower = line.lowercased()
        if lower.contains("drm") { return "This video is copy-protected (DRM), so it can't be downloaded." }
        if lower.contains("unsupported url") || lower.contains("no video") { return "No downloadable video was found on that page." }
        if line.isEmpty { return "The site took too long to answer. Try again." }
        return String(line.prefix(200)) + " Sites change often; Downstream updates its video support every few days."
    }
}

final class PageJob: AsyncJob {
    override func run() async throws -> URL {
        guard let tool = Tool.find("yt-dlp") else { throw DownloadError(PageVideo.missing) }
        guard let ffmpeg = FFmpeg.path else { throw DownloadError(FFmpeg.missing) }
        // Links added by hand have not been looked at yet; this refuses whole channels and live streams.
        if item.variantID == nil { _ = try await PageVideo.inspect(item.url) }

        let work = Files.workFolder(item)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var expected: Double?, finishedBytes = 0.0, best = 0.0, result: String?
        let arguments = PageVideo.common + PageVideo.selection(item.variantID) + [
            "--progress", "--newline", "--no-simulate", "-N", String(connections), "--ffmpeg-location", ffmpeg,
            "--progress-template", "download:DSP|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes,progress.total_bytes_estimate)s",
            "--print", "before_dl:DSI|%(filesize,filesize_approx)s|%(title)s", "--print", "after_move:DSF|%(filepath)s",
            "-P", work.path, "-o", "%(title).150B.%(ext)s", "--", item.url.absoluteString]

        let outcome = try await Tool.run(tool, arguments, launch: { [self] p in try launch(p) }, onLine: { [self] line in
            let f = line.components(separatedBy: "|")
            switch f[0] {
            case "DSI" where f.count >= 3:
                expected = Double(f[1])
                emit(.named(Files.sanitize(f[2...].joined(separator: "|"))))
            case "DSP" where f.count == 4:
                // Picture and sound arrive as separate files, one after the other.
                let bytes = finishedBytes + (Double(f[2]) ?? 0)
                if let total = expected ?? Double(f[3]), total > 0 { best = max(best, min(0.99, bytes / total)) }
                if f[1] == "finished" { finishedBytes = bytes }
                emit(.progress(JobSnapshot(received: Int64(bytes), total: nil, fraction: best)))
            case "DSF" where f.count >= 2: result = f[1...].joined(separator: "|")
            default: break
            }
        })
        try Task.checkCancellation()
        guard outcome.status == 0, let result else { throw DownloadError(PageVideo.explain(outcome.errors)) }
        let file = URL(fileURLWithPath: result)
        guard file.standardizedFileURL.path.hasPrefix(work.standardizedFileURL.path + "/") else { throw DownloadError("Couldn't save the finished file.") }
        let destination = Files.uniqueURL(folder: item.folder, name: Files.sanitize(file.lastPathComponent))
        try FileManager.default.moveItem(at: file, to: destination)
        Files.removePartials(item)
        return destination
    }
}
