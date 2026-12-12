# LineDraw iOS

> ## 本次大改：由「操作 LINE App 畫面」改為「App 內登入 → 直接呼叫 LINE 優惠券平台 API 抽選」
>
> 舊版（build 18 以前）用 WebDriverAgent（WDA）＋ OCR 操作 iPhone 上的 LINE App，要裝 DeviceBridge（Rust）、DDI、本機 VPN、
> 手機配對，還有 Mac 輔助程式。**這些全部移除了**。新版是純 SwiftUI App：
>
> 1. 你在 App 內的網頁（WKWebView）自己登入 LINE（QR 或 Email／密碼，由 LINE 官方頁面處理）。
> 2. App 攔截授權碼、換成授權（`id_token`），存進鑰匙圈（僅此裝置）。
> 3. 之後直接呼叫 LINE 優惠券平台 API 抽選：先查狀態、再送出、遇到 503 自動重試。
>
> 這是破壞性改版：不向下相容舊的操作流程，舊版需要的 WDA／配對／Mac 程式不再使用。
> **授權只有約 1 小時，到期必須由你重新登入**（App 不會、也不能自動續期）。
> **iOS 無法在背景準時執行程式**：定時抽選時 LineDraw 必須停在前景、螢幕保持喚醒（見下方〈平台限制〉）。

原生 iPhone LINE 抽選工具（SwiftUI，繁體中文）。**無 VIP 驗證、無註冊；帳號數不限；來源可在 Funbox 與陀螺獵人之間切換。**
目前版本：**2.0.0（build 19）**。自有程式碼採 [PolyForm Noncommercial 1.0.0](LICENSE)（公開原始碼、限非商業使用；不是 OSI 定義的開源授權）；
第三方元件（SwiftSoup）保留原授權。此倉庫公開原始碼，未提供 App Store 版本。

## 功能

- **LINE 登入（多帳號）**：每個帳號有獨立的 WebView 資料區（`WKWebsiteDataStore(forIdentifier:)`，cookie／storage 隔離）。重新登入通常一鍵「許可」。
- **清單**：Funbox（`uxux11.github.io/funbox-line`）或陀螺獵人（`beybladehunter.com/api/funbox/data`）；篩選、搜尋；也可手動貼上 `lin.ee`／`liff.line.me` 連結或 20–40 碼活動編號；另有 10 個內建測試活動（見下）。
- **抽選**：立即抽、活動開始時、指定時間；多帳號並行（上限 5），同一帳號的多個活動依序。
- **自動重試**：503／502／504／網路錯誤才重試；預設最多嘗試 30 次（含第一次）、間隔 3 秒，設定頁可改。
- **授權邊界**：即將到期／已過期提醒、重試中到期自動暫停、重新登入（必須同一個 LINE 帳號）後自動接續。
- **紀錄**：每帳號每活動一筆確定結果、毫秒時間的抽選 Log（可篩選、匯出已遮罩）、舊版（WDA 版）紀錄唯讀保留。

## 架構

```
ios-app/
├─ Core/                Swift Package「LineDrawCore」：不依賴 UI，可在 macOS 上 swift test，時鐘與網址皆可注入
│  ├─ LINE 協定         PKCE、授權網址、導向攔截、token 交換、id_token 解析、coupon API、活動 key 解析
│  ├─ 授權狀態          AccountManager（needs_login／active／expiring）、SecretStore 協定、SyncedClock（伺服器時鐘校正）
│  ├─ DrawEngine        抽選迴圈：先查狀態、重試、逾時後先查再決定、授權邊界
│  ├─ DrawCoordinator   排程：預檢 T−90 秒、開火 T、並行／依序、重啟恢復、登入後接續
│  ├─ NotificationPlanner  iOS 本機通知規劃（純函式）
│  ├─ LogStore／Mask    2000 筆環形緩衝、token 遮罩
│  └─ Catalog／Database 清單解析（Funbox HTML、陀螺獵人 JSON）、本機資料庫（舊版資料可直接升級）
├─ App/                 SwiftUI：抽選、排程、帳號、紀錄、設定；LoginView（WKWebView）；Keychain；本機通知
├─ UITests/             模擬器端對端驗證（截圖）
├─ scripts/             generate-project.rb（產生 Xcode 專案）、fake_line_server.py（本機假 LINE，僅供驗證）
└─ Resources/           圖示、第三方聲明
docs/validation/        驗證報告、截圖、手動驗收清單（MANUAL_ACCEPTANCE.md）
```

