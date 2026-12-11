import XCTest
@testable import LineDrawCore

// MARK: - 假時鐘（虛擬時間；sleep 登記等待者，由 run(until:) 推進時間）

final class ManualClock: LDClock, @unchecked Sendable {
    private struct Waiter { let id: UUID; let deadline: Date; let cont: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var current: Date
    private var waiters: [Waiter] = []
    private(set) var registrations = 0
    /// 本機時鐘比「真實時間軸」快多少（模擬手機時鐘不準）。
    init(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    var waiterCount: Int { lock.lock(); defer { lock.unlock() }; return waiters.count }
    var registrationCount: Int { lock.lock(); defer { lock.unlock() }; return registrations }

    func sleep(for seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        if seconds <= 0 { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled { lock.unlock(); c.resume(throwing: CancellationError()); return }
                registrations += 1
                waiters.append(Waiter(id: id, deadline: current.addingTimeInterval(seconds), cont: c))
                lock.unlock()
            }
        } onCancel: {
            lock.lock(); let w = waiters.first { $0.id == id }; waiters.removeAll { $0.id == id }; lock.unlock()
            w?.cont.resume(throwing: CancellationError())
        }
    }

    /// 把時間推進到最早的等待者並叫醒它們。沒有等待者回 false。
    @discardableResult
    func advanceToNextWaiter() -> Bool {
        lock.lock()
        guard let next = waiters.map(\.deadline).min() else { lock.unlock(); return false }
        if next > current { current = next }
        let due = waiters.filter { $0.deadline <= current }
        waiters.removeAll { $0.deadline <= current }
        lock.unlock()
        due.forEach { $0.cont.resume() }
        return true
    }

    func advance(by seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds)
        let due = waiters.filter { $0.deadline <= current }
        waiters.removeAll { $0.deadline <= current }
        lock.unlock()
        due.forEach { $0.cont.resume() }
    }

    /// 反覆「等任務安靜 → 推進到下一個等待者」直到條件成立。
    func run(until condition: () -> Bool, maxVirtual: TimeInterval = 4 * 3600, file: StaticString = #filePath, line: UInt = #line) async {
        let limit = now().addingTimeInterval(maxVirtual)
        var quietPolls = 0
        var lastReg = registrationCount
        var spins = 0
        while !condition() {
            try? await Task.sleep(nanoseconds: 2_000_000)
            spins += 1
            if spins > 20_000 { XCTFail("等待逾時（實際時間）", file: file, line: line); return }
            let reg = registrationCount
            if reg == lastReg && waiterCount > 0 { quietPolls += 1 } else { quietPolls = 0; lastReg = reg }
            if quietPolls >= 4 {
                quietPolls = 0
                if now() > limit { XCTFail("虛擬時間超過上限", file: file, line: line); return }
                advanceToNextWaiter()
                lastReg = registrationCount
            }
        }
    }
}

// MARK: - 假 HTTP（可程式化回 503／401／逾時／斷線）

final class FakeHTTP: HTTPClient, @unchecked Sendable {
    enum Step {
        case json(Int, String)
        case status(Int)
        case fail(TransportFailure)
        case hang        // 永遠不回應，直到被取消
    }
    struct Recorded { let method: String; let url: URL; let headers: [String: String]; let body: String; let at: Date; var path: String { url.path } }

    let clock: ManualClock
    private let lock = NSLock()
    private var log: [Recorded] = []
    private var counters: [String: Int] = [:]
    var scripts: [String: [Step]] = [:]
    /// 伺服器時鐘比虛擬本機時鐘快多少秒（影響回應的 Date 標頭）。
    var serverSkew: TimeInterval = 0
    /// 每個請求的虛擬耗時。
    var latency: TimeInterval = 0
    var onRequest: (@Sendable (Recorded) -> Void)?
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private var inFlightByMethod: [String: Int] = [:]
    private(set) var maxInFlightByMethod: [String: Int] = [:]

