import SwiftUI
import UIKit
import WebKit
import UserNotifications
import LineDrawCore

enum LoginUIResult { case success(LoginResult), failure(String) }

@MainActor
final class AppModel: ObservableObject {
    // MARK: 依賴
    let store: DatabaseStore?
    let log: LogStore
    let sync = SyncedClock(clock: SystemClock())
    let secrets: SecretStore
    let accounts: AccountManager
    let coordinator: DrawCoordinator
    let http: HTTPClient = URLSessionHTTPClient()
    let endpoints: LineEndpoints
    let notifier = AppNotifier()
    private let network: CatalogNetwork
    let isUITest: Bool
    let supportDir: URL

    // MARK: 畫面狀態
    @Published var data = DatabaseSnapshot()
    @Published var accountList: [Account] = []
    @Published var jobs: [Job] = []
    @Published var logTick = 0
    @Published var now = Date()
    @Published var banners: [Notice] = []
    @Published var fatalStorage = false
    @Published var error: String?
    @Published var notice: String?
    @Published var syncing = false
    @Published var filter = CatalogFilter()
    @Published var selected = Set<String>()
    @Published var notificationStatus: UNAuthorizationStatus = .notDetermined
    @Published var tab = 0
    private var syncTask: Task<Void, Never>?
    private var replanTask: Task<Void, Never>?
    private var logRefreshPending = false

    init() {
        let args = ProcessInfo.processInfo.arguments
        var uiTest = false
        #if DEBUG
        uiTest = args.contains("--ui-testing")
        #endif
        isUITest = uiTest
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(uiTest ? "LineDraw-UITests" : "LineDraw", isDirectory: true)
        supportDir = support
        let keychain = KeychainSecretStore(service: uiTest ? "com.beybladehunter.linedraw.ios.uitests" : "com.beybladehunter.linedraw.ios.id-token")
        secrets = keychain
        var ep = LineEndpoints.production
        #if DEBUG
        // 除錯版可把 LINE 端點指向本機假伺服器（scripts/fake_line_server.py）；正式版沒有這個入口。
        if let i = args.firstIndex(of: "--fake-line"), i + 1 < args.count, let url = URL(string: args[i + 1]) { ep = .local(url) }
        if uiTest && args.contains("--reset-state") { try? FileManager.default.removeItem(at: support); keychain.deleteAll() }
        #endif
        endpoints = ep
        network = CatalogNetwork(http: http)
        log = LogStore(fileURL: support.appendingPathComponent("log.json"))

        var storeTemp: DatabaseStore?
        var storageFailed = false
        do { storeTemp = try DatabaseStore(file: support.appendingPathComponent("state.json")) } catch { storageFailed = true }
        store = storeTemp
        let st = storeTemp
        let sync = self.sync
        accounts = AccountManager(secrets: keychain, sync: sync, settings: { st?.snapshot.ldSettings ?? LDSettings() }, maxAccounts: nil,
                                  initial: st?.snapshot.accounts ?? [], persist: { list in _ = try? st?.mutate { try $0.saveAccounts(list) } })
        let accountsRef = accounts
        coordinator = DrawCoordinator(api: CouponAPI(http: http, endpoints: ep, sync: sync), sync: sync, auth: accountsRef,
                                      accountLookup: { accountsRef.account($0) }, log: log, notifier: notifier,
                                      store: FileJobStore(url: support.appendingPathComponent("jobs.json")),
                                      results: st ?? InMemoryResultSink(), settings: { st?.snapshot.ldSettings ?? LDSettings() })
        if storageFailed { fatalStorage = true; error = "本機資料無法讀取；原檔已保留，請勿移除 App。" }
        // 第一次啟動／從舊版升級：加入內建測試活動一次（旗標記在資料庫；使用者刪掉後不再加回；不會自動抽）
        _ = try? st?.mutate { try $0.seedTestCampaignsIfNeeded() }
        wire()
        refresh()
        coordinator.restore()
        refresh()
        NotificationService.shared.setup()
        NotificationService.shared.onStatusChange = { [weak self] s in self?.notificationStatus = s; self?.replanNotifications() }
        #if DEBUG
        DebugHooks.apply(to: self, args: args)
        #endif
    }

