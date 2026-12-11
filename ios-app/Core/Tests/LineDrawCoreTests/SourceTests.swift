import XCTest
@testable import LineDrawCore

/// 規格 §8 清單來源（Funbox＋陀螺獵人，真實＋fixture）與本機資料庫（舊版資料不遺失、`catalog:` 隔離）。
final class SourceTests: XCTestCase {
    private let html = "<section id='page-draws'><div class='draw-store' data-draw-city='台北市'><b class='draw-store-name'>測試店</b><div class='draw-start'>抽選：2026/10/02 11:00~2026/10/03 21:00</div><div class='draw-items'>ROWS</div></div></section>"
    private let liff = "https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4"
    private var valid: String { "<div class='draw-item draw-item-clickable' data-draw-id='one' data-draw-href='\(liff)'><b class='draw-product'>商品 A</b></div>" }
    private let sales = "<div class='draw-item'><b class='draw-product'>BX-37（採取上架販售）</b></div>"
    private var hunterRow: [String: Any] { ["id": 42, "line_url": liff, "city": "台北市", "store_name": "測試店", "product_name": "商品 A",
                                            "start_time": "2026-10-02 11:00:00", "end_time": "2026-10-03 21:00:00"] }
    private func payload(_ rows: [[String: Any]]) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: ["stores": [["city": "台北市", "store_name": "測試店"]], "draws": rows]), encoding: .utf8)!
    }
    private func website() throws -> [Draw] { try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: valid)) }
    private func hunter() throws -> [Draw] { try CatalogSource.beybladeHunter.parse(payload([hunterRow])) }
    private func database() throws -> LocalDatabase {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try LocalDatabase(file: dir.appendingPathComponent("state.json"))
    }

    // MARK: 解析

    func testFunboxFixtureParsesAndSkipsSalesRows() throws {
        let rows = try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: sales + valid + sales))
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0].product, "商品 A"); XCTAssertEqual(rows[0].couponKey, "01M8Y3957QHWZRYSZVX8N22TY4")
        XCTAssertEqual(rows[0].startsAt, WireJSON.parseDate("2026-10-02T03:00:00Z"))   // 台北 11:00
        XCTAssertThrowsError(try CatalogParser.parse("<html>login</html>"))
        XCTAssertThrowsError(try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: valid + valid)))
    }

    /// 2026/12 真實頁面出現的「待補網址」列（沒有 data-draw-href）：略過這些列，其餘照常解析。
    func testPendingUrlRowsAreSkippedInsteadOfRejectingTheWholePage() throws {
        let pending = "<div class=\"draw-item draw-item-pending\" data-draw-id=\"draw-roster-11-bx54\" data-draw-pending=\"true\"><div class=\"draw-product\">BX-54</div><span class=\"draw-pending-label\">待補網址</span></div>"
        let rows = try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: pending + valid + pending))
        XCTAssertEqual(rows.map(\.product), ["商品 A"])
        XCTAssertThrowsError(try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: valid + "<div class=\"draw-item\" data-draw-id=\"bad\"><div class=\"draw-product\">壞列</div></div>")),
                             "沒有標示待補、卻缺網址的列仍視為損壞")
    }

    func testUnresolvedShortLinkHasNoKeyAndIsNotDrawable() throws {
        let rows = try CatalogParser.parse(html.replacingOccurrences(of: "ROWS", with: "<div class='draw-item draw-item-clickable' data-draw-id='x' data-draw-href='https://lin.ee/abc'><b class='draw-product'>P</b></div>"))
        XCTAssertNil(rows[0].couponKey); XCTAssertFalse(rows[0].drawable(at: Date(timeIntervalSince1970: 1_790_000_000)))
    }

    func testHunterFixtureUsesTaipeiTimesAndSharesIdentityWithFunbox() throws {
        let h = try hunter()[0], f = try website()[0]
        XCTAssertEqual(h.startsAt, WireJSON.parseDate("2026-10-02T03:00:00Z")); XCTAssertEqual(h.endsAt, WireJSON.parseDate("2026-10-03T13:00:00Z"))
        XCTAssertEqual(h.activityKey, f.activityKey); XCTAssertNotEqual(h.id, f.id)
        XCTAssertTrue(h.id.hasPrefix(CatalogSource.hunterPrefix))
        XCTAssertTrue(CatalogSource.beybladeHunter.owns(h)); XCTAssertFalse(CatalogSource.funbox.owns(h))
        XCTAssertTrue(CatalogSource.funbox.owns(f)); XCTAssertFalse(CatalogSource.beybladeHunter.owns(f))
        XCTAssertEqual(h.couponKey, "01M8Y3957QHWZRYSZVX8N22TY4")
    }

    func testHunterEmptyDrawsIsValidAndMalformedRejected() throws {
        XCTAssertTrue(try CatalogSource.beybladeHunter.parse("{\"stores\":[],\"draws\":[]}").isEmpty)
        for (key, value) in [("id", true as Any), ("id", 0), ("start_time", "2026-02-30 11:00:00"), ("end_time", "2026-10-01 21:00:00"), ("line_url", "https://evil.test/x"), ("store_name", "")] {
            var r = hunterRow; r[key] = value
            XCTAssertThrowsError(try BeybladeHunterParser.parse(payload([r])), "\(key)")
        }
        XCTAssertThrowsError(try BeybladeHunterParser.parse(payload([hunterRow, hunterRow])))
        XCTAssertThrowsError(try BeybladeHunterParser.parse("{}"))
    }

    /// 真實 Funbox：GET 並解析（筆數 > 0）。離線時設 LINEDRAW_OFFLINE=1 略過。
    func testRealFunboxPageParses() async throws {
        if ProcessInfo.processInfo.environment["LINEDRAW_OFFLINE"] == "1" { throw XCTSkip("LINEDRAW_OFFLINE=1") }
        let res = try await URLSessionHTTPClient().send(HTTPRequest(url: CatalogSource.funbox.dataURL, headers: ["User-Agent": CatalogNetwork.userAgent]))
        XCTAssertEqual(res.status, 200)
        let rows = try CatalogParser.parse(res.text)
        XCTAssertGreaterThan(rows.count, 0)
        XCTAssertTrue(rows.allSatisfy { CatalogSource.funbox.owns($0) })
        let short = rows.filter { $0.url.hasPrefix("https://lin.ee/") }.count
        print("REAL_FUNBOX rows=\(rows.count) lin.ee=\(short) stores=\(Set(rows.map(\.store)).count)")
    }

    /// 真實陀螺獵人 API：驗證回應「結構」（目前 draws 為空陣列是正常的），再用同結構的非空資料驗證解析。
    func testRealHunterAPIStructureAndNonEmptyFixtureOfSameShape() async throws {
        if ProcessInfo.processInfo.environment["LINEDRAW_OFFLINE"] == "1" { throw XCTSkip("LINEDRAW_OFFLINE=1") }
        let res = try await URLSessionHTTPClient().send(HTTPRequest(url: CatalogSource.beybladeHunter.dataURL, headers: ["User-Agent": CatalogNetwork.userAgent]))
        XCTAssertEqual(res.status, 200)
        let obj = try XCTUnwrap(res.json)
        XCTAssertTrue(obj["stores"] is [Any], "stores 應為陣列"); let draws = try XCTUnwrap(obj["draws"] as? [[String: Any]])
        for row in draws { for k in ["id", "line_url", "city", "store_name", "product_name", "start_time", "end_time"] { XCTAssertNotNil(row[k], k) } }
        let parsed = try CatalogSource.beybladeHunter.parse(res.text)     // 真實回應可被解析（空陣列也合法）
        XCTAssertEqual(parsed.count, draws.count)
        print("REAL_HUNTER keys=\(obj.keys.sorted()) stores=\((obj["stores"] as? [Any])?.count ?? -1) draws=\(draws.count)")
        // 同結構的非空 fixture
        var second = hunterRow; second["id"] = "43"; second["product_name"] = "商品 B"; second["line_url"] = "https://lin.ee/p6ZCIu7"
        let fixture = try BeybladeHunterParser.parse(payload([hunterRow, second]))
        XCTAssertEqual(fixture.map(\.product), ["商品 A", "商品 B"]); XCTAssertNil(fixture[1].couponKey)
    }

    func testCatalogNetworkResolvesOnlyUnknownLinksAndKeepsOrder() async throws {
        let http = ChainHTTP()
        let body = html.replacingOccurrences(of: "ROWS", with:
            "<div class='draw-item draw-item-clickable' data-draw-id='a' data-draw-href='https://lin.ee/known'><b class='draw-product'>A</b></div>"
          + "<div class='draw-item draw-item-clickable' data-draw-id='b' data-draw-href='https://lin.ee/fresh'><b class='draw-product'>B</b></div>")
        http.routes[CatalogSource.funbox.dataURL.absoluteString] = .body(body)
        http.routes["https://lin.ee/fresh"] = .redirect("https://liff.line.me/1654883387-DxN9w07M/c/01M8Y39SHA9W01CXAV1GNP7F07")
        let rows = try await CatalogNetwork(http: http).fetch(source: .funbox, known: ["https://lin.ee/known": liff])
        XCTAssertEqual(rows.map(\.product), ["A", "B"])
        XCTAssertEqual(rows[0].couponKey, "01M8Y3957QHWZRYSZVX8N22TY4"); XCTAssertEqual(rows[1].couponKey, "01M8Y39SHA9W01CXAV1GNP7F07")
        XCTAssertFalse(http.hits.contains("https://lin.ee/known"), "已知連結不重複連外")
    }

    func testSourceFailureKeepsPreviousListAndShowsClearError() async throws {
        var db = try database(); try db.merge(website(), area: .website)
        let before = try Data(contentsOf: db.file)
        let http = ChainHTTP(); http.routes[CatalogSource.beybladeHunter.dataURL.absoluteString] = .status(503)
        do { _ = try await CatalogNetwork(http: http).fetch(source: .beybladeHunter); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("保留前次清單")) }
        http.routes[CatalogSource.beybladeHunter.dataURL.absoluteString] = .fail
        do { _ = try await CatalogNetwork(http: http).fetch(source: .beybladeHunter); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("來源連線失敗")) }
        XCTAssertEqual(try Data(contentsOf: db.file), before); XCTAssertEqual(db.snapshot.draws.filter { !$0.archived }.count, 1)
    }

    // MARK: 篩選

    func testFilterORWithinANDbetweenAndArchivedExcluded() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func draw(_ i: Int, city: String, start: Double?, end: Double?) -> Draw {
            Draw(id: "d\(i)", activityKey: "k\(i)", store: "店", city: city, product: "商品\(i)", url: liff, canonicalURL: liff,
                 startsAt: start.map { now.addingTimeInterval($0) }, endsAt: end.map { now.addingTimeInterval($0) }, ordinal: i)
        }
        let ready = draw(0, city: "台北市", start: -100, end: 100), upcoming = draw(1, city: "台中市", start: 100, end: 200)
        var f = CatalogFilter(); f.cities = ["台北市", "台中市"]; f.statuses = [.ready, .notStarted]
        XCTAssertTrue(f.matches(ready, recorded: false, now: now)); XCTAssertTrue(f.matches(upcoming, recorded: false, now: now))
        f.query = "商品1"; XCTAssertFalse(f.matches(ready, recorded: false, now: now)); XCTAssertTrue(f.matches(upcoming, recorded: false, now: now))
        var archived = ready; archived.archived = true
        XCTAssertFalse(CatalogFilter().matches(archived, recorded: false, now: now))
        XCTAssertEqual(ready.eligibility(at: now.addingTimeInterval(100)), .expired)
    }

    // MARK: 資料庫：舊版資料不遺失、來源切換、`catalog:` 隔離

    func testLegacyWDAVersionStateLoadsAndRecordsSurviveResave() throws {
        let legacy = """
        {"version":1,"draws":[{"id":"one:abc","activityKey":"coupon:1654883387-DxN9w07M:01M8Y3957QHWZRYSZVX8N22TY4","store":"測試店","city":"台北市","product":"商品 A","url":"\(liff)","canonicalURL":"\(liff)","timeLabel":"x","startsAt":"2026-10-02T03:00:00.000Z","endsAt":"2026-10-03T13:00:00.000Z","ordinal":0,"archived":false,"area":"website"},
        {"id":"test:01M3PFR9C1EN49S8949WFHDPGA","activityKey":"coupon:x:y","store":"陀螺獵人","city":"實機測試","product":"抽選測試 · 第 1 筆","url":"https://lin.ee/Qd5hJVq","timeLabel":"x","ordinal":0,"archived":false,"area":"test"}],
        "records":{"6:預設:website\\ncoupon:1654883387-DxN9w07M:01M8Y3957QHWZRYSZVX8N22TY4":{"id":"coupon:1654883387-DxN9w07M:01M8Y3957QHWZRYSZVX8N22TY4","product":"商品 A","store":"測試店","status":"SUBMITTED","evidence":"舊版已送出","updatedAt":"2026-10-02T03:05:00.000Z"}},
        "manualUndo":{},"settings":{"profile":"預設","profiles":["預設"],"autoFriend":true,"autoContinue":true,"appearance":"dark","reduceTransparency":false,"reduceMotion":false},
        "consentVersion":2,"lastSync":"2026-10-02T03:00:00.000Z","syncSummary":"1 筆 · 新增 1 · 封存 0","diagnostics":[],"bridgeOutbox":[],"selectedCatalog":"beybladehunter","catalogSync":{"beybladehunter":{"lastSync":"2026-10-02T04:00:00.000Z","summary":"0 筆"}}}
        """
        var db = try database()
        try FileManager.default.createDirectory(at: db.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: db.file)
        db = try LocalDatabase(file: db.file)
        XCTAssertEqual(db.snapshot.catalog, .beybladeHunter, "來源選擇不遺失")
        XCTAssertEqual(db.snapshot.draws.count, 2); XCTAssertEqual(db.snapshot.settings.appearance, "dark"); XCTAssertEqual(db.snapshot.consentVersion, 2)
        XCTAssertEqual(db.records(profile: "預設", area: .website).count, 1)
        XCTAssertEqual(db.legacyWebsiteRecords().first?.status, "SUBMITTED")
        XCTAssertNil(db.snapshot.accounts); XCTAssertEqual(db.snapshot.ldSettings, LDSettings())
        // 新版寫入（帳號／設定／結果）之後，舊紀錄與清單仍在
        try db.saveAccounts([Account(sub: "u", displayName: "X", createdAt: Date())]); try db.saveSettings(LDSettings())
        let reopened = try LocalDatabase(file: db.file)
        XCTAssertEqual(reopened.legacyWebsiteRecords().count, 1); XCTAssertEqual(reopened.snapshot.draws.count, 2); XCTAssertEqual(reopened.snapshot.accounts?.count, 1)
        XCTAssertEqual(reopened.snapshot.syncInfo(for: .funbox).lastSync, WireJSON.parseDate("2026-10-02T03:00:00Z"))
    }

    func testSwitchPersistsSourceAndRetainsBothCaches() throws {
        var db = try database(); let f = try website(), h = try hunter()
        let first = Date(timeIntervalSince1970: 1), second = Date(timeIntervalSince1970: 2)
        try db.merge(f, area: .website, now: first)
        try db.merge(h, area: .website, source: .beybladeHunter, selectSource: true, now: second)
        let reopened = try LocalDatabase(file: db.file)
        XCTAssertEqual(reopened.snapshot.catalog, .beybladeHunter); XCTAssertEqual(reopened.snapshot.draws.filter { !$0.archived }.count, 2)
        XCTAssertEqual(reopened.snapshot.syncInfo(for: .funbox).lastSync, first); XCTAssertEqual(reopened.snapshot.syncInfo(for: .beybladeHunter).lastSync, second)
        XCTAssertEqual(reopened.knownCanonicalURLs(for: .funbox)[f[0].url], f[0].canonicalURL)
    }

    func testEmptyHunterArchivesOnlyItsOwnCacheAndRejectedSwitchChangesNothing() throws {
        var db = try database(); let f = try website(), h = try hunter()
        try db.merge(f, area: .website); try db.merge(h, area: .website, source: .beybladeHunter)
        try db.merge([], area: .website, source: .beybladeHunter, selectSource: true)
        XCTAssertEqual(db.snapshot.draws.first { $0.id == f[0].id }?.archived, false)
        XCTAssertEqual(db.snapshot.draws.first { $0.id == h[0].id }?.archived, true)
        let before = try Data(contentsOf: db.file)
        XCTAssertThrowsError(try db.merge(f, area: .website, source: .beybladeHunter, selectSource: true))   // 來源與資料不符
        XCTAssertThrowsError(try db.merge([], area: .website, source: .funbox, selectSource: true))
        XCTAssertEqual(db.snapshot.catalog, .beybladeHunter); XCTAssertEqual(try Data(contentsOf: db.file), before)
    }

    func testTransientResolutionFailurePreservesIdentity() throws {
        var db = try database(); let row = try website()[0]
        try db.merge([row], area: .website)
        var unresolved = row; unresolved.canonicalURL = nil; unresolved.activityKey = LinkPolicy.key(row.url)
        try db.merge([unresolved], area: .website)
        XCTAssertEqual(db.snapshot.draws[0].activityKey, row.activityKey); XCTAssertEqual(db.snapshot.draws[0].couponKey, row.couponKey)
    }

    func testCorruptStorageNeverOverwritten() throws {
        let d = try database(); try FileManager.default.createDirectory(at: d.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let raw = Data("invalid".utf8); try raw.write(to: d.file)
        XCTAssertThrowsError(try LocalDatabase(file: d.file)); XCTAssertEqual(try Data(contentsOf: d.file), raw)
    }

    // MARK: 每帳號每活動結果

    func testDefinitiveResultIsNeverOverwrittenButErrorCanBe() throws {
        var db = try database(); let acct = UUID()
        func rec(_ s: String, _ msg: String = "") -> DrawResultRecord { DrawResultRecord(accountID: acct, accountName: "X", couponKey: testKey, status: s, message: msg, updatedAt: Date()) }
        XCTAssertTrue(try db.recordResult(rec("ERROR", "e1")))
        XCTAssertTrue(try db.recordResult(rec("ERROR", "e2")), "ERROR 可被覆寫")
        XCTAssertEqual(db.result(account: acct, key: testKey)?.message, "e2")
        XCTAssertTrue(try db.recordResult(rec("LOST")), "ERROR 可被確定結果覆寫")
        XCTAssertFalse(try db.recordResult(rec("WON")), "確定結果不被覆寫")
        XCTAssertFalse(try db.recordResult(rec("ERROR")))
        XCTAssertEqual(try LocalDatabase(file: db.file).result(account: acct, key: testKey)?.status, "LOST")
        // 不同帳號互不影響
        XCTAssertTrue(try db.recordResult(DrawResultRecord(accountID: UUID(), accountName: "Y", couponKey: testKey, status: "WON", updatedAt: Date())))
        let other = db.snapshot.drawResults!.values.first { $0.accountName == "Y" }!.accountID
        try db.removeResults(account: other); XCTAssertEqual(db.snapshot.drawResults?.count, 1)
        XCTAssertEqual(DrawResultRecord(accountID: acct, accountName: "", couponKey: "", status: "REVIEW", updatedAt: Date()).statusTitle, "審核中")
    }

    func testCustomCampaignAddRemoveAndSurvivesSourceSync() throws {
        var db = try database()
        let url = "https://liff.line.me/1654883387-DxN9w07M/c/\(testKey)"
        let d = Draw(id: "custom:\(testKey)", activityKey: LinkPolicy.key(url), store: "手動新增", city: "自訂", product: "我的活動", url: url, canonicalURL: url,
                     startsAt: nil, endsAt: nil, ordinal: 0, area: .custom)
        try db.addCustom(d); try db.merge(website(), area: .website)
        XCTAssertEqual(db.snapshot.draws.filter { $0.area == .custom }.count, 1)
        XCTAssertEqual(d.couponKey, testKey); XCTAssertTrue(d.drawable(at: Date()))
        try db.removeCustom(id: d.id); XCTAssertTrue(db.snapshot.draws.filter { $0.area == .custom }.isEmpty)
        var bad = d; bad.canonicalURL = nil
        XCTAssertThrowsError(try db.addCustom(bad))
    }

    func testLinkPolicyRejectsForeignHostsAndCredentials() {
        XCTAssertFalse(LinkPolicy.allowed("https://lin.ee.evil.test/abc")); XCTAssertFalse(LinkPolicy.allowed("https://user@lin.ee/abc"))
        XCTAssertNil(LinkPolicy.canonical("https://liff.line.me/test/c/id?next=evil")); XCTAssertFalse(LinkPolicy.allowed("http://lin.ee/abc"))
    }

    func testUsageDeclarationVersionForcesReconsentAfterRewrite() {
        XCTAssertEqual(UsageDeclaration.version, 3)
        XCTAssertTrue(UsageDeclaration.paragraphs.joined().contains("鑰匙圈"))
        XCTAssertFalse(UsageDeclaration.paragraphs.joined().contains("WDA"))
    }
}

