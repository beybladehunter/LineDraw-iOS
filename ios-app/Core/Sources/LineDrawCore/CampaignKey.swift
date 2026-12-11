import Foundation

public enum CampaignKeyError: Error, Equatable, LocalizedError {
    case invalidInput, tooManyRedirects, unresolved, transport(String)
    public var errorDescription: String? {
        switch self {
        case .invalidInput: return "無法辨識這個連結，需要 lin.ee 短網址、liff.line.me 連結或 20–40 碼活動編號。"
        case .tooManyRedirects: return "連結轉址次數過多。"
        case .unresolved: return "連結沒有導向任何 LINE 抽選活動。"
        case .transport(let m): return "解析連結時網路失敗：\(m)"
        }
    }
}

/// 活動編號（key）：20–40 位英數。
public enum CampaignKey {
    private static let bare = try! NSRegularExpression(pattern: "^[0-9A-Za-z]{20,40}$")
    private static let inPath = try! NSRegularExpression(pattern: "/c/([0-9A-Za-z]{20,40})")

    public static func isKey(_ s: String) -> Bool {
        bare.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// 從網址文字取出 key：先原樣比對，再 urldecode（最多兩輪，涵蓋 liff.state=%2Fc%2F… 與雙重編碼）。
    public static func extract(fromURLText text: String) -> String? {
        var candidate = text
        for _ in 0..<3 {
            let ns = candidate as NSString
            if let m = inPath.firstMatch(in: candidate, range: NSRange(location: 0, length: ns.length)) {
                return ns.substring(with: m.range(at: 1))
            }
            guard let decoded = candidate.removingPercentEncoding, decoded != candidate else { break }
            candidate = decoded
        }
        return nil
    }

    public enum Input: Equatable {
        case key(String)
        case direct(String)        // liff.line.me/…/c/{key}：key 就在路徑上，不用連外
        case shortLink(URL)        // lin.ee/xxxx：要跟隨轉址
    }

    public static func classify(_ raw: String) -> Input? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isKey(trimmed) { return .key(trimmed) }
        var text = trimmed
        if !text.lowercased().hasPrefix("http") { text = "https://" + text }
        guard let url = URL(string: text), let host = url.host?.lowercased(), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil else { return nil }
        if host == "lin.ee" { return url.path.count > 1 ? .shortLink(url) : nil }
        if host == "line.me" || host.hasSuffix(".line.me") {
            return extract(fromURLText: text).map { .direct($0) }
        }
        return nil
    }
}

/// 把使用者輸入（裸 key／liff 直鏈／lin.ee 短網址）轉成活動 key。
public struct CampaignKeyResolver: Sendable {
    public let http: HTTPClient
    public var maxRedirects = 8
    public var timeout: TimeInterval = 20
    public var clock: LDClock
    public init(http: HTTPClient, clock: LDClock = SystemClock()) { self.http = http; self.clock = clock }

    public func resolve(_ raw: String) async throws -> String {
        switch CampaignKey.classify(raw) {
        case .none: throw CampaignKeyError.invalidInput
        case .key(let k): return k
        case .direct(let k): return k
        case .shortLink(let url): return try await follow(url)
        }
    }

    /// GET 跟隨轉址（最多 8 次、20 秒、UA Mozilla/5.0）；每一跳都用 urldecode 後的網址比對 `/c/{key}`，
    /// 取到 key 就停（與「從最終網址取 key」結果相同，但少打幾個不必要的請求）。
    private func follow(_ start: URL) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var current = start
        for hop in 0...maxRedirects {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw CampaignKeyError.transport("逾時") }
            if let key = CampaignKey.extract(fromURLText: current.absoluteString) { return key }
            if hop == maxRedirects { throw CampaignKeyError.tooManyRedirects }
            let res: HTTPResponse
            do {
                res = try await http.send(HTTPRequest(method: "GET", url: current, headers: ["User-Agent": "Mozilla/5.0", "Accept": "text/html,*/*"], timeout: remaining))
            } catch { throw CampaignKeyError.transport(TransportFailure.from(error).description) }
            guard (300...399).contains(res.status), let loc = res.header("location"),
                  let next = URL(string: loc, relativeTo: current)?.absoluteURL, next.scheme?.lowercased() == "https" else {
                throw CampaignKeyError.unresolved
            }
            current = next
        }
        throw CampaignKeyError.tooManyRedirects
    }
}
