import Foundation
import Network

/// The extension's way in. Listens on the loopback interface only and answers nobody but our own extension:
/// browsers attach an Origin header that web pages cannot forge, and the extension's ID is fixed.
public final class LocalServer {
    public static let port: UInt16 = 41537
    public static let extensionID = "ekaaohhhjkmlhdnkccckeoggiiobjmee"
    public static var origin: String { "chrome-extension://\(extensionID)" }

    private let manager: DownloadManager
    private let port: UInt16
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "downstream.server")
    public var onAdded: (() -> Void)?
    public var onState: ((String?) -> Void)?

    public init(manager: DownloadManager, port: UInt16 = LocalServer.port) { self.manager = manager; self.port = port }

    public func start() {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: parameters)
            l.newConnectionHandler = { [weak self] in self?.accept($0) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let e) = state { self?.onState?("Browser connection unavailable: \(e.localizedDescription)") }
                if case .ready = state { self?.onState?(nil) }
            }
            l.start(queue: queue)
            listener = l
        } catch { onState?("Browser connection unavailable: \(error.localizedDescription)") }
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 60) { c.cancel() }
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return c.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch Self.parse(buffer) {
            case .complete(let r): self.respond(c, r)
            case .invalid: self.send(c, 400, ["error": "Bad request"])
            case .partial: if done || error != nil { c.cancel() } else { self.read(c, buffer) }
            }
        }
    }

    struct Request { var method: String; var path: String; var headers: [String: String]; var body: Data }
    enum Parsed { case partial, invalid, complete(Request) }

    static func parse(_ data: Data) -> Parsed {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return data.count > 65536 ? .invalid : .partial }
        let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= 1 << 20, headers["transfer-encoding"] == nil else { return .invalid }
        let body = data[split.upperBound...]
        guard body.count >= length else { return .partial }
        return .complete(Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(length))))
    }

    static func isTrusted(_ r: Request, port: UInt16) -> Bool {
        r.headers["origin"] == origin && ["127.0.0.1:\(port)", "localhost:\(port)"].contains(r.headers["host"] ?? "")
    }

    private func respond(_ c: NWConnection, _ r: Request) {
        guard Self.isTrusted(r, port: port) else { return send(c, 403, ["error": "Forbidden"]) }
        if r.method == "OPTIONS" { return send(c, 204, [:]) }
        guard r.method == "POST" else { return send(c, 405, ["error": "Method not allowed"]) }
        if r.path == "/ping" { return send(c, 200, ["app": "Downstream"]) }
        guard let request = try? JSONDecoder().decode(AddRequest.self, from: r.body) else { return send(c, 400, ["error": "Bad request"]) }
        Task { @MainActor in
            do {
                switch r.path {
                case "/download":
                    let id = try manager.add(request)
                    onAdded?()
                    send(c, 200, ["id": id.uuidString])
                case "/inspect":
                    let info = try await manager.inspect(request)
                    let variants = info.variants.map { v -> [String: Any] in
                        var d: [String: Any] = ["url": v.url.absoluteString, "label": v.label, "bandwidth": v.bandwidth]
                        if let a = v.audioURL { d["audioURL"] = a.absoluteString }
                        if let id = v.id { d["variantID"] = id }
                        return d
                    }
                    send(c, 200, ["isMaster": info.isMaster, "variants": variants])
                default: send(c, 404, ["error": "Not found"])
                }
            } catch { send(c, 422, ["error": error.localizedDescription]) }
        }
    }

    private func send(_ c: NWConnection, _ status: Int, _ json: [String: Any]) {
        let body = status == 204 ? Data() : ((try? JSONSerialization.data(withJSONObject: json)) ?? Data())
        let head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
            + "Access-Control-Allow-Origin: \(Self.origin)\r\nAccess-Control-Allow-Headers: content-type\r\nAccess-Control-Allow-Private-Network: true\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }
}
