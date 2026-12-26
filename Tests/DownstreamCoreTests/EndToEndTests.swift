import XCTest
import CryptoKit
@testable import DownstreamCore

/// Real downloads against scripts/test-server.mjs. Run with scripts/e2e.sh.
@MainActor
final class EndToEndTests: XCTestCase {
    var base = "", home: URL!, manager: DownloadManager!

    override func setUp() async throws {
        guard let b = ProcessInfo.processInfo.environment["DOWNSTREAM_TEST_SERVER"] else { throw XCTSkip("needs scripts/e2e.sh") }
        base = b
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("files"), withIntermediateDirectories: true)
        manager = fresh()
        manager.preferences.maxActive = 20
    }
    override func tearDown() async throws { manager?.shutdown(); if let home { try? FileManager.default.removeItem(at: home) } }

    func fresh() -> DownloadManager { DownloadManager(stateFolder: home.appendingPathComponent("state"), defaultDownloads: home.appendingPathComponent("files")) }
    func item(_ id: UUID) -> DownloadItem { manager.items.first { $0.id == id }! }
    func add(_ path: String, _ change: (inout AddRequest) -> Void = { _ in }) throws -> UUID { var r = AddRequest(url: URL(string: base + path)!); change(&r); return try manager.add(r) }
    func settle(_ id: UUID, _ seconds: Double = 40) async throws {
        let end = Date() + seconds
        while ![.finished, .failed].contains(item(id).state) { if Date() > end { return XCTFail("timed out: \(item(id))") }; try await Task.sleep(nanoseconds: 50_000_000) }
    }
    func digest(_ id: UUID) throws -> String { SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(item(id).finalPath, item(id).error ?? "")))).map { String(format: "%02x", $0) }.joined() }
    var expected: Data { var d = Data(); for i in stride(from: 0, to: 24 << 20, by: 32) { d.append(contentsOf: SHA256.hash(data: Data(String(i).utf8))) }; return d }
    func hash(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    func testFiles() async throws {
        let want = expected
        let whole = try ["/big.bin", "/noranges.bin", "/unknown.bin", "/limited.bin", "/flaky.bin"].map { try add($0) }
        let changing = try add("/changing.bin"), named = try add("/named"), empty = try add("/empty.bin")
        let cookie = try add("/cookie.bin") { $0.cookies = "s=1"; $0.referer = "https://site.test/" }
        let hop = try add("/hop") { $0.cookies = "s=1" }
        let missing = try add("/missing.bin"), page = try add("/page.html?x") , webpage = try add("/web")
        let started = Date()
        for id in whole { try await settle(id); XCTAssertEqual(try digest(id), hash(want), item(id).filename) }
        print("whole files took", Date().timeIntervalSince(started))
        for id in [changing, named, empty, cookie, hop, missing, page, webpage] { try await settle(id) }
        XCTAssertEqual(try digest(changing), hash(Data(want.reversed())))
        XCTAssertEqual(item(named).filename, "_report 1.pdf")   // path parts neutralised
        XCTAssertEqual(item(empty).received, 0); XCTAssertEqual(item(empty).state, .finished)
        XCTAssertEqual(item(cookie).state, .finished); XCTAssertEqual(item(hop).state, .finished, item(hop).error ?? "")
        XCTAssertEqual(item(missing).state, .failed); XCTAssertTrue(item(missing).error!.contains("404"))
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + "/stats")!)
        let stats = try JSONDecoder().decode([String: [String: Int]].self, from: data)
        XCTAssertGreaterThanOrEqual(stats["/big.bin"]!["max"]!, 6, "should use several connections")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("files").path).filter { $0.hasPrefix(".") && !$0.contains(missing.uuidString) && !$0.contains(webpage.uuidString) }
        XCTAssertEqual(leftovers, [])
    }

    func testPauseRelaunchResume() async throws {
        manager.preferences.connections = 2
        let id = try add("/big.bin")
        while item(id).received < 4 << 20 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(manager.isKeepingAwake)
        manager.pause(id)
        XCTAssertFalse(manager.isKeepingAwake)
        let before = item(id).received
        XCTAssertEqual(item(id).state, .paused)
        XCTAssertLessThan(before, 24 << 20)
        manager.shutdown()
        manager = fresh()   // as if the app had been quit and reopened
        XCTAssertEqual(item(id).received, before)
        manager.resume(id)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertGreaterThanOrEqual(item(id).received, before, "must continue, not restart")
        try await settle(id)
        XCTAssertEqual(try digest(id), hash(expected))
    }

    func testHiddenWindow() async throws {
        manager.displaying = false
        manager.preferences.connections = 2
        let id = try add("/big.bin")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(manager.isKeepingAwake)
        manager.pause(id)   // exact progress is recorded even though little was published
        XCTAssertGreaterThan(item(id).received, 0)
        manager.resume(id)
        try await settle(id)
        XCTAssertEqual(try digest(id), hash(expected))
        XCTAssertFalse(manager.isKeepingAwake, "the Mac may sleep again")
    }

    /// Uses scripts/fake-yt-dlp, which speaks yt-dlp's output format without touching the internet.
    func testPages() async throws {
        let info = try await manager.inspect(AddRequest(url: URL(string: "https://www.youtube.com/watch?v=ok")!))
        XCTAssertEqual(info.variants.map(\.label), ["1080p", "720p", "Audio only"])
        func page(_ s: String) throws -> UUID { try manager.add(AddRequest(url: URL(string: s)!)) }
        let good = try page("https://youtu.be/ok"), drm = try page("https://youtu.be/drm"), viaHTML = try add("/page.html".replacingOccurrences(of: ".html", with: ""))
        let paused = try page("https://youtu.be/slow")
        while item(paused).received == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        manager.pause(paused)
        for id in [good, drm, viaHTML] { try await settle(id) }
        // Both have the same title and either may finish first.
        XCTAssertEqual(Set([good, viaHTML].map { item($0).filename }), ["A clip with pipe.mp4", "A clip with pipe (1).mp4"], item(good).error ?? "")
        XCTAssertTrue(item(drm).error!.contains("DRM")); XCTAssertEqual(item(viaHTML).state, .finished, item(viaHTML).error ?? "")
        XCTAssertEqual(item(paused).state, .paused)
        manager.resume(paused); try await settle(paused); XCTAssertEqual(item(paused).state, .finished, item(paused).error ?? "")
    }

    func testStreams() async throws {
        let info = try await manager.inspect(AddRequest(url: URL(string: base + "/hls/master.m3u8")!))
        XCTAssertEqual(info.variants.map(\.label), ["360p", "180p"])
        let dashInfo = try await manager.inspect(AddRequest(url: URL(string: base + "/dash/m.mpd")!))
        XCTAssertEqual(dashInfo.variants.map(\.label), ["360p", "180p"])
        var ids: [(UUID, Int)] = []
        ids.append((try add("/hls/master.m3u8") { $0.title = "Best: one / two" }, 360))
        ids.append((try add("/hls/master.m3u8") { $0.url = info.variants[1].url; $0.audioURL = info.variants[1].audioURL; $0.kind = .hls }, 180))
        ids.append((try add("/aes/a.m3u8"), 360))
        ids.append((try add("/fmp4/f.m3u8"), 360))
        ids.append((try add("/dash/m.mpd"), 360))
        ids.append((try add("/dash/m.mpd") { $0.variantID = dashInfo.variants[1].id }, 180))
        let drm = try add("/drm.m3u8"), live = try add("/live.m3u8")
        for (id, height) in ids {
            try await settle(id)
            guard let path = item(id).finalPath else { XCTFail(item(id).url.path + ": " + (item(id).error ?? "")); continue }
            XCTAssertEqual(try probe(path), "h264,\(height) aac 8", item(id).url.path)
        }
        XCTAssertEqual(item(ids[0].0).filename, "Best one two.mp4")
        try await settle(drm); try await settle(live)
        XCTAssertTrue(item(drm).error!.contains("DRM")); XCTAssertTrue(item(live).error!.contains("live"))
    }

    /// Decodes the whole file, then summarises it as "codec,height audio seconds".
    func probe(_ path: String) throws -> String {
        func run(_ tool: String, _ a: [String]) throws -> (String, Int32) {
            let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/\(tool)"); p.arguments = a; p.standardOutput = o; p.standardError = o
            try p.run(); let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            return (String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), p.terminationStatus)
        }
        let decode = try run("ffmpeg", ["-v", "error", "-xerror", "-i", path, "-f", "null", "-"])
        XCTAssertEqual(decode.0, "", "decode errors in \(path)"); XCTAssertEqual(decode.1, 0)
        let v = try run("ffprobe", ["-v", "error", "-select_streams", "v", "-show_entries", "stream=codec_name,height", "-of", "csv=p=0", path]).0
        let a = try run("ffprobe", ["-v", "error", "-select_streams", "a", "-show_entries", "stream=codec_name", "-of", "csv=p=0", path]).0
        let d = try run("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path]).0
        return "\(v) \(a) \(Int((Double(d) ?? 0).rounded()))"
    }
}

