# 驗證報告（iOS API 版，2026-12-12）

環境：macOS（Darwin 27.2）、Xcode 27.1（Swift 6.4，語言模式 5）、模擬器 iPhone 16 Pro（iOS 18.6）。
**沒有**實機、**沒有**真實 LINE 登入、**沒有**對真實 LINE 端點送出任何請求（LINE 登入與優惠券 API 一律走本機假伺服器）。

## 1. Core 單元／整合測試：141 項全過

指令：`swift test --package-path ios-app/Core`（約 5 秒；原始輸出摘要在 [evidence/swift-test-summary.txt](evidence/swift-test-summary.txt)）

| 測試類別 | 項數 | 涵蓋（規格 §11） |
|---|---|---|
| ProtocolTests | 13 | PKCE（RFC 7636 向量、48／16 位元組熵、無 nonce）、授權網址逐字比對、導向攔截與 state 驗證、token 請求 body 逐字比對（含 `appId` 大小寫）、id_token／exp 解析、活動 key 解析（裸 key／liff 直鏈／lin.ee、8 次轉址上限）、**4 筆真實 lin.ee 對 lin.ee 做真實轉址查詢，全部解出預期 key** |
| EngineTests | 28 | 重試狀態機：503×N 後成功、503 用盡（次數含第一次）、401 中途、**POST 逾時後先查狀態發現已抽過就不重送**、重試關閉、間隔與次數設定生效（含範圍夾回）、502／504、非重試錯誤顯示原始狀態碼與前 200 字、離線＝暫時性、200 但內容壞掉視為不確定、已有結果不 POST、活動結束即停、授權到期當下停止且之後不再送出、即將到期只通知一次、120 秒等待切成 12 段 10 秒檢查 |
| BoundaryTests | 22 | B1 登入後通知規劃、B3 排程在授權到期之後（waiting_login＋「請在 HH:mm 之後重新登入」）、預檢仍無授權 → skipped_needs_login＋通知＋Log、60 秒緩衝邊界、B4 到期暫停→重新登入同 sub 自動接續／不同 sub 拒絕／活動已結束或次數用盡不接續／可取消、B6／B7／B8、B9 活動時間驗證與「立即抽」覆寫、時鐘差警示 |
| SchedulerTests | 16 | 預檢在 T−90 秒、第一次 POST 在校正後 T（±1 秒）、手機時鐘不準時用伺服器時間、預檢失敗後開火先 GET、取消、重複／已有結果略過、**跨帳號並行恰為 5**、同帳號依序、**重啟恢復**（開火前、錯過開火且授權有效、錯過開火且授權過期、重試中、活動已結束、已結束任務保留） |
| AccountTests | 16 | token 只進 SecretStore（Account 序列化不含 token）、三種授權狀態與門檻可調、剩餘時間用伺服器校正時間、重新登入 sub 檢查、同帳號不重複新增、**帳號不限（12 個）**、上限機制只擋新增（Android 開源版用）、時鐘差估計器收斂與重設 |
| SourceTests | 19 | Funbox／陀螺獵人解析（fixture）、**真實 Funbox 抓取解析**、**真實陀螺獵人 API 結構＋同結構非空 fixture**、來源切換與快取分開、`catalog:` 隔離、**舊版（WDA 版）state.json 升級後清單／紀錄／來源選擇不遺失**、確定結果不覆寫只有 ERROR 可覆寫、手動新增活動、來源失敗保留上次清單 |
| LogTests | 6 | 欄位、18 種事件、毫秒顯示、2000 筆上限、token／授權碼／verifier／Bearer 遮罩、持久化 |
| LocalServerTests | 10 | **真實 URLSession ↔ 本機假 LINE 伺服器（真實 TCP）**：token 交換→登入→抽選全流程、`Content-Length: 0` 與空 body、Bearer 是 id_token、503×3 後成功、**POST 真實逾時後先查狀態**、連線被切斷、401、伺服器關閉（離線）、非重試錯誤、Date 標頭時鐘差、排程預檢→開火 |
| StorageTests | 3 | DatabaseStore 並行寫入、FileJobStore、新帳號預先配置 id |
| TestCampaignTests | 8 | **內建 10 個測試活動**：10 個編號合法（26 碼）且唯一、第一次加入 10 筆（標題／店家／短網址備註／無起訖）、重複啟動不重複、刪除後不再加回（含全刪）、舊版升級只加一次且不覆蓋既有資料、同編號手動貼上不重複不覆蓋、同步與切換來源後仍在 |

測試中的真實網路請求（只有 GET）：4 筆 `lin.ee` 轉址、Funbox 頁面一次、陀螺獵人 API 一次；離線時設 `LINEDRAW_OFFLINE=1` 略過。

### 來源可用性（實測）