    static let infoPending = #"{"title":"測試活動","isLottery":true,"maxTicketPerUser":1,"bot":{"name":"測試店"},"userStats":{"lotteryStatus":null}}"#
    static func infoWith(_ status: String) -> String { #"{"title":"測試活動","isLottery":true,"maxTicketPerUser":1,"bot":{"name":"測試店"},"userStats":{"lotteryStatus":"\#(status)"}}"# }
    static func drawResult(_ status: String, ticket: String = "T-1") -> String { #"{"lotteryStatus":"\#(status)","userTicketId":"\#(ticket)"}"# }

    init(clock: ManualClock) {
        self.clock = clock
        scripts["GET"] = [.json(200, Self.infoPending)]
        scripts["POST"] = [.json(200, Self.drawResult("LOST"))]
    }

    var requests: [Recorded] { lock.lock(); defer { lock.unlock() }; return log }
    func requests(_ method: String) -> [Recorded] { requests.filter { $0.method == method && $0.path.hasPrefix("/api/v2/coupon/") } }
    var gets: [Recorded] { requests("GET") }
    var posts: [Recorded] { requests("POST") }

    private func begin(_ rec: Recorded, method: String) -> Step {
        lock.lock(); defer { lock.unlock() }
        log.append(rec)
        let n = counters[method, default: 0]; counters[method] = n + 1
        let list = scripts[method] ?? [.status(404)]
        inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
        inFlightByMethod[method, default: 0] += 1
        maxInFlightByMethod[method] = max(maxInFlightByMethod[method, default: 0], inFlightByMethod[method]!)
        return list[min(n, list.count - 1)]
    }
    private func end(_ method: String) { lock.lock(); inFlight -= 1; inFlightByMethod[method, default: 1] -= 1; lock.unlock() }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let rec = Recorded(method: request.method, url: request.url, headers: request.headers,
                           body: String(decoding: request.body ?? Data(), as: UTF8.self), at: clock.now())
        let step = begin(rec, method: request.method)
        defer { end(request.method) }
        onRequest?(rec)
        if latency > 0 { try await clock.sleep(for: latency) }
        let dateHeader = HTTPDate.format(clock.now().addingTimeInterval(serverSkew))
        switch step {
        case .json(let status, let body): return HTTPResponse(status: status, headers: ["Date": dateHeader, "Content-Type": "application/json"], body: Data(body.utf8))
        case .status(let status): return HTTPResponse(status: status, headers: ["Date": dateHeader], body: Data("error body".utf8))
        case .fail(let f): throw f
        case .hang:
            try await clock.sleep(for: 10_000_000)
            throw TransportFailure(kind: .timeout, detail: "逾時", mayHaveReachedServer: true)
        }
    }
}

extension TransportFailure {
    static let timeout = TransportFailure(kind: .timeout, detail: "逾時", mayHaveReachedServer: true)
    static let offline = TransportFailure(kind: .offline, detail: "沒有網路連線", mayHaveReachedServer: false)
    static let reset = TransportFailure(kind: .connectionLost, detail: "連線中斷", mayHaveReachedServer: true)
}

// MARK: - JWT 與設定盒

func makeJWT(exp: Date, iat: Date? = nil, sub: String = "ub8b3562f", name: String? = "測試帳號", picture: String? = nil) -> String {
    func b64(_ obj: [String: Any]) -> String { Base64URL.encode(try! JSONSerialization.data(withJSONObject: obj)) }
    var payload: [String: Any] = ["iss": "https://access.line.me", "aud": "1654883387", "exp": Int(exp.timeIntervalSince1970), "sub": sub]
    if let iat { payload["iat"] = Int(iat.timeIntervalSince1970) }
    if let name { payload["name"] = name }
    if let picture { payload["picture"] = picture }
    return b64(["alg": "ES256", "typ": "JWT"]) + "." + b64(payload) + ".c2lnbmF0dXJl"
}

final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock(); private var _v = LDSettings()
    var value: LDSettings { get { lock.lock(); defer { lock.unlock() }; return _v } set { lock.lock(); _v = newValue; lock.unlock() } }
}

let testKey = "01M8Y3957QHWZRYSZVX8N22TY4"

// MARK: - 組裝好的測試環境

final class Rig: @unchecked Sendable {
    let clock: ManualClock
    /// 預設是假 HTTP；整合測試可改成真實 URLSession＋本機假伺服器。
    let client: HTTPClient
    let endpoints: LineEndpoints
    let apiTimeout: TimeInterval
    let sync: SyncedClock
    let http: FakeHTTP
    let secrets = InMemorySecretStore()
    let settings = SettingsBox()
    let log: LogStore
    let notices = NoticeCollector()
    let results = InMemoryResultSink()
    let store = InMemoryJobStore()
    let accounts: AccountManager
    private(set) var coordinator: DrawCoordinator!

