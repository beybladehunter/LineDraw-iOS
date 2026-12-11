import XCTest
@testable import LineDrawCore

/// 端對端整合測試：真實 URLSession ↔ 本機假 LINE 伺服器（token 端點＋優惠券 API），伺服器可程式化回 503／401／逾時／斷線。
/// 不碰真實 LINE；等待用假時鐘（虛擬時間），網路是真的。
final class LocalServerTests: XCTestCase {
    typealias Req = LocalHTTPServer.Request
    typealias Reply = LocalHTTPServer.Reply

    private func rig(server: LocalHTTPServer, apiTimeout: TimeInterval = 5) -> Rig {
        Rig(start: Date(), client: URLSessionHTTPClient(), endpoints: .local(server.baseURL), apiTimeout: apiTimeout)
    }
    private func server(_ handler: @escaping (Req) -> Reply) throws -> LocalHTTPServer {
        let s = LocalHTTPServer(); s.setHandler(handler); try s.start()
        addTeardownBlock { s.stop() }
        return s
    }
    private func ok(_ body: String) -> Reply { .respond(status: 200, body: body) }
    private func login(_ rig: Rig, name: String = "小明", sub: String = "uE2E") throws -> Account { try rig.login(name, sub: sub, lifetime: 3600) }

    func testEndToEndTokenExchangeLoginAndDrawOverRealHTTP() async throws {
        let now = Date()
        let jwt = makeJWT(exp: now.addingTimeInterval(3600), iat: now, sub: "uE2E", name: "端對端")
        let srv = try server { [self] req in
            if req.path == "/oauth2/v2.1/token" { return ok(#"{"access_token":"NOT-USED","id_token":"\#(jwt)","refresh_token":"NOT-USED","expires_in":43200}"#) }
            if req.method == "GET" { return ok(FakeHTTP.infoPending) }
            return ok(FakeHTTP.drawResult("WON", ticket: "TK-E2E"))
        }
        let rig = rig(server: srv)
        // 1) 授權碼換 token（本機假伺服器）
        let tokens = try await TokenExchanger(http: URLSessionHTTPClient(), endpoints: .local(srv.baseURL)).exchange(code: "CODE-1", verifier: "VERIFIER-1")
        let tokenReq = try XCTUnwrap(srv.requests.first)
        XCTAssertEqual(tokenReq.method, "POST"); XCTAssertEqual(tokenReq.headers["content-type"], "application/x-www-form-urlencoded;charset=UTF-8")
        XCTAssertEqual(String(decoding: tokenReq.body, as: UTF8.self), TokenExchanger.requestBody(code: "CODE-1", verifier: "VERIFIER-1"))
        let account = try rig.accounts.applyLogin(tokens, reloginOf: nil, now: rig.clock.now()).account
        XCTAssertEqual(account.sub, "uE2E")
        // 2) 抽選
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [account.id], mode: .now))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done); XCTAssertEqual(rig.job.resultStatus, "WON")
        let coupon = srv.requests.filter { $0.path.hasPrefix("/api/v2/coupon/") }
        XCTAssertEqual(coupon.map(\.method), ["GET", "POST"])
        XCTAssertEqual(coupon[0].path, "/api/v2/coupon/\(testKey)")
        XCTAssertEqual(coupon[0].headers["authorization"], "Bearer \(jwt)", "Bearer 是 id_token")
        XCTAssertEqual(coupon[0].headers["accept"], "application/json")
        XCTAssertEqual(coupon[1].path, "/api/v2/coupon/\(testKey)/draw"); XCTAssertEqual(coupon[1].query, "shouldEnsureFriend=true&insightParam=")
        XCTAssertEqual(coupon[1].headers["content-length"], "0", "POST 必須帶 Content-Length: 0（否則 Akamai 回 411）")
        XCTAssertTrue(coupon[1].body.isEmpty)
        XCTAssertEqual(rig.results.result(account.id, testKey)?.ticketID, "TK-E2E")
    }

    func testServerThatRejectsMissingContentLengthWith411IsSatisfied() async throws {
        let srv = try server { [self] req in
            if req.method == "POST" && req.headers["content-length"] == nil { return .respond(status: 411) }
            return req.method == "GET" ? ok(FakeHTTP.infoPending) : ok(FakeHTTP.drawResult("LOST"))
        }
        let rig = rig(server: srv); let a = try login(rig)
        let out = await rig.drive(rig.context(a), checkStatusFirst: true)
        XCTAssertEqual(out, .finished(status: "LOST", existing: false, ticketID: "T-1", attempts: 1))
    }

    func testServiceUnavailableThreeTimesThenSuccessOverRealHTTP() async throws {
        let counter = Box<Int>(); counter.value = 0
        let srv = try server { [self] req in
            if req.method == "GET" { return ok(FakeHTTP.infoPending) }
            counter.value = (counter.value ?? 0) + 1
            return counter.value! <= 3 ? .respond(status: 503, body: "busy") : ok(FakeHTTP.drawResult("WON"))
        }
        let rig = rig(server: srv); let a = try login(rig)
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "T-1", attempts: 4))
        XCTAssertEqual(srv.requests("POST").count, 4)
        XCTAssertEqual(srv.requests("GET").count, 0)
    }

    func testRealTimeoutOnPostThenStatusCheckFindsResultAndNeverResends() async throws {
        let srv = try server { [self] req in
            req.method == "POST" ? .hang : ok(FakeHTTP.infoWith("WON"))
        }
        let rig = rig(server: srv, apiTimeout: 0.4)
        let a = try login(rig)
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: true, ticketID: nil, attempts: 2))
        XCTAssertEqual(srv.requests("POST").count, 1, "逾時後先查狀態，已有結果就不重送")
        XCTAssertEqual(srv.requests("GET").count, 1)
    }

    func testDroppedConnectionDuringPostIsUncertainThenRechecked() async throws {
        let posts = Box<Int>(); posts.value = 0
        let srv = try server { [self] req in
            if req.method == "GET" { return ok(FakeHTTP.infoPending) }
            posts.value = (posts.value ?? 0) + 1
            return posts.value == 1 ? .drop : ok(FakeHTTP.drawResult("LOST"))
        }
        let rig = rig(server: srv); let a = try login(rig)
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "LOST", existing: false, ticketID: "T-1", attempts: 2))
        XCTAssertEqual(srv.requests.map(\.method), ["POST", "GET", "POST"])
    }

    func testUnauthorizedPausesAndSendsNothingAfter401() async throws {
        let srv = try server { req in req.method == "POST" ? .respond(status: 401, body: #"{"message":"Invalid idToken"}"#) : .respond(status: 200, body: FakeHTTP.infoPending) }
        let rig = rig(server: srv); let a = try login(rig)
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .pausedLogin(attempts: 0))
        XCTAssertEqual(srv.requests.count, 1)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
    }

    func testOfflineServerDownIsTransientWithoutStatusCheckAndExhausts() async throws {
        let srv = try server { [self] _ in ok(FakeHTTP.infoPending) }
        let rig = rig(server: srv); let a = try login(rig)
        rig.settings.value.retryMaxAttempts = 3
        srv.stop()          // 連線被拒：請求確定沒有送達
        let out = await rig.drive(rig.context(a))
        guard case .gaveUp(.exhausted, _, _, 3) = out else { return XCTFail("\(out)") }
        XCTAssertTrue(srv.requests.isEmpty); XCTAssertEqual(rig.notices.count(.gaveUp), 1)
    }

    func testNonRetryableErrorOverRealHTTPShowsStatusAndBody() async throws {
        let srv = try server { req in req.method == "POST" ? .respond(status: 403, body: #"{"code":"FORBIDDEN"}"#) : .respond(status: 200, body: FakeHTTP.infoPending) }
        let rig = rig(server: srv); let a = try login(rig)
        let out = await rig.drive(rig.context(a), checkStatusFirst: true)
        guard case .gaveUp(.terminalError, let message, 403, 1) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(message, "HTTP 403：{\"code\":\"FORBIDDEN\"}")
    }

    func testServerDateHeaderSkewIsLearnedOverRealHTTP() async throws {
        let srv = try server { [self] _ in ok(FakeHTTP.infoPending) }
        srv.dateSkew = 9
        let rig = rig(server: srv); let a = try login(rig)
        _ = await rig.drive(rig.context(a), checkStatusFirst: true)
        XCTAssertEqual(rig.sync.offset, 9, accuracy: 1.2)
        XCTAssertTrue(rig.sync.hasSkewWarning)
    }

    func testScheduledJobEndToEndPreflightThenPostOverRealHTTP() async throws {
        let srv = try server { [self] req in req.method == "GET" ? ok(FakeHTTP.infoPending) : ok(FakeHTTP.drawResult("WON")) }
        let rig = rig(server: srv); let a = try login(rig)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(300)))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done)
        XCTAssertEqual(srv.requests.map(\.method), ["GET", "POST"], "預檢 GET → 開火 POST")
    }
}
