import XCTest
@testable import LineDrawCore

/// 內建 10 個測試抽選活動：第一次／升級時加入、不重複、刪除後不加回、同步與切換來源後仍在、編號合法。
final class TestCampaignTests: XCTestCase {
    private func database() throws -> LocalDatabase {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try LocalDatabase(file: dir.appendingPathComponent("state.json"))
    }
    private func customs(_ db: LocalDatabase) -> [Draw] { db.snapshot.draws.filter { $0.area == .custom }.sorted { $0.ordinal < $1.ordinal } }
    private let expected: [(String, String)] = [
        ("https://lin.ee/xENPcUT", "01M8Y37N52YTJH5DVFW82WYTFD"), ("https://lin.ee/SqIrVmW", "01M8Y3957QHWZRYSZVX8N22TY4"),
        ("https://lin.ee/p6ZCIu7", "01M8Y39SHA9W01CXAV1GNP7F07"), ("https://lin.ee/Pb7KZZi", "01M8Y3A5Q9MFDQW13PS1RFSJGH"),
        ("https://lin.ee/V7HPOZG", "01M8Y3AJRQMM5K6S0DET2APCDF"), ("https://lin.ee/qcqE87f", "01M9N0W235JRJ8EMZ4RHPWJCK3"),
        ("https://lin.ee/wPRx2xg", "01M9N0XJNXWW96WTXWHVNPF9X0"), ("https://lin.ee/y3H6hk0", "01M9N0YEW3H4CVRHHHWFC70Q1B"),
        ("https://lin.ee/8xJUt0r", "01M9N0Z09M96JQJESQN5K5QXDF"), ("https://lin.ee/96fUUYg", "01M9N10J86W692HJWPR0Q4RX5C")]

    func testTenKeysAreValidUniqueAndMatchTheGivenList() {
        XCTAssertEqual(TestCampaigns.entries.count, 10)
        XCTAssertEqual(TestCampaigns.entries.map(\.shortURL), expected.map(\.0)); XCTAssertEqual(TestCampaigns.entries.map(\.key), expected.map(\.1))
        XCTAssertEqual(Set(TestCampaigns.entries.map(\.key)).count, 10); XCTAssertEqual(Set(TestCampaigns.entries.map(\.shortURL)).count, 10)
        for e in TestCampaigns.entries {
            XCTAssertTrue(CampaignKey.isKey(e.key), e.key)                    // 20–40 位英數
            XCTAssertEqual(e.key.count, 26)
            XCTAssertEqual(CampaignKey.classify(e.shortURL), .shortLink(URL(string: e.shortURL)!))
        }
        XCTAssertEqual(TestCampaigns.entries.map(\.title), (1...10).map { String(format: "測試抽選 %02d", $0) })
    }

    func testFirstLaunchAddsTenCustomCampaignsWithoutTimesOrNetwork() throws {
        var db = try database()
        XCTAssertEqual(try db.seedTestCampaignsIfNeeded(), 10)
        let list = customs(db)
        XCTAssertEqual(list.count, 10)
        XCTAssertEqual(list.map(\.product), (1...10).map { String(format: "測試抽選 %02d", $0) })
        for (d, e) in zip(list, expected) {
            XCTAssertEqual(d.area, .custom); XCTAssertEqual(d.store, "測試活動"); XCTAssertEqual(d.url, e.0)         // 備註顯示原始短網址
            XCTAssertTrue(d.timeLabel.contains(e.0)); XCTAssertEqual(d.couponKey, e.1); XCTAssertNotNil(d.canonicalURL)
            XCTAssertNil(d.startsAt); XCTAssertNil(d.endsAt)                                                         // 沒有起訖時間
            XCTAssertTrue(d.drawable(at: Date())); XCTAssertEqual(d.eligibility(), .unknown); XCTAssertFalse(d.runnable())   // 可勾選，但不是「可抽選（自動）」
            XCTAssertEqual(d.id, "custom:\(e.1)")
        }
        XCTAssertEqual(db.snapshot.testCampaignsSeeded, TestCampaigns.version)
        XCTAssertNil(db.snapshot.drawResults, "只是加入清單：不會自動抽、沒有任何結果")
    }

    func testRepeatedLaunchesDoNotDuplicate() throws {
        var db = try database(); try db.seedTestCampaignsIfNeeded()
        for _ in 0..<3 { var reopened = try LocalDatabase(file: db.file); XCTAssertEqual(try reopened.seedTestCampaignsIfNeeded(), 0); db = reopened }
        XCTAssertEqual(customs(db).count, 10)
        XCTAssertEqual(Set(customs(db).map(\.id)).count, 10)
    }

    func testDeletedCampaignsAreNeverAddedBackAndOthersStay() throws {
        var db = try database(); try db.seedTestCampaignsIfNeeded()
        try db.removeCustom(id: "custom:\(expected[0].1)"); try db.removeCustom(id: "custom:\(expected[9].1)")
        XCTAssertEqual(customs(db).count, 8)
        var reopened = try LocalDatabase(file: db.file)
        XCTAssertEqual(try reopened.seedTestCampaignsIfNeeded(), 0)
        XCTAssertEqual(customs(reopened).count, 8)
        XCTAssertFalse(customs(reopened).contains { $0.couponKey == expected[0].1 })
        // 全刪光也不加回
        for d in customs(reopened) { try reopened.removeCustom(id: d.id) }
        var again = try LocalDatabase(file: reopened.file)
        XCTAssertEqual(try again.seedTestCampaignsIfNeeded(), 0); XCTAssertTrue(customs(again).isEmpty)
    }