### 協定摘要（來源：統一規格 §3）

| 步驟 | 內容 |
|---|---|
| 授權網址 | `https://access.line.me/oauth2/v2.1/authorize?app_id=1654883387-DxN9w07M&client_id=1654883387&scope=openid profile&state=…&response_type=code&code_challenge_method=S256&code_challenge=…&liff_sdk_version=2.31.1&type=L&redirect_uri=…`（無 nonce） |
| 攔截 | 導向 `https://coupon.line-apps.com/liff/` 的請求：阻止載入，讀 `code`，驗證 `state` |
| 換 token | `POST https://api.line.me/oauth2/v2.1/token`（表單；`appId` 大小寫不對稱是故意的）→ 取 `id_token`，解 `exp`／`sub`／`name`／`picture` |
| 抽選 | `GET /api/v2/coupon/{key}`；`POST /api/v2/coupon/{key}/draw?shouldEnsureFriend=true&insightParam=`（空 body、`Content-Length: 0`）；Bearer 是 `id_token` |

App 不保存 `access_token`／`refresh_token`；授權碼與 `code_verifier` 用完即丟，不進 log、不進檔案。

## 安裝與使用

需求：macOS＋Xcode（用 Xcode 27.1 驗證）、iPhone（iOS 17 以上；`WKWebsiteDataStore(forIdentifier:)` 的最低版本）。

```sh
gem install xcodeproj                      # 只有重新產生專案時需要
ruby ios-app/scripts/generate-project.rb   # 產生 ios-app/LineDraw.xcodeproj（專案檔已提交，通常不用重產）
open ios-app/LineDraw.xcodeproj            # 設定自己的 Team 與 Bundle ID，選 iPhone 執行
```

不寫入個人 Team、描述檔或憑證；請在 Xcode 自行簽署。免費 Apple Account 的簽章 7 天到期，需重新安裝。

1. 第一次開啟：閱讀使用說明並同意；允許通知。
2. 「帳號」→「新增 LINE 帳號」，在 App 內完成 LINE 登入。
3. 「抽選」→ 選來源、同步、勾選活動 →「抽選…」→ 選帳號與時間。
4. 「排程」看倒數、重試次數、結果；「紀錄」看每帳號結果與 Log。

## 帳號與來源

- **帳號不限**（iOS 版沒有上限）；**沒有 VIP 驗證**。同一個 LINE 帳號重複登入只會更新原帳號。
- **來源可切換**：Funbox／陀螺獵人，選擇會保存。兩個來源的清單分開快取，互不覆蓋；陀螺獵人的活動 ID 帶 `catalog:beybladehunter:` 前綴（沿用舊規則），
  所以切換、同步、封存都只影響自己的來源。抽選結果以「帳號＋活動」保存，兩個來源看到同一個活動時共用。
- 陀螺獵人 API 只回傳尚未結束的活動，**目前（2026-12-11 實測）`draws` 為空陣列是正常的**；App 會顯示「目前沒有進行中的抽選」。
- Funbox 頁面偶爾會有「待補網址」預告列（沒有抽選連結）；App 略過這些列，不會讓整次同步失敗。
- **舊版資料不遺失**：舊版的清單、參加紀錄（`state.json`）直接沿用；新版另外保存結果，舊紀錄在「紀錄 → 舊版」唯讀顯示。
  舊版只記錄「已送出」，不代表中獎。

## 內建測試活動

App 內建 **10 個測試抽選活動**（「測試抽選 01」…「10」，店家「測試活動」），方便驗收真實登入與抽選流程：

