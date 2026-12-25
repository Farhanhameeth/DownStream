import CryptoKit
import Foundation

/// Fetches yt-dlp, and the JavaScript runtime it needs for YouTube, from their official GitHub releases.
/// They are downloaded rather than bundled because sites change often and yt-dlp has to keep up.
@MainActor
public final class ToolInstaller: ObservableObject {
    public enum State: Equatable { case checking, ready, installing(Double), failed(String) }
    @Published public private(set) var state: State = .checking

    struct Installed: Codable { var folders: [String: String] = [:]; var checked = Date.distantPast }

    private let root: URL
    private var running = false
    private var index: URL { root.appendingPathComponent("installed.json") }

    public init(supportFolder: URL) {
        root = supportFolder.appendingPathComponent("tools", isDirectory: true)
        publish(load())
    }

    private func load() -> Installed { (try? JSONDecoder().decode(Installed.self, from: Data(contentsOf: index))) ?? Installed() }

    private func publish(_ installed: Installed) { Tool.managed = installed.folders.mapValues { root.appendingPathComponent($0) } }

    /// Installs whatever is missing, and looks for a newer yt-dlp every few days.
    public func prepare() async {
        guard !running else { return }
        running = true
        defer { running = false }
        var installed = load()
        installed.folders = installed.folders.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.value).path) }
        publish(installed)
        let missing = Release.all.filter { Tool.find($0.name) == nil }
        guard !missing.isEmpty || (installed.folders["yt-dlp"] != nil && Date().timeIntervalSince(installed.checked) > 3 * 86400) else { state = .ready; return }

        // A copy that already works stays in use while a newer one is fetched.
        if missing.isEmpty { state = .ready } else { state = .installing(0) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (n, release) in (missing.isEmpty ? Release.all.filter { $0.name == "yt-dlp" } : missing).enumerated() {
                let folder = try await release.install(into: root, current: installed.folders[release.name]) { [weak self] part in
                    Task { @MainActor in if let self, case .installing = self.state { self.state = .installing((Double(n) + part) / Double(max(1, missing.count))) } }
                }
                installed.folders[release.name] = folder
                publish(installed)
                try JSONEncoder().encode(installed).write(to: index, options: .atomic)
            }
            installed.checked = Date()
            try JSONEncoder().encode(installed).write(to: index, options: .atomic)
            state = .ready
        } catch { state = missing.isEmpty ? .ready : .failed("Couldn't set up video support: \(error.localizedDescription)") }
    }

    /// Clears out replaced versions. Call at launch, before any download can be using them.
    public func removeOldVersions() {
        let keep = Set(load().folders.values).union(["installed.json"])
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !keep.contains(name) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}

struct Release {
    var name: String, repository: String, archive: String, checksums: String, binary: String

    static let all: [Release] = {
        #if arch(arm64)
        let cpu = "aarch64"
        #else
        let cpu = "x86_64"
        #endif
        let deno = "deno-\(cpu)-apple-darwin.zip"
        // yt-dlp comes last: once it is there, everything it needs is too.
        return [Release(name: "deno", repository: "denoland/deno", archive: deno, checksums: deno + ".sha256sum", binary: "deno"),
                Release(name: "yt-dlp", repository: "yt-dlp/yt-dlp", archive: "yt-dlp_macos.zip", checksums: "SHA2-256SUMS", binary: "yt-dlp_macos")]
    }()

    /// Finds the published SHA-256 for a file in "<hash>  <name>" lines.
    static func checksum(in text: String, for file: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if f.count == 2, f[1].drop(while: { $0 == "*" }) == file, f[0].count == 64, f[0].allSatisfy(\.isHexDigit) { return f[0].lowercased() }
        }
        return nil
    }

    /// Returns the name of the folder holding the newest version.
    func install(into root: URL, current: String?, progress: @escaping (Double) -> Void) async throws -> String {
        let github = "https://github.com/\(repository)/releases/"
        // "latest" redirects to the tag; using the tag keeps the archive and its checksum in step.
        let (_, page) = try await URLSession.shared.data(from: URL(string: github + "latest")!)
        guard let tag = page.url?.lastPathComponent, page.url?.path.contains("/releases/tag/") == true,
              tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else { throw DownloadError("GitHub didn't answer as expected.") }
        let folder = "\(name)-\(tag)"
        if folder == current { return folder }
        let base = github + "download/\(tag)/"
        let (sums, _) = try await URLSession.shared.data(from: URL(string: base + checksums)!)
        guard let expected = Self.checksum(in: String(decoding: sums, as: UTF8.self), for: archive) else { throw DownloadError("The checksum for \(name) is missing.") }

        let zip = try await Self.fetch(URL(string: base + archive)!, progress: progress)
        defer { try? FileManager.default.removeItem(at: zip) }
        let actual = SHA256.hash(data: try Data(contentsOf: zip, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw DownloadError("The \(name) download was damaged, so it wasn't used.") }

        let staging = root.appendingPathComponent("staging-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await Self.command("/usr/bin/ditto", ["-xk", zip.path, staging.path])
        // The checksum has vouched for these files; with the mark left on, macOS would refuse to run them.
        try? await Self.command("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staging.path])
        let program = staging.appendingPathComponent(binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        try await Self.command(program.path, ["--version"])
        if binary != name { try FileManager.default.createSymbolicLink(atPath: staging.appendingPathComponent(name).path, withDestinationPath: binary) }
        let destination = root.appendingPathComponent(folder)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: staging, to: destination)
        return folder
    }

    private static func command(_ path: String, _ arguments: [String]) async throws {
        let r = try await Tool.run(path, arguments, launch: { try $0.run() }, onLine: { _ in })
        guard r.status == 0 else { throw DownloadError("\((path as NSString).lastPathComponent) didn't run.") }
    }

    private static func fetch(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        var watch: NSKeyValueObservation?
        defer { watch?.invalidate() }
        return try await withCheckedThrowingContinuation { c in
            let task = URLSession.shared.downloadTask(with: url) { file, response, error in
                do {
                    if let error { throw error }
                    guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else { throw DownloadError("The download failed.") }
                    let kept = FileManager.default.temporaryDirectory.appendingPathComponent("downstream-\(UUID().uuidString).zip")
                    try FileManager.default.moveItem(at: file, to: kept)
                    c.resume(returning: kept)
                } catch { c.resume(throwing: error) }
            }
            watch = task.progress.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) }
            task.resume()
        }
    }
}