    func testUpgradeFromLegacyStateAddsOnceAndKeepsEverythingElse() throws {
        let legacy = """
        {"version":1,"draws":[{"id":"one:abc","activityKey":"coupon:1654883387-DxN9w07M:01M8Y3957QHWZRYSZVX8N22TY4","store":"舊店","city":"台北市","product":"舊活動","url":"https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4","canonicalURL":"https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4","timeLabel":"x","ordinal":0,"archived":false,"area":"website"}],
        "records":{},"manualUndo":{},"settings":{"profile":"預設","profiles":["預設"],"autoFriend":true,"autoContinue":true,"appearance":"system","reduceTransparency":false,"reduceMotion":false},
        "consentVersion":2,"syncSummary":"1 筆","diagnostics":[]}
        """
        var db = try database()
        try FileManager.default.createDirectory(at: db.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: db.file)
        db = try LocalDatabase(file: db.file)
        XCTAssertNil(db.snapshot.testCampaignsSeeded)
        // 舊清單裡已有同編號（測試抽選 02）→ 不重複（只加 9 筆），舊資料不被覆蓋
        XCTAssertEqual(try db.seedTestCampaignsIfNeeded(), 9)
        XCTAssertEqual(customs(db).count, 9); XCTAssertEqual(db.snapshot.draws.count, 10)
        XCTAssertEqual(db.snapshot.draws.first { $0.id == "one:abc" }?.product, "舊活動")
        XCTAssertFalse(customs(db).contains { $0.couponKey == expected[1].1 })
        XCTAssertEqual(db.snapshot.consentVersion, 2)
        var again = try LocalDatabase(file: db.file); XCTAssertEqual(try again.seedTestCampaignsIfNeeded(), 0)
    }

    func testExistingManualCampaignWithSameKeyIsNotDuplicatedNorOverwrittenBySeeding() throws {
        var db = try database()
        try db.addCustom(.custom(key: expected[2].1, title: "我自己取的名字", input: expected[2].1, ordinal: 0))
        XCTAssertEqual(try db.seedTestCampaignsIfNeeded(), 9)
        XCTAssertEqual(customs(db).count, 10)
        XCTAssertEqual(customs(db).filter { $0.couponKey == expected[2].1 }.count, 1)
        XCTAssertEqual(customs(db).first { $0.couponKey == expected[2].1 }?.product, "我自己取的名字")
    }

    func testManualPasteOfATestKeyDoesNotCreateADuplicateAndKeepsPosition() throws {
        var db = try database(); try db.seedTestCampaignsIfNeeded()
        let before = customs(db).map(\.id)
        try db.addCustom(.custom(key: expected[4].1, title: "改名", input: "https://lin.ee/V7HPOZG", ordinal: 99))
        XCTAssertEqual(customs(db).count, 10); XCTAssertEqual(customs(db).map(\.id), before, "就地更新，不改排序")
        XCTAssertEqual(customs(db)[4].product, "改名")
        // 貼一個全新編號 → 第 11 筆，排在最後
        try db.addCustom(.custom(key: "01MZZZZZZZZZZZZZZZZZZZZZZZ", title: "新的", input: "01MZZZZZZZZZZZZZZZZZZZZZZZ", ordinal: 10))
        XCTAssertEqual(customs(db).count, 11); XCTAssertEqual(customs(db).last?.product, "新的")
    }

    func testSyncAndSourceSwitchNeverRemoveThem() throws {
        var db = try database(); try db.seedTestCampaignsIfNeeded()
        let html = "<section id='page-draws'><div class='draw-store' data-draw-city='台北市'><b class='draw-store-name'>店</b><div class='draw-start'>抽選：2026/10/02 11:00~2026/10/03 21:00</div><div class='draw-items'><div class='draw-item draw-item-clickable' data-draw-id='one' data-draw-href='https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4'><b class='draw-product'>A</b></div></div></div></section>"
        try db.merge(CatalogParser.parse(html), area: .website, now: Date())                                              // Funbox 同步
        XCTAssertEqual(customs(db).count, 10)
        try db.merge([], area: .website, source: .beybladeHunter, selectSource: true, now: Date())                         // 切到陀螺獵人（空清單）
        XCTAssertEqual(db.snapshot.catalog, .beybladeHunter); XCTAssertEqual(customs(db).count, 10); XCTAssertTrue(customs(db).allSatisfy { !$0.archived })
        try db.merge([], area: .website, source: .beybladeHunter, now: Date())                                            // 再同步
        try db.merge(CatalogParser.parse(html), area: .website, source: .funbox, selectSource: true, now: Date())          // 切回
        XCTAssertEqual(customs(db).count, 10); XCTAssertEqual(customs(db).map(\.product), (1...10).map { String(format: "測試抽選 %02d", $0) })
        let reopened = try LocalDatabase(file: db.file); XCTAssertEqual(customs(reopened).count, 10)
    }
}