/// DatabaseStore／FileJobStore（App 實際使用的持久化）。
final class StorageTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testDatabaseStoreIsThreadSafeAndPersistsResults() throws {
        let dir = tempDir(); let store = try DatabaseStore(file: dir.appendingPathComponent("state.json"))
        let acct = UUID()
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            store.record(DrawResultRecord(accountID: acct, accountName: "X", couponKey: "K\(i % 8)" + String(repeating: "A", count: 20), status: i % 2 == 0 ? "ERROR" : "LOST", updatedAt: Date()))
        }
        let reopened = try LocalDatabase(file: dir.appendingPathComponent("state.json"))
        XCTAssertEqual(reopened.snapshot.drawResults?.count, 8)
        XCTAssertTrue(store.hasDefinitiveResult(accountID: acct, key: "K1" + String(repeating: "A", count: 20)))
    }

    func testFileJobStoreRoundTripAndCorruptFileIsEmpty() throws {
        let dir = tempDir(); let url = dir.appendingPathComponent("jobs.json")
        let store = FileJobStore(url: url)
        XCTAssertTrue(store.load().isEmpty)
        let rig = Rig(); let a = try rig.login()
        try rig.coordinator.arm(ArmRequest(campaign: rig.ref(), accountIDs: [a.id], mode: .atTime, fireAt: rig.clock.now().addingTimeInterval(600)))
        store.save(rig.coordinator.jobs)
        XCTAssertEqual(store.load().map(\.id), rig.coordinator.jobs.map(\.id))
        try Data("garbage".utf8).write(to: url); XCTAssertTrue(store.load().isEmpty)
        rig.coordinator.stopAllTasks()
    }

    func testNewAccountCanUsePreallocatedIdForItsWebDataStore() throws {
        let rig = Rig(); let id = UUID()
        let jwt = makeJWT(exp: rig.clock.now().addingTimeInterval(3600), iat: rig.clock.now(), sub: "uNew", name: "新帳號")
        let r = try rig.accounts.applyLogin(LoginTokens(idToken: jwt, claims: try IDToken.parse(jwt)), reloginOf: nil, newAccountID: id)
        XCTAssertEqual(r.account.id, id); XCTAssertEqual(r.account.webDataStoreID, id); XCTAssertEqual(r.kind, .added)
    }
}
