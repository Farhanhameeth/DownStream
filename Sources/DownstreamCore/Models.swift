import Foundation

public enum MediaKind: String, Codable { case file, hls, dash, page }

public enum DownloadState: String, Codable { case queued, running, paused, finished, failed }

/// A contiguous byte range. `pos` is the next byte to write, `end` is inclusive.
public struct Segment: Codable, Equatable {
    public var start: Int64
    public var pos: Int64
    public var end: Int64
    public init(start: Int64, pos: Int64, end: Int64) { self.start = start; self.pos = pos; self.end = end }
    public var isComplete: Bool { pos > end }
    public var remaining: Int64 { max(0, end - pos + 1) }
}

public struct DownloadItem: Identifiable, Codable {
    public var id = UUID()
    public var url: URL
    public var kind: MediaKind
    public var filename: String
    /// True until the server has had a chance to supply a better name.
    public var nameIsProvisional: Bool
    public var folder: URL
    public var state: DownloadState = .queued
    public var received: Int64 = 0
    public var total: Int64?
    /// 0...1, used by streams where the byte total is not known in advance.
    public var fraction: Double?
    public var segments: [Segment] = []
    public var etag: String?
    public var supportsRanges = false
    public var audioURL: URL?
    public var variantID: String?
    public var referer: String?
    public var userAgent: String?
    public var added = Date()
    public var error: String?
    public var finalPath: String?
    /// Session cookies: deliberately absent from CodingKeys so they are never written to disk.
    public var cookies: String?

    enum CodingKeys: String, CodingKey {
        case id, url, kind, filename, nameIsProvisional, folder, state, received, total, fraction
        case segments, etag, supportsRanges, audioURL, variantID, referer, userAgent, added, error, finalPath
    }

    public var progress: Double? {
        if state == .finished { return 1 }
        if let fraction { return fraction }
        if let total, total > 0 { return min(1, Double(received) / Double(total)) }
        return nil
    }

    var context: HTTPContext {
        HTTPContext(referer: referer, userAgent: userAgent, cookies: cookies, cookieHost: url.host)
    }
}

public enum Category: String, CaseIterable, Identifiable {
    case video = "Video", audio = "Audio", documents = "Documents", archives = "Apps & Archives", other = "Other"
    public var id: String { rawValue }

    public static func of(_ filename: String) -> Category {
        switch (filename as NSString).pathExtension.lowercased() {
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "ts", "flv", "mpg", "mpeg": return .video
        case "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus": return .audio
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "epub", "pages", "numbers", "key": return .documents
        case "dmg", "pkg", "zip", "gz", "tgz", "xz", "bz2", "7z", "rar", "tar", "iso", "app": return .archives
        default: return .other
        }
    }
}

public struct DownloadError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
