import Foundation

public struct CouponInfo: Equatable, Sendable {
    public var title: String?
    public var isLottery: Bool?
    public var maxTicketPerUser: Int?
    public var botName: String?
    /// `userStats.lotteryStatus` 原值；null／PENDING 代表尚未抽。
    public var lotteryStatus: String?
    /// 已有結果（WON／LOST／其他，非 null、非 PENDING）。
    public var existingResult: String? {
        guard let s = lotteryStatus?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s.uppercased() != "PENDING" else { return nil }
        return s.uppercased()
    }
}

public struct DrawResponse: Equatable, Sendable {
    /// `lotteryStatus` 大寫；缺少時視為 REVIEW。
    public var lotteryStatus: String
    public var userTicketId: String?
}

/// 一次 API 呼叫的失敗分類（規格 §3.3、§5）。
public enum CouponFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// 401：憑證無效／過期 → 走 §4（停止送出、轉 needs_login）。
    case unauthorized
    /// 503／502／504／連線逾時／網路錯誤。`uncertain`＝POST 可能已送達伺服器（B7）。
    case transient(status: Int?, detail: String, uncertain: Bool)
    /// 其他非 200：終止並顯示原始狀態碼與回應前 200 字。
    case terminal(status: Int, body: String)
    /// 200 但內容無法解析。
    case malformed(detail: String)

    public var description: String {
        switch self {
        case .unauthorized: return "HTTP 401 授權無效或已過期"
        case .transient(let s, let d, _): return s.map { "HTTP \($0) \(d)" } ?? d
        case .terminal(let s, let b): return "HTTP \(s)：\(b)"
        case .malformed(let d): return "回應格式異常：\(d)"
        }
    }
    public var httpStatus: Int? {
        switch self {
        case .unauthorized: return 401
        case .transient(let s, _, _): return s
        case .terminal(let s, _): return s
        case .malformed: return nil
        }
    }
}

public struct CouponAPI: Sendable {
    public let http: HTTPClient
    public let endpoints: LineEndpoints
    public let sync: SyncedClock?
    public var timeout: TimeInterval
    public static let retryableStatuses: Set<Int> = [502, 503, 504]

    public init(http: HTTPClient, endpoints: LineEndpoints = .production, sync: SyncedClock? = nil, timeout: TimeInterval = 15) {
        self.http = http; self.endpoints = endpoints; self.sync = sync; self.timeout = timeout
    }

    private func url(_ key: String, draw: Bool) -> URL {
        var s = endpoints.couponBase.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        s += "/api/v2/coupon/\(key)"
        if draw { s += "/draw?shouldEnsureFriend=true&insightParam=" }
        return URL(string: s)!
    }
    private func headers(_ token: String) -> [String: String] { ["Authorization": "Bearer \(token)", "Accept": "application/json"] }

    private func perform(_ req: HTTPRequest) async throws -> (HTTPResponse, Int) {
        let started = Date()
        let sent = sync?.clock.now() ?? started
        do {
            let res = try await http.send(req)
            let received = sync?.clock.now() ?? Date()
            sync?.record(sentAt: sent, receivedAt: received, dateHeader: res.header("date"))
            return (res, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        } catch {
            let f = TransportFailure.from(error)
            throw CouponFailure.transient(status: nil, detail: f.description, uncertain: req.method == "POST" && f.mayHaveReachedServer)
        }
    }

    private func classify(_ res: HTTPResponse, method: String) -> CouponFailure? {
        switch res.status {
        case 200: return nil
        case 401: return .unauthorized
        case let s where Self.retryableStatuses.contains(s): return .transient(status: s, detail: "暫時性錯誤", uncertain: false)
        default: return .terminal(status: res.status, body: Mask.scrub(String(res.text.prefix(200))))
        }
    }

    /// `GET /api/v2/coupon/{key}`。回傳 (資訊, 耗時 ms)。
    public func info(key: String, token: String) async throws -> (CouponInfo, Int) {
        let (res, ms) = try await perform(HTTPRequest(method: "GET", url: url(key, draw: false), headers: headers(token), timeout: timeout))
        if let f = classify(res, method: "GET") { throw f }
        guard let obj = res.json else { throw CouponFailure.malformed(detail: "不是 JSON 物件") }
        let userStats = obj["userStats"] as? [String: Any]
        let status = userStats?["lotteryStatus"]
        return (CouponInfo(title: obj["title"] as? String, isLottery: obj["isLottery"] as? Bool,
                           maxTicketPerUser: (obj["maxTicketPerUser"] as? NSNumber)?.intValue,
                           botName: (obj["bot"] as? [String: Any])?["name"] as? String,
                           lotteryStatus: status is NSNull ? nil : status as? String), ms)
    }

    /// `POST /api/v2/coupon/{key}/draw?shouldEnsureFriend=true&insightParam=`；body 為空字串、Content-Length: 0。
    public func draw(key: String, token: String) async throws -> (DrawResponse, Int) {
        let (res, ms) = try await perform(HTTPRequest(method: "POST", url: url(key, draw: true), headers: headers(token), body: Data(), timeout: timeout))
        if let f = classify(res, method: "POST") { throw f }
        guard let obj = res.json else { throw CouponFailure.malformed(detail: "不是 JSON 物件") }
        let status = (obj["lotteryStatus"] as? String)?.trimmingCharacters(in: .whitespaces).uppercased() ?? ""
        return (DrawResponse(lotteryStatus: status.isEmpty ? "REVIEW" : status, userTicketId: obj["userTicketId"] as? String), ms)
    }
}
