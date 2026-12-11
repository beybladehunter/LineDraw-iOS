import Foundation

public struct EngineContext: Sendable {
    public var accountID: UUID
    public var accountName: String
    public var campaignKey: String
    public var campaignTitle: String?
    /// 活動結束時間（校正後時間軸）；nil＝未知。
    public var campaignEnd: Date?
    public init(accountID: UUID, accountName: String, campaignKey: String, campaignTitle: String? = nil, campaignEnd: Date? = nil) {
        self.accountID = accountID; self.accountName = accountName; self.campaignKey = campaignKey
        self.campaignTitle = campaignTitle; self.campaignEnd = campaignEnd
    }
    var label: String { campaignTitle.map { "\($0)（\(campaignKey.prefix(6))…）" } ?? "\(campaignKey.prefix(6))…" }
}

public struct EngineProgress: Equatable, Sendable {
    public enum Phase: String, Sendable { case statusCheck, drawing, retryWait }
    public var attempt: Int
    public var maxAttempts: Int
    public var phase: Phase
    public var nextRetryAt: Date?
    public var expiryWarned: Bool
}

public enum GaveUpReason: String, Equatable, Sendable { case exhausted, retryDisabled, terminalError, campaignEnded }

public enum EngineOutcome: Equatable, Sendable {
    /// `existing`＝GET 發現已有結果（不送 POST）。
    case finished(status: String, existing: Bool, ticketID: String?, attempts: Int)
    case gaveUp(reason: GaveUpReason, message: String, httpStatus: Int?, attempts: Int)
    /// 授權到期／401：已停止對該帳號送出請求（保留已用嘗試次數）。
    case pausedLogin(attempts: Int)
    case cancelled(attempts: Int)
}

/// 單一（帳號，活動）的抽選迴圈：B4 授權邊界、B6 網路錯誤、B7 結果不確定、B8 已有結果＋§5 重試。
/// 時鐘與 HTTP 都可注入；不碰 UI、不碰持久化。
public final class DrawEngine: @unchecked Sendable {
    public static let authCheckSlice: TimeInterval = 10

    private let api: CouponAPI
    private let sync: SyncedClock
    private let auth: AuthProviding
    private let log: LogStore
    private let notifier: Notifier
    private let settings: @Sendable () -> LDSettings

    public init(api: CouponAPI, sync: SyncedClock, auth: AuthProviding, log: LogStore, notifier: Notifier = NullNotifier(),
                settings: @escaping @Sendable () -> LDSettings) {
        self.api = api; self.sync = sync; self.auth = auth; self.log = log; self.notifier = notifier; self.settings = settings
    }

    private enum WaitResult { case ok, authLost, cancelled }

