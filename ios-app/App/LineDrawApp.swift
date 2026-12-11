import SwiftUI
import LineDrawCore

@main
struct LineDrawApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup { RootView().environmentObject(model).preferredColorScheme(model.colorScheme) }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.accepted {
                TabView(selection: $model.tab) {
                    CatalogView().tabItem { Label("抽選", systemImage: "ticket") }.tag(0)
                    SchedulesView().tabItem { Label("排程", systemImage: "timer") }.tag(1)
                    AccountsView().tabItem { Label("帳號", systemImage: "person.crop.circle") }.tag(2)
                    HistoryView().tabItem { Label("紀錄", systemImage: "clock.arrow.circlepath") }.tag(3)
                    SettingsView().tabItem { Label("設定", systemImage: "gearshape") }.tag(4)
                }
            } else { ConsentView() }
        }
        .transaction { if reduceMotion || model.data.settings.reduceMotion { $0.disablesAnimations = true; $0.animation = nil } }
        .alert("提醒", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button("知道了", role: .cancel) { model.error = nil } } message: { Text(model.error ?? "") }
        // 每秒更新倒數（授權剩餘、開火倒數）；回到前景時重新排通知並刷新狀態
        .task(id: scenePhase) {
            guard scenePhase == .active else { model.log.flush(); return }
            model.refresh(); model.replanNotifications()
            await NotificationService.shared.refreshStatus()
            while !Task.isCancelled { model.tick(); try? await Task.sleep(for: .seconds(1)) }
        }
    }
}
