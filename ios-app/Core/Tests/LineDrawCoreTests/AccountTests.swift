import XCTest
@testable import LineDrawCore

/// 規格 §7 帳號與儲存、B1 登入成功、B2 授權狀態與倒數、帳號上限（iOS 不限；Android 開源版 1）。
final class AccountTests: XCTestCase {
    func testLoginStoresTokenOnlyInSecretStoreAndExpiryInAccount() throws {
        let rig = Rig()
        let a = try rig.login("小明", sub: "uA", lifetime: 3600)
        XCTAssertEqual(a.sub, "uA"); XCTAssertEqual(a.displayName, "小明")
        XCTAssertEqual(a.expiresAt, rig.clock.now().addingTimeInterval(3600))
        XCTAssertEqual(a.lastLoginAt, rig.clock.now())
        let stored = rig.secrets.read("idtoken.\(a.id.uuidString)")
        XCTAssertNotNil(stored)
        // Account 序列化後不含 token（token 只在 Keychain）
        let json = String(decoding: try WireJSON.encoder().encode(a), as: UTF8.self)
        XCTAssertFalse(json.contains(stored!)); XCTAssertFalse(json.lowercased().contains("idtoken"))
        XCTAssertEqual(rig.accounts.credential(for: a.id)?.token, stored)
        XCTAssertEqual(rig.secrets.keys.count, 1, "只保存 id_token，不保存 access_token／refresh_token")
        XCTAssertEqual(a.webDataStoreID, a.id)
    }

    func testStatusThresholdsAndCountdown() throws {
        let rig = Rig(); rig.settings.value.expiryWarnMin = 10
        let a = try rig.login(lifetime: 3600)
        func status() -> AuthStatus { rig.accounts.status(of: rig.accounts.account(a.id)!) }
        XCTAssertEqual(status(), .active)
        XCTAssertEqual(rig.accounts.remaining(of: a), 3600)
        rig.clock.advance(by: 3600 - 11 * 60); XCTAssertEqual(status(), .active)        // 剩 11 分
        rig.clock.advance(by: 60);              XCTAssertEqual(status(), .expiring)     // 剩 10 分（≤ 門檻）
        rig.clock.advance(by: 9 * 60 + 59);     XCTAssertEqual(status(), .expiring)     // 剩 1 秒
        rig.clock.advance(by: 1);               XCTAssertEqual(status(), .needsLogin)   // 到期
        XCTAssertEqual(Countdown.mmss(3600), "60:00"); XCTAssertEqual(Countdown.mmss(599.4), "09:59")
        XCTAssertEqual(Countdown.mmss(0), "00:00"); XCTAssertEqual(Countdown.mmss(-5), "00:00"); XCTAssertEqual(Countdown.mmss(61), "01:01")
    }

    func testWarnThresholdIsConfigurable() throws {
        let rig = Rig(); let a = try rig.login(lifetime: 3600)
        rig.settings.value.expiryWarnMin = 50
        rig.clock.advance(by: 11 * 60)   // 剩 49 分
        XCTAssertEqual(rig.accounts.status(of: a.id), .expiring)
    }

    func testUnknownAccountOrMissingTokenNeedsLogin() throws {
        let rig = Rig()
        XCTAssertEqual(rig.accounts.status(of: UUID()), .needsLogin)
        let a = try rig.login()
        rig.secrets.delete("idtoken.\(a.id.uuidString)")
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
    }

    func testStatusUsesServerCorrectedTime() throws {
        let rig = Rig(); let a = try rig.login(lifetime: 3600)
        // 伺服器比本機快 30 分鐘：校正後只剩 30 分
        rig.sync.record(sentAt: rig.clock.now(), receivedAt: rig.clock.now(), serverDate: rig.clock.now().addingTimeInterval(1800))
        XCTAssertEqual(rig.accounts.remaining(of: a)!, 3600 - 1800.5, accuracy: 1)
    }

    func testReloginWithSameSubUpdatesTokenAndKeepsAccount() throws {
        let rig = Rig()
        let a = try rig.login("小明", sub: "uA", lifetime: 600)
        rig.clock.advance(by: 700)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        let b = try rig.login("小明（改名）", sub: "uA", lifetime: 3600, reloginOf: a.id)
        XCTAssertEqual(b.id, a.id); XCTAssertEqual(rig.accounts.accounts.count, 1)
        XCTAssertEqual(rig.accounts.status(of: a.id), .active)
        XCTAssertEqual(rig.accounts.account(a.id)?.displayName, "小明（改名）")
    }

    func testReloginWithDifferentSubIsRejectedAndKeepsOldState() throws {
        let rig = Rig()
        let a = try rig.login("甲", sub: "uA", lifetime: 3600)
        let before = rig.secrets.read("idtoken.\(a.id.uuidString)")
        XCTAssertThrowsError(try rig.login("乙", sub: "uB", lifetime: 3600, reloginOf: a.id)) {
            XCTAssertEqual($0 as? LoginError, .differentAccount)
            XCTAssertTrue(($0 as! LoginError).localizedDescription.contains("另一個 LINE 帳號"))
        }
        XCTAssertEqual(rig.secrets.read("idtoken.\(a.id.uuidString)"), before)
        XCTAssertEqual(rig.accounts.accounts.count, 1); XCTAssertEqual(rig.accounts.account(a.id)?.sub, "uA")
    }

    func testReloginOfMissingAccountFails() throws {
        let rig = Rig()
        XCTAssertThrowsError(try rig.login(reloginOf: UUID())) { XCTAssertEqual($0 as? LoginError, .accountMissing) }
    }

