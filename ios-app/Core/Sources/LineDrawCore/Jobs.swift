import Foundation

public enum JobMode: String, Codable, Sendable, CaseIterable {
    case atStart = "at_start", atTime = "at_time", now
    public var title: String { switch self { case .atStart: "活動開始時"; case .atTime: "指定時間"; case .now: "立即抽" } }
}

public enum JobState: String, Codable, Sendable {
    case waiting, waitingLogin = "waiting_login", preflight, drawing, retryWait = "retry_wait", pausedLogin = "paused_login"
    case done, gaveUp = "gave_up", skippedNeedsLogin = "skipped_needs_login", cancelled
    public var isTerminal: Bool { switch self { case .done, .gaveUp, .skippedNeedsLogin, .cancelled: return true; default: return false } }
    public var title: String {
        switch self {
        case .waiting: "等待開始"; case .waitingLogin: "需要重新登入"; case .preflight: "預檢中"; case .drawing: "抽選中"
        case .retryWait: "等待重試"; case .pausedLogin: "已暫停（需登入）"; case .done: "已完成"; case .gaveUp: "已放棄"
        case .skippedNeedsLogin: "已略過（未登入）"; case .cancelled: "已取消"
        }
    }
}

public struct CampaignRef: Codable, Equatable, Sendable {
    public var key: String
    public var title: String
    public var startsAt: Date?
    public var endsAt: Date?
    public init(key: String, title: String, startsAt: Date? = nil, endsAt: Date? = nil) {
        self.key = key; self.title = title; self.startsAt = startsAt; self.endsAt = endsAt
    }
}

public struct Job: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var seq: Int
    public var campaign: CampaignRef
    public var accountID: UUID
    public var accountName: String
    public var mode: JobMode
    /// 開火時間（校正後時間軸）；`now` 模式為建立時間。
    public var fireAt: Date
    public var state: JobState
    public var attempt: Int
    public var maxAttempts: Int
    public var nextRetryAt: Date?
    /// WON／LOST／REVIEW…（完成時）。
    public var resultStatus: String?
    public var message: String?
    public var expiryNoticeSent: Bool
    public var createdAt: Date
    public var updatedAt: Date
    /// 排隊順序：同一帳號依 (fireAt, seq) 先後執行。
    var order: (Date, Int) { (fireAt, seq) }
}

public enum ArmError: Error, Equatable, LocalizedError {
    case noAccounts, campaignEnded, missingStartTime, timeInPast, beforeCampaignStart, afterCampaignEnd, missingFireTime
    public var errorDescription: String? {
        switch self {
        case .noAccounts: return "請至少選擇一個帳號。"
        case .campaignEnded: return "活動已結束，無法抽選。"
        case .missingStartTime: return "這個活動沒有開始時間，請改用「指定時間」或「立即抽」。"
        case .timeInPast: return "指定的時間已經過了。"
        case .beforeCampaignStart: return "指定時間早於活動開始時間；活動開始前不能抽選。"
        case .afterCampaignEnd: return "指定時間晚於活動結束時間。"
        case .missingFireTime: return "請指定抽選時間。"
        }
    }
}

public struct ArmRequest: Sendable {
    public var campaign: CampaignRef
    public var accountIDs: [UUID]
    public var mode: JobMode
    public var fireAt: Date?
    public init(campaign: CampaignRef, accountIDs: [UUID], mode: JobMode, fireAt: Date? = nil) {
        self.campaign = campaign; self.accountIDs = accountIDs; self.mode = mode; self.fireAt = fireAt
    }
}

public struct ArmResult: Sendable {
    public enum SkipReason: String, Sendable { case alreadyHasResult, alreadyArmed, needsLogin, unknownAccount }
    public var jobs: [Job]
    public var skipped: [(accountID: UUID, reason: SkipReason)]
    /// `at_start` 但活動已經開始時，改成立即抽。
    public var convertedToNow: Bool
}

/// B3：授權會在抽選開始前過期時給使用者的建議。
public struct LoginAdvice: Equatable, Sendable {
    /// 這個時間之後登入取得的授權，才能撐到開火時間（含 60 秒緩衝）。
    public var earliestLogin: Date
    public var message: String
}

public protocol JobStore: Sendable {
    func load() -> [Job]
    func save(_ jobs: [Job])
}

public final class InMemoryJobStore: JobStore, @unchecked Sendable {
    private let lock = NSLock(); private var jobs: [Job] = []
    public init(_ initial: [Job] = []) { jobs = initial }
    public func load() -> [Job] { lock.lock(); defer { lock.unlock() }; return jobs }
    public func save(_ jobs: [Job]) { lock.lock(); self.jobs = jobs; lock.unlock() }
}

