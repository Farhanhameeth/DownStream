import Foundation

/// The browser identity a download should be fetched with.
struct HTTPContext {
    static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36"

    var referer: String?
    var userAgent: String?
    var cookies: String?
    var cookieHost: String?

    func request(_ url: URL, range: String? = nil) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        r.setValue(userAgent ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        // Compressed bodies would make byte offsets meaningless.
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let referer { r.setValue(referer, forHTTPHeaderField: "Referer") }
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        if let cookies, !cookies.isEmpty, mayReceiveCookies(url) { r.setValue(cookies, forHTTPHeaderField: "Cookie") }
        return r
    }

    /// Cookies only ever go back to the host they came from.
    func mayReceiveCookies(_ url: URL) -> Bool { url.host != nil && url.host == cookieHost }

    func redirected(_ request: URLRequest) -> URLRequest {
        guard let url = request.url, !mayReceiveCookies(url) else { return request }
        var r = request
        r.setValue(nil, forHTTPHeaderField: "Cookie")
        return r
    }

    static func sessionConfiguration(connections: Int) -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = connections
        c.urlCache = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 7 * 24 * 3600
        return c
    }

    static func describe(status: Int) -> String {
        switch status {
        case 401, 403: return "The server refused access (HTTP \(status)). The link may have expired or need you to be signed in. Reload the page and send it again."
        case 404, 410: return "The file is no longer there (HTTP \(status))."
        case 429: return "The server says there were too many requests (HTTP 429). Try again later."
        default: return "The server returned an error (HTTP \(status))."
        }
    }
}

/// Small whole-body fetches: playlists, keys and stream segments.
final class Fetcher: NSObject, URLSessionTaskDelegate {
    let context: HTTPContext
    private var session: URLSession!

    init(context: HTTPContext, connections: Int = 6) {
        self.context = context
        super.init()
        session = URLSession(configuration: HTTPContext.sessionConfiguration(connections: connections), delegate: self, delegateQueue: nil)
    }

    func invalidate() { session.invalidateAndCancel() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(context.redirected(request))
    }

    /// Returns the body and the URL it finally came from.
    func data(_ url: URL, range: ClosedRange<Int64>? = nil, attempts: Int = 5) async throws -> (Data, URL) {
        var last: Error = DownloadError("Download failed.")
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(min(8, pow(2, Double(attempt - 1))) * 0.5 * 1e9)) }
            do {
                let header = range.map { "bytes=\($0.lowerBound)-\($0.upperBound)" }
                let (body, response) = try await session.data(for: context.request(url, range: header))
                guard let http = response as? HTTPURLResponse else { throw DownloadError("Unexpected response.") }
                guard (200..<300).contains(http.statusCode) else {
                    let error = DownloadError(HTTPContext.describe(status: http.statusCode))
                    if [401, 403, 404, 410].contains(http.statusCode) && attempt >= 1 { throw Permanent(error: error) }
                    throw error
                }
                var data = body
                if let range {
                    let length = Int(range.upperBound - range.lowerBound + 1)
                    if http.statusCode == 200 {   // server ignored Range
                        guard Int64(data.count) > range.upperBound else { throw DownloadError("The server sent an incomplete segment.") }
                        data = data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                    }
                    guard data.count == length else { throw DownloadError("The server sent an incomplete segment.") }
                }
                return (data, http.url ?? url)
            } catch let p as Permanent {
                throw p.error
            } catch {
                try Task.checkCancellation()
                last = error
            }
        }
        throw last
    }

    /// Cuts one large file into ranged pieces, if the server allows that.
    func split(_ resource: HLSMedia.Resource, pieceSize: Int64 = 4 << 20) async throws -> [HLSMedia.Resource] {
        let (_, response) = try await session.data(for: context.request(resource.url, range: "bytes=0-0"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 206, let total = SegmentedJob.contentRange(http)?.total, total > 0 else { return [resource] }
        return stride(from: Int64(0), to: total, by: Int64.Stride(pieceSize)).enumerated().map { i, start in
            .init(url: resource.url, range: start...(min(total, start + pieceSize) - 1), localName: String(format: "piece%06d", i))
        }
    }

    private struct Permanent: Error { let error: DownloadError }
}
