import XCTest
@testable import LineDrawCore

/// 規格 §4 授權邊界 B1–B9（排程層）：假時鐘＋假 HTTP。
final class BoundaryTests: XCTestCase {
    private func hhmm(_ d: Date, _ tz: TimeZone) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.timeZone = tz; f.dateFormat = "HH:mm"; return f.string(from: d)
    }
    let taipei = TimeZone(identifier: "Asia/Taipei")!

    // MARK: B1 登入成功 → 到期前提醒

    func testB1LoginSchedulesWarnAndExpiryNotifications() throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 3600)
        let acct = rig.accounts.account(a.id)!
        let plan = NotificationPlanner.plan(jobs: [], accounts: [acct], hasToken: { rig.accounts.credential(for: $0.id) != nil },
                                            settings: rig.settings.value, now: rig.clock.now(), offset: 0)
        XCTAssertEqual(plan.count, 2)
        XCTAssertEqual(plan[0].fireAt, acct.expiresAt!.addingTimeInterval(-600)); XCTAssertEqual(plan[0].title, "授權即將到期")
        XCTAssertEqual(plan[1].fireAt, acct.expiresAt!); XCTAssertEqual(plan[1].title, "授權已到期")
        // 門檻可調
        var s = rig.settings.value; s.expiryWarnMin = 25
        let plan2 = NotificationPlanner.plan(jobs: [], accounts: [acct], hasToken: { _ in true }, settings: s, now: rig.clock.now(), offset: 0)
        XCTAssertEqual(plan2[0].fireAt, acct.expiresAt!.addingTimeInterval(-1500))
        // 通知關閉就不排
        s.notificationsEnabled = false
        XCTAssertTrue(NotificationPlanner.plan(jobs: [], accounts: [acct], hasToken: { _ in true }, settings: s, now: rig.clock.now(), offset: 0).isEmpty)
        // 已過期的帳號不排；伺服器時鐘差會換算成本機時間
        let shifted = NotificationPlanner.plan(jobs: [], accounts: [acct], hasToken: { _ in true }, settings: rig.settings.value, now: rig.clock.now(), offset: 5)
        XCTAssertEqual(shifted[1].fireAt, acct.expiresAt!.addingTimeInterval(-5))
        rig.clock.advance(by: 4000)
        XCTAssertTrue(NotificationPlanner.plan(jobs: [], accounts: [acct], hasToken: { _ in true }, settings: rig.settings.value, now: rig.clock.now(), offset: 0).isEmpty)
    }

    // MARK: B3 排程在授權到期之後

    func testB3ScheduleAfterTokenExpiryIsAllowedButWaitingLoginWithAdvice() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 3600)
        let T = rig.clock.now().addingTimeInterval(2 * 3600)
        let res = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        XCTAssertEqual(res.jobs.count, 1)
        let job = res.jobs[0]
        XCTAssertEqual(job.state, .waitingLogin, "排程仍可建立，但狀態為 waiting_login")
        let advice = rig.coordinator.loginAdvice(for: job, timeZone: taipei)!
        // 登入太早（授權撐不到 T+60 秒）沒有意義：請在 T + 60 − 3600 之後登入
        XCTAssertEqual(advice.earliestLogin, T.addingTimeInterval(60 - 3600))
        XCTAssertEqual(advice.message, "此帳號授權會在抽選開始前過期，請在 \(hhmm(advice.earliestLogin, taipei)) 之後重新登入")
        XCTAssertEqual(rig.log.entries.first { $0.event == .armed }?.level, .warn)

        // 通知規劃：T−15 分「請重新登入」＋ T−3 分
        let plan = NotificationPlanner.plan(jobs: rig.coordinator.jobs, accounts: rig.accounts.accounts, hasToken: { rig.accounts.credential(for: $0.id) != nil },
                                            settings: rig.settings.value, now: rig.clock.now(), offset: 0, timeZone: taipei)
        let relogin = plan.first { $0.title == "請重新登入" }
        XCTAssertEqual(relogin?.fireAt, T.addingTimeInterval(-15 * 60))
        XCTAssertTrue(relogin!.body.contains("小明")); XCTAssertTrue(relogin!.body.contains(hhmm(T, taipei)))
        XCTAssertEqual(plan.first { $0.title == "3 分鐘後開始抽選" }?.fireAt, T.addingTimeInterval(-180))
        rig.coordinator.stopAllTasks()
    }

    func testB3ReloginLeadMinutesIsConfigurable() throws {
        let rig = Rig(); let a = try rig.login(lifetime: 600)
        rig.settings.value.reloginLeadMin = 30
        let T = rig.clock.now().addingTimeInterval(2 * 3600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        let plan = NotificationPlanner.plan(jobs: rig.coordinator.jobs, accounts: rig.accounts.accounts, hasToken: { _ in true },
                                            settings: rig.settings.value, now: rig.clock.now(), offset: 0)
        XCTAssertEqual(plan.first { $0.title == "請重新登入" }?.fireAt, T.addingTimeInterval(-30 * 60))
        rig.coordinator.stopAllTasks()
    }

    func testB3ReloginBeforePreflightClearsWaitingLoginAndDrawsOnTime() async throws {
        let rig = Rig(); let a = try rig.login("小明", sub: "uA", lifetime: 3600)
        let T = rig.clock.now().addingTimeInterval(2 * 3600)
        rig.http.scripts["POST"] = [.json(200, FakeHTTP.drawResult("WON"))]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        XCTAssertEqual(rig.job.state, .waitingLogin)
        rig.clock.advance(by: 2 * 3600 - 20 * 60)          // 到 T−20 分
        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: a.id)
        rig.coordinator.accountDidLogin(a.id)
        XCTAssertEqual(rig.job.state, .waiting)
        XCTAssertNil(rig.coordinator.loginAdvice(for: rig.job))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done); XCTAssertEqual(rig.job.resultStatus, "WON")
        XCTAssertEqual(rig.http.posts.count, 1)
    }

    func testB3PreflightWithoutValidAuthSkipsAndNotifiesNeverSilently() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 3600)
        let T = rig.clock.now().addingTimeInterval(2 * 3600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .skippedNeedsLogin)
        XCTAssertEqual(rig.notices.count(.reloginNeeded), 1, "必須通知使用者，不得靜默丟棄")
        XCTAssertEqual(rig.count(.skipped), 1)
        XCTAssertTrue(rig.http.requests.isEmpty, "沒有授權就不送任何請求")
        XCTAssertEqual(rig.http.requests.count, 0)
        XCTAssertNotNil(rig.job.message)
    }

    func testB3PreflightSkipsWhenTokenValidNowButExpiresBeforeFireTime() async throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 3600)
        let T = rig.clock.now().addingTimeInterval(3600 + 30)    // 授權在 T 之前 30 秒到期，但預檢（T−90）時仍有效
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        XCTAssertEqual(rig.job.state, .waitingLogin)
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .skippedNeedsLogin)
        XCTAssertTrue(rig.http.posts.isEmpty)
    }

    func testB3BufferIsSixtySeconds() throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 3600)
        let ok = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(3600 - 60)))
        XCTAssertEqual(ok.jobs[0].state, .waiting, "授權恰好撐到 T+60 秒：正常")
        let rig2 = Rig(); let b = try rig2.login("小明", lifetime: 3600)
        let late = try rig2.coordinator.arm(ArmRequest(campaign: rig2.ref(), accountIDs: [b.id], mode: .atTime, fireAt: rig2.clock.now().addingTimeInterval(3600 - 59)))
        XCTAssertEqual(late.jobs[0].state, .waitingLogin, "少 1 秒緩衝就算不夠")
        rig.coordinator.stopAllTasks(); rig2.coordinator.stopAllTasks()
    }

    func testNowModeWithoutValidAuthIsSkippedAtArmTime() throws {
        let rig = Rig()
        let a = try rig.login(lifetime: 60)
        rig.clock.advance(by: 120)
        let r = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        XCTAssertTrue(r.jobs.isEmpty); XCTAssertEqual(r.skipped.first?.reason, .needsLogin)
    }

    // MARK: B4 重試迴圈中授權到期 → 暫停 → 重新登入後自動接續

    private func pauseThenRelogin(_ rig: Rig, name: String = "小明", sub: String = "uA", lifetime: TimeInterval = 100) async throws -> Account {
        let a = try rig.login(name, sub: sub, lifetime: lifetime)
        rig.settings.value.retryIntervalSec = 30
        rig.http.scripts["POST"] = [.status(503), .status(503), .status(503), .status(503), .status(503), .status(503), .json(200, FakeHTTP.drawResult("WON"))]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 3600), accountIDs: [a.id], mode: .now))
        await rig.waitFor { rig.job.state == .pausedLogin }
        return a
    }

    func testB4PausesOnExpiryThenResumesAutomaticallyAfterReloginWithSameSub() async throws {
        let rig = Rig()
        let a = try await pauseThenRelogin(rig)
        let usedBefore = rig.job.attempt
        let postsBefore = rig.http.posts.count
        let requestsBefore = rig.http.requests.count
        XCTAssertGreaterThan(usedBefore, 0); XCTAssertEqual(rig.job.attempt, postsBefore)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        XCTAssertEqual(rig.notices.count(.tokenExpired), 1); XCTAssertEqual(rig.notices.count(.tokenExpiring), 1)
        XCTAssertEqual(rig.job.expiryNoticeSent, true)
        // 暫停期間不送請求
        rig.clock.advance(by: 300); await rig.settle()
        XCTAssertEqual(rig.http.posts.count, postsBefore)

        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: a.id)
        rig.coordinator.accountDidLogin(a.id)
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done); XCTAssertEqual(rig.job.resultStatus, "WON")
        XCTAssertEqual(rig.count(.resumed), 1)
        XCTAssertEqual(rig.http.requests[requestsBefore...].first?.method, "GET", "接續時先查狀態，不盲目重送")
        XCTAssertEqual(rig.http.posts.count, 7)      // 6 次 503（兩段）＋ 1 次成功
        XCTAssertEqual(rig.notices.count(.tokenExpiring), 1, "同一個任務只通知一次即將到期")
        XCTAssertEqual(rig.results.result(a.id, testKey)?.status, "WON")
    }

    func testB4ReloginWithDifferentSubIsRefusedAndJobStaysPaused() async throws {
        let rig = Rig()
        let a = try await pauseThenRelogin(rig)
        XCTAssertThrowsError(try rig.login("路人", sub: "uOTHER", lifetime: 3600, reloginOf: a.id)) { XCTAssertEqual($0 as? LoginError, .differentAccount) }
        rig.coordinator.accountDidLogin(a.id)     // 即使 UI 誤呼叫也不能接續：帳號仍是 needs_login
        await rig.settle()
        XCTAssertEqual(rig.job.state, .pausedLogin)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        XCTAssertEqual(rig.count(.resumed), 0)
    }

    func testB4DoesNotResumeAfterCampaignEnded() async throws {
        let rig = Rig()
        let a = rig.clock.now()   // 只為了避免未使用警告
        _ = a
        let acct = try rig.login("小明", sub: "uA", lifetime: 100)
        rig.settings.value.retryIntervalSec = 30
        rig.http.scripts["POST"] = [.status(503)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 500), accountIDs: [acct.id], mode: .now))
        await rig.waitFor { rig.job.state == .pausedLogin }
        rig.clock.advance(by: 1000)                                    // 活動已結束
        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: acct.id)
        let posts = rig.http.posts.count
        rig.coordinator.accountDidLogin(acct.id)
        await rig.settle()
        XCTAssertEqual(rig.job.state, .gaveUp); XCTAssertEqual(rig.http.posts.count, posts)
    }

    func testB4DoesNotResumeWhenAttemptsExhausted() async throws {
        let rig = Rig()
        let acct = try rig.login("小明", sub: "uA", lifetime: 100)
        rig.settings.value.retryIntervalSec = 30; rig.settings.value.retryMaxAttempts = 6
        rig.http.scripts["POST"] = [.status(503)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(end: 3600), accountIDs: [acct.id], mode: .now))
        await rig.waitFor { rig.job.state == .pausedLogin }
        XCTAssertEqual(rig.job.attempt, 4)     // 0、30、60、90 秒各一次，100 秒授權到期
        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: acct.id)
        rig.settings.value.retryMaxAttempts = 4
        rig.coordinator.accountDidLogin(acct.id)
        await rig.settle()
        XCTAssertEqual(rig.job.state, .gaveUp)
    }

    func testB4UserCanCancelPausedJob() async throws {
        let rig = Rig()
        let a = try await pauseThenRelogin(rig)
        rig.coordinator.cancel(rig.job.id)
        XCTAssertEqual(rig.job.state, .cancelled)
        try rig.login("小明", sub: "uA", lifetime: 3600, reloginOf: a.id)
        rig.coordinator.accountDidLogin(a.id)
        await rig.settle()
        XCTAssertEqual(rig.job.state, .cancelled, "取消後不會自動接續")
    }

    func testB4UnauthorizedFrom401PausesJobAndMarksAccount() async throws {
        let rig = Rig(); let a = try rig.login("小明", sub: "uA", lifetime: 3600)
        rig.http.scripts["POST"] = [.status(503), .status(401)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        await rig.waitFor { rig.job.state == .pausedLogin }
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        XCTAssertEqual(rig.job.attempt, 1)
        XCTAssertEqual(rig.http.posts.count, 2)
    }

    // MARK: B6／B7／B8（排程層）

    func testB6OfflineExhaustedLeavesGaveUpAndNotifiesAndRecordsError() async throws {
        let rig = Rig(); let a = try rig.login("小明")
        rig.settings.value.retryMaxAttempts = 3
        rig.http.scripts["POST"] = [.fail(.offline)]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .gaveUp); XCTAssertEqual(rig.notices.count(.gaveUp), 1)
        XCTAssertEqual(rig.results.result(a.id, testKey)?.status, "ERROR")
    }

    func testB8AlreadyDrawnIsRecordedWithoutPostAndDefinitiveResultIsNotOverwritten() async throws {
        let rig = Rig(); let a = try rig.login("小明")
        rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith("WON"))]
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done); XCTAssertEqual(rig.job.resultStatus, "WON")
        XCTAssertTrue(rig.http.posts.isEmpty)
        XCTAssertEqual(rig.results.result(a.id, testKey)?.existing, true)
        // 之後再排同一個活動：本機已有確定結果 → 略過
        let again = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .now))
        XCTAssertEqual(again.skipped.first?.reason, .alreadyHasResult)
    }

    func testPreflightFindsExistingResultAndNeverPosts() async throws {
        let rig = Rig(); let a = try rig.login("小明")
        rig.http.scripts["GET"] = [.json(200, FakeHTTP.infoWith("LOST"))]
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.job.state, .done); XCTAssertEqual(rig.job.resultStatus, "LOST")
        XCTAssertTrue(rig.http.posts.isEmpty)
    }

    // MARK: B9 活動時間

    func testB9ArmValidation() throws {
        let rig = Rig(); let a = try rig.login(lifetime: 7200)
        let now = rig.clock.now()
        func arm(_ ref: CampaignRef, _ mode: JobMode, _ at: TimeInterval? = nil) throws -> ArmResult {
            try rig.coordinator.arm(ArmRequest(campaign: ref, accountIDs: [a.id], mode: mode, fireAt: at.map { now.addingTimeInterval($0) }))
        }
        // 結束後拒絕
        XCTAssertThrowsError(try arm(rig.ref(end: -1), .now)) { XCTAssertEqual($0 as? ArmError, .campaignEnded) }
        XCTAssertThrowsError(try arm(rig.ref(end: -1), .atTime, 100)) { XCTAssertEqual($0 as? ArmError, .campaignEnded) }
        // 指定時間必須在活動期間內
        XCTAssertThrowsError(try arm(rig.ref(start: 1000, end: 5000), .atTime, 500)) { XCTAssertEqual($0 as? ArmError, .beforeCampaignStart) }
        XCTAssertThrowsError(try arm(rig.ref(start: 1000, end: 5000), .atTime, 5000)) { XCTAssertEqual($0 as? ArmError, .afterCampaignEnd) }
        XCTAssertThrowsError(try arm(rig.ref(), .atTime, -5)) { XCTAssertEqual($0 as? ArmError, .timeInPast) }
        XCTAssertThrowsError(try arm(rig.ref(), .atTime)) { XCTAssertEqual($0 as? ArmError, .missingFireTime) }
        XCTAssertThrowsError(try arm(rig.ref(), .atStart)) { XCTAssertEqual($0 as? ArmError, .missingStartTime) }
        XCTAssertThrowsError(try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [], mode: .now))) { XCTAssertEqual($0 as? ArmError, .noAccounts) }
        XCTAssertTrue(rig.coordinator.jobs.isEmpty)
    }

    func testB9NotYetStartedIsNotDrawnUntilStartButImmediateOverrides() async throws {
        let rig = Rig(); let a = try rig.login(lifetime: 7200)
        let start = rig.clock.now().addingTimeInterval(900)
        let r = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(start: 900, end: 3000), accountIDs: [a.id], mode: .atStart))
        XCTAssertEqual(r.jobs[0].fireAt, start); XCTAssertEqual(r.jobs[0].mode, .atStart)
        await rig.clock.run(until: { rig.clock.now() >= start.addingTimeInterval(-10) })
        XCTAssertTrue(rig.http.posts.isEmpty, "開始前不抽")
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.http.posts.count, 1); XCTAssertGreaterThanOrEqual(rig.http.posts[0].at, start.addingTimeInterval(-1))

        // 「立即抽」是使用者明確覆寫
        let rig2 = Rig(); let b = try rig2.login(lifetime: 7200)
        try rig2.coordinator.arm(ArmRequest(campaign: rig2.ref(start: 900, end: 3000), accountIDs: [b.id], mode: .now))
        await rig2.runUntilJobsFinish()
        XCTAssertEqual(rig2.http.posts.count, 1)
    }

    func testB9AtStartWhenAlreadyStartedBecomesImmediate() throws {
        let rig = Rig(); let a = try rig.login(lifetime: 7200)
        let r = try rig.coordinator.arm(ArmRequest(campaign: rig.ref(start: -60, end: 3000), accountIDs: [a.id], mode: .atStart))
        XCTAssertTrue(r.convertedToNow); XCTAssertEqual(r.jobs[0].mode, .now)
        rig.coordinator.stopAllTasks()
    }

    func testClockSkewWarningIsLoggedAndNotifiedOnce() async throws {
        let rig = Rig(); let a = try rig.login(lifetime: 7200)
        rig.http.serverSkew = 6
        let T = rig.clock.now().addingTimeInterval(600)
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: T))
        await rig.runUntilJobsFinish()
        XCTAssertEqual(rig.count(.clockSkew), 1); XCTAssertEqual(rig.notices.count(.clockSkew), 1)
        XCTAssertEqual(rig.sync.offset, 6, accuracy: 1)
    }

    // MARK: B5 通知規劃

    func testB5PlannerRespectsOffsetCapAndDoesNotRemindAboutPastTimes() throws {
        let rig = Rig(); let a = try rig.login("小明", lifetime: 100 * 60)
        let now = rig.clock.now()
        var jobs: [Job] = []
        for i in 0..<30 {
            jobs.append(Job(id: UUID(), seq: i, campaign: rig.ref(), accountID: a.id, accountName: "小明", mode: .atTime,
                            fireAt: now.addingTimeInterval(Double(300 + i * 120)), state: .waiting, attempt: 0, maxAttempts: 30, nextRetryAt: nil,
                            resultStatus: nil, message: nil, expiryNoticeSent: false, createdAt: now, updatedAt: now))
        }
        let plan = NotificationPlanner.plan(jobs: jobs, accounts: rig.accounts.accounts, hasToken: { _ in true }, settings: rig.settings.value, now: now, offset: 0)
        XCTAssertLessThanOrEqual(plan.count, NotificationPlanner.maxCount)
        XCTAssertEqual(plan, plan.sorted { $0.fireAt < $1.fireAt })
        XCTAssertTrue(plan.allSatisfy { $0.fireAt > now })
        XCTAssertEqual(Set(plan.map(\.id)).count, plan.count)
        XCTAssertTrue(plan.allSatisfy { $0.id.hasPrefix(NotificationPlanner.idPrefix) })
    }
}
