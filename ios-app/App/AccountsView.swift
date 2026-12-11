import SwiftUI
import LineDrawCore

struct AccountsView: View {
    @EnvironmentObject var model: AppModel
    @State private var login = false
    @State private var loginFor: Account?
    @State private var removing: Account?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("授權（id_token）約 1 小時後過期，到期必須重新登入；App 不會自動續期。登入狀態保留在 App 內，重新登入通常一鍵「許可」即可。帳號數不限。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if model.sync.hasSkewWarning { Label("手機時鐘與伺服器相差 \(String(format: "%.1f", model.sync.offset)) 秒（超過 2 秒），已自動校正；建議開啟「自動設定時間」。", systemImage: "clock.badge.exclamationmark").font(.footnote).foregroundStyle(.orange) }
                }
                if model.accountList.isEmpty {
                    Section { ContentUnavailableView("尚未登入", systemImage: "person.crop.circle.badge.plus", description: Text("按下方「新增 LINE 帳號」，在 App 內的 LINE 登入頁完成登入。")) }.listRowBackground(Color.clear)
                }
                ForEach(model.accountList) { a in
                    AccountCard(account: a, onRelogin: { loginFor = a }, onRemove: { removing = a })
                }
            }
            .listStyle(.insetGrouped).scrollContentBackground(.hidden).background { AppBackdrop() }
            .safeAreaInset(edge: .top) { BannerStack() }
            .safeAreaInset(edge: .bottom) {
                Button { login = true } label: { Label("新增 LINE 帳號", systemImage: "plus.circle.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("addAccount").padding(.horizontal, 16).padding(.bottom, 8)
            }
            .navigationTitle("帳號")
            .sheet(isPresented: $login) { LoginSheet(relogin: nil) }
            .sheet(item: $loginFor) { LoginSheet(relogin: $0) }
            .confirmationDialog("移除帳號？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button("移除 \(removing?.displayName ?? "")", role: .destructive) { if let a = removing { model.removeAccount(a) }; removing = nil }
            } message: { Text("會刪除這個帳號的登入憑證、App 內的登入狀態與它的抽選紀錄，並取消它的排程任務。") }
        }
    }
}

struct AccountCard: View {
    @EnvironmentObject var model: AppModel
    let account: Account; let onRelogin: () -> Void; let onRemove: () -> Void
    var body: some View {
        let st = model.status(account)
        let rem = model.remaining(account)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 4) {
                    Text(account.displayName).font(.headline).accessibilityIdentifier("accountName")
                    StatusBadge(text: st.title, color: st.color)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("授權剩餘").font(.caption2).foregroundStyle(.secondary)
                    CountdownText(remaining: rem, status: st).accessibilityIdentifier("remaining:\(account.displayName)")
                }
            }
            HStack {
                if st == .active {
                    Button(action: onRelogin) { Label("重新登入", systemImage: "arrow.clockwise") }.buttonStyle(.bordered).accessibilityIdentifier("relogin:\(account.displayName)")
                } else {
                    Button(action: onRelogin) { Label("重新登入", systemImage: "arrow.clockwise") }.buttonStyle(.borderedProminent).accessibilityIdentifier("relogin:\(account.displayName)")
                }
                Spacer()
                Button("移除", role: .destructive, action: onRemove).buttonStyle(.bordered)
            }
        }.padding(.vertical, 6)
    }
}
