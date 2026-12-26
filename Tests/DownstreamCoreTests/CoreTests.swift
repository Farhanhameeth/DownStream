import XCTest
@testable import DownstreamCore

final class CoreTests: XCTestCase {
    let base = URL(string: "https://cdn.example.com/a/b/index.m3u8")!

    func testFilenames() {
        XCTAssertEqual(Files.sanitize("../../etc/passwd"), "etc passwd")
        XCTAssertEqual(Files.sanitize("a/b:c\u{0}d.mp4"), "a b c d.mp4")
        XCTAssertEqual(Files.sanitize("..."), "download")
        XCTAssertLessThanOrEqual(Files.sanitize(String(repeating: "é", count: 400) + ".mp4").utf8.count, 210)
        let u = URL(string: "https://x.com/v?id=1")!
        XCTAssertEqual(Files.resolveName(current: "Episode 1. The start", provisional: false, suggested: "v.mp4", disposition: false, mime: "video/mp4", url: u), "Episode 1. The start.mp4")
        XCTAssertEqual(Files.resolveName(current: "v", provisional: true, suggested: "real.zip", disposition: true, mime: nil, url: u), "real.zip")
    }

    func testSameNameFinishingTogether() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let parts = (0..<40).map { folder.appendingPathComponent(".part\($0)") }
        for p in parts { try Data(p.lastPathComponent.utf8).write(to: p) }
        DispatchQueue.concurrentPerform(iterations: parts.count) { _ = try? Files.place(parts[$0], in: folder, name: "clip.mp4") }
        let saved = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.filter { $0.lastPathComponent.hasPrefix("clip") }.count, 40)
        XCTAssertEqual(Set(try saved.map { try Data(contentsOf: $0) }).count, 40)
    }

    func testMaster() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English, main",DEFAULT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d,mp4a.40",AUDIO="aud"
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,AUDIO="aud"
        /hi.m3u8
        """
        guard case .master(let v) = try HLSPlaylist.parse(text, base: base) else { return XCTFail() }
        XCTAssertEqual(v.map(\.label), ["1080p", "360p"])
        XCTAssertEqual(v[0].url.absoluteString, "https://cdn.example.com/hi.m3u8")
        XCTAssertEqual(v[1].audioURL?.absoluteString, "https://cdn.example.com/a/b/audio.m3u8")
    }

    func testMediaByteRangesAndHostileURLs() throws {
        let ok = "#EXTM3U\n#EXTINF:4,\n#EXT-X-BYTERANGE:100@50\nf.ts\n#EXTINF:4,\n#EXT-X-BYTERANGE:20\nf.ts\n#EXT-X-ENDLIST"
        guard case .media(let m) = try HLSPlaylist.parse(ok, base: base) else { return XCTFail() }
        XCTAssertEqual(m.resources.map(\.range), [50...149, 150...169])
        XCTAssertThrowsError(try HLSPlaylist.parse("#EXTM3U\n#EXTINF:4,\nfile:///etc/passwd\n#EXT-X-ENDLIST", base: base))
    }

    func testProtectedAndLiveAreRefused() {
        func message(_ s: String) -> String { do { _ = try HLSPlaylist.parse(s, base: base); return "" } catch { return error.localizedDescription } }
        XCTAssertTrue(message("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://k\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST").contains("DRM"))
        XCTAssertTrue(message("#EXTM3U\n#EXTINF:4,\na.ts").contains("live"))
    }

    func testDASH() throws {
        let xml = """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S"><Period>
        <AdaptationSet mimeType="video/mp4"><SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="$RepresentationID$/i.mp4" media="$RepresentationID$/$Number%03d$.m4s"/>
        <Representation id="v1" bandwidth="1000" height="360"/><Representation id="v2" bandwidth="2000" height="720"/></AdaptationSet>
        <AdaptationSet mimeType="audio/mp4"><Representation id="a" bandwidth="1"><SegmentTemplate media="a-$Time$.m4s"><SegmentTimeline><S t="5" d="2" r="2"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet>
        </Period></MPD>
        """
        let m = try DASHManifest(data: Data(xml.utf8), base: base)
        XCTAssertEqual(m.video.map(\.id), ["v2", "v1"])
        XCTAssertEqual(m.video[0].resources.map(\.url.lastPathComponent), ["i.mp4", "001.m4s", "002.m4s", "003.m4s"])
        XCTAssertEqual(m.bestAudio?.resources.map(\.url.lastPathComponent), ["a-5.m4s", "a-7.m4s", "a-9.m4s"])
        let drm = xml.replacingOccurrences(of: "<SegmentTemplate timescale", with: "<ContentProtection/><SegmentTemplate timescale").replacingOccurrences(of: "<AdaptationSet mimeType=\"audio/mp4\">", with: "<AdaptationSet mimeType=\"audio/mp4\"><ContentProtection/>")
        XCTAssertThrowsError(try DASHManifest(data: Data(drm.utf8), base: base))
    }

    func testCookiesStayWithTheirHost() {
        let c = HTTPContext(referer: nil, userAgent: nil, cookies: "s=1", cookieHost: "a.com")
        XCTAssertEqual(c.request(URL(string: "https://a.com/x")!).value(forHTTPHeaderField: "Cookie"), "s=1")
        XCTAssertNil(c.request(URL(string: "https://b.com/x")!).value(forHTTPHeaderField: "Cookie"))
        var r = c.request(URL(string: "https://a.com/x")!); r.url = URL(string: "https://b.com/y")!
        XCTAssertNil(c.redirected(r).value(forHTTPHeaderField: "Cookie"))
    }

    func testServerTrustsOnlyTheExtension() {
        func req(_ origin: String?, host: String = "127.0.0.1:9") -> LocalServer.Request { .init(method: "POST", path: "/", headers: ["host": host].merging(origin.map { ["origin": $0] } ?? [:]) { a, _ in a }, body: Data()) }
        XCTAssertTrue(LocalServer.isTrusted(req(LocalServer.origin), port: 9))
        XCTAssertFalse(LocalServer.isTrusted(req("https://evil.com"), port: 9))
        XCTAssertFalse(LocalServer.isTrusted(req(nil), port: 9))
        XCTAssertFalse(LocalServer.isTrusted(req(LocalServer.origin, host: "evil.com:9"), port: 9))
    }

    func testPageVideos() throws {
        let u = URL(string: "https://www.youtube.com/watch?v=x")!
        XCTAssertEqual(StreamDetector.kind(url: u, mime: nil), .page)
        XCTAssertFalse(PageVideo.isKnownSite(URL(string: "https://notyoutube.com/")!))
        let formats: [[String: Any]] = [["vcodec": "none", "acodec": "mp4a"], ["vcodec": "avc1", "height": 1920, "width": 1080], ["vcodec": "avc1", "height": 640, "width": 360]]
        XCTAssertEqual(try PageVideo.variants(["formats": formats], url: u).map(\.label), ["1080p", "360p", "Audio only"])
        XCTAssertThrowsError(try PageVideo.variants(["_type": "playlist", "entries": [[:], [:]]], url: u))
        XCTAssertThrowsError(try PageVideo.variants(["is_live": true], url: u))
        XCTAssertTrue(PageVideo.explain("ERROR: [x] This video is DRM protected").contains("DRM"))
    }

    func testChecksumLookup() {
        let h = String(repeating: "ab", count: 32)
        XCTAssertEqual(Release.checksum(in: "\(String(repeating: "cd", count: 32))  yt-dlp_macos\n\(h)  yt-dlp_macos.zip", for: "yt-dlp_macos.zip"), h)
        XCTAssertEqual(Release.checksum(in: "\(h) *deno.zip", for: "deno.zip"), h)
        XCTAssertNil(Release.checksum(in: "nothex  yt-dlp_macos.zip", for: "yt-dlp_macos.zip"))
    }

    func testCookiesAreNeverSaved() throws {
        var i = DownloadItem(url: base, kind: .hls, filename: "x", nameIsProvisional: false, folder: base)
        i.cookies = "secret-value"
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(i), as: UTF8.self).contains("secret-value"))
    }
}
