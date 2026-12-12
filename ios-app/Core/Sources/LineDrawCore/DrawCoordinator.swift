import Foundation

/// 喚醒式訊號：狀態有變化時叫醒所有等待者（用版本號避免漏掉「檢查後、等待前」的變化）。
final class ChangeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var _version = 0
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    var version: Int { lock.lock(); defer { lock.unlock() }; return _version }
    func fire() {
        lock.lock(); _version += 1; let w = waiters; waiters = [:]; lock.unlock()
        w.values.forEach { $0.resume(returning: true) }
    }
    /// 回傳 false＝等待被取消。
    func wait(after v: Int) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if _version != v || Task.isCancelled { lock.unlock(); c.resume(returning: !Task.isCancelled); return }
                waiters[id] = c; lock.unlock()
            }
        } onCancel: {
            lock.lock(); let c = waiters.removeValue(forKey: id); lock.unlock()
            c?.resume(returning: false)
        }
    }
}

/// 排程與抽選協調：預檢（T−90 秒）、開火（T 時刻第一次 POST）、授權邊界（B3／B4）、
/// 同帳號依序／跨帳號並行（上限 5）、持久化與重啟恢復。
public final class DrawCoordinator: @unchecked Sendable {
    public struct Config: Sendable {
        public var preflightLead: TimeInterval = 90
        /// 定時抽選的第一次請求在「預定時間 + 這個值」才送出（立即抽不受影響）。
        /// 時鐘靠 LINE 回應的 Date 標頭校正，精度只有 1 秒；寧可晚半秒，也不要比活動開始時間早送。
        /// 顯示的預定時間、授權覆蓋判斷、預檢時間都仍以預定時間計算。
        public var fireBias: TimeInterval = 0.5
        public var loginBuffer: TimeInterval = 60
        public var maxParallelAccounts = 5
        public var preflightStatusTries = 3
        public var keepTerminalJobs = 200
        public init() {}
    }

    private let config: Config
    private let api: CouponAPI
    private let engine: DrawEngine
    private let sync: SyncedClock
    private let auth: AuthProviding
    private let accountLookup: @Sendable (UUID) -> Account?
    private let log: LogStore
    private let notifier: Notifier
    private let store: JobStore
    private let results: ResultSink
    private let settings: @Sendable () -> LDSettings

    private let lock = NSLock()
    private var jobsByID: [UUID: Job] = [:]
    private var queued: Set<UUID> = []
    private var running: Set<UUID> = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var nextSeq = 1
    private let signal = ChangeSignal()
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private var skewNoticed = false
    private var stopped = false

    public init(config: Config = Config(), api: CouponAPI, sync: SyncedClock, auth: AuthProviding,
                accountLookup: @escaping @Sendable (UUID) -> Account?, log: LogStore, notifier: Notifier = NullNotifier(),
                store: JobStore = InMemoryJobStore(), results: ResultSink, settings: @escaping @Sendable () -> LDSettings) {
        self.config = config; self.api = api; self.sync = sync; self.auth = auth; self.accountLookup = accountLookup
        self.log = log; self.notifier = notifier; self.store = store; self.results = results; self.settings = settings
        self.engine = DrawEngine(api: api, sync: sync, auth: auth, log: log, notifier: notifier, settings: settings)
    }

    // MARK: 查詢與觀察

