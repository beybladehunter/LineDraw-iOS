import Foundation

/// 敏感字串遮罩：token、授權碼、verifier 一律只留前 6 碼加「…」。
public enum Mask {
    public static func token(_ s: String) -> String { s.count <= 6 ? "…" : String(s.prefix(6)) + "…" }

    private static let patterns: [(NSRegularExpression, Int)] = {
        func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
        return [
            (re("eyJ[A-Za-z0-9_\\-]{3,}\\.[A-Za-z0-9_\\-]{3,}\\.[A-Za-z0-9_\\-]*"), 0),                       // JWT
            (re("(Bearer\\s+)([A-Za-z0-9._~+/=\\-]{3,})"), 2),                                                  // Authorization
            (re("((?:code_verifier|code|id_token|access_token|refresh_token|verifier|token)=)([^&\\s\"']+)"), 2), // 表單／查詢字串
            (re("(\"(?:code_verifier|id_token|access_token|refresh_token|verifier|token)\"\\s*:\\s*\")([^\"]+)(\")"), 2), // JSON（"code" 在 JSON 回應裡是錯誤代碼，不遮）
        ]
    }()

    public static func scrub(_ text: String) -> String {
        var out = text
        for (regex, group) in patterns {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                let r = group == 0 ? m.range : m.range(at: group)
                guard r.location != NSNotFound else { continue }
                out = (out as NSString).replacingCharacters(in: r, with: token(ns.substring(with: r)))
            }
        }
        return out
    }
}

public enum LogLevel: String, Codable, Sendable, CaseIterable { case info = "INFO", warn = "WARN", error = "ERROR" }

public enum LogEvent: String, Codable, Sendable, CaseIterable {
    case loginOK = "LOGIN_OK", loginFail = "LOGIN_FAIL", tokenExpiring = "TOKEN_EXPIRING", tokenExpired = "TOKEN_EXPIRED"
    case armed = "ARMED", preflight = "PREFLIGHT", fire = "FIRE", attempt = "ATTEMPT", retryWait = "RETRY_WAIT"
    case resultWon = "RESULT_WON", resultLost = "RESULT_LOST", resultReview = "RESULT_REVIEW", resultAlready = "RESULT_ALREADY"
    case gaveUp = "GAVE_UP", pausedLogin = "PAUSED_LOGIN", resumed = "RESUMED", skipped = "SKIPPED", clockSkew = "CLOCK_SKEW"
}

public struct LogEntry: Codable, Identifiable, Equatable, Sendable {
    public var seq: Int
    public var tsMs: Int64
    public var level: LogLevel
    public var event: LogEvent
    public var accountName: String?
    public var campaign: String?
    public var httpStatus: Int?
    public var attempt: Int?
    public var maxAttempts: Int?
    public var elapsedMs: Int?
    public var message: String
    public var id: Int { seq }
    public var date: Date { Date(timeIntervalSince1970: Double(tsMs) / 1000) }

    /// 單行文字（顯示到毫秒，台北時間）。
    public var line: String {
        var parts = [Self.timeText(tsMs), "#\(seq)", level.rawValue, event.rawValue]
        if let a = accountName { parts.append("帳號=\(a)") }
        if let c = campaign { parts.append("活動=\(c)") }
        if let h = httpStatus { parts.append("HTTP \(h)") }
        if let a = attempt { parts.append("第 \(a)\(maxAttempts.map { "/\($0)" } ?? "") 次") }
        if let e = elapsedMs { parts.append("\(e)ms") }
        parts.append(message)
        return parts.joined(separator: " ")
    }
    public static func timeText(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "Asia/Taipei")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}

/// 記憶體環形緩衝（最近 2000 筆）＋可選檔案持久化；訊息寫入前一律遮罩。
public final class LogStore: @unchecked Sendable {
    public static let defaultCapacity = 2000
    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private var nextSeq = 1
    private let capacity: Int
    private let clock: LDClock
    private let fileURL: URL?
    private var unsaved = 0
    private var observers: [UUID: @Sendable (LogEntry) -> Void] = [:]

    public init(capacity: Int = LogStore.defaultCapacity, clock: LDClock = SystemClock(), fileURL: URL? = nil) {
        self.capacity = capacity; self.clock = clock; self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([LogEntry].self, from: data) {
            buffer = Array(saved.suffix(capacity)); nextSeq = (saved.last?.seq ?? 0) + 1
        }
    }

    public var entries: [LogEntry] { lock.lock(); defer { lock.unlock() }; return buffer }

    @discardableResult
    public func append(_ level: LogLevel, _ event: LogEvent, _ message: String, account: String? = nil, campaign: String? = nil,
                       httpStatus: Int? = nil, attempt: Int? = nil, maxAttempts: Int? = nil, elapsedMs: Int? = nil) -> LogEntry {
        let ms = Int64((clock.now().timeIntervalSince1970 * 1000).rounded())
        lock.lock()
        let entry = LogEntry(seq: nextSeq, tsMs: ms, level: level, event: event, accountName: account.map(Mask.scrub),
                             campaign: campaign.map(Mask.scrub), httpStatus: httpStatus, attempt: attempt, maxAttempts: maxAttempts,
                             elapsedMs: elapsedMs, message: Mask.scrub(message))
        nextSeq += 1
        buffer.append(entry)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        unsaved += 1
        let shouldSave = fileURL != nil && unsaved >= 20
        let listeners = Array(observers.values)
        lock.unlock()
        if shouldSave { flush() }
        listeners.forEach { $0(entry) }
        return entry
    }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable (LogEntry) -> Void) -> UUID {
        let id = UUID(); lock.lock(); observers[id] = handler; lock.unlock(); return id
    }
    public func removeObserver(_ id: UUID) { lock.lock(); observers[id] = nil; lock.unlock() }

    public func flush() {
        guard let fileURL else { return }
        lock.lock(); let snapshot = buffer; unsaved = 0; lock.unlock()
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: fileURL, options: .atomic) }
    }

    public func clear() { lock.lock(); buffer = []; unsaved = 0; lock.unlock(); flush() }

    /// 匯出文字（遮罩後）。
    public func exportText(header: String = "LineDraw iOS log") -> String {
        header + "\n" + entries.map { Mask.scrub($0.line) }.joined(separator: "\n") + "\n"
    }
}