public protocol ResultSink: Sendable {
    func hasDefinitiveResult(accountID: UUID, key: String) -> Bool
    func record(_ record: DrawResultRecord)
}

public final class InMemoryResultSink: ResultSink, @unchecked Sendable {
    private let lock = NSLock(); private var map: [String: DrawResultRecord] = [:]
    public init() {}
    public func hasDefinitiveResult(accountID: UUID, key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return map[DrawResultRecord.key(accountID, key)]?.isDefinitive == true }
    public func record(_ record: DrawResultRecord) {
        lock.lock(); defer { lock.unlock() }
        if let old = map[record.id], old.isDefinitive { return }   // 確定結果不被覆寫
        map[record.id] = record
    }
    public var all: [DrawResultRecord] { lock.lock(); defer { lock.unlock() }; return Array(map.values) }
    public func result(_ account: UUID, _ key: String) -> DrawResultRecord? { lock.lock(); defer { lock.unlock() }; return map[DrawResultRecord.key(account, key)] }
}

// MARK: - 本機通知規劃（B5：iOS 無法在背景準時執行，只能事先排好本機通知）

public struct PlannedNotification: Equatable, Sendable {
    public var id: String
    /// 本機掛鐘時間（已扣除伺服器時鐘差）。
    public var fireAt: Date
    public var title: String
    public var body: String
}

public enum NotificationPlanner {
    public static let idPrefix = "ld."
    /// iOS 最多保留 64 則待發本機通知，留一點餘裕。
    public static let maxCount = 56

    /// 純函式：依目前的帳號、任務、設定算出所有要排的通知。`offset`＝伺服器時間 − 本機時間。
    public static func plan(jobs: [Job], accounts: [Account], hasToken: (Account) -> Bool, settings: LDSettings,
                            now: Date, offset: TimeInterval, buffer: TimeInterval = 60, timeZone: TimeZone = .current) -> [PlannedNotification] {
        guard settings.notificationsEnabled else { return [] }
        var out: [PlannedNotification] = []
        func local(_ server: Date) -> Date { server.addingTimeInterval(-offset) }
        func hhmm(_ d: Date) -> String {
            let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.timeZone = timeZone; f.dateFormat = "HH:mm"; return f.string(from: d)
        }
        let serverNow = now.addingTimeInterval(offset)
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })

        // 1) 每個授權：到期前門檻、到期當下
        for a in accounts where hasToken(a) {
            guard let exp = a.expiresAt, exp > serverNow else { continue }
            let warnAt = exp.addingTimeInterval(-settings.expiryWarn)
            if warnAt > serverNow {
                out.append(.init(id: "\(idPrefix)warn.\(a.id.uuidString)", fireAt: local(warnAt), title: "授權即將到期",
                                 body: "\(a.displayName) 的授權約 \(settings.expiryWarnMin) 分鐘後到期。需要抽選的話請先重新登入。"))
            }
            out.append(.init(id: "\(idPrefix)exp.\(a.id.uuidString)", fireAt: local(exp), title: "授權已到期",
                             body: "\(a.displayName) 的授權已到期，請打開 LineDraw 重新登入。"))
        }

        // 2) 每個排程時間點：T − reloginLead（需要重新登入時）、T − 3 分
        let pending = jobs.filter { !$0.state.isTerminal && $0.mode != .now && $0.fireAt > serverNow }
        for (fireAt, group) in Dictionary(grouping: pending, by: { $0.fireAt }) {
            let epoch = Int(fireAt.timeIntervalSince1970)
            let needLogin = group.filter { j in
                guard let a = byID[j.accountID], hasToken(a), let exp = a.expiresAt else { return true }
                return exp < j.fireAt.addingTimeInterval(buffer)
            }
            let leadAt = fireAt.addingTimeInterval(-settings.reloginLead)
            if !needLogin.isEmpty, leadAt > serverNow {
                let names = Array(Set(needLogin.map(\.accountName))).sorted().joined(separator: "、")
                out.append(.init(id: "\(idPrefix)relogin.\(epoch)", fireAt: local(leadAt), title: "請重新登入",
                                 body: "\(names) 的授權會在 \(hhmm(local(fireAt))) 的抽選前過期，請現在打開 LineDraw 重新登入。"))
            }
            let t3 = fireAt.addingTimeInterval(-180)
            if t3 > serverNow {
                out.append(.init(id: "\(idPrefix)t3.\(epoch)", fireAt: local(t3), title: "3 分鐘後開始抽選",
                                 body: "請打開 LineDraw 並讓畫面保持喚醒；iOS 無法在背景準時抽選。"))
            }
        }
        return Array(out.sorted { $0.fireAt < $1.fireAt }.prefix(maxCount))
    }
}
