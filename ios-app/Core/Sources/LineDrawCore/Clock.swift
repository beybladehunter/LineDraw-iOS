import Foundation

/// 可注入的時鐘：`now()` 是本機掛鐘，`sleep` 是單調等待（測試用假時鐘取代）。
public protocol LDClock: Sendable {
    func now() -> Date
    func sleep(for seconds: TimeInterval) async throws
}

public struct SystemClock: LDClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(for seconds: TimeInterval) async throws {
        guard seconds > 0 else { try Task.checkCancellation(); return }
        // Task.sleep 使用 ContinuousClock（單調），不受手動調整系統時間影響。
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// 以 coupon API 回應標頭 `Date` 估算「伺服器時間 − 本機時間」（clockOffset）。
/// 標頭只有 1 秒解析度：真實伺服器時間 ∈ [Date, Date+1)，回應產生於本機送出與收到之間，
/// 所以每個樣本給出一個 offset 區間，多個樣本取交集可收斂；交集為空（時鐘被調整）就以新樣本重來。
public final class SyncedClock: @unchecked Sendable {
    public let clock: LDClock
    private let lock = NSLock()
    private var lo: TimeInterval?
    private var hi: TimeInterval?
    private var samples = 0
    public static let skewWarnThreshold: TimeInterval = 2

    public init(clock: LDClock) { self.clock = clock }

    /// 伺服器時間 − 本機時間（秒）。沒有樣本時為 0。
    public var offset: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard let lo, let hi else { return 0 }
        return (lo + hi) / 2
    }
    public var offsetMs: Int { Int((offset * 1000).rounded()) }
    public var sampleCount: Int { lock.lock(); defer { lock.unlock() }; return samples }
    public var hasSkewWarning: Bool { abs(offset) > Self.skewWarnThreshold }

    /// 校正後的現在時間。
    public func now() -> Date { clock.now().addingTimeInterval(offset) }
    /// 校正後的時間點 → 本機掛鐘時間。
    public func localDate(forCorrected date: Date) -> Date { date.addingTimeInterval(-offset) }

    public func record(sentAt: Date, receivedAt: Date, serverDate: Date) {
        let newLo = serverDate.timeIntervalSince(receivedAt)
        let newHi = serverDate.addingTimeInterval(1).timeIntervalSince(sentAt)
        lock.lock(); defer { lock.unlock() }
        samples += 1
        if let l = lo, let h = hi {
            let nl = max(l, newLo), nh = min(h, newHi)
            if nl <= nh { lo = nl; hi = nh } else { lo = newLo; hi = newHi }
        } else { lo = newLo; hi = newHi }
        if let l = lo, let h = hi, l > h { lo = newLo; hi = newHi }
    }
    public func record(sentAt: Date, receivedAt: Date, dateHeader: String?) {
        guard let dateHeader, let d = HTTPDate.parse(dateHeader) else { return }
        record(sentAt: sentAt, receivedAt: receivedAt, serverDate: d)
    }
    public func reset() { lock.lock(); lo = nil; hi = nil; samples = 0; lock.unlock() }

    public func sleep(for seconds: TimeInterval) async throws { try await clock.sleep(for: seconds) }
    /// 等到「校正後時間」target（第一次 POST 要在 T 時刻送出）。
    public func sleep(untilCorrected target: Date) async throws {
        while true {
            try Task.checkCancellation()
            let remaining = target.timeIntervalSince(now())
            if remaining <= 0 { return }
            try await clock.sleep(for: remaining)
        }
    }
}

public enum HTTPDate {
    private static let formats = ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"]
    public static func parse(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        for format in formats { f.dateFormat = format; if let d = f.date(from: raw) { return d } }
        return nil
    }
    public static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }
}
