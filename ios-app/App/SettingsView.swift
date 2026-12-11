import SwiftUI
import UserNotifications
import LineDrawCore

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    func bind<T>(_ kp: WritableKeyPath<LDSettings, T>) -> Binding<T> { Binding(get: { model.settings[keyPath: kp] }, set: { v in model.updateSettings { $0[keyPath: kp] = v } }) }

    var notificationText: String {
        switch model.notificationStatus {
        case .authorized, .provisional, .ephemeral: "系統已允許通知"
        case .denied: "系統已拒絕通知（請到「設定 → LineDraw → 通知」開啟）"
        default: "尚未向系統要求通知權限"
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("自動重試", isOn: bind(\.retryEnabled)).accessibilityIdentifier("retryEnabled")
                    NumberRow(title: "重試間隔", unit: "秒", range: LDSettings.retryIntervalRange, id: "retryIntervalSec", value: bind(\.retryIntervalSec)).disabled(!model.settings.retryEnabled)
                    NumberRow(title: "最多嘗試", unit: "次", range: LDSettings.retryMaxAttemptsRange, id: "retryMaxAttempts", value: bind(\.retryMaxAttempts)).disabled(!model.settings.retryEnabled)
                } header: { Text("抽選與重試") } footer: {
                    Text("\(model.settings.retrySummary)。遇到 503／502／504 或網路錯誤才重試；401 會停下並要求重新登入，其他錯誤（400／403／404…）直接終止並顯示原始回應。間隔是「上一次回應結束到下一次請求開始」。").accessibilityIdentifier("retrySummary")
                }
                Section {
                    NumberRow(title: "授權即將到期提醒", unit: "分鐘前", range: LDSettings.expiryWarnRange, id: "expiryWarnMin", value: bind(\.expiryWarnMin))
                    NumberRow(title: "定時抽選前提醒登入", unit: "分鐘前", range: LDSettings.reloginLeadRange, id: "reloginLeadMin", value: bind(\.reloginLeadMin))
                } header: { Text("授權提醒") } footer: { Text("授權只有約 1 小時。授權會在定時抽選開始前過期時，會在抽選前這麼多分鐘提醒你重新登入；開始前 90 秒預檢仍沒有有效授權，該帳號的任務會略過並通知。") }
                Section {
                    Toggle("系統通知", isOn: bind(\.notificationsEnabled)).accessibilityIdentifier("notificationsEnabled")
                    Text(notificationText).font(.footnote).foregroundStyle(.secondary)
                    if model.notificationStatus == .notDetermined { Button("要求通知權限") { Task { await NotificationService.shared.requestAuthorization() } } }
                } header: { Text("通知") } footer: { Text("通知用來提醒你：重新登入、開始前 3 分鐘、授權到期、抽選結果。") }
                Section {
                    Label("iOS 無法在背景準時執行程式", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.subheadline.weight(.semibold))
                    Text("定時抽選只能在 LineDraw 位於前景時進行：建立排程後，App 會保持螢幕喚醒（不自動鎖定）；請不要手動鎖定螢幕或切到別的 App。本機通知只能提醒，不能代替你抽選。這是 iOS 平台的限制，不是 App 的選項。")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("settingsBackgroundNote")
                } header: { Text("平台限制") }
                Section("外觀") {
                    Picker("主題", selection: Binding(get: { model.data.settings.appearance }, set: { v in model.updateApp { $0.appearance = v } })) { Text("跟隨系統").tag("system"); Text("淺色").tag("light"); Text("深色").tag("dark") }
                    Toggle("降低透明度", isOn: Binding(get: { model.data.settings.reduceTransparency }, set: { v in model.updateApp { $0.reduceTransparency = v } }))
                }
                Section {
                    Button("重設抽選設定為預設值") { model.updateSettings { $0 = LDSettings() } }
                    LabeledContent("版本", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
                    Link("Funbox 來源", destination: CatalogSource.funbox.pageURL)
                    Link("陀螺獵人來源", destination: CatalogSource.beybladeHunter.pageURL)
                    Button("重新閱讀使用說明（需重新同意）") { model.decline() }
                } header: { Text("關於") } footer: { Text("自有程式碼採 PolyForm Noncommercial 1.0.0，限非商業使用。") }
            }.navigationTitle("設定").safeAreaInset(edge: .top) { BannerStack() }
        }
    }
}
