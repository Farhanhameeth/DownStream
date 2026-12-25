import Foundation

struct DASHTrack {
    var id: String
    var isAudio: Bool
    var bandwidth: Int
    var height: Int?
    var resources: [HLSMedia.Resource]
    /// The track is one plain file rather than a list of segments.
    var isSingleFile: Bool
}

struct DASHManifest {
    var tracks: [DASHTrack] = []

    var video: [DASHTrack] { tracks.filter { !$0.isAudio }.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) } }
    var bestAudio: DASHTrack? { tracks.filter(\.isAudio).max { $0.bandwidth < $1.bandwidth } }

    init(data: Data, base: URL) throws {
        guard let root = (try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]))?.rootElement(), root.localName == "MPD" else {
            throw DownloadError("The server didn't return a valid video playlist. The link may have expired.")
        }
        if root.attr("type") == "dynamic" { throw DownloadError("This is a live stream that hasn't ended. Only finished videos can be downloaded.") }
        let periods = root.children(named: "Period")
        guard let period = periods.first else { throw DownloadError("The video playlist is empty.") }
        guard periods.count == 1 else { throw DownloadError("This video is split into several parts (often because of adverts), which isn't supported yet.") }
        let duration = Self.seconds(period.attr("duration")) ?? Self.seconds(root.attr("mediaPresentationDuration"))
        let periodBase = Self.base(period, Self.base(root, base))
        var protected = false

        for set in period.children(named: "AdaptationSet") {
            let setBase = Self.base(set, periodBase)
            for rep in set.children(named: "Representation") {
                let mime = rep.attr("mimeType") ?? set.attr("mimeType") ?? set.attr("contentType") ?? ""
                guard mime.hasPrefix("video") || mime.hasPrefix("audio") else { continue }
                if !set.children(named: "ContentProtection").isEmpty || !rep.children(named: "ContentProtection").isEmpty { protected = true; continue }
                let bandwidth = Int(rep.attr("bandwidth") ?? "") ?? 0
                let id = rep.attr("id") ?? "\(tracks.count)"
                let (resources, single) = try Self.resources([rep, set, period], base: Self.base(rep, setBase), id: id, bandwidth: bandwidth, duration: duration)
                guard !resources.isEmpty else { continue }
                tracks.append(DASHTrack(id: id, isAudio: mime.hasPrefix("audio"), bandwidth: bandwidth,
                                        height: Int(rep.attr("height") ?? set.attr("height") ?? ""), resources: resources, isSingleFile: single))
            }
        }
        if tracks.isEmpty { throw DownloadError(protected ? "This video is copy-protected (DRM), so it can't be downloaded." : "The video playlist is empty.") }
    }

    private static func base(_ e: XMLElement, _ parent: URL) -> URL {
        guard let s = e.children(named: "BaseURL").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else { return parent }
        return HLSPlaylist.resolve(s, parent) ?? parent
    }

    private static func resources(_ levels: [XMLElement], base: URL, id: String, bandwidth: Int, duration: Double?) throws -> ([HLSMedia.Resource], Bool) {
        let damaged = DownloadError("The video playlist is damaged.")
        var result: [HLSMedia.Resource] = []
        func add(_ s: String, range: String? = nil) throws {
            guard let url = s.isEmpty ? base : HLSPlaylist.resolve(s, base) else { throw damaged }
            var bytes: ClosedRange<Int64>?
            if let p = range?.split(separator: "-").compactMap({ Int64($0) }), p.count == 2, p[0] <= p[1] { bytes = p[0]...p[1] }
            result.append(.init(url: url, range: bytes, localName: String(format: "seg%06d.mp4", result.count)))
        }

        let templates = levels.flatMap { $0.children(named: "SegmentTemplate") }   // nearest level first
        if !templates.isEmpty {
            func value(_ name: String) -> String? { templates.lazy.compactMap { $0.attr(name) }.first }
            guard let media = value("media") else { throw damaged }
            let timescale = Double(value("timescale") ?? "1") ?? 1
            var number = Int(value("startNumber") ?? "1") ?? 1
            if let initial = value("initialization") { try add(expand(initial, id: id, bandwidth: bandwidth, number: 0, time: 0)) }
            if let timeline = templates.lazy.compactMap({ $0.children(named: "SegmentTimeline").first }).first {
                var time: Int64 = 0
                let entries = timeline.children(named: "S")
                for (i, s) in entries.enumerated() {
                    if let t = Int64(s.attr("t") ?? "") { time = t }
                    guard let d = Int64(s.attr("d") ?? ""), d > 0 else { throw damaged }
                    var repeats = Int(s.attr("r") ?? "0") ?? 0
                    if repeats < 0 {   // "until the next entry, or the end"
                        let end = i + 1 < entries.count ? Int64(entries[i + 1].attr("t") ?? "") : duration.map { Int64($0 * timescale) + (Int64(value("presentationTimeOffset") ?? "") ?? 0) }
                        repeats = max(0, Int((Double((end ?? time) - time) / Double(d)).rounded(.up)) - 1)
                    }
                    guard result.count + repeats < 200_000 else { throw damaged }
                    for _ in 0...repeats {
                        try add(expand(media, id: id, bandwidth: bandwidth, number: number, time: time))
                        number += 1; time += d
                    }
                }
            } else {
                guard let d = Double(value("duration") ?? ""), d > 0, timescale > 0, let duration else { throw damaged }
                let count = (duration * timescale / d - 1e-6).rounded(.up)
                guard count > 0, count < 200_000 else { throw damaged }
                for n in number..<(number + Int(count)) { try add(expand(media, id: id, bandwidth: bandwidth, number: n, time: Int64(Double(n - number) * d))) }
            }
            return (result, false)
        }
        if let list = levels.lazy.compactMap({ $0.children(named: "SegmentList").first }).first {
            if let i = list.children(named: "Initialization").first { try add(i.attr("sourceURL") ?? "", range: i.attr("range")) }
            for s in list.children(named: "SegmentURL") { try add(s.attr("media") ?? "", range: s.attr("mediaRange")) }
            return (result, false)
        }
        try add("")
        return (result, true)
    }

    /// Fills in $RepresentationID$, $Number%05d$ and friends.
    static func expand(_ template: String, id: String, bandwidth: Int, number: Int, time: Int64) -> String {
        var out = ""
        for (i, part) in template.components(separatedBy: "$").enumerated() {
            if i % 2 == 0 { out += part; continue }
            if part.isEmpty { out += "$"; continue }
            let pieces = part.split(separator: "%", maxSplits: 1)
            let value: String
            switch pieces[0] {
            case "RepresentationID": value = id
            case "Bandwidth": value = String(bandwidth)
            case "Number": value = String(number)
            case "Time": value = String(time)
            default: out += "$\(part)$"; continue
            }
            let width = pieces.count > 1 ? min(20, Int(pieces[1].filter(\.isNumber)) ?? 0) : 0
            out += String(repeating: "0", count: max(0, width - value.count)) + value
        }
        return out
    }

    /// Parses ISO 8601 durations such as PT1H2M3.5S.
    static func seconds(_ iso: String?) -> Double? {
        guard let iso, iso.hasPrefix("P") else { return nil }
        var number = "", total = 0.0
        for c in iso {
            if c.isNumber || c == "." { number.append(c); continue }
            let v = Double(number) ?? 0
            number = ""
            switch c { case "D": total += v * 86400; case "H": total += v * 3600; case "M": total += v * 60; case "S": total += v; default: break }
        }
        return total > 0 ? total : nil
    }
}

private extension XMLElement {
    func attr(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    func children(named name: String) -> [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name } }
}