- **Funbox**：HTTP 200，頁面約 156 KB，解析出 **148 筆**（74 間店）、148 筆都是 `lin.ee`。**發現並修正一個真實問題**：頁面出現 8 個「待補網址」預告列（`data-draw-pending`，沒有 `data-draw-href`），舊解析器會因此讓整次同步失敗（「部分抽選列缺漏身份或網址」）；現在略過這些列（commit 2f8d7ce），沒標示待補卻缺網址的列仍視為損壞。
- **陀螺獵人**：HTTP 200，JSON 鍵為 `draws`、`stores`（77 間店）；**`draws` 目前為空陣列（正常）**。同結構的非空 fixture 解析通過。
- 4 筆測試活動（見 MANUAL_ACCEPTANCE.md）的 `lin.ee` 都解出預期 key。

## 2. 模擬器驗證（UI 測試＋截圖）

指令（先啟動本機假 LINE：`python3 ios-app/scripts/fake_line_server.py --fail503 4`）：

```sh
TEST_RUNNER_SCREENSHOT_DIR=$PWD/docs/validation/screenshots TEST_RUNNER_FAKE_LINE_URL=http://127.0.0.1:8765 \
xcodebuild test -project ios-app/LineDraw.xcodeproj -scheme LineDraw \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES
```

四個 UI 測試皆通過（`Test Case ... passed`）：`testCatalogSourcesAndSettings`、`testSourceSelectionPersistsAcrossRelaunch`、`testMultiAccountLoginScheduleRetryAndHistory`、`testBuiltInTestCampaignsVisibleOnBothSources`。
**注意**：在這台機器上 `xcodebuild test` 在最後一個測試結束後偶爾不會自行結束（程序閒置、無 CPU），我是看到 `Test Case ... passed`／證據檔寫出後手動結束它；因此沒有 xcresult 整體的 `TEST SUCCEEDED` 行可附（單獨跑前兩個測試時有出現 `** TEST SUCCEEDED **`）。證據文字在 [evidence/](evidence/)。

| 規格要求 | 結果 | 證據 |
|---|---|---|
| ① 真實 Funbox 同步 | 同步後 **148 筆**（新增 148、封存 0） | [01](screenshots/01-catalog-funbox.png)、evidence/uitest-testCatalogSourcesAndSettings.txt |
| ② 陀螺獵人真實 API | 同步後 0 筆，顯示「目前沒有進行中的抽選（來源回傳空清單屬正常）」 | [03](screenshots/03-catalog-hunter-empty.png) |
| ③ 來源切換與保存 | 切到陀螺獵人→切回 Funbox（快取仍在）；**殺掉 App 重開後仍是陀螺獵人** | [02](screenshots/02-source-sheet.png)、[06](screenshots/06-source-persisted.png) |
| ④ 來源失敗保留清單 | 由 Core 測試驗證（`testSourceFailureKeepsPreviousListAndShowsClearError`）；App 另有 `--catalog-failure` 除錯開關，**UI 截圖未做** | — |
| 多帳號列表（三色倒數） | 3 個種子帳號＋1 個經 WKWebView 登入的帳號；授權剩餘 mm:ss 倒數、正常綠／即將到期橘 | [10](screenshots/10-accounts-seeded.png)、[12](screenshots/12-accounts-four.png) |
| **WKWebView 登入攔截（對假 LINE）** | WebView 載入假授權頁→按連結→302 導向 `coupon.line-apps.com/liff/?code&state`→App 攔截（不真的載入）→換 token→帳號出現 | [11](screenshots/11-login-webview.png)；假伺服器紀錄 `PKCE ok`、`errors: []` |
| 設定頁預設值 | 重試 開／3 秒／最多 30 次（含第一次）、到期提醒 10、登入提前 15、通知 開；修改後摘要即時更新；平台限制說明 | [04](screenshots/04-settings-defaults.png)、[04b](screenshots/04b-settings-background-note.png)、[05](screenshots/05-settings-changed.png) |
| 排程／重試畫面 | 4 帳號「立即抽」：第 n/30 次、下次重試倒數；每帳號 503×4 後第 5 次成功（假伺服器 `draw_posts=20, draw_503=16`、4 筆 WON） | [14](screenshots/14-arm-sheet.png)、[15](screenshots/15-schedule-retrying.png)、[18](screenshots/18-schedule-done.png) |
| B3：授權在抽選前過期 | 授權只剩 9 分鐘的帳號排「指定時間（+10 分）」→「需要重新登入」＋紅字「此帳號授權會在抽選開始前過期，請在 08:25 之後重新登入」 | [16](screenshots/16-arm-sheet-attime.png)、[17](screenshots/17-schedule-waiting-login.png) |
| 結果與 Log | 每帳號結果、毫秒 Log（顏色、n/30、HTTP 狀態、耗時） | [19](screenshots/19-history-results.png)、[20](screenshots/20-history-log.png) |
| 手動貼上 lin.ee | 兩個短網址經**真實轉址解析**後新增為活動 | [13](screenshots/13-catalog-custom.png) |
| **內建 10 個測試活動** | 全新安裝、尚未同步（離線狀態）就看得到「測試活動」群組、「測試抽選 01～」、短網址備註、可勾選並出現「抽選…」；切到陀螺獵人（同步後清單為空）仍在；貼上已存在的短網址（真實轉址解析）不重複（UI 測試 `testBuiltInTestCampaignsVisibleOnBothSources`、C 的貼上步驟） | [21](screenshots/21-test-campaigns-funbox-source.png)、[22](screenshots/22-test-campaigns-hunter-source.png)、[13](screenshots/13-catalog-custom.png) |
| 本機通知 | 模擬器已允許通知；抽選結果以系統通知顯示（截圖上方橫幅）。**排程通知（UNCalendarNotificationTrigger）的實際觸發未在模擬器等待驗證** | 17、19、20 |

