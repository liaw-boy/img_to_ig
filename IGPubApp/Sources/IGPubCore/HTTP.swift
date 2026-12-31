import Foundation

/// Every network call goes through this protocol so tests can replace it with a fake.
public protocol HTTPClient: Sendable {
    func send(_ method: String, _ url: URL, body: Data?, headers: [String: String]) async throws -> (status: Int, body: Data)
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    // A redirect could leak a signed URL or token elsewhere.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct URLSessionHTTP: HTTPClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }()
    static let maxResponse = 5_000_000

    public init() {}

    public func send(_ method: String, _ url: URL, body: Data?, headers: [String: String]) async throws
        -> (status: Int, body: Data) {
        guard url.scheme?.lowercased() == "https" else { throw IGPubError("只允許 https 網址") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (bytes, resp) = try await Self.session.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if resp.expectedContentLength > Self.maxResponse { bytes.task.cancel(); throw IGPubError("伺服器回應過大") }
        var data = Data()
        for try await b in bytes {
            data.append(b)
            if data.count > Self.maxResponse { bytes.task.cancel(); throw IGPubError("伺服器回應過大") }
        }
        return (status, data)
    }
}

/// Removes identifying data from an error message before it leaves the app.
public func scrub(_ text: String, _ c: AppConfig, home: String = NSHomeDirectory()) -> String {
    let text = text.replacingOccurrences(of: home, with: "~")
        .replacing(#/\/Volumes\/[^\/\n）]+/#, with: "/Volumes/<磁碟>")
        .replacing(#/https?:\/\/[^\s"')]+/#, with: "<網址>")
    let t = redact(text, c.userId, c.bucket, c.endpointHost).replacing(#/\d{8,}/#, with: "…")
    // A file name may hold spaces, brackets or colons, so nothing marks where it starts: hide everything up to the
    // last one, except which step it was.
    return t.replacing(#/(?i)^(上傳 |建立貼文 |建立 |等待 Instagram 處理 |發佈 )?[\s\S]*\.(jpe?g|txt)/#) { "\($0.1 ?? "")<file>.\($0.2.lowercased())" }
}

public func redact(_ text: String, _ secrets: String...) -> String {
    var out = text
    for s in secrets where s.count >= 6 { out = out.replacingOccurrences(of: s, with: "***") }
    return out
}
