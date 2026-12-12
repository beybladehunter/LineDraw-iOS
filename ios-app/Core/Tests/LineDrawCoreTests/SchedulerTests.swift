import XCTest
@testable import LineDrawCore

/// 規格 §6：預檢時間、開火時間、並行／依序、取消、重啟後恢復。
final class SchedulerTests: XCTestCase {
    func testPreflightAtMinus90SecondsAndFirstPostAtFireTime() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("WON"))]
        await rig.runUntilJobsFinish()
        let pre = rig.http.gets.first!
        XCTAssertEqual(pre.at, T.addingTimeInterval(-90), "預檢在 T−90 秒")
        XCTAssertEqual(rig.http.gets.count, 1, "預檢已確認狀態，開火時不再先 GET（第一次 POST 準時送出）")
        XCTAssertEqual(rig.http.posts.count, 1)
        // 時鐘校正只有 1 秒精度（Date 標頭整秒），估計值可能偏差 ±0.5 秒；測試環境的「真實伺服器」正好在整秒上，
        // 估計會多出 0.5 秒。沒有安全偏移時，這裡會比真實的 T 早 0.5 秒送出；加上 +0.5 秒後最壞情況剛好落在 T。
        XCTAssertGreaterThanOrEqual(rig.http.posts[0].at, T, "絕不會比預定時間早送（含時鐘估計誤差的最壞情況）")
        XCTAssertLessThan(rig.http.posts[0].at, T.addingTimeInterval(1), "也不會晚超過 1 秒")
        XCTAssertEqual(rig.job.state, .done)
        XCTAssertEqual(rig.events.prefix(4), [.armed, .preflight, .preflight, .fire])
    }

    func testFireTimeUsesServerCorrectedClockWhenPhoneClockIsOff() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        rig.http.serverSkew = 4       // 伺服器比手機快 4 秒
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        // T 是伺服器時間軸；手機掛鐘上要提早約 4 秒送出
        XCTAssertEqual(rig.http.posts[0].at.timeIntervalSince(T), -4, accuracy: 1.0)
        XCTAssertEqual(rig.http.gets[0].at, T.addingTimeInterval(-90), "預檢前還沒有時鐘樣本，照本機時間")
    }

    func testPostFiresEvenIfPreflightStatusCheckKeepsFailingButChecksFirst() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        rig.http.scripts["GET"] = [.status(503), .status(503), .status(503), .json(200, FakeHTTP.infoPending)]
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        // 預檢 3 次都失敗 → 開火時 GET 先行（B8），然後 POST
        XCTAssertEqual(rig.http.requests.map(\.method), ["GET", "GET", "GET", "GET", "POST"])
        XCTAssertEqual(rig.job.state, .done)
    }

    func testPreflightTerminalErrorStopsWithoutPost() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        rig.http.scripts["GET"] = [.json(404, "{\"message\":\"not found\"}")]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(600)))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .gaveUp); XCTAssertTrue(rig.job.message!.contains("404"))
        XCTAssertTrue(rig.http.posts.isEmpty)
    }

    func testCancelWaitingJobSendsNothing() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(600)))
        rig.coordinator.cancel(rig.job.id)
        XCTAssertEqual(rig.job.state, .cancelled)
        await rig.settle(); rig.clock.advance(by: 1000); await rig.settle()
        XCTAssertTrue(rig.http.requests.isEmpty)
        XCTAssertFalse(rig.coordinator.hasPendingWork)
    }

    func testCancelDuringRetryStopsRequests() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        rig.http.scripts["POST"] = [.status(503)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        await rig.waitFor { rig.job.attempt >= 3 }
        rig.coordinator.cancel(rig.job.id)
        let n = rig.http.requests.count
        rig.clock.advance(by: 500); await rig.settle()
        XCTAssertEqual(rig.http.requests.count, n); XCTAssertEqual(rig.job.state, .cancelled)
    }

    func testDuplicateAndAlreadyDoneAccountsAreSkipped() throws {
        let rig = Rig(); let a = try rig.login("甲", sub: "a", lifetime: 7200); let b = try rig.login("乙", sub: "b", lifetime: 7200)
        let T = rig.clock.now().addingTimeInterval(600)
        let first = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        XCTAssertEqual(first.jobs.count, 1)
        rig.results.record(DrawResultRecord(accountID: b.id, accountName: "乙", couponKey: testKey, status: "LOST", updatedAt: rig.clock.now()))
        let second = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id, b.id, UUID()], mode: .atTime, fireAt: T))
        XCTAssertTrue(second.jobs.isEmpty)
        XCTAssertEqual(second.skipped.map(\.reason), [.alreadyArmed, .alreadyHasResult, .unknownAccount])
        rig.coordinator.stopAllTasks()
    }

    func testAccountsDrawInParallelUpToFiveAndSameAccountCampaignsRunInOrder() async throws {
        let rig = Rig()
        let accounts = try (0..<7).map { try rig.login("帳號\($0)", sub: "u\($0)", lifetime: 7200) }
        rig.http.latency = 2
        rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("LOST"))]
        let T = rig.clock.now().addingTimeInterval(300)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: accounts.map(\.id), mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.http.posts.count, 7)
        XCTAssertEqual(rig.http.maxInFlightByMethod["POST"], 5, "不同帳號並行，上限 5")
        XCTAssertTrue(rig.coordinator.jobs.allSatisfy { $0.state == .done })
    }

    func testSameAccountMultipleCampaignsRunSequentiallyInArmedOrder() async throws {
        let rig = Rig(); let a = try rig.login("甲", lifetime: 7200)
        rig.http.latency = 2
        let T = rig.clock.now().addingTimeInterval(300)
        let keys = ["01M8Y3957QHWZRYSZVX8N22TY4", "01M8Y39SHA9W01CXAV1GNP7F07", "01M8Y3A5Q9MFDQW13PS1RFSJGH"]
        for k in keys { try rig.coordinator.arm(ArmRequest(campaign: rig.ref(key: k, title: k), accountIDs: [a.id], mode: .atTime, fireAt: T)) }
        await rig.runUntilJobsFinish()
        let posts = rig.http.posts
        XCTAssertEqual(posts.map { $0.path }, keys.map { "/api/v2/coupon/\($0)/draw" }, "依建立順序")
        XCTAssertEqual(rig.http.maxInFlightByMethod["POST"], 1, "同一帳號依序")
        for (x, y) in zip(posts, posts.dropFirst()) { XCTAssertGreaterThanOrEqual(y.at.timeIntervalSince(x.at), 2) }
    }

    // MARK: 重啟恢復

    private func restarted(_ rig: Rig) -> DrawCoordinator {
        rig.coordinator.stopAllTasks()    // 模擬程序被終止：不改狀態、不再寫入
        let c = rig.makeCoordinator()
        c.restore()
        return c
    }

    func testRestartBeforeFireTimeRestoresScheduleAndFiresOnce() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        XCTAssertEqual(rig.store.load().count, 1, "排程已持久化")
        let c2 = restarted(rig)
        XCTAssertEqual(c2.jobs.count, 1); XCTAssertEqual(c2.jobs[0].state, .waiting)
        await rig.runUntilJobsFinish(coordinator: c2)
        XCTAssertEqual(c2.jobs[0].state, .done)
        XCTAssertEqual(rig.http.posts.count, 1, "舊程序的任務已停止，只會抽一次")
        XCTAssertEqual(rig.http.posts[0].at.timeIntervalSince(T), 0, accuracy: 1.0)
    }

    func testRestartAfterFireTimeWithValidTokenDrawsImmediatelyAndChecksStatusFirst() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 3000), accountIDs: [a.id], mode: .atTime, fireAt: T))
        rig.coordinator.stopAllTasks()
        rig.clock.advance(by: 700)       // App 沒在跑的期間錯過了 T
        let c2 = rig.makeCoordinator(); c2.restore()
        await rig.runUntilJobsFinish(coordinator: c2)
        XCTAssertEqual(c2.jobs[0].state, .done)
        XCTAssertEqual(rig.http.requests.map(\.method), ["GET", "POST"])
        XCTAssertTrue(rig.log.entries.contains { $0.event == .resumed && $0.level == .warn })
    }

    func testRestartAfterFireTimeWithoutTokenPausesUntilLogin() async throws {
        let rig = Rig(); let a = try rig.login("小明", sub: "uA", lifetime: 900)
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 6000), accountIDs: [a.id], mode: .atTime, fireAt: T))
        rig.coordinator.stopAllTasks()
        rig.clock.advance(by: 1200)      // 授權已過期
        let c2 = rig.makeCoordinator(); c2.restore()
        XCTAssertEqual(c2.jobs[0].state, .pausedLogin)
        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: a.id)
        c2.accountDidLogin(a.id)
        await rig.runUntilJobsFinish(coordinator: c2)
        XCTAssertEqual(c2.jobs[0].state, .done)
    }

    func testRestartMidRetryResumesWithUsedAttemptsAndStatusCheck() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        rig.http.scripts["POST"] = [.status(503)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 3000), accountIDs: [a.id], mode: .now))
        await rig.waitFor { rig.job.attempt >= 3 }
        let used = rig.job.attempt
        rig.coordinator.stopAllTasks()
        rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("WON"))]
        let before = rig.http.requests.count
        let c2 = rig.makeCoordinator(); c2.restore()
        await rig.runUntilJobsFinish(coordinator: c2)
        XCTAssertEqual(c2.jobs[0].state, .done); XCTAssertEqual(c2.jobs[0].resultStatus, "WON")
        XCTAssertGreaterThanOrEqual(c2.jobs[0].attempt, used + 1, "嘗試次數沿用，不從 0 重來")
        XCTAssertEqual(rig.http.requests[before].method, "GET")
    }

    func testRestartAfterCampaignEndedGivesUp() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 900), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(600)))
        rig.coordinator.stopAllTasks(); rig.clock.advance(by: 1000)
        let c2 = rig.makeCoordinator(); c2.restore()
        XCTAssertEqual(c2.jobs[0].state, .gaveUp); XCTAssertTrue(rig.http.requests.isEmpty)
    }

    func testTerminalJobsSurviveRestartAndClearFinishedRemovesThem() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        await rig.runUntilJobsFinish()
        let c2 = restarted(rig)
        XCTAssertEqual(c2.jobs.count, 1); XCTAssertEqual(c2.jobs[0].state, .done)
        XCTAssertEqual(rig.http.posts.count, 1)
        c2.clearFinished(); XCTAssertTrue(c2.jobs.isEmpty); XCTAssertTrue(rig.store.load().isEmpty)
    }

    func testJobsAreCodableRoundTrip() throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 7200)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(start: 100, end: 900), accountIDs: [a.id], mode: .atStart))
        let data = try WireJSON.encoder().encode(rig.coordinator.jobs)
        let back = try WireJSON.decoder().decode([Job].self, from: data)
        XCTAssertEqual(back.count, 1); XCTAssertEqual(back[0].campaign, rig.job.campaign); XCTAssertEqual(back[0].state, rig.job.state)
        XCTAssertEqual(JobState.pausedLogin.rawValue, "paused_login"); XCTAssertEqual(JobState.skippedNeedsLogin.rawValue, "skipped_needs_login")
        rig.coordinator.stopAllTasks()
    }
}