假伺服器端證據（[evidence/uitest-testMultiAccountLoginScheduleRetryAndHistory.txt](evidence/uitest-testMultiAccountLoginScheduleRetryAndHistory.txt)）：授權頁 1 次且參數齊全（無 nonce、`redirect_uri` 正確）、token 端點收到的表單欄位與 PKCE（`sha256(code_verifier) == code_challenge`）全部驗證通過、4 次狀態 GET（抽之前先查）、`errors: []`。

### Keychain

`--keychain-selftest`（Debug 啟動參數）：寫入、讀取、覆寫、刪除皆成功，屬性為 `AfterFirstUnlockThisDeviceOnly`（[evidence/keychain-selftest.txt](evidence/keychain-selftest.txt)）。
**踩到的坑**：完全不簽章的 simulator 版（`CODE_SIGNING_ALLOWED=NO`）沒有 entitlement，Keychain 會回 `-34018`，登入／種子帳號都會失敗；改用 ad-hoc 簽章（`CODE_SIGN_IDENTITY=-`）即正常。實機與 Xcode 自動簽署不受影響。

### Release 組態

`xcodebuild -configuration Release` 建置成功，二進位檔不含 `--fake-line`（除錯入口只存在於 Debug）。

## 3. 未驗證（只有使用者能做，或需要實機）

- **真實 LINE 登入**：QR／Email／密碼、「登入者身分認證」4 位數頁、同意頁，以及這些頁面在 **WKWebView** 內是否正常（User-Agent 設為近似 Safari，是否足夠未知）。
- **真實抽選**與 LINE 實際回應（`lotteryStatus` 各值、`userTicketId`、503 實況、401 行為、授權真實壽命 3600 秒）。
- 實機上的**本機通知排程觸發**、**螢幕保持喚醒**（`isIdleTimerDisabled`）、前景／背景切換與被系統暫停後的補抽行為。
- 時鐘校正在真實 Akamai 回應標頭上的表現（`Date` 標頭可能被快取而不準）。
- Liquid Glass（iOS 26+）外觀：模擬器只有 iOS 18.6 runtime，沒有看到 iOS 26 以上的實際畫面（程式以 `#available(iOS 26, *)` 分支，其餘用材質）。
- 其他尺寸（iPad、橫向）與深色模式的視覺檢查。

## 4. 與規格不同／補充之處

1. **部署目標 iOS 17.0**（規格：沿用既有設定，但需 ≥ 17）。舊專案是 27.0；本機模擬器只有 iOS 18.6 runtime，27.0 無法在模擬器執行，且 17.0 是 `WKWebsiteDataStore(forIdentifier:)` 的最低版本。
2. **兩個專案目錄比較**：`ios-app` 與 LineDraw-beyblade/ios-app（build 18）原始碼逐檔相同（只有 README 文字不同），採 LineDraw-iOS 倉庫版本為起點（它是公開版，多了 BUILDING 說明與對外措辭）。
3. **401 那次請求不算「已用嘗試次數」**（沒有真正抽到）；規格只說「保留已用嘗試次數」。
4. **定時抽選前的「請重新登入」通知只在需要時發**（授權撐不到 T+60 秒）；T−3 分鐘的提醒則每個排程時間點都發。規格 B3 寫在「若授權會過期」的條件下，我如此解讀。
5. 預檢要求「授權在開火時間（T）仍有效」；撐不到就略過。建立排程時另用 60 秒緩衝決定是否標 waiting_login。
6. 預檢 `GET` 成功時，開火當下不再先 `GET`（第一次 `POST` 才能準時在 T）；預檢查不到才在開火時先 `GET`。
7. 通知種類多了 `result`（抽選結果的系統通知），規格的 Notice 清單未列。
8. Funbox 解析器為了真實頁面改動（略過「待補網址」列）。
9. `jobs`／帳號等新資料用獨立檔案或選用欄位保存；舊 `state.json` 版本號仍是 1。
10. **預設內建 10 個測試活動**（協調者的新指示）：規格 §11 原本寫「測試碼不要寫進出貨的 App 預設清單」，此處依後來的明確指示內建。
11. 事件清單遵照規格的 18 種；「使用者取消」記為 `SKIPPED`。