    public var jobs: [Job] { lock.lock(); defer { lock.unlock() }; return jobsByID.values.sorted { ($0.fireAt, $0.seq) < ($1.fireAt, $1.seq) } }
    public func job(_ id: UUID) -> Job? { lock.lock(); defer { lock.unlock() }; return jobsByID[id] }
    /// 還有未結束的任務（iOS：此時要讓螢幕保持喚醒）。
    public var hasPendingWork: Bool { jobs.contains { !$0.state.isTerminal } }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID(); lock.lock(); observers[id] = handler; lock.unlock(); return id
    }
    public func removeObserver(_ id: UUID) { lock.lock(); observers[id] = nil; lock.unlock() }

    /// 等所有任務結束（測試用）。
    public func waitUntilIdle() async {
        while true {
            let v = signal.version
            if !hasPendingWork { return }
            if await signal.wait(after: v) == false { return }
        }
    }

    // MARK: 內部狀態更新

    @discardableResult
    private func mutate(_ id: UUID, _ body: (inout Job) -> Void) -> Job? {
        lock.lock()
        guard !stopped, var j = jobsByID[id] else { lock.unlock(); return nil }
        body(&j); j.updatedAt = sync.now(); jobsByID[id] = j
        let snapshot = jobsByID.values.sorted { ($0.fireAt, $0.seq) < ($1.fireAt, $1.seq) }
        let handlers = Array(observers.values)
        lock.unlock()
        store.save(snapshot)
        handlers.forEach { $0() }
        signal.fire()
        return j
    }

    private func lifetime(of accountID: UUID) -> TimeInterval {
        guard let a = accountLookup(accountID), let exp = a.expiresAt, let iat = a.issuedAt else { return LineConstants.nominalTokenLifetime }
        return exp.timeIntervalSince(iat)
    }

    /// 這個帳號目前的授權能不能撐到 `fireAt`（含緩衝）。
    private func covers(_ accountID: UUID, fireAt: Date) -> Bool {
        guard let cred = auth.credential(for: accountID) else { return false }
        return cred.expiresAt >= fireAt.addingTimeInterval(config.loginBuffer) && cred.expiresAt > sync.now()
    }

    // MARK: 建立排程

    @discardableResult
    public func arm(_ request: ArmRequest) throws -> ArmResult {
        guard !request.accountIDs.isEmpty else { throw ArmError.noAccounts }
        let now = sync.now()
        if let end = request.campaign.endsAt, now >= end { throw ArmError.campaignEnded }
        var mode = request.mode
        var fireAt = now
        var converted = false
        switch mode {
        case .now: break
        case .atStart:
            guard let start = request.campaign.startsAt else { throw ArmError.missingStartTime }
            if start <= now { mode = .now; converted = true } else { fireAt = start }
        case .atTime:
            guard let t = request.fireAt else { throw ArmError.missingFireTime }
            guard t > now else { throw ArmError.timeInPast }
            if let start = request.campaign.startsAt, t < start { throw ArmError.beforeCampaignStart }
            if let end = request.campaign.endsAt, t >= end { throw ArmError.afterCampaignEnd }
            fireAt = t
        }

        var created: [Job] = []
        var skipped: [(accountID: UUID, reason: ArmResult.SkipReason)] = []
        let s = settings()
        for accountID in request.accountIDs {
            guard let account = accountLookup(accountID) else { skipped.append((accountID, .unknownAccount)); continue }
            if results.hasDefinitiveResult(accountID: accountID, key: request.campaign.key) { skipped.append((accountID, .alreadyHasResult)); continue }
            let dup = jobs.contains { $0.accountID == accountID && $0.campaign.key == request.campaign.key && !$0.state.isTerminal }
            if dup { skipped.append((accountID, .alreadyArmed)); continue }
            let valid = mode == .now ? (auth.credential(for: accountID).map { $0.expiresAt > now } ?? false) : covers(accountID, fireAt: fireAt)
            if mode == .now && !valid { skipped.append((accountID, .needsLogin)); continue }

            lock.lock(); let seq = nextSeq; nextSeq += 1; lock.unlock()
            let job = Job(id: UUID(), seq: seq, campaign: request.campaign, accountID: accountID, accountName: account.displayName, mode: mode,
                          fireAt: fireAt, state: valid ? .waiting : .waitingLogin, attempt: 0, maxAttempts: s.retryEnabled ? s.retryMaxAttempts : 1,
                          nextRetryAt: nil, resultStatus: nil, message: nil, expiryNoticeSent: false, createdAt: now, updatedAt: now)
            lock.lock(); jobsByID[job.id] = job; lock.unlock()
            created.append(job)
            let when = mode == .now ? "立即" : "開火時間 \(LogEntry.timeText(Int64(fireAt.timeIntervalSince1970 * 1000)))"
            log.append(valid ? .info : .warn, .armed, "已建立任務（\(mode.title)，\(when)）" + (valid ? "" : "；此帳號授權會在抽選開始前過期，狀態：需要重新登入"),
                       account: account.displayName, campaign: request.campaign.title)
        }
        persistAndNotify()
        for job in created { spawn(job.id) { await self.timeline(job.id) } }
        return ArmResult(jobs: created, skipped: skipped, convertedToNow: converted)
    }

    private func persistAndNotify() {
        lock.lock()
        let snapshot = jobsByID.values.sorted { ($0.fireAt, $0.seq) < ($1.fireAt, $1.seq) }
        let handlers = Array(observers.values); lock.unlock()
        store.save(snapshot); handlers.forEach { $0() }; signal.fire()
    }

    private func spawn(_ id: UUID, _ work: @escaping @Sendable () async -> Void) {
        let task = Task { await work() }
        lock.lock(); tasks[id]?.cancel(); tasks[id] = task; lock.unlock()
    }

    // MARK: 時間線：預檢 → 等到 T → 輪到自己 → 抽選

    private func timeline(_ id: UUID) async {
        guard let job = job(id) else { return }
        do {
            var statusKnown = false
            if job.mode != .now {
                try await sync.sleep(untilCorrected: job.fireAt.addingTimeInterval(-config.preflightLead))
                guard self.job(id)?.state.isTerminal == false else { return }
                switch await preflight(id) {
                case .stop: return
                case .proceed(let known): statusKnown = known
                }
                try await sync.sleep(untilCorrected: job.fireAt.addingTimeInterval(config.fireBias))
            }
            guard self.job(id)?.state.isTerminal == false else { return }
            await runWhenTurn(id, checkStatusFirst: !statusKnown)
        } catch { /* 取消 */ }
    }

    private enum PreflightResult { case proceed(statusKnown: Bool), stop }

    private func preflight(_ id: UUID) async -> PreflightResult {
        guard let job = job(id) else { return .stop }
        mutate(id) { $0.state = .preflight }
        log.append(.info, .preflight, "預檢開始（開火前 \(Int(config.preflightLead)) 秒）", account: job.accountName, campaign: job.campaign.title)

        guard let cred = auth.credential(for: job.accountID), cred.expiresAt > job.fireAt else {
            skipNeedsLogin(id, "預檢時沒有能撐到開火時間的有效授權")
            return .stop
        }
        var known = false
        for attempt in 1...max(1, config.preflightStatusTries) {
            if Task.isCancelled { return .stop }
            do {
                let (info, ms) = try await api.info(key: job.campaign.key, token: cred.token)
                known = true
                if let existing = info.existingResult {
                    finishAlready(id, status: existing, httpStatus: 200)
                    return .stop
                }
                log.append(.info, .preflight, "活動存在、尚未抽選（GET \(ms) ms，時鐘差 \(sync.offsetMs) ms）", account: job.accountName, campaign: job.campaign.title, httpStatus: 200, elapsedMs: ms)
                if info.isLottery == false { log.append(.warn, .preflight, "活動資料標示 isLottery=false；仍會在開火時嘗試", account: job.accountName, campaign: job.campaign.title) }
                break
            } catch let f as CouponFailure {
                switch f {
                case .unauthorized:
                    auth.markNeedsLogin(job.accountID)
                    skipNeedsLogin(id, "預檢時授權被拒絕（HTTP 401）")
                    return .stop
                case .terminal(let status, let body):
                    giveUp(id, message: "活動無法讀取 HTTP \(status)：\(body)", httpStatus: status, record: true)
                    return .stop
                default:
                    log.append(.warn, .preflight, "預檢查詢失敗（\(attempt)/\(config.preflightStatusTries)）：\(f)", account: job.accountName, campaign: job.campaign.title, httpStatus: f.httpStatus)
                    if attempt < config.preflightStatusTries { try? await sync.sleep(for: 1) }
                }
            } catch { return .stop }
        }
        if sync.hasSkewWarning {
            log.append(.warn, .clockSkew, "本機時鐘與伺服器相差 \(sync.offsetMs) ms（超過 2 秒），已用校正後時間計時", account: job.accountName, campaign: job.campaign.title)
            if firstSkewNotice() { notifier.notify(Notice(kind: .clockSkew, message: "手機時鐘與伺服器相差 \(String(format: "%.1f", sync.offset)) 秒；已自動校正，但建議開啟「自動設定時間」。", at: sync.now())) }
        }
        mutate(id) { if $0.state == .preflight { $0.state = .waiting } }
        return .proceed(statusKnown: known)
    }

    private func skipNeedsLogin(_ id: UUID, _ why: String) {
        guard let job = mutate(id, { $0.state = .skippedNeedsLogin; $0.message = why }) else { return }
        log.append(.error, .skipped, "任務略過：\(why)。請重新登入後重新建立排程", account: job.accountName, campaign: job.campaign.title)
        notifier.notify(Notice(kind: .reloginNeeded, accountID: job.accountID,
                               message: "\(job.accountName) 沒有有效授權，「\(job.campaign.title)」的抽選已略過。請重新登入後重新建立排程。", at: sync.now()))
    }

    private func giveUp(_ id: UUID, message: String, httpStatus: Int?, record: Bool) {
        guard let job = mutate(id, { $0.state = .gaveUp; $0.message = message; $0.nextRetryAt = nil }) else { return }
        log.append(.error, .gaveUp, message, account: job.accountName, campaign: job.campaign.title, httpStatus: httpStatus)
        notifier.notify(Notice(kind: .gaveUp, accountID: job.accountID, message: "\(job.accountName)：\(message)", at: sync.now()))
        if record {
            results.record(DrawResultRecord(accountID: job.accountID, accountName: job.accountName, couponKey: job.campaign.key, title: job.campaign.title,
                                            status: "ERROR", httpStatus: httpStatus, message: message, updatedAt: sync.now()))
        }
    }

    private func finishAlready(_ id: UUID, status: String, httpStatus: Int?) {
        guard let job = mutate(id, { $0.state = .done; $0.resultStatus = status; $0.message = "既有狀態（之前已抽過）"; $0.nextRetryAt = nil }) else { return }
        log.append(.info, .resultAlready, "既有狀態 \(status)，不送出抽選", account: job.accountName, campaign: job.campaign.title, httpStatus: httpStatus)
        results.record(DrawResultRecord(accountID: job.accountID, accountName: job.accountName, couponKey: job.campaign.key, title: job.campaign.title,
                                        status: status, existing: true, httpStatus: httpStatus, message: "既有狀態（之前已抽過）", updatedAt: sync.now()))
        notifier.notify(Notice(kind: .result, accountID: job.accountID, message: "\(job.accountName)「\(job.campaign.title)」既有狀態：\(Self.statusTitle(status))", at: sync.now()))
    }

    static func statusTitle(_ s: String) -> String { DrawResultRecord(accountID: UUID(), accountName: "", couponKey: "", status: s, updatedAt: Date()).statusTitle }

    // MARK: 輪到自己（同帳號依序、跨帳號並行 ≤ 5）

    private func isMyTurn(_ job: Job) -> Bool {
        // 呼叫時已持有 lock
        let runningJobs = running.compactMap { jobsByID[$0] }
        if runningJobs.contains(where: { $0.accountID == job.accountID }) { return false }
        let nowC = sync.now()
        let mine = (job.fireAt, job.seq)
        // 同一帳號：排在前面、而且已到時間的任務先做完（依 (開火時間, 建立順序)）。
        let blockingStates: Set<JobState> = [.waiting, .preflight, .drawing, .retryWait]
        let sameAccountAhead = jobsByID.values.contains {
            $0.id != job.id && $0.accountID == job.accountID && blockingStates.contains($0.state) && ($0.fireAt, $0.seq) < mine && $0.fireAt <= nowC
        }
        if sameAccountAhead { return false }
        // 跨帳號：全域並行上限；排在前面、正在排隊的其他帳號先拿名額。
        let ahead = queued.compactMap { jobsByID[$0] }.filter { $0.id != job.id && ($0.fireAt, $0.seq) < mine }
        let competitors = Set(ahead.map(\.accountID)).count
        return runningJobs.count + competitors < config.maxParallelAccounts
    }

    private func claimTurn(_ id: UUID) -> Bool {
        lock.lock()
        guard let j = jobsByID[id], !j.state.isTerminal, isMyTurn(j) else { lock.unlock(); return false }
        queued.remove(id); running.insert(id)
        lock.unlock()
        return true
    }

    private func runWhenTurn(_ id: UUID, checkStatusFirst: Bool, resumed: Bool = false) async {
        enqueue(id)
        while true {
            let v = signal.version
            guard let j = job(id), !j.state.isTerminal else { dequeue(id); return }
            if claimTurn(id) { break }
            if await signal.wait(after: v) == false { dequeue(id); return }
        }
        defer { releaseRunning(id) }
        guard let job = mutate(id, { $0.state = .drawing; $0.nextRetryAt = nil }) else { return }
        if !resumed {
            let late = sync.now().timeIntervalSince(job.fireAt)
            let detail = job.mode == .now ? "立即抽選" : "到達開火時間" + (late > 2 ? "（晚了 \(Int(late * 1000)) ms，App 可能曾被系統暫停）" : "（偏差 \(Int(max(late, 0) * 1000)) ms）")
            log.append(late > 2 && job.mode != .now ? .warn : .info, .fire, detail, account: job.accountName, campaign: job.campaign.title)
        }
        let ctx = EngineContext(accountID: job.accountID, accountName: job.accountName, campaignKey: job.campaign.key,
                                campaignTitle: job.campaign.title, campaignEnd: job.campaign.endsAt)
        let outcome = await engine.run(ctx, startAttempts: job.attempt, checkStatusFirst: checkStatusFirst, expiryWarned: job.expiryNoticeSent) { [weak self] p in
            self?.apply(progress: p, to: id)
        }
        finish(id, outcome)
    }

    private func firstSkewNotice() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !skewNoticed; skewNoticed = true; return first }
    private func enqueue(_ id: UUID) { lock.lock(); queued.insert(id); lock.unlock() }
    private func dequeue(_ id: UUID) { lock.lock(); queued.remove(id); lock.unlock() }
    private func releaseRunning(_ id: UUID) { lock.lock(); running.remove(id); lock.unlock(); signal.fire() }

    private func apply(progress p: EngineProgress, to id: UUID) {
        mutate(id) { j in
            guard !j.state.isTerminal else { return }
            j.attempt = p.attempt; j.maxAttempts = p.maxAttempts; j.expiryNoticeSent = p.expiryWarned
            j.state = p.phase == .retryWait ? .retryWait : .drawing
            j.nextRetryAt = p.phase == .retryWait ? p.nextRetryAt : nil
        }
    }

    private func finish(_ id: UUID, _ outcome: EngineOutcome) {
        guard let job = self.job(id), job.state != .cancelled else { return }
        switch outcome {
        case .finished(let status, let existing, let ticket, let attempts):
            mutate(id) { $0.state = .done; $0.resultStatus = status; $0.attempt = max($0.attempt, attempts); $0.nextRetryAt = nil
                $0.message = existing ? "既有狀態（之前已抽過）" : nil }
            results.record(DrawResultRecord(accountID: job.accountID, accountName: job.accountName, couponKey: job.campaign.key, title: job.campaign.title,
                                            status: status, existing: existing, ticketID: ticket, httpStatus: 200,
                                            message: existing ? "既有狀態（之前已抽過）" : "", updatedAt: sync.now()))
            notifier.notify(Notice(kind: .result, accountID: job.accountID, message: "\(job.accountName)「\(job.campaign.title)」\(existing ? "既有狀態" : "結果")：\(Self.statusTitle(status))", at: sync.now()))
        case .gaveUp(let reason, let message, let httpStatus, let attempts):
            mutate(id) { $0.state = .gaveUp; $0.message = message; $0.attempt = max($0.attempt, attempts); $0.nextRetryAt = nil }
            if reason != .campaignEnded {
                results.record(DrawResultRecord(accountID: job.accountID, accountName: job.accountName, couponKey: job.campaign.key, title: job.campaign.title,
                                                status: "ERROR", httpStatus: httpStatus, message: message, updatedAt: sync.now()))
            }
        case .pausedLogin(let attempts):
            mutate(id) { $0.state = .pausedLogin; $0.attempt = attempts; $0.nextRetryAt = nil; $0.message = "授權已過期；重新登入後自動接續" }
        case .cancelled(let attempts):
            mutate(id) { if !$0.state.isTerminal { $0.state = .cancelled; $0.attempt = attempts; $0.nextRetryAt = nil } }
        }
    }

    /// 停止所有計時與抽選任務，但**不改變**任何任務狀態、也不再寫入持久化（模擬程序被終止；測試與 App 關閉用）。
    public func stopAllTasks() {
        lock.lock(); stopped = true; let all = Array(tasks.values); tasks = [:]; lock.unlock()
        all.forEach { $0.cancel() }
        signal.fire()
    }

    // MARK: 取消／帳號變化

    public func cancel(_ id: UUID) {
        lock.lock(); let task = tasks.removeValue(forKey: id); lock.unlock()
        guard let before = job(id), !before.state.isTerminal else { return }
        task?.cancel()
        guard let job = mutate(id, { $0.state = .cancelled; $0.message = "使用者取消"; $0.nextRetryAt = nil }) else { return }
        log.append(.info, .skipped, "使用者取消任務", account: job.accountName, campaign: job.campaign.title)
    }

    public func cancelAll(forAccount accountID: UUID) { jobs.filter { $0.accountID == accountID && !$0.state.isTerminal }.forEach { cancel($0.id) } }

    /// 清除已結束的任務紀錄。
    public func clearFinished() {
        lock.lock(); jobsByID = jobsByID.filter { !$0.value.state.isTerminal }; lock.unlock()
        persistAndNotify()
    }

    /// 帳號登入／重新登入成功後呼叫（sub 比對由 AccountManager.applyLogin 負責）。
    public func accountDidLogin(_ accountID: UUID) {
        let now = sync.now()
        for job in jobs where job.accountID == accountID {
            switch job.state {
            case .waitingLogin:
                if covers(accountID, fireAt: job.fireAt) {
                    mutate(job.id) { $0.state = .waiting }
                    log.append(.info, .resumed, "重新登入完成，授權可撐到開火時間", account: job.accountName, campaign: job.campaign.title)
                }
            case .pausedLogin:
                if let end = job.campaign.endsAt, now >= end {
                    mutate(job.id) { $0.state = .gaveUp; $0.message = "重新登入時活動已結束" }
                    log.append(.warn, .gaveUp, "重新登入時活動已結束，不再接續", account: job.accountName, campaign: job.campaign.title)
                    continue
                }
                let s = settings()
                let cap = s.retryEnabled ? s.retryMaxAttempts : 1
                if job.attempt >= cap {
                    mutate(job.id) { $0.state = .gaveUp; $0.message = "嘗試次數已用盡（\(job.attempt)/\(cap)）" }
                    log.append(.error, .gaveUp, "嘗試次數已用盡，不再接續", account: job.accountName, campaign: job.campaign.title, attempt: job.attempt, maxAttempts: cap)
                    continue
                }
                guard auth.credential(for: accountID) != nil else { continue }
                mutate(job.id) { $0.state = .retryWait; $0.nextRetryAt = now; $0.message = nil }
                log.append(.info, .resumed, "重新登入完成，自動接續抽選（已用 \(job.attempt) 次）", account: job.accountName, campaign: job.campaign.title, attempt: job.attempt, maxAttempts: cap)
                spawn(job.id) { await self.runWhenTurn(job.id, checkStatusFirst: true, resumed: true) }
            default: break
            }
        }
    }

    /// B3：授權會在抽選開始前過期時的提示文字。
    public func loginAdvice(for job: Job, timeZone: TimeZone = .current) -> LoginAdvice? {
        guard job.state == .waitingLogin else { return nil }
        let earliest = job.fireAt.addingTimeInterval(config.loginBuffer - lifetime(of: job.accountID))
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.timeZone = timeZone; f.dateFormat = "HH:mm"
        return LoginAdvice(earliestLogin: earliest, message: "此帳號授權會在抽選開始前過期，請在 \(f.string(from: earliest)) 之後重新登入")
    }

    // MARK: 重啟恢復

    /// App 啟動時呼叫：載入持久化的任務並接續。
    public func restore() {
        let saved = store.load()
        let now = sync.now()
        lock.lock()
        for j in saved { jobsByID[j.id] = j; nextSeq = max(nextSeq, j.seq + 1) }
        lock.unlock()
        for j in saved where !j.state.isTerminal {
            let hasCred = auth.credential(for: j.accountID).map { $0.expiresAt > now } ?? false
            if let end = j.campaign.endsAt, now >= end {
                mutate(j.id) { $0.state = .gaveUp; $0.message = "App 重新啟動時活動已結束" }
                log.append(.warn, .gaveUp, "App 重新啟動時活動已結束，任務標為放棄", account: j.accountName, campaign: j.campaign.title)
                continue
            }
            switch j.state {
            case .waiting, .waitingLogin, .preflight:
                if j.mode != .now && j.fireAt > now {
                    mutate(j.id) { $0.state = self.covers(j.accountID, fireAt: j.fireAt) ? .waiting : .waitingLogin }
                    log.append(.info, .resumed, "App 重新啟動，已恢復排程", account: j.accountName, campaign: j.campaign.title)
                    spawn(j.id) { await self.timeline(j.id) }
                } else if hasCred {
                    mutate(j.id) { $0.state = .waiting }
                    log.append(.warn, .resumed, "App 在預定時間之後才啟動，立即抽選", account: j.accountName, campaign: j.campaign.title)
                    spawn(j.id) { await self.runWhenTurn(j.id, checkStatusFirst: true, resumed: true) }
                } else {
                    mutate(j.id) { $0.state = .pausedLogin; $0.message = "App 重新啟動時已過預定時間且尚未登入；登入後自動接續" }
                    log.append(.warn, .pausedLogin, "App 在預定時間之後才啟動且尚未登入，任務暫停；登入後自動接續", account: j.accountName, campaign: j.campaign.title)
                }
            case .drawing, .retryWait:
                if hasCred {
                    mutate(j.id) { $0.state = .retryWait; $0.nextRetryAt = now }
                    log.append(.info, .resumed, "App 重新啟動，接續抽選（已用 \(j.attempt) 次，先查詢狀態）", account: j.accountName, campaign: j.campaign.title, attempt: j.attempt, maxAttempts: j.maxAttempts)
                    spawn(j.id) { await self.runWhenTurn(j.id, checkStatusFirst: true, resumed: true) }
                } else {
                    mutate(j.id) { $0.state = .pausedLogin; $0.message = "App 重新啟動時沒有有效授權；登入後自動接續" }
                    log.append(.warn, .pausedLogin, "App 重新啟動時沒有有效授權，任務暫停", account: j.accountName, campaign: j.campaign.title)
                }
            case .pausedLogin, .done, .gaveUp, .skippedNeedsLogin, .cancelled: break
            }
        }
        // 只留最近的已結束任務
        lock.lock()
        let terminal = jobsByID.values.filter { $0.state.isTerminal }.sorted { $0.updatedAt > $1.updatedAt }
        for old in terminal.dropFirst(config.keepTerminalJobs) { jobsByID[old.id] = nil }
        lock.unlock()
        persistAndNotify()
    }
}