    init(maxAccounts: Int? = nil, start: Date? = nil, client: HTTPClient? = nil, endpoints: LineEndpoints? = nil, apiTimeout: TimeInterval = 15) {
        clock = start.map { ManualClock(start: $0) } ?? ManualClock()
        sync = SyncedClock(clock: clock)
        http = FakeHTTP(clock: clock)
        self.client = client ?? http
        self.endpoints = endpoints ?? .local(URL(string: "http://fake.local")!)
        self.apiTimeout = apiTimeout
        log = LogStore(clock: clock)
        let box = settings
        accounts = AccountManager(secrets: secrets, sync: sync, settings: { box.value }, maxAccounts: maxAccounts)
        coordinator = makeCoordinator()
    }

    func makeCoordinator(store: JobStore? = nil, config: DrawCoordinator.Config = .init()) -> DrawCoordinator {
        let box = settings
        let accounts = self.accounts
        return DrawCoordinator(config: config, api: CouponAPI(http: client, endpoints: endpoints, sync: sync, timeout: apiTimeout), sync: sync,
                               auth: accounts, accountLookup: { accounts.account($0) }, log: log, notifier: notices,
                               store: store ?? self.store, results: results, settings: { box.value })
    }

    func engine() -> DrawEngine {
        let box = settings
        return DrawEngine(api: CouponAPI(http: client, endpoints: endpoints, sync: sync, timeout: apiTimeout), sync: sync, auth: accounts,
                          log: log, notifier: notices, settings: { box.value })
    }

    /// 登入一個帳號（token 壽命預設 3600 秒，從「現在」起算）。
    @discardableResult
    func login(_ name: String = "小明", sub: String? = nil, lifetime: TimeInterval = 3600, reloginOf: UUID? = nil) throws -> Account {
        let now = clock.now()
        let jwt = makeJWT(exp: now.addingTimeInterval(lifetime), iat: now, sub: sub ?? "sub-\(name)", name: name)
        let tokens = LoginTokens(idToken: jwt, claims: try IDToken.parse(jwt))
        return try accounts.applyLogin(tokens, reloginOf: reloginOf, now: now).account
    }

    func ref(start: TimeInterval? = nil, end: TimeInterval? = nil, key: String = testKey, title: String = "測試活動") -> CampaignRef {
        CampaignRef(key: key, title: title, startsAt: start.map { clock.now().addingTimeInterval($0) }, endsAt: end.map { clock.now().addingTimeInterval($0) })
    }

    var events: [LogEvent] { log.entries.map(\.event) }
    func count(_ e: LogEvent) -> Int { log.entries.filter { $0.event == e }.count }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var _v: T?
    var value: T? { get { lock.lock(); defer { lock.unlock() }; return _v } set { lock.lock(); _v = newValue; lock.unlock() } }
}

extension Rig {
    func context(_ account: Account, end: TimeInterval? = nil) -> EngineContext {
        EngineContext(accountID: account.id, accountName: account.displayName, campaignKey: testKey, campaignTitle: "測試活動",
                      campaignEnd: end.map { clock.now().addingTimeInterval($0) })
    }

    /// 在虛擬時間下跑完一次引擎。
    func drive(_ ctx: EngineContext, startAttempts: Int = 0, checkStatusFirst: Bool = false, progress: @escaping @Sendable (EngineProgress) -> Void = { _ in }) async -> EngineOutcome {
        let box = Box<EngineOutcome>()
        let engine = self.engine()
        let task = Task { box.value = await engine.run(ctx, startAttempts: startAttempts, checkStatusFirst: checkStatusFirst, progress: progress) }
        await clock.run(until: { box.value != nil })
        await task.value
        return box.value!
    }
}

extension Rig {
    /// 讓虛擬時間往前走，直到所有任務都結束（或條件成立）。
    func runUntilJobsFinish(maxVirtual: TimeInterval = 6 * 3600, coordinator c: DrawCoordinator? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        let coord = c ?? coordinator!
        await clock.run(until: { !coord.hasPendingWork }, maxVirtual: maxVirtual, file: file, line: line)
    }
    func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        await clock.run(until: condition, file: file, line: line)
    }
    var job: Job { coordinator.jobs[0] }
    /// 真實時間短暫讓出，等剛被叫醒的任務跑完同步片段。
    func settle() async { try? await Task.sleep(nanoseconds: 30_000_000) }
}
