import XCTest
@testable import LineDrawCore

/// 規格 §5 重試與 B4／B6／B7／B8／B9 的引擎行為。全部用假時鐘＋假 HTTP，不碰真實 LINE。
final class EngineTests: XCTestCase {
    func testFirstAttemptWinsAndRequestShapeIsExact() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("WON", ticket: "TK-9"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "TK-9", attempts: 1))
        XCTAssertEqual(rig.http.posts.count, 1); XCTAssertEqual(rig.http.gets.count, 0)
        let p = rig.http.posts[0]
        XCTAssertEqual(p.url.path, "/api/v2/coupon/\(testKey)/draw")
        XCTAssertEqual(p.url.query, "shouldEnsureFriend=true&insightParam=")
        XCTAssertEqual(p.body, "")
        let token = rig.secrets.read("idtoken.\(a.id.uuidString)")!
        XCTAssertEqual(p.headers["Authorization"], "Bearer \(token)")
        XCTAssertEqual(p.headers["Accept"], "application/json")
        XCTAssertEqual(rig.events, [.attempt, .resultWon])
    }

    func testRetriesThroughFourServiceUnavailableThenSucceeds() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.status(503), .status(503), .status(503), .status(503), .json(200, FakeHTTP.drawResult("WON"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "T-1", attempts: 5))
        XCTAssertEqual(rig.http.posts.count, 5)
        XCTAssertEqual(rig.http.gets.count, 0, "503 是明確回應，不需要先查狀態")
        for (x, y) in zip(rig.http.posts, rig.http.posts.dropFirst()) { XCTAssertEqual(y.at.timeIntervalSince(x.at), 3, accuracy: 0.001) }
        XCTAssertEqual(rig.count(.retryWait), 8)   // 每次失敗兩筆（錯誤＋幾秒後重試）
        XCTAssertTrue(rig.log.entries.contains { $0.event == .attempt && $0.attempt == 5 && $0.maxAttempts == 30 })
    }

    func testServiceUnavailableExhaustsAttemptsExactlyAndNotifies() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryMaxAttempts = 5
        rig.http.scripts["POST"] = [.status(503)]
        let out = await rig.drive(rig.context(a))
        guard case .gaveUp(.exhausted, _, let status, let attempts) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(status, 503); XCTAssertEqual(attempts, 5)
        XCTAssertEqual(rig.http.posts.count, 5, "總嘗試次數含第一次")
        XCTAssertEqual(rig.notices.count(.gaveUp), 1)
        XCTAssertEqual(rig.count(.gaveUp), 1)
        XCTAssertEqual(rig.settings.value.retrySummary, "最多嘗試 5 次（含第一次），每次間隔 3 秒")
    }

    func testDefaultsMatchSpec() {
        let s = LDSettings()
        XCTAssertTrue(s.retryEnabled); XCTAssertEqual(s.retryIntervalSec, 3); XCTAssertEqual(s.retryMaxAttempts, 30)
        XCTAssertEqual(s.expiryWarnMin, 10); XCTAssertEqual(s.reloginLeadMin, 15); XCTAssertTrue(s.notificationsEnabled)
        XCTAssertEqual(s.retrySummary, "最多嘗試 30 次（含第一次），每次間隔 3 秒")
    }

    func testSettingsAreClampedToDocumentedRanges() {
        var s = LDSettings(); s.retryIntervalSec = 0; s.retryMaxAttempts = 5000; s.expiryWarnMin = 99; s.reloginLeadMin = 0
        let c = s.clamped()
        XCTAssertEqual(c.retryIntervalSec, 1); XCTAssertEqual(c.retryMaxAttempts, 999); XCTAssertEqual(c.expiryWarnMin, 50); XCTAssertEqual(c.reloginLeadMin, 1)
        s.retryIntervalSec = 500; s.retryMaxAttempts = 0; s.expiryWarnMin = -3; s.reloginLeadMin = 70
        let d = s.clamped()
        XCTAssertEqual(d.retryIntervalSec, 120); XCTAssertEqual(d.retryMaxAttempts, 1); XCTAssertEqual(d.expiryWarnMin, 1); XCTAssertEqual(d.reloginLeadMin, 55)
        // 解碼時也會夾回範圍；缺少的欄位用預設
        let decoded = try! JSONDecoder().decode(LDSettings.self, from: Data(#"{"retryIntervalSec":9999}"#.utf8))
        XCTAssertEqual(decoded.retryIntervalSec, 120); XCTAssertEqual(decoded.retryMaxAttempts, 30)
    }

    func testRetryIntervalAndMaxAttemptsSettingsTakeEffect() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryIntervalSec = 7; rig.settings.value.retryMaxAttempts = 3
        rig.http.scripts["POST"] = [.status(503)]
        _ = await rig.drive(rig.context(a))
        XCTAssertEqual(rig.http.posts.count, 3)
        XCTAssertEqual(rig.http.posts[1].at.timeIntervalSince(rig.http.posts[0].at), 7, accuracy: 0.001)
        XCTAssertEqual(rig.http.posts[2].at.timeIntervalSince(rig.http.posts[1].at), 7, accuracy: 0.001)
    }

    func testRetryDisabledRecordsFailureWithoutRetrying() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryEnabled = false
        rig.http.scripts["POST"] = [.status(503)]
        let out = await rig.drive(rig.context(a))
        guard case .gaveUp(.retryDisabled, _, 503, 1) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(rig.http.posts.count, 1)
        XCTAssertEqual(rig.notices.count(.gaveUp), 1)
    }

    func testBadGatewayAndGatewayTimeoutAreRetryableToo() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.status(502), .status(504), .status(503), .json(200, FakeHTTP.drawResult("LOST"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "LOST", existing: false, ticketID: "T-1", attempts: 4))
    }

    func testNonRetryableStatusesStopAndShowRawStatusAndBody() async throws {
        for status in [400, 403, 404, 410, 500] {
            let rig = Rig(); let a = try rig.login()
            let body = String(repeating: "X", count: 300)
            rig.http.scripts["POST"] = [.json(status, body)]
            let out = await rig.drive(rig.context(a))
            guard case .gaveUp(.terminalError, let message, let s, let attempts) = out else { return XCTFail("\(status) \(out)") }
            XCTAssertEqual(s, status); XCTAssertEqual(attempts, 1); XCTAssertEqual(rig.http.posts.count, 1)
            XCTAssertTrue(message.hasPrefix("HTTP \(status)："))
            XCTAssertEqual(message.count, "HTTP \(status)：".count + 200, "只顯示回應前 200 字")
        }
    }

    // MARK: B4 授權

    func testUnauthorizedMidwayStopsImmediatelyAndKeepsUsedAttempts() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.status(503), .status(503), .status(401), .json(200, FakeHTTP.drawResult("WON"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .pausedLogin(attempts: 2), "401 沒有真正抽到，不算一次嘗試")
        XCTAssertEqual(rig.http.posts.count, 3, "401 之後不再送出任何請求")
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        XCTAssertNil(rig.accounts.credential(for: a.id))
        XCTAssertEqual(rig.notices.count(.tokenExpired), 1)
        XCTAssertEqual(rig.count(.pausedLogin), 1)
    }

    func testStatusCheckUnauthorizedAlsoPauses() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["GET"] = [.status(401)]
        let out = await rig.drive(rig.context(a), checkStatusFirst: true)
        XCTAssertEqual(out, .pausedLogin(attempts: 0)); XCTAssertEqual(rig.http.posts.count, 0)
    }

    func testExpiryWarningSentOnceThenPausedAtExpiryWithNoRequestAfterExpiry() async throws {
        let rig = Rig(); let a = try rig.login(lifetime: 200)    // 剩 200 秒，門檻 10 分鐘 → 一開始就算「即將到期」
        rig.settings.value.retryIntervalSec = 30
        rig.http.scripts["POST"] = [.status(503)]
        let exp = rig.accounts.account(a.id)!.expiresAt!
        let out = await rig.drive(rig.context(a))
        guard case .pausedLogin = out else { return XCTFail("\(out)") }
        XCTAssertEqual(rig.notices.count(.tokenExpiring), 1, "同一個任務只通知一次")
        XCTAssertEqual(rig.notices.count(.tokenExpired), 1)
        XCTAssertTrue(rig.http.posts.allSatisfy { $0.at < exp }, "到期後不得再送出請求")
        // 校正後時間的估計誤差 ≤ 1 秒（Date 標頭只有 1 秒解析度）
        XCTAssertEqual(rig.clock.now().timeIntervalSince(exp), 0, accuracy: 1.0, "在到期時刻停止，不會等滿重試間隔")
        let n = rig.http.requests.count
        rig.clock.advance(by: 600)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.http.requests.count, n)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
    }

    func testLongRetryWaitIsSlicedIntoTenSecondAuthChecks() async throws {
        let rig = Rig(); let a = try rig.login(lifetime: 3600)
        rig.settings.value.retryIntervalSec = 120; rig.settings.value.retryMaxAttempts = 2
        rig.http.scripts["POST"] = [.status(503)]
        let before = rig.clock.registrationCount
        _ = await rig.drive(rig.context(a))
        XCTAssertEqual(rig.clock.registrationCount - before, 12, "120 秒等待切成 12 段 10 秒，每段之後檢查授權")
        XCTAssertEqual(rig.http.posts[1].at.timeIntervalSince(rig.http.posts[0].at), 120, accuracy: 0.001)
    }

    func testTokenExpiringInTheMiddleOfALongWaitPausesAtExpiryNotAfter() async throws {
        let rig = Rig(); let a = try rig.login(lifetime: 100)
        rig.settings.value.retryIntervalSec = 120
        rig.http.scripts["POST"] = [.status(503)]
        let exp = rig.accounts.account(a.id)!.expiresAt!
        let out = await rig.drive(rig.context(a))
        guard case .pausedLogin(1) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(rig.http.posts.count, 1, "第二次嘗試之前授權就過期了，不得送出")
        XCTAssertLessThanOrEqual(rig.clock.now().timeIntervalSince(exp), 1.0)
    }

    func testResumeWithExhaustedAttemptsGivesUpWithoutAnyRequest() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryMaxAttempts = 4
        let out = await rig.drive(rig.context(a), startAttempts: 4, checkStatusFirst: true)
        guard case .gaveUp(.exhausted, _, nil, 4) = out else { return XCTFail("\(out)") }
        XCTAssertTrue(rig.http.requests.isEmpty)
    }

    // MARK: B6／B7／B8

    func testTimeoutThenStatusCheckFindsAlreadyDrawnAndNeverResends() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.fail(.timeout), .json(200, FakeHTTP.drawResult("LOST"))]
        rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith("WON"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: true, ticketID: nil, attempts: 2))
        XCTAssertEqual(rig.http.posts.count, 1, "結果不確定時不得盲目重送")
        XCTAssertEqual(rig.http.gets.count, 1)
        XCTAssertEqual(rig.count(.resultAlready), 1)
        // 順序：POST（逾時）→ GET → 結束
        let order = rig.http.requests.map(\.method)
        XCTAssertEqual(order, ["POST", "GET"])
    }

    func testTimeoutThenStatusPendingThenPostsAgain() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.fail(.reset), .json(200, FakeHTTP.drawResult("WON"))]
        rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith("PENDING"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "T-1", attempts: 2))
        XCTAssertEqual(rig.http.requests.map(\.method), ["POST", "GET", "POST"])
    }

    func testOfflineIsTransientLikeServiceUnavailableWithoutStatusCheck() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.fail(.offline), .fail(.offline), .json(200, FakeHTTP.drawResult("LOST"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "LOST", existing: false, ticketID: "T-1", attempts: 3))
        XCTAssertEqual(rig.http.gets.count, 0, "請求確定沒送出（離線），不必先查狀態")
    }

    func testOfflineExhaustedNotifiesUser() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryMaxAttempts = 3
        rig.http.scripts["POST"] = [.fail(.offline)]
        let out = await rig.drive(rig.context(a))
        guard case .gaveUp(.exhausted, _, nil, 3) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(rig.notices.count(.gaveUp), 1)
    }

    func testStatusCheckFailureDuringUncertainStateKeepsCheckingBeforePosting() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.fail(.timeout), .json(200, FakeHTTP.drawResult("WON"))]
        rig.http.scripts["GET"] = [.status(503), .json(200, FakeHTTP.infoWith("PENDING"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "T-1", attempts: 3))
        XCTAssertEqual(rig.http.requests.map(\.method), ["POST", "GET", "GET", "POST"], "狀態沒確認前不送 POST")
    }

    func testMalformedSuccessBodyIsTreatedAsUncertain() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.json(200, "<html>oops</html>"), .json(200, FakeHTTP.drawResult("WON"))]
        rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith("PENDING"))]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "WON", existing: false, ticketID: "T-1", attempts: 2))
        XCTAssertEqual(rig.http.requests.map(\.method), ["POST", "GET", "POST"])
    }

    func testExistingResultIsRecordedWithoutPosting() async throws {
        for status in ["WON", "LOST", "REVIEW", "something_else"] {
            let rig = Rig(); let a = try rig.login()
            rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith(status))]
            let out = await rig.drive(rig.context(a), checkStatusFirst: true)
            XCTAssertEqual(out, .finished(status: status.uppercased(), existing: true, ticketID: nil, attempts: 1))
            XCTAssertTrue(rig.http.posts.isEmpty, "已有結果不得送出 POST")
        }
    }

    func testNullOrPendingStatusMeansNotDrawnYet() async throws {
        for body in [FakeHTTP.infoPending, FakeHTTP.infoWith("PENDING"), FakeHTTP.infoWith("")] {
            let rig = Rig(); let a = try rig.login()
            rig.http.scripts["GET"] = [.json(200, body)]
            rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("LOST"))]
            let out = await rig.drive(rig.context(a), checkStatusFirst: true)
            XCTAssertEqual(out, .finished(status: "LOST", existing: false, ticketID: "T-1", attempts: 1))
            XCTAssertEqual(rig.http.requests.map(\.method), ["GET", "POST"])
        }
    }

    func testMissingLotteryStatusInDrawResponseIsReview() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.json(200, "{}")]
        let out = await rig.drive(rig.context(a))
        XCTAssertEqual(out, .finished(status: "REVIEW", existing: false, ticketID: nil, attempts: 1))
        XCTAssertEqual(rig.count(.resultReview), 1)
    }

    // MARK: B9 活動時間

    func testCampaignEndingDuringRetryStopsWithoutFurtherPosts() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.status(503)]
        let ctx = rig.context(a, end: 10)
        let end = ctx.campaignEnd!
        let out = await rig.drive(ctx)
        guard case .gaveUp(.campaignEnded, _, _, _) = out else { return XCTFail("\(out)") }
        XCTAssertTrue(rig.http.posts.allSatisfy { $0.at < end })
        XCTAssertEqual(rig.http.posts.count, 4)   // 0、3、6、9 秒
    }

    func testClockOffsetIsLearnedFromServerDateHeader() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.serverSkew = 5
        rig.http.scripts["POST"] = [.status(503), .status(503), .status(503), .json(200, FakeHTTP.drawResult("LOST"))]
        _ = await rig.drive(rig.context(a))
        XCTAssertEqual(rig.sync.offset, 5, accuracy: 1.0)
        XCTAssertTrue(rig.sync.hasSkewWarning)
        XCTAssertGreaterThan(rig.sync.sampleCount, 3)
    }

    func testCancelDuringRetryWaitReturnsCancelled() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.http.scripts["POST"] = [.status(503)]
        let box = Box<EngineOutcome>(); let engine = rig.engine(); let ctx = rig.context(a)
        let task = Task { box.value = await engine.run(ctx, checkStatusFirst: false) { _ in } }
        while rig.clock.waiterCount == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel(); await task.value
        XCTAssertEqual(box.value, .cancelled(attempts: 1))
    }

    func testProgressReportsAttemptsAndNextRetry() async throws {
        let rig = Rig(); let a = try rig.login()
        rig.settings.value.retryMaxAttempts = 3
        rig.http.scripts["POST"] = [.status(503)]
        let seen = Box<[EngineProgress]>(); seen.value = []
        let lock = NSLock()
        _ = await rig.drive(rig.context(a)) { p in lock.lock(); seen.value = (seen.value ?? []) + [p]; lock.unlock() }
        let list = seen.value!
        XCTAssertTrue(list.contains { $0.attempt == 1 && $0.phase == .drawing })
        XCTAssertTrue(list.contains { $0.attempt == 2 && $0.phase == .retryWait && $0.nextRetryAt != nil && $0.maxAttempts == 3 })
    }
}
