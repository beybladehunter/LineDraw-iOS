import Foundation

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval
    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 20) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    /// 標頭名稱一律小寫。
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        self.body = body
    }
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public var text: String { String(decoding: body, as: UTF8.self) }
    public var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
}

/// 連線層失敗（沒有取得 HTTP 回應）。
public struct TransportFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable { case timeout, offline, connectionLost, other }
    public var kind: Kind
    public var detail: String
    /// 請求有可能已經送達伺服器（逾時／連線中途中斷）。POST 遇到這種狀況結果不確定（規格 B7）。
    public var mayHaveReachedServer: Bool
    public init(kind: Kind, detail: String, mayHaveReachedServer: Bool) {
        self.kind = kind; self.detail = detail; self.mayHaveReachedServer = mayHaveReachedServer
    }
    public var description: String { "\(kind.rawValue): \(detail)" }

    public static func from(_ error: Error) -> TransportFailure {
        if let t = error as? TransportFailure { return t }
        guard let u = error as? URLError else {
            return TransportFailure(kind: .other, detail: String(describing: error), mayHaveReachedServer: true)
        }
        switch u.code {
        case .timedOut: return .init(kind: .timeout, detail: "逾時", mayHaveReachedServer: true)
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return .init(kind: .offline, detail: "沒有網路連線", mayHaveReachedServer: false)
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return .init(kind: .offline, detail: "無法連到主機", mayHaveReachedServer: false)
        case .networkConnectionLost: return .init(kind: .connectionLost, detail: "連線中斷", mayHaveReachedServer: true)
        case .cancelled: return .init(kind: .other, detail: "已取消", mayHaveReachedServer: true)
        default: return .init(kind: .other, detail: "網路錯誤 \(u.code.rawValue)", mayHaveReachedServer: true)
        }
    }
}

public protocol HTTPClient: Sendable {
    /// 回傳任何 HTTP 狀態（含 4xx／5xx）；連線層失敗丟 `TransportFailure`。不自動跟隨轉址。
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// URLSession 實作：ephemeral、不存 cookie／快取、不自動跟隨轉址。
public final class URLSessionHTTPClient: NSObject, HTTPClient, URLSessionTaskDelegate, @unchecked Sendable {
    private let session: URLSession
    public override init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        let box = RedirectRefuser()
        session = URLSession(configuration: config, delegate: box, delegateQueue: nil)
        super.init()
    }
    deinit { session.finishTasksAndInvalidate() }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        if let body = request.body {
            r.httpBody = body
            // 空 body 的 POST 也必須帶 Content-Length: 0（否則 Akamai 回 411）。
            r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        }
        do {
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else {
                throw TransportFailure(kind: .other, detail: "非 HTTP 回應", mayHaveReachedServer: true)
            }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields { headers["\(k)".lowercased()] = "\(v)" }
            return HTTPResponse(status: http.statusCode, headers: headers, body: data)
        } catch {
            throw TransportFailure.from(error)
        }
    }
}

private final class RedirectRefuser: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