/// Uses the real internet: installs the real tools, then downloads a Creative Commons film from YouTube.
/// Run with DOWNSTREAM_LIVE=1 swift test --filter LiveTests
@MainActor
final class LiveTests: XCTestCase {
    func testFreshInstallAndYouTube() async throws {
        guard ProcessInfo.processInfo.environment["DOWNSTREAM_LIVE"] != nil else { throw XCTSkip("set DOWNSTREAM_LIVE=1") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home); Tool.managed = [:]; Tool.searchesSystem = true }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("files"), withIntermediateDirectories: true)
        Tool.searchesSystem = false   // a Mac with no Homebrew
        let tools = ToolInstaller(supportFolder: home), start = Date()
        XCTAssertNil(Tool.find("yt-dlp"))
        await tools.prepare()
        XCTAssertEqual(tools.state, .ready)
        print("installed in", Int(Date().timeIntervalSince(start)), "s:", Tool.managed.values.map(\.lastPathComponent).sorted())
        Tool.managed = [:]
        let relaunched = ToolInstaller(supportFolder: home), again = Date()
        relaunched.removeOldVersions()
        await relaunched.prepare()
        XCTAssertEqual(relaunched.state, .ready); XCTAssertLessThan(Date().timeIntervalSince(again), 1, "nothing to download twice")
        let film = URL(string: "https://www.youtube.com/watch?v=aqz-KE-bpKQ")!   // Big Buck Bunny, CC BY, Blender Foundation
        let m = DownloadManager(stateFolder: home.appendingPathComponent("state"), defaultDownloads: home.appendingPathComponent("files"))
        let info = try await m.inspect(AddRequest(url: film))
        print("choices", info.variants.map(\.label))
        for quality in ["360", "audio"] {
            var r = AddRequest(url: film); r.variantID = quality; r.kind = .page
            let id = try m.add(r), end = Date() + 90
            while let i = m.items.first(where: { $0.id == id }), ![.finished, .failed].contains(i.state), Date() < end { try await Task.sleep(nanoseconds: 200_000_000) }
            let item = try XCTUnwrap(m.items.first { $0.id == id })
            print("youtube", quality, item.state, item.filename, item.received, item.error ?? "")
            XCTAssertEqual(item.state, .finished)
            if let p = item.finalPath, let keep = ProcessInfo.processInfo.environment["DOWNSTREAM_LIVE_KEEP"] { try FileManager.default.copyItem(atPath: p, toPath: keep + "/live-\(quality)." + (p as NSString).pathExtension) }
        }
    }
}