    private func wire() {
        store?.onChange = { [weak self] in Task { @MainActor in self?.refresh() } }
        accounts.observe { [weak self] in Task { @MainActor in self?.refresh(); self?.replanNotifications() } }
        coordinator.observe { [weak self] in Task { @MainActor in self?.refresh(); self?.replanNotifications() } }
        log.observe { [weak self] _ in Task { @MainActor in self?.scheduleLogRefresh() } }
        notifier.handler = { [weak self] n in Task { @MainActor in self?.receive(n) } }
    }

    func refresh() {
        if let s = store?.snapshot { data = s }
        accountList = accounts.accounts
        jobs = coordinator.jobs
        UIApplication.shared.isIdleTimerDisabled = coordinator.hasPendingWork     // 有排程時保持螢幕喚醒（B5）
    }
    private func scheduleLogRefresh() {
        guard !logRefreshPending else { return }
        logRefreshPending = true
        Task { try? await Task.sleep(for: .milliseconds(250)); logRefreshPending = false; logTick += 1 }
    }
    func tick() { now = Date() }
    var correctedNow: Date { sync.now() }

    // MARK: 通知
    private func receive(_ n: Notice) {
        // 抽選結果只發系統通知（結果在「紀錄」分頁），不佔畫面橫幅；授權／失敗類才顯示橫幅
        if n.kind != .result { banners.insert(n, at: 0); if banners.count > 6 { banners.removeLast() } }
        if data.ldSettings.notificationsEnabled {
            let title: String
            switch n.kind {
            case .reloginNeeded: title = "請重新登入"; case .tokenExpiring: title = "授權即將過期"; case .tokenExpired: title = "授權已過期"
            case .gaveUp: title = "抽選失敗"; case .clockSkew: title = "手機時鐘不準"; case .result: title = "抽選結果"
            }
            NotificationService.shared.post(title, n.message)
        }
    }
    func dismiss(_ n: Notice) { banners.removeAll { $0.id == n.id } }

