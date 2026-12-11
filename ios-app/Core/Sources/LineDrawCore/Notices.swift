import Foundation

public enum NoticeKind: String, Codable, Sendable {
    case reloginNeeded = "relogin_needed"
    case tokenExpiring = "token_expiring"
    case tokenExpired = "token_expired"
    case gaveUp = "gave_up"
    case clockSkew = "clock_skew"
    /// 抽選有結果（iOS 額外用於本機通知；規格的 Notice 清單未列，屬於實作補充）。
    case result = "result"
}

public struct Notice: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var kind: NoticeKind
    public var accountID: UUID?
    public var message: String
    public var at: Date
    public init(id: UUID = UUID(), kind: NoticeKind, accountID: UUID? = nil, message: String, at: Date) {
        self.id = id; self.kind = kind; self.accountID = accountID; self.message = message; self.at = at
    }
}

/// 立即性通知（App 層轉成本機通知＋畫面橫幅）。
public protocol Notifier: Sendable { func notify(_ notice: Notice) }

public struct NullNotifier: Notifier { public init() {}; public func notify(_ notice: Notice) {} }

/// 收集用（測試與 App 橫幅）。
public final class NoticeCollector: Notifier, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Notice] = []
    public init() {}
    public func notify(_ notice: Notice) { lock.lock(); items.append(notice); lock.unlock() }
    public var notices: [Notice] { lock.lock(); defer { lock.unlock() }; return items }
    public func count(_ kind: NoticeKind) -> Int { notices.filter { $0.kind == kind }.count }
}
