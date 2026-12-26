import Foundation

public enum Files {
    /// Turns arbitrary remote text into a safe single path component.
    public static func sanitize(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines).union(.illegalCharacters)
        var s = raw.components(separatedBy: bad).joined(separator: " ")
        s = s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        while s.hasPrefix(".") || s.hasPrefix(" ") { s.removeFirst() }
        // APFS limits names to 255 bytes; leave room for " (n)" and ".part".
        let ext = (s as NSString).pathExtension
        let keepExt = !ext.isEmpty && ext.utf8.count <= 10
        var stem = keepExt ? (s as NSString).deletingPathExtension : s
        while stem.utf8.count > 200 { stem.removeLast() }
        stem = stem.trimmingCharacters(in: .whitespaces)
        if stem.isEmpty { stem = "download" }
        return keepExt ? "\(stem).\(ext)" : stem
    }

    public static func uniqueURL(folder: URL, name: String) -> URL {
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    private static let naming = NSLock()

    /// Moves a finished download into place. Choosing the name and moving happen as one step,
    /// so two downloads with the same name can finish together.
    static func place(_ file: URL, in folder: URL, name: String) throws -> URL {
        naming.lock(); defer { naming.unlock() }
        let destination = uniqueURL(folder: folder, name: name)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    static let mimeExtensions: [String: String] = [
        "video/mp4": "mp4", "video/webm": "webm", "video/quicktime": "mov", "video/x-matroska": "mkv",
        "video/x-flv": "flv", "video/ogg": "ogv", "video/mp2t": "ts", "video/x-m4v": "m4v",
        "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/ogg": "ogg",
        "audio/webm": "webm", "audio/wav": "wav", "audio/flac": "flac",
        "application/pdf": "pdf", "application/zip": "zip",
    ]

    /// Combines the caller's preferred name with what the server says about the file.
    static func resolveName(current: String, provisional: Bool, suggested: String?, disposition: Bool, mime: String?, url: URL) -> String {
        var name = provisional && (disposition || current == "download") ? (suggested ?? current) : current
        let urlExt = url.pathExtension.lowercased()
        let known = mime.flatMap { mimeExtensions[$0.lowercased()] }
        if (name as NSString).pathExtension.isEmpty || !looksLikeExtension((name as NSString).pathExtension) {
            let suggestedExt = suggested.map { ($0 as NSString).pathExtension } ?? ""
            let ext = known ?? (urlExt.isEmpty ? suggestedExt : urlExt)
            if !ext.isEmpty { name += "." + ext }
        }
        return sanitize(name)
    }

    /// "Episode 1. The start" has a path extension as far as NSString is concerned; it is not one.
    static func looksLikeExtension(_ s: String) -> Bool {
        (1...5).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } && s.contains(where: \.isLetter)
    }

    static func partURL(_ item: DownloadItem) -> URL { item.folder.appendingPathComponent(".\(item.id.uuidString).downstream-part") }

    static func workFolder(_ item: DownloadItem) -> URL { item.folder.appendingPathComponent(".\(item.id.uuidString).downstream-parts", isDirectory: true) }

    static func removePartials(_ item: DownloadItem) {
        try? FileManager.default.removeItem(at: partURL(item))
        try? FileManager.default.removeItem(at: workFolder(item))
    }
}