    func replanNotifications() {
        replanTask?.cancel()
        replanTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            let accts = self.accounts
            let plan = NotificationPlanner.plan(jobs: self.coordinator.jobs, accounts: accts.accounts, hasToken: { accts.credential(for: $0.id) != nil },
                                                settings: self.data.ldSettings, now: Date(), offset: self.sync.offset)
            await NotificationService.shared.apply(plan)
        }
    }

    // MARK: 設定
    var settings: LDSettings { data.ldSettings }
    func updateSettings(_ body: (inout LDSettings) -> Void) {
        guard let store else { return }
        var s = data.ldSettings; body(&s)
        _ = try? store.mutate { try $0.saveSettings(s) }
        refresh(); replanNotifications()
    }
    func updateApp(_ body: (inout AppSettings) -> Void) {
        guard let store else { return }
        try? store.mutate { try $0.update { body(&$0.settings) } }; refresh()
    }
    func accept() { try? store?.mutate { try $0.update { $0.consentVersion = UsageDeclaration.version } }; refresh(); Task { await NotificationService.shared.requestAuthorization() } }
    func decline() { try? store?.mutate { try $0.update { $0.consentVersion = 0 } }; refresh(); notice = "尚未同意使用說明，功能保持關閉。" }
    var accepted: Bool { data.consentVersion == UsageDeclaration.version && !fatalStorage }
    var colorScheme: ColorScheme? { switch data.settings.appearance { case "dark": .dark; case "light": .light; default: nil } }

    // MARK: 清單
    var catalogSource: CatalogSource { data.catalog }
    var catalogInfo: CatalogSync { data.syncInfo(for: catalogSource) }
    var sourceDraws: [Draw] { data.draws.filter { $0.area == .website && catalogSource.owns($0) }.sorted { $0.ordinal < $1.ordinal } }
    var customDraws: [Draw] { data.draws.filter { $0.area == .custom }.sorted { $0.ordinal < $1.ordinal } }
    var allDraws: [Draw] { sourceDraws + customDraws }
    func resultRecords(for draw: Draw) -> [DrawResultRecord] {
        guard let key = draw.couponKey else { return [] }
        return (data.drawResults ?? [:]).values.filter { $0.couponKey == key }.sorted { $0.accountName < $1.accountName }
    }
    func allAccountsDone(_ draw: Draw) -> Bool {
        let ids = Set(accountList.map(\.id)); guard !ids.isEmpty else { return false }
        let done = Set(resultRecords(for: draw).filter(\.isDefinitive).map(\.accountID))
        return ids.isSubset(of: done)
    }
    var visible: [Draw] { allDraws.filter { filter.matches($0, recorded: allAccountsDone($0), now: now) } }
    var cities: [String] { Array(Set(allDraws.filter { !$0.archived }.map(\.city))).sorted() }
    var selectable: [Draw] { visible.filter { $0.drawable(at: now) } }
    var selectedDraws: [Draw] { selectable.filter { selected.contains($0.id) } }
    func toggle(_ d: Draw) { guard d.drawable(at: now) else { return }; if selected.contains(d.id) { selected.remove(d.id) } else { selected.insert(d.id) } }
    func selectAll() { selected = Set(selectable.map(\.id)) }
    func clearSelection() { selected = [] }
    var readyCount: Int { allDraws.filter { $0.runnable(at: now) }.count }

    func chooseSource(_ source: CatalogSource) {
        guard source != catalogSource else { sync(source: source); return }
        try? store?.mutate { try $0.update { $0.selectedCatalog = source } }    // 選擇立即保存；快取清單照常顯示
        selected = []; filter = CatalogFilter(); refresh()
        self.sync(source: source)
    }

    func sync(source: CatalogSource? = nil) {
        guard !syncing, let store else { return }
        let src = source ?? catalogSource
        syncing = true; notice = nil
        syncTask = Task {
            defer { syncing = false }
            do {
                let known = store.read { $0.knownCanonicalURLs(for: src) }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--catalog-failure"), src == .beybladeHunter { throw LineDrawError.message("測試來源同步失敗，保留前次清單。") }
                #endif
                let rows = try await network.fetch(source: src, known: known)
                try store.mutate { try $0.merge(rows, area: .website, source: src, selectSource: true, now: Date()) }
                refresh()
                notice = src == .beybladeHunter && rows.isEmpty ? "陀螺獵人目前沒有進行中的抽選（來源回傳空清單屬正常）。" : nil
            } catch is CancellationError {
                notice = "已取消同步，保留前次清單。"
            } catch {
                self.error = (error as? LineDrawError)?.errorDescription ?? "同步失敗：\(error.localizedDescription)（保留前次清單）"
            }
        }
    }
    func cancelSync() { syncTask?.cancel() }

    /// 手動貼上連結／編號新增活動（lin.ee 短網址會連外解析轉址）。
    func addCustom(_ input: String, title: String) async -> String? {
        do {
            let key = try await CampaignKeyResolver(http: http).resolve(input)
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            // 清單裡已經有同編號的活動、又沒有指定新名稱：不重複、不覆蓋
            if name.isEmpty, let existing = customDraws.first(where: { $0.id == "custom:\(key)" }) { notice = "「\(existing.product)」已在清單中，沒有重複新增。"; return nil }
            let draw = Draw.custom(key: key, title: name.isEmpty ? "活動 \(key.prefix(8))…" : name, input: input.trimmingCharacters(in: .whitespacesAndNewlines),
                                   ordinal: (customDraws.map(\.ordinal).max() ?? -1) + 1)     // 同編號：就地更新，不會多一筆
            try store?.mutate { try $0.addCustom(draw) }; refresh()
            return nil
        } catch { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }
    func removeCustom(_ d: Draw) { try? store?.mutate { try $0.removeCustom(id: d.id) }; selected.remove(d.id); refresh() }

    // MARK: 抽選
    struct ArmSummary { var created = 0; var skipped: [String] = []; var errors: [String] = [] }
    func arm(draws: [Draw], accountIDs: [UUID], mode: JobMode, fireAt: Date?) -> ArmSummary {
        var summary = ArmSummary()
        for d in draws {
            guard let key = d.couponKey else { summary.errors.append("\(d.product)：連結尚未解析"); continue }
            let ref = CampaignRef(key: key, title: d.product, startsAt: d.startsAt, endsAt: d.endsAt)
            do {
                let r = try coordinator.arm(ArmRequest(campaign: ref, accountIDs: accountIDs, mode: mode, fireAt: fireAt))
                summary.created += r.jobs.count
                for s in r.skipped {
                    let who = accountList.first { $0.id == s.accountID }?.displayName ?? "帳號"
                    switch s.reason {
                    case .alreadyHasResult: summary.skipped.append("\(who)：「\(d.product)」已有結果")
                    case .alreadyArmed: summary.skipped.append("\(who)：「\(d.product)」已在排程中")
                    case .needsLogin: summary.skipped.append("\(who)：需要先重新登入")
                    case .unknownAccount: break
                    }
                }
            } catch { summary.errors.append("\(d.product)：\((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
        }
        selected = []; refresh(); replanNotifications()
        return summary
    }
    func cancel(_ job: Job) { coordinator.cancel(job.id) }
    func clearFinishedJobs() { coordinator.clearFinished(); refresh() }

    // MARK: 帳號與登入
    func status(_ a: Account) -> AuthStatus { accounts.status(of: a, now: correctedNow) }
    func remaining(_ a: Account) -> TimeInterval? { accounts.remaining(of: a, now: correctedNow) }
    func removeAccount(_ a: Account) {
        coordinator.cancelAll(forAccount: a.id)
        accounts.remove(a.id)
        try? store?.mutate { try $0.removeResults(account: a.id) }
        Task { try? await WKWebsiteDataStore.remove(forIdentifier: a.webDataStoreID) }
        refresh()
    }

    /// WebView 攔截到授權導向後：驗證 → 換 token → 保存。
    func completeLogin(_ outcome: LineAuth.RedirectOutcome, pkce: PKCESession, relogin: Account?, pendingID: UUID) async -> LoginUIResult {
        func fail(_ m: String) -> LoginUIResult { log.append(.error, .loginFail, m, account: relogin?.displayName); return .failure(m) }
        switch outcome {
        case .denied(let e): return fail(e == "access_denied" ? "你在 LINE 頁面拒絕了授權。" : "LINE 回報錯誤：\(e)")
        case .stateMismatch: return fail("登入回應的 state 不一致，已中止（可能是過期的頁面）。")
        case .missingCode: return fail("登入回應沒有授權碼。")
        case .code(let code):
            do {
                let tokens = try await TokenExchanger(http: http, endpoints: endpoints).exchange(code: code, verifier: pkce.verifier)
                let result = try accounts.applyLogin(tokens, reloginOf: relogin?.id, newAccountID: pendingID)
                if result.kind == .refreshedExisting && result.account.id != pendingID { try? await WKWebsiteDataStore.remove(forIdentifier: pendingID) }
                log.append(.info, .loginOK, "\(result.kind == .added ? "新增帳號" : "重新登入")成功；授權到期 \(LogEntry.timeText(Int64(result.account.expiresAt!.timeIntervalSince1970 * 1000)))",
                           account: result.account.displayName)
                coordinator.accountDidLogin(result.account.id)
                refresh(); replanNotifications()
                return .success(result)
            } catch let e as LoginError { return fail(e.errorDescription ?? "登入失敗") }
            catch { return fail((error as? LocalizedError)?.errorDescription ?? "登入失敗：\(error.localizedDescription)") }
        }
    }
    func loginCancelled(pendingID: UUID, wasNew: Bool) {
        if wasNew { Task { try? await WKWebsiteDataStore.remove(forIdentifier: pendingID) } }
    }

    // MARK: 紀錄
    var legacyRecords: [ParticipationRecord] { store?.read { $0.legacyWebsiteRecords() } ?? [] }
    var results: [DrawResultRecord] { (data.drawResults ?? [:]).values.sorted { $0.updatedAt > $1.updatedAt } }
    func clearLog() { log.clear(); logTick += 1 }
}