    public func run(_ ctx: EngineContext, startAttempts: Int = 0, checkStatusFirst: Bool, expiryWarned: Bool = false,
                    progress: @escaping @Sendable (EngineProgress) -> Void = { _ in }) async -> EngineOutcome {
        var attempts = startAttempts
        var needStatus = checkStatusFirst
        var uncertain = false
        var warned = expiryWarned

        func maxAttempts() -> Int { let s = settings(); return s.retryEnabled ? s.retryMaxAttempts : 1 }
        var currentPhase = EngineProgress.Phase.drawing
        var currentNext: Date?
        func emit(_ phase: EngineProgress.Phase? = nil, next: Date? = nil) {
            if let phase { currentPhase = phase; currentNext = next }
            progress(EngineProgress(attempt: attempts, maxAttempts: maxAttempts(), phase: currentPhase, nextRetryAt: currentNext, expiryWarned: warned))
        }
        func pause() -> EngineOutcome {
            auth.markNeedsLogin(ctx.accountID)
            log.append(.warn, .tokenExpired, "授權已過期或無效，已立即停止對這個帳號送出請求", account: ctx.accountName, campaign: ctx.label)
            log.append(.warn, .pausedLogin, "任務暫停（已用 \(attempts) 次嘗試）；重新登入後會自動接續", account: ctx.accountName, campaign: ctx.label,
                       attempt: attempts, maxAttempts: maxAttempts())
            notifier.notify(Notice(kind: .tokenExpired, accountID: ctx.accountID,
                                   message: "\(ctx.accountName) 的授權已過期，抽選已暫停。請重新登入，登入後會自動接續。", at: sync.now()))
            return .pausedLogin(attempts: attempts)
        }
        /// 檢查授權剩餘時間：到期→nil；即將到期→發一次通知。
        func authorized() -> Credential? {
            guard let cred = auth.credential(for: ctx.accountID) else { return nil }
            let remaining = cred.expiresAt.timeIntervalSince(sync.now())
            guard remaining > 0 else { return nil }
            if remaining <= settings().expiryWarn && !warned {
                warned = true
                log.append(.warn, .tokenExpiring, "授權剩餘 \(Int(remaining)) 秒，即將過期；繼續重試直到過期", account: ctx.accountName, campaign: ctx.label)
                notifier.notify(Notice(kind: .tokenExpiring, accountID: ctx.accountID,
                                       message: "\(ctx.accountName) 的授權即將過期，請重新登入，登入後會自動接續抽選。", at: sync.now()))
                emit()
            }
            return cred
        }
        func waitRetry(_ interval: Int) async -> WaitResult {
            var left = TimeInterval(interval)
            while left > 0 {
                guard let cred = authorized() else { return .authLost }
                var step = min(Self.authCheckSlice, left)
                step = min(step, max(cred.expiresAt.timeIntervalSince(sync.now()), 0))
                if step <= 0 { return .authLost }
                do { try await sync.sleep(for: step) } catch { return .cancelled }
                left -= step
            }
            return authorized() == nil ? .authLost : .ok
        }

        while true {
            if Task.isCancelled { return .cancelled(attempts: attempts) }
            guard let cred = authorized() else { return pause() }
            if let end = ctx.campaignEnd, sync.now() >= end {
                log.append(.warn, .gaveUp, "活動已結束，停止抽選", account: ctx.accountName, campaign: ctx.label)
                return .gaveUp(reason: .campaignEnded, message: "活動已結束", httpStatus: nil, attempts: attempts)
            }
            let max = maxAttempts()
            if attempts >= max {
                // 例如重新登入後接續，但次數早已用盡。
                let msg = "已用盡 \(max) 次嘗試"
                log.append(.error, .gaveUp, msg, account: ctx.accountName, campaign: ctx.label, attempt: attempts, maxAttempts: max)
                return .gaveUp(reason: settings().retryEnabled ? .exhausted : .retryDisabled, message: msg, httpStatus: nil, attempts: attempts)
            }
            attempts += 1
            let checking = needStatus || uncertain
            emit(checking ? .statusCheck : .drawing)
            var failure: CouponFailure?

            if checking {
                log.append(.info, .attempt, uncertain ? "上一次結果不確定，先查詢目前狀態（GET），不盲目重送" : "抽選前先查詢目前狀態（GET）",
                           account: ctx.accountName, campaign: ctx.label, attempt: attempts, maxAttempts: max)
                do {
                    let (info, ms) = try await api.info(key: ctx.campaignKey, token: cred.token)
                    if let existing = info.existingResult {
                        log.append(.info, .resultAlready, "既有狀態 \(existing)，不再送出抽選", account: ctx.accountName, campaign: ctx.label,
                                   httpStatus: 200, attempt: attempts, maxAttempts: max, elapsedMs: ms)
                        return .finished(status: existing, existing: true, ticketID: nil, attempts: attempts)
                    }
                    needStatus = false; uncertain = false
                } catch let f as CouponFailure { failure = f } catch { failure = .transient(status: nil, detail: "\(error)", uncertain: false) }
            }

            if failure == nil {
                log.append(.info, .attempt, "送出抽選（POST）", account: ctx.accountName, campaign: ctx.label, attempt: attempts, maxAttempts: max)
                do {
                    let (res, ms) = try await api.draw(key: ctx.campaignKey, token: cred.token)
                    let event: LogEvent = res.lotteryStatus == "WON" ? .resultWon : res.lotteryStatus == "LOST" ? .resultLost : .resultReview
                    log.append(.info, event, "抽選結果 \(res.lotteryStatus)", account: ctx.accountName, campaign: ctx.label,
                               httpStatus: 200, attempt: attempts, maxAttempts: max, elapsedMs: ms)
                    return .finished(status: res.lotteryStatus, existing: false, ticketID: res.userTicketId, attempts: attempts)
                } catch let f as CouponFailure { failure = f } catch { failure = .transient(status: nil, detail: "\(error)", uncertain: true) }
            }

            guard let f = failure else { continue }
            switch f {
            case .unauthorized:
                attempts -= 1   // 沒有真正送出，不算一次嘗試
                return pause()
            case .terminal(let status, let body):
                let msg = "HTTP \(status)：\(body)"
                log.append(.error, .gaveUp, "不可重試的錯誤，已終止：\(msg)", account: ctx.accountName, campaign: ctx.label, httpStatus: status, attempt: attempts, maxAttempts: max)
                notifier.notify(Notice(kind: .gaveUp, accountID: ctx.accountID, message: "\(ctx.accountName) 抽選失敗：\(msg)", at: sync.now()))
                return .gaveUp(reason: .terminalError, message: msg, httpStatus: status, attempts: attempts)
            case .malformed(let d):
                // 200 但內容讀不懂：結果不確定，當作暫時性處理並先查狀態。
                uncertain = true
                failure = .transient(status: 200, detail: d, uncertain: true)
            case .transient(_, _, let u):
                if u { uncertain = true }
            }

            let detail = failure.map { "\($0)" } ?? ""
            let s = settings()
            log.append(.warn, .retryWait, "暫時性錯誤：\(detail)", account: ctx.accountName, campaign: ctx.label, httpStatus: failure?.httpStatus, attempt: attempts, maxAttempts: max)
            if !s.retryEnabled {
                log.append(.error, .gaveUp, "重試已關閉，停止（\(detail)）", account: ctx.accountName, campaign: ctx.label, httpStatus: failure?.httpStatus, attempt: attempts, maxAttempts: max)
                notifier.notify(Notice(kind: .gaveUp, accountID: ctx.accountID, message: "\(ctx.accountName) 抽選失敗（重試已關閉）：\(detail)", at: sync.now()))
                return .gaveUp(reason: .retryDisabled, message: detail, httpStatus: failure?.httpStatus, attempts: attempts)
            }
            if attempts >= max {
                log.append(.error, .gaveUp, "已用盡 \(max) 次嘗試仍失敗：\(detail)", account: ctx.accountName, campaign: ctx.label, httpStatus: failure?.httpStatus, attempt: attempts, maxAttempts: max)
                notifier.notify(Notice(kind: .gaveUp, accountID: ctx.accountID, message: "\(ctx.accountName) 已用盡 \(max) 次嘗試，抽選失敗：\(detail)", at: sync.now()))
                return .gaveUp(reason: .exhausted, message: "已用盡 \(max) 次嘗試：\(detail)", httpStatus: failure?.httpStatus, attempts: attempts)
            }
            let next = sync.now().addingTimeInterval(TimeInterval(s.retryIntervalSec))
            log.append(.info, .retryWait, "\(s.retryIntervalSec) 秒後重試", account: ctx.accountName, campaign: ctx.label, attempt: attempts, maxAttempts: max)
            emit(.retryWait, next: next)
            switch await waitRetry(s.retryIntervalSec) {
            case .ok: break
            case .authLost: return pause()
            case .cancelled: return .cancelled(attempts: attempts)
            }
        }
    }
}
