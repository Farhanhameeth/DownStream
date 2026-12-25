import Foundation

enum StreamDetector {
    static func kind(url: URL, mime: String?) -> MediaKind? {
        if PageVideo.isKnownSite(url) { return .page }
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mime ?? "") { return .hls }
        if ext == "mpd" || mime == "application/dash+xml" { return .dash }
        return nil
    }
}

public struct HLSVariant: Codable, Equatable {
    public var url: URL
    public var bandwidth: Int
    public var height: Int?
    public var audioURL: URL?
    /// Identifies a DASH representation inside its manifest.
    public var id: String?
    public var label: String {
        if id == "audio" { return "Audio only" }
        if id == "best" { return "Best quality" }
        if let height { return "\(height)p" }
        return bandwidth > 0 ? "\(bandwidth / 1000) kbps" : "Stream"
    }
}

enum HLSPlaylist {
    case master([HLSVariant])
    case media(HLSMedia)

    static func parse(_ text: String, base: URL) throws -> HLSPlaylist {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.first?.replacingOccurrences(of: "\u{FEFF}", with: "").hasPrefix("#EXTM3U") == true else { throw DownloadError("The server didn't return a valid video playlist. The link may have expired.") }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) { return .master(try parseMaster(lines, base: base)) }
        return .media(try HLSMedia(lines: lines, base: base))
    }

    static func attributes(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var result: [String: String] = [:], key = "", value = "", inValue = false, quoted = false
        for c in line[line.index(after: colon)...] {
            if c == "\"" { quoted.toggle() }
            else if c == "," && !quoted { result[key.trimmingCharacters(in: .whitespaces)] = value; key = ""; value = ""; inValue = false }
            else if c == "=" && !inValue { inValue = true }
            else if inValue { value.append(c) } else { key.append(c) }
        }
        if !key.isEmpty { result[key.trimmingCharacters(in: .whitespaces)] = value }
        return result
    }

    private static func parseMaster(_ lines: [String], base: URL) throws -> [HLSVariant] {
        var audio: [String: (url: URL, isDefault: Bool)] = [:]
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            let a = attributes(line)
            guard a["TYPE"] == "AUDIO", let group = a["GROUP-ID"], let uri = a["URI"], let url = resolve(uri, base) else { continue }
            let isDefault = a["DEFAULT"] == "YES"
            if audio[group] == nil || (isDefault && audio[group]?.isDefault == false) { audio[group] = (url, isDefault) }
        }
        var variants: [HLSVariant] = [], pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") { pending = attributes(line) }
            else if !line.hasPrefix("#"), let a = pending {
                pending = nil
                guard let url = resolve(line, base) else { continue }
                let height = a["RESOLUTION"]?.lowercased().split(separator: "x").last.flatMap { Int($0) }
                let v = HLSVariant(url: url, bandwidth: Int(a["BANDWIDTH"] ?? "") ?? 0, height: height, audioURL: a["AUDIO"].flatMap { audio[$0]?.url })
                if !variants.contains(where: { $0.url == v.url }) { variants.append(v) }
            }
        }
        guard !variants.isEmpty else { throw DownloadError("The video playlist is empty.") }
        return variants.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }
    }

    /// Playlists come from the web, so only web URLs are acceptable inside them.
    static func resolve(_ s: String, _ base: URL) -> URL? {
        guard let u = URL(string: s, relativeTo: base)?.absoluteURL, ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }
}

struct HLSMedia {
    struct Resource { var url: URL; var range: ClosedRange<Int64>?; var localName: String }

    var resources: [Resource] = []
    /// The same playlist, rewritten to point at the local copies.
    var localLines: [String] = []
    var isEncrypted = false
    var hasInit = false
    var segmentExtension = "ts"

    init(lines: [String], base: URL) throws {
        guard lines.contains("#EXT-X-ENDLIST") || lines.contains("#EXT-X-PLAYLIST-TYPE:VOD") else {
            throw DownloadError("This is a live stream that hasn't ended. Only finished videos can be downloaded.")
        }
        hasInit = lines.contains { $0.hasPrefix("#EXT-X-MAP:") }
        var range: ClosedRange<Int64>?, nextOffset: Int64 = 0, keys = 0, inits = 0, segments = 0

        func parseRange(_ s: String) -> ClosedRange<Int64>? {
            let p = s.split(separator: "@")
            guard let n = p.first.flatMap({ Int64($0) }), n > 0 else { return nil }
            let offset = p.count > 1 ? (Int64(p[1]) ?? 0) : nextOffset
            guard offset >= 0, n <= Int64.max - offset else { return nil }
            return offset...(offset + n - 1)
        }

        for line in lines {
            if line.hasPrefix("#EXT-X-KEY:") {
                let a = HLSPlaylist.attributes(line), method = a["METHOD"] ?? "NONE"
                if method == "NONE" { localLines.append("#EXT-X-KEY:METHOD=NONE"); continue }
                guard method == "AES-128", (a["KEYFORMAT"] ?? "identity") == "identity", let url = HLSPlaylist.resolve(a["URI"] ?? "", base) else {
                    throw DownloadError("This video is copy-protected (DRM), so it can't be downloaded.")
                }
                isEncrypted = true
                let name = "key\(keys).bin"; keys += 1
                resources.append(Resource(url: url, range: nil, localName: name))
                let iv = a["IV"].map { $0.allSatisfy { $0.isHexDigit || $0 == "x" || $0 == "X" } ? ",IV=\($0)" : "" } ?? ""
                localLines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"\(name)\"\(iv)")
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = HLSPlaylist.attributes(line)
                guard let url = HLSPlaylist.resolve(a["URI"] ?? "", base) else { throw DownloadError("The video playlist is damaged.") }
                let name = "init\(inits).mp4"; inits += 1
                resources.append(Resource(url: url, range: a["BYTERANGE"].flatMap(parseRange), localName: name))
                localLines.append("#EXT-X-MAP:URI=\"\(name)\"")
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                range = parseRange(String(line.dropFirst(17)))
            } else if !line.hasPrefix("#") {
                guard let url = HLSPlaylist.resolve(line, base) else { throw DownloadError("The video playlist is damaged.") }
                if segments == 0 {
                    let ext = url.pathExtension.lowercased()
                    segmentExtension = hasInit ? "mp4" : (["aac", "mp3", "ac3", "ec3"].contains(ext) ? ext : "ts")
                }
                let name = String(format: "seg%06d.%@", segments, segmentExtension); segments += 1
                resources.append(Resource(url: url, range: range, localName: name))
                nextOffset = range.map { $0.upperBound + 1 } ?? 0
                range = nil
                localLines.append(name)
            } else if ["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXTINF", "#EXT-X-DISCONTINUITY", "#EXT-X-ENDLIST"]
                        .contains(where: { line == $0 || line.hasPrefix($0 + ":") }) {
                localLines.append(line)
            }
        }
        if localLines.last != "#EXT-X-ENDLIST" { localLines.append("#EXT-X-ENDLIST") }
        guard segments > 0 else { throw DownloadError("The video playlist is empty.") }
    }
}

public struct StreamInfo: Codable {
    public var isMaster: Bool
    public var variants: [HLSVariant]
}
