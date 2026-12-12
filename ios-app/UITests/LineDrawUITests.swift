import XCTest

/// 模擬器端對端驗證（Debug 組態）。截圖與證據寫到 SCREENSHOT_DIR（環境變數 TEST_RUNNER_SCREENSHOT_DIR）。
/// - 真實網路：Funbox 清單、陀螺獵人 API、lin.ee 解析（只有 GET）。
/// - LINE 登入／優惠券 API：一律走本機假伺服器（scripts/fake_line_server.py，環境變數 TEST_RUNNER_FAKE_LINE_URL）；不碰真實 LINE。
final class LineDrawUITests: XCTestCase {
    let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"] ?? NSTemporaryDirectory()
    let fake = ProcessInfo.processInfo.environment["FAKE_LINE_URL"] ?? "http://127.0.0.1:8765"
    var evidence: [String] = []

    override func setUp() { continueAfterFailure = false }
    override func tearDown() {
        let short = String(name.split(separator: " ").last?.dropLast() ?? "test")
        let evDir = (dir as NSString).deletingLastPathComponent + "/evidence"
        try? FileManager.default.createDirectory(atPath: evDir, withIntermediateDirectories: true)
        try? evidence.joined(separator: "\n").appending("\n").write(toFile: evDir + "/uitest-\(short).txt", atomically: true, encoding: .utf8)
    }

