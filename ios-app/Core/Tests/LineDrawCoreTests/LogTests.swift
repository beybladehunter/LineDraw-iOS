import XCTest
@testable import LineDrawCore

/// 規格 §9 log：欄位、2000 筆上限、遮罩、匯出。
final class LogTests: XCTestCase {
    func testMaskKeepsFirstSixCharactersOnly() {
        XCTAssertEqual(Mask.token("abcdefghijkl"), "abcdef…"); XCTAssertEqual(Mask.token("abc"), "…")
    }

    func testScrubMasksJWTBearerCodeVerifierAndJSONFields() {
        let jwt = makeJWT(exp: Date(timeIntervalSince1970: 1_800_003_600), sub: "uSECRETSUB")
        let text = "Authorization: Bearer \(jwt) | https://x/liff/?code=ABCDEF123456&state=ST&code_verifier=VERIFIERSECRET123 | {\"id_token\":\"IDTOKENSECRET1\",\"access_token\":\"ACCESSSECRET1\",\"refresh_token\":\"REFRESHSECRET1\"}"
        let out = Mask.scrub(text)
        for secret in [jwt, "ABCDEF123456", "VERIFIERSECRET123", "IDTOKENSECRET1", "ACCESSSECRET1", "REFRESHSECRET1"] {
            XCTAssertFalse(out.contains(secret), "洩漏：\(secret)")
        }
        XCTAssertTrue(out.contains("ABCDEF…")); XCTAssertTrue(out.contains("state=ST"))
        XCTAssertEqual(Mask.scrub("沒有任何機密"), "沒有任何機密")
    }

    func testEntriesAreScrubbedOnAppendAndExport() {
        let clock = ManualClock(); let log = LogStore(clock: clock)
        let jwt = makeJWT(exp: clock.now(), sub: "x")
        log.append(.error, .loginFail, "token=\(jwt) code=CODECODE99", account: "A", campaign: "Bearer abcdefghijk")
        let e = log.entries[0]
        XCTAssertFalse(e.message.contains(jwt)); XCTAssertFalse(e.message.contains("CODECODE99")); XCTAssertFalse(e.campaign!.contains("abcdefghijk"))
        XCTAssertFalse(log.exportText().contains(jwt))
    }

    func testFieldsSequenceAndMillisecondDisplay() {
        let clock = ManualClock(start: Date(timeIntervalSince1970: 1_800_000_000.123))
        let log = LogStore(clock: clock)
        let e1 = log.append(.info, .attempt, "m1", account: "小明", campaign: "活動", httpStatus: 503, attempt: 2, maxAttempts: 30, elapsedMs: 41)
        let e2 = log.append(.warn, .retryWait, "m2")
        XCTAssertEqual(e1.seq, 1); XCTAssertEqual(e2.seq, 2)
        XCTAssertEqual(e1.tsMs, 1_800_000_000_123)
        XCTAssertTrue(e1.line.contains(".123")); XCTAssertTrue(e1.line.contains("HTTP 503")); XCTAssertTrue(e1.line.contains("第 2/30 次")); XCTAssertTrue(e1.line.contains("41ms"))
        XCTAssertEqual(LogEvent.allCases.count, 18)   // 規格 §9 事件
        XCTAssertEqual(Set(LogEvent.allCases.map(\.rawValue)), ["LOGIN_OK","LOGIN_FAIL","TOKEN_EXPIRING","TOKEN_EXPIRED","ARMED","PREFLIGHT","FIRE","ATTEMPT","RETRY_WAIT",
            "RESULT_WON","RESULT_LOST","RESULT_REVIEW","RESULT_ALREADY","GAVE_UP","PAUSED_LOGIN","RESUMED","SKIPPED","CLOCK_SKEW"])
        XCTAssertEqual(LogLevel.allCases.map(\.rawValue), ["INFO", "WARN", "ERROR"])
    }

    func testKeepsOnlyLatest2000AndSequenceKeepsGrowing() {
        let log = LogStore(clock: ManualClock())
        for i in 0..<2105 { log.append(.info, .attempt, "n\(i)") }
        XCTAssertEqual(log.entries.count, 2000)
        XCTAssertEqual(log.entries.first?.seq, 106); XCTAssertEqual(log.entries.last?.seq, 2105)
        XCTAssertEqual(LogStore.defaultCapacity, 2000)
    }

    func testPersistenceRoundTripAndObservers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("log.json")
        let log = LogStore(clock: ManualClock(), fileURL: file)
        let seen = Box<Int>(); seen.value = 0
        log.observe { _ in seen.value = (seen.value ?? 0) + 1 }
        log.append(.info, .armed, "a"); log.append(.info, .fire, "b"); log.flush()
        XCTAssertEqual(seen.value, 2)
        let reopened = LogStore(clock: ManualClock(), fileURL: file)
        XCTAssertEqual(reopened.entries.map(\.message), ["a", "b"])
        XCTAssertEqual(reopened.append(.info, .fire, "c").seq, 3)
        reopened.clear(); XCTAssertTrue(reopened.entries.isEmpty)
    }
}