    func testAddingSameLineAccountTwiceRefreshesInsteadOfDuplicating() throws {
        let rig = Rig()
        let a = try rig.login("甲", sub: "uA")
        let jwt = makeJWT(exp: rig.clock.now().addingTimeInterval(3600), iat: rig.clock.now(), sub: "uA", name: "甲")
        let r = try rig.accounts.applyLogin(LoginTokens(idToken: jwt, claims: try IDToken.parse(jwt)), reloginOf: nil)
        XCTAssertEqual(r.kind, .refreshedExisting); XCTAssertEqual(r.account.id, a.id); XCTAssertEqual(rig.accounts.accounts.count, 1)
    }

    func testIOSHasNoAccountLimit() throws {
        let rig = Rig(maxAccounts: nil)
        for i in 0..<12 { _ = try rig.login("帳號\(i)", sub: "u\(i)") }
        XCTAssertEqual(rig.accounts.accounts.count, 12)
        XCTAssertEqual(Set(rig.accounts.accounts.map(\.webDataStoreID)).count, 12, "每帳號獨立的 WebView 資料區")
        XCTAssertEqual(Set(rig.accounts.accounts.map(\.sub)).count, 12)
    }

    func testAccountLimitMechanismOnlyBlocksNewAccounts() throws {
        // 同一份核心在 Android 開源版會設上限 1；iOS 不設。這裡驗證機制本身（只擋「新增帳號」，不擋重新登入）。
        let rig = Rig(maxAccounts: 1)
        let a = try rig.login("甲", sub: "uA")
        XCTAssertThrowsError(try rig.login("乙", sub: "uB")) { XCTAssertEqual($0 as? LoginError, .limitReached(1)) }
        XCTAssertNoThrow(try rig.login("甲", sub: "uA", reloginOf: a.id))
        XCTAssertNoThrow(try rig.login("甲", sub: "uA"))
        XCTAssertEqual(rig.accounts.accounts.count, 1)
    }

    func testMarkNeedsLoginDropsTokenButKeepsAccount() throws {
        let rig = Rig(); let a = try rig.login()
        rig.accounts.markNeedsLogin(a.id)
        XCTAssertEqual(rig.accounts.status(of: a.id), .needsLogin)
        XCTAssertNil(rig.accounts.credential(for: a.id)); XCTAssertNil(rig.secrets.read("idtoken.\(a.id.uuidString)"))
        XCTAssertNotNil(rig.accounts.account(a.id))
    }

    func testRemoveDeletesAccountAndSecret() throws {
        let rig = Rig(); let a = try rig.login()
        rig.accounts.remove(a.id)
        XCTAssertTrue(rig.accounts.accounts.isEmpty); XCTAssertTrue(rig.secrets.keys.isEmpty)
    }

    func testPersistAndObserveCallbacks() throws {
        let box = Box<[Account]>()
        let clock = ManualClock(); let secrets = InMemorySecretStore()
        let m = AccountManager(secrets: secrets, sync: SyncedClock(clock: clock), persist: { box.value = $0 })
        let counter = Box<Int>(); counter.value = 0
        m.observe { counter.value = (counter.value ?? 0) + 1 }
        let jwt = makeJWT(exp: clock.now().addingTimeInterval(3600), iat: clock.now(), sub: "u1", name: "X")
        try m.applyLogin(LoginTokens(idToken: jwt, claims: try IDToken.parse(jwt)), reloginOf: nil)
        XCTAssertEqual(box.value?.count, 1); XCTAssertEqual(counter.value, 1)
    }

    func testClockOffsetEstimatorConvergesAndResetsOnInconsistentSamples() {
        let clock = ManualClock(); let sync = SyncedClock(clock: clock)
        let t = clock.now()
        // 伺服器比本機快 3.3 秒；樣本的 Date 標頭只有 1 秒解析度
        for i in 0..<12 {
            let local = t.addingTimeInterval(Double(i) * 0.37)
            let server = local.addingTimeInterval(3.3)
            sync.record(sentAt: local, receivedAt: local.addingTimeInterval(0.05), serverDate: Date(timeIntervalSince1970: server.timeIntervalSince1970.rounded(.down)))
        }
        XCTAssertEqual(sync.offset, 3.3, accuracy: 0.25)
        XCTAssertTrue(sync.hasSkewWarning)
        // 時鐘突然被調整 → 交集為空 → 以新樣本重來
        let later = t.addingTimeInterval(100)
        sync.record(sentAt: later, receivedAt: later, serverDate: later)
        XCTAssertEqual(sync.offset, 0.5, accuracy: 0.6)
        XCTAssertFalse(sync.hasSkewWarning)
        XCTAssertEqual(HTTPDate.parse("Sat, 12 Dec 2026 04:00:00 GMT"), Date(timeIntervalSince1970: 1_797_048_000))
        XCTAssertEqual(HTTPDate.format(Date(timeIntervalSince1970: 1_797_048_000)), "Sat, 12 Dec 2026 04:00:00 GMT")
    }

    func testSkewWarningThresholdIsTwoSeconds() {
        let clock = ManualClock(); let t = clock.now()
        let a = SyncedClock(clock: clock); a.record(sentAt: t, receivedAt: t, serverDate: t.addingTimeInterval(1.2))
        XCTAssertFalse(a.hasSkewWarning)
        let b = SyncedClock(clock: clock); b.record(sentAt: t, receivedAt: t, serverDate: t.addingTimeInterval(2.6))
        XCTAssertTrue(b.hasSkewWarning)
    }
}