- 活動編號與原始短網址直接寫在程式裡（`TestCampaigns`），**不靠連網解析**，離線也看得到；備註欄顯示原始短網址。
- 以「手動新增（自訂）活動」的形式出現，沒有起訖時間，只能「立即抽」或「指定時間」；可勾選、批次抽選、單獨抽選，與一般活動完全一樣，**不會自動抽**。
- **第一次啟動與從舊版升級時各加入一次**（旗標記在本機資料庫）；之後你左滑「移除」就不會再自動加回。已存在同編號的活動不重複、不覆蓋；手動貼上同一個短網址也不會多出一筆。
- 不分來源：Funbox 與陀螺獵人兩個來源下都看得到；切換來源、重新同步都不會讓它們消失。
- 這些是測試用的活動編號；若不需要可全部移除。

## 定時抽選與授權到期（規格 §4–§6）

- **預檢**：開火前 90 秒確認授權、`GET` 活動狀態（同時校正時鐘、暖連線、確認是否已抽過）。**開火**：以伺服器校正後的時間，第一次 `POST` 在 T + 0.5 秒送出（安全偏移：時鐘校正只有 1 秒精度，寧可晚半秒，也不要比活動開始時間早送；立即抽不受影響）。
- **授權會在抽選前過期**：建立排程時立即標示「此帳號授權會在抽選開始前過期，請在 HH:mm 之後重新登入」（任務狀態「需要重新登入」）；
  抽選前「重新登入提前」分鐘（預設 15）發通知與橫幅；開始前 90 秒仍無有效授權 → 該帳號任務「已略過」並通知，不會靜默丟棄。
- **重試中授權到期**：每次嘗試前與每 10 秒檢查剩餘時間；剩餘 ≤ 門檻（預設 10 分鐘）通知一次並繼續重試；到期或收到 401 立刻停止送出、任務暫停、通知「授權已過期」。
  **重新登入同一個 LINE 帳號**後，若活動仍在期間內且次數未用盡，自動接續（先查狀態再送）；登入別的帳號會被拒絕。
- **結果不確定**（POST 逾時或連線中斷）：下一次嘗試前先 `GET` 狀態，已有結果就記錄、不再送出。**抽之前一律先查狀態**，已抽過就直接記錄「既有狀態」。
- **活動時間**：開始前不抽（除非你按「立即抽」）；結束後拒絕。時間來源為清單的開始／結束時間（台北時區）。
- 任務持久化：App 重啟後恢復（錯過開火時間且授權仍有效會立即補抽並標示延遲；授權已過期則暫停等你登入）。

### 設定（設定頁都看得到、可修改）

| 設定 | 預設 | 範圍 |
|---|---|---|
| 自動重試 | 開 | 開／關（關閉時遇 503 只記錄失敗） |
| 重試間隔 | 3 秒 | 1–120（上一次回應結束到下一次請求開始） |
| 最多嘗試 | **30 次（含第一次）** | 1–999 |
| 授權即將到期提醒 | 10 分鐘 | 1–50 |
| 定時抽選前提醒登入 | 15 分鐘 | 1–55 |
| 系統通知 | 開 | 開／關 |

## 平台限制（請務必閱讀）

- **iOS 無法在背景準時執行程式。** 定時抽選只能在 LineDraw 位於前景時進行。建立排程後 App 會用 `isIdleTimerDisabled` 保持螢幕喚醒（不自動鎖定）；
  請不要手動鎖定螢幕、不要切到別的 App。App 會用**本機通知**（`UNCalendarNotificationTrigger`）在「重新登入提前」分鐘、「開始前 3 分鐘」、「授權門檻與到期」提醒你，
  但**通知只能提醒，不能代替你抽選**。App 內的排程頁與設定頁都有同樣的說明。
- 授權（`id_token`）實際只活 3600 秒，`refresh_token` 無法使用（`invalid_client`）。v1 **一律視為無法續期**，到期必須重新登入；
  WebView 內留有 LINE 登入狀態，所以重新登入常可一鍵完成，但這是便利，不是續期。