    func launch(reset: Bool = true, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--accept-consent"] + (reset ? ["--reset-state"] : []) + extra
        app.launch()
        return app
    }
    func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let s = XCUIScreen.main.screenshot()
        try? s.pngRepresentation.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
        let a = XCTAttachment(screenshot: s); a.name = name; a.lifetime = .keepAlways; add(a)
    }
    func tab(_ app: XCUIApplication, _ title: String) { app.tabBars.buttons[title].tap() }
    func wait(_ e: XCUIElement, _ t: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(e.waitForExistence(timeout: t), "找不到 \(e)", file: file, line: line) }
    func waitFor(_ t: TimeInterval = 20, _ cond: () -> Bool) -> Bool { let end = Date().addingTimeInterval(t); while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.5) }; return cond() }
    func note(_ s: String) { evidence.append(s); print("EVIDENCE \(s)") }

    // MARK: A. 來源同步（真實網路）、來源切換、設定頁預設值

    func testCatalogSourcesAndSettings() throws {
        let app = launch()
        app.buttons["syncCatalog"].tap()
        let summary = app.staticTexts["syncSummary"]
        XCTAssertTrue(waitFor(150) { summary.exists && summary.label.contains("筆") && !summary.label.contains("尚未") }, "Funbox 同步沒有完成：\(summary.label)")
        note("Funbox 同步摘要：\(summary.label)")
        note("Funbox 可抽選：\(app.staticTexts["readyCount"].label)")
        shot("01-catalog-funbox")

        app.buttons["chooseCatalog"].tap()
        wait(app.buttons["catalogSource:beybladehunter"])
        shot("02-source-sheet")
        app.buttons["catalogSource:beybladehunter"].tap()
        XCTAssertTrue(waitFor(60) { app.staticTexts["catalogNotice"].exists || app.staticTexts["syncSummary"].label.contains("0 筆") })
        note("陀螺獵人同步摘要：\(app.staticTexts["syncSummary"].label)；提示：\(app.staticTexts["catalogNotice"].exists ? app.staticTexts["catalogNotice"].label : "-")")
        XCTAssertTrue(app.buttons["chooseCatalog"].label.contains("陀螺獵人"))
        shot("03-catalog-hunter-empty")

        // 切回 Funbox：清單仍在（兩個來源快取分開保存）
        app.buttons["chooseCatalog"].tap(); wait(app.buttons["catalogSource:funbox"]); app.buttons["catalogSource:funbox"].tap()
        XCTAssertTrue(waitFor(30) { app.buttons["chooseCatalog"].label.contains("Funbox") && app.staticTexts["readyCount"].exists })
        note("切回 Funbox 後摘要：\(app.staticTexts["syncSummary"].label)")

        // 設定頁預設值
        tab(app, "設定")
        wait(app.textFields["field:retryMaxAttempts"])
        shot("04-settings-defaults")
        note("預設 間隔=\(app.textFields["field:retryIntervalSec"].value ?? "?") 最多=\(app.textFields["field:retryMaxAttempts"].value ?? "?") 到期提醒=\(app.textFields["field:expiryWarnMin"].value ?? "?") 登入提前=\(app.textFields["field:reloginLeadMin"].value ?? "?")")
        XCTAssertEqual(app.textFields["field:retryIntervalSec"].value as? String, "3")
        XCTAssertEqual(app.textFields["field:retryMaxAttempts"].value as? String, "30")
        XCTAssertEqual(app.textFields["field:expiryWarnMin"].value as? String, "10")
        XCTAssertEqual(app.textFields["field:reloginLeadMin"].value as? String, "15")
        XCTAssertTrue(app.staticTexts["retrySummary"].label.contains("最多嘗試 30 次（含第一次）"))
        app.swipeUp()
        XCTAssertTrue(waitFor(5) { app.staticTexts["settingsBackgroundNote"].exists }, "設定頁要寫明 iOS 無法背景準時執行")
        note("設定頁平台限制：\(app.staticTexts["settingsBackgroundNote"].label)")
        shot("04b-settings-background-note")
        app.swipeDown(); app.swipeDown()

        // 修改最多嘗試次數（用 ± 按鈕）→ 摘要即時更新
        let stepper = app.steppers.element(boundBy: 1)
        for _ in 0..<3 { stepper.buttons["Decrement"].tap() }
        XCTAssertTrue(waitFor(5) { app.staticTexts["retrySummary"].label.contains("最多嘗試 27 次（含第一次）") }, app.staticTexts["retrySummary"].label)
        note("修改後摘要：\(app.staticTexts["retrySummary"].label.prefix(40))")
        shot("05-settings-changed")
    }

    // MARK: B. 來源選擇保存（重新啟動後仍是陀螺獵人）

    func testSourceSelectionPersistsAcrossRelaunch() throws {
        var app = launch()
        app.buttons["chooseCatalog"].tap(); wait(app.buttons["catalogSource:beybladehunter"]); app.buttons["catalogSource:beybladehunter"].tap()
        XCTAssertTrue(waitFor(60) { !app.staticTexts["syncSummary"].label.contains("尚未") })
        app.terminate()
        app = launch(reset: false)
        wait(app.buttons["chooseCatalog"])
        XCTAssertTrue(app.buttons["chooseCatalog"].label.contains("陀螺獵人"), app.buttons["chooseCatalog"].label)
        note("重新啟動後來源：\(app.buttons["chooseCatalog"].label)")
        shot("06-source-persisted")
    }

    // MARK: C. 多帳號、WebView 登入（假 LINE）、排程、重試、紀錄

    func testMultiAccountLoginScheduleRetryAndHistory() throws {
        let app = launch(extra: ["--fake-line", fake, "--seed-accounts", "3"])
        tab(app, "帳號")
        wait(app.buttons["addAccount"])
        XCTAssertEqual(app.staticTexts.matching(identifier: "accountName").count, 3)
        shot("10-accounts-seeded")

        // 新增帳號：WKWebView 載入（假）授權頁 → 按連結 → 302 導向 coupon.line-apps.com/liff/ → App 攔截 → 換 token
        app.buttons["addAccount"].tap()
        let link = app.webViews.links.element(boundBy: 0)
        wait(link, 30)
        Thread.sleep(forTimeInterval: 2)      // 等頁面實際畫出來再截圖
        shot("11-login-webview")
        link.tap()
        XCTAssertTrue(waitFor(30) { app.staticTexts.matching(identifier: "accountName").count == 4 }, "登入後應有 4 個帳號")
        note("WebView 登入成功，帳號數：\(app.staticTexts.matching(identifier: "accountName").count)")
        shot("12-accounts-four")

        // 內建 10 個測試活動（離線也在）；手動貼上其中一個短網址（真實轉址解析）→ 不會重複
        tab(app, "抽選")
        let customSelects = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'select:custom:'"))
        app.buttons["addCustom"].tap()
        let field = app.textFields["pasteField"]; wait(field); field.tap(); field.typeText("https://lin.ee/SqIrVmW")
        app.buttons["pasteAdd"].tap()
        XCTAssertTrue(waitFor(30) { !app.textFields["pasteField"].exists }, "解析短網址失敗")
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("測試抽選\n")
        wait(app.buttons["select:custom:01M8Y37N52YTJH5DVFW82WYTFD"])
        Thread.sleep(forTimeInterval: 1)
        XCTAssertLessThanOrEqual(customSelects.count, 10)
        let sameKeyRows = app.buttons.matching(identifier: "select:custom:01M8Y3957QHWZRYSZVX8N22TY4").count
        XCTAssertEqual(sameKeyRows, 1, "同編號貼上不應重複")
        note("貼上已存在的測試活動短網址（lin.ee/SqIrVmW，真實轉址解析）後，該編號的列數：\(sameKeyRows)（沒有重複）")
        shot("13-catalog-custom")
        // 第一筆：立即抽（所有帳號）
        let selects = customSelects
        selects.element(boundBy: 0).tap()
        app.buttons["startBatch"].tap()
        wait(app.buttons["confirmArm"])
        app.segmentedControls["modePicker"].buttons["立即抽"].tap()
        shot("14-arm-sheet")
        app.buttons["confirmArm"].tap()
        // 排程頁：重試中
        XCTAssertTrue(waitFor(30) { app.staticTexts.matching(NSPredicate(format: "label CONTAINS '下次重試'")).count > 0 }, "沒有看到重試倒數")
        Thread.sleep(forTimeInterval: 1.5)
        shot("15-schedule-retrying")
        note("重試畫面：\(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '下次重試'")).firstMatch.label)")

        // 第二筆：指定時間（預設 +10 分）→ 授權只剩 9 分鐘的 Alice 會是 waiting_login
        tab(app, "抽選")
        selects.element(boundBy: 1).tap()
        app.buttons["startBatch"].tap()
        wait(app.buttons["confirmArm"])
        app.segmentedControls["modePicker"].buttons["指定時間"].tap()
        shot("16-arm-sheet-attime")
        app.buttons["confirmArm"].tap()
        wait(app.staticTexts["loginAdvice"], 15)
        note("B3 提示：\(app.staticTexts["loginAdvice"].label)")
        Thread.sleep(forTimeInterval: 1)
        shot("17-schedule-waiting-login")

        // 等第一筆全部完成
        XCTAssertTrue(waitFor(90) { app.staticTexts.matching(NSPredicate(format: "label CONTAINS '下次重試'")).count == 0 }, "重試沒有結束")
        Thread.sleep(forTimeInterval: 1)
        shot("18-schedule-done")

        tab(app, "紀錄")
        let logSegment = app.segmentedControls["historyPicker"].buttons["Log"]
        wait(logSegment)
        shot("19-history-results")
        logSegment.tap()
        wait(app.descendants(matching: .any)["logList"], 10)
        Thread.sleep(forTimeInterval: 1)
        shot("20-history-log")

        // 伺服器端證據
        if let url = URL(string: fake + "/__admin/state"), let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) { note("fake 伺服器狀態：\n\(text)") }
    }

    // MARK: D. 內建測試活動：不連網也在、兩個來源下都看得到、可勾選

    func testBuiltInTestCampaignsVisibleOnBothSources() throws {
        let app = launch()      // 全新資料夾：第一次啟動，沒有同步、沒有任何帳號
        let first = app.buttons["select:custom:01M8Y37N52YTJH5DVFW82WYTFD"]
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("測試抽選\n")       // 送出搜尋、收起鍵盤
        wait(first, 10)
        XCTAssertTrue(app.staticTexts["測試抽選 01"].exists)
        XCTAssertTrue(app.staticTexts["https://lin.ee/xENPcUT"].exists, "備註要顯示原始短網址")
        note("Funbox 來源（尚未同步）：測試抽選 01 可見；備註顯示 https://lin.ee/xENPcUT")
        Thread.sleep(forTimeInterval: 1)
        shot("21-test-campaigns-funbox-source")
        first.tap()
        XCTAssertTrue(app.buttons["startBatch"].waitForExistence(timeout: 5), "可勾選並批次抽選")
        note("勾選後出現「抽選…」按鈕（可批次／單獨抽選）")

        app.buttons["chooseCatalog"].tap(); wait(app.buttons["catalogSource:beybladehunter"]); app.buttons["catalogSource:beybladehunter"].tap()
        XCTAssertTrue(waitFor(60) { !app.staticTexts["syncSummary"].label.contains("尚未") })
        search.tap(); search.typeText("測試抽選\n")
        wait(first, 10)
        XCTAssertTrue(app.buttons["chooseCatalog"].label.contains("陀螺獵人"))
        note("陀螺獵人來源（同步後清單為空）：測試抽選仍在")
        Thread.sleep(forTimeInterval: 1)
        shot("22-test-campaigns-hunter-source")
    }
}