- 登入頁是 LINE 官方網頁；App 不自動點擊、不讀取、不記錄你輸入的帳號密碼。WKWebView 的 User-Agent 設為近似 Safari，
  **LINE 登入頁在 WKWebView 內的實際相容性（QR、驗證碼頁、同意頁）只有真機登入能確認**（見驗證狀態）。
- 時鐘：以 coupon API 回應標頭 `Date` 估算與伺服器的時差（多個樣本取交集，誤差約 ±0.5 秒）；差距超過 2 秒會顯示警示。標頭只有 1 秒解析度，開火時間因此有約 ±1 秒的不確定。
- 抽選結果以 LINE 回應為準；「中獎」不代表已領取，請依店家／LINE 官方帳號的後續說明處理。

## 驗證狀態（誠實版）

詳見 [docs/validation/VALIDATION.md](docs/validation/VALIDATION.md)（含指令、測試數、截圖）。

| 項目 | 狀態 |
|---|---|
| Core 單元／整合測試（假時鐘＋假 HTTP＋本機假伺服器），`swift test` | **已測**：141 項全過（詳見 VALIDATION.md） |
| 規格 §11 全部項目：PKCE、授權網址、token／JWT、4 筆真實 `lin.ee` 解析、重試狀態機、授權邊界 B1–B9、排程、來源、log 遮罩 | **已測** |
| 真實 Funbox 抓取解析、陀螺獵人真實 API 結構（draws 目前為空）＋非空 fixture | **已測**（發現並修正「待補網址」列造成整頁解析失敗的問題） |
| 模擬器（iPhone 16 Pro）：真實 Funbox 同步、來源切換與保存、設定預設值、多帳號列表、WKWebView 登入攔截（對本機假 LINE）、排程／重試畫面 | **已測**（截圖在 docs/validation/screenshots） |
| Keychain 寫入／讀取／刪除、ThisDeviceOnly 屬性 | **已在模擬器驗證**（見 VALIDATION.md） |
| **真實 LINE 登入（QR／Email／驗證碼頁／同意頁）、真實抽選、WKWebView 對 LINE 頁面的相容性** | **未驗證，只有你能做**（[MANUAL_ACCEPTANCE.md](docs/validation/MANUAL_ACCEPTANCE.md)） |
| 實機上的本機通知、螢幕保持喚醒、前景／背景切換行為 | **未驗證**（模擬器不能完整代表） |
| 授權在真實環境下的壽命與 401 行為 | **未驗證**（依 LINE 實錄與規格；以 3600 秒為準） |

## 開發與驗證指令

```sh
swift test --package-path ios-app/Core                      # Core 全部測試（會對 lin.ee／Funbox／陀螺獵人做唯讀 GET；離線設 LINEDRAW_OFFLINE=1）
python3 ios-app/scripts/fake_line_server.py --fail503 4     # 本機假 LINE（授權頁／token／coupon API），給 Debug 組態的 --fake-line 使用
xcodebuild -project ios-app/LineDraw.xcodeproj -scheme LineDraw -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' CODE_SIGNING_ALLOWED=NO build
```

Debug 組態才有的啟動參數（Release 沒有）：`--fake-line <url>`、`--seed-accounts <n>`、`--ui-testing`、`--reset-state`、`--accept-consent`、`--tab <n>`、`--keychain-selftest`。
假伺服器與假 token **只用於本機驗證，從不連真實 LINE**。

## 隱私與安全

- `id_token` 只存在鑰匙圈（`AfterFirstUnlockThisDeviceOnly`，不同步 iCloud）；帳號資料檔不含 token。
- log 一律遮罩（token、授權碼、verifier 只留前 6 碼加「…」）；匯出前再遮罩一次。
- App 不上傳任何資料；網路連線只有：LINE 登入與優惠券平台、Funbox／陀螺獵人清單、`lin.ee` 短網址解析。
- 不提交機密：倉庫內沒有任何 token、cookie、帳密或個人 Team 設定。

## 授權

PolyForm Noncommercial 1.0.0（見 [LICENSE](LICENSE)），限非商業使用。
