import SwiftUI
import LineDrawCore

struct SchedulesView: View {
    @EnvironmentObject var model: AppModel
    @State private var loginFor: Account?
    var active: [Job] { model.jobs.filter { !$0.state.isTerminal } }
    var finished: [Job] { model.jobs.filter { $0.state.isTerminal }.sorted { $0.updatedAt > $1.updatedAt } }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(model.coordinator.hasPendingWork ? "有排程進行中：螢幕會保持喚醒" : "沒有排程", systemImage: model.coordinator.hasPendingWork ? "sun.max.fill" : "moon.zzz")
                            .font(.headline).foregroundStyle(model.coordinator.hasPendingWork ? .orange : .secondary).accessibilityIdentifier("wakeStatus")
                        Text("iOS 無法在背景準時執行程式。定時抽選必須讓 LineDraw 停在前景、螢幕不要鎖定；App 會提前用本機通知提醒（重新登入、開始前 3 分鐘、授權到期），但通知本身不會替你抽選。")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("backgroundLimitNote")
                        if model.sync.hasSkewWarning { Label("手機時鐘與伺服器相差 \(String(format: "%.1f", model.sync.offset)) 秒（已自動校正）", systemImage: "clock.badge.exclamationmark").font(.footnote).foregroundStyle(.orange) }
                    }.padding(.vertical, 4)
                }
                if active.isEmpty && finished.isEmpty {
                    Section { ContentUnavailableView("還沒有任務", systemImage: "timer", description: Text("在「抽選」分頁選好活動，按「抽選…」建立立即或定時任務。")) }.listRowBackground(Color.clear)
                }
                if !active.isEmpty { Section("進行中") { ForEach(active) { JobRow(job: $0, loginFor: $loginFor) } } }
                if !finished.isEmpty {
                    Section {
                        ForEach(finished) { JobRow(job: $0, loginFor: $loginFor) }
                    } header: { HStack { Text("已結束"); Spacer(); Button("清除") { model.clearFinishedJobs() }.font(.caption) } }
                }
            }
            .listStyle(.insetGrouped).scrollContentBackground(.hidden).background { AppBackdrop() }
            .safeAreaInset(edge: .top) { BannerStack() }
            .navigationTitle("排程")
            .sheet(item: $loginFor) { LoginSheet(relogin: $0) }
        }
    }
}

struct JobRow: View {
    @EnvironmentObject var model: AppModel
    let job: Job
    @Binding var loginFor: Account?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(job.campaign.title).font(.body.weight(.semibold)); Spacer()
                StatusBadge(text: job.state.title, color: job.state.color)
            }
            Text("\(job.accountName) · \(job.mode.title)").font(.caption).foregroundStyle(.secondary)
            switch job.state {
            case .waiting, .waitingLogin, .preflight:
                Label("\(countdown(to: job.fireAt)) 後開火（\(dateText(job.fireAt, seconds: true))）", systemImage: "timer").font(.subheadline).monospacedDigit()
            case .drawing:
                Label("第 \(job.attempt)/\(job.maxAttempts) 次嘗試", systemImage: "arrow.triangle.2.circlepath").font(.subheadline)
            case .retryWait:
                Label("第 \(job.attempt)/\(job.maxAttempts) 次 · \(job.nextRetryAt.map { "下次重試 \(countdown(to: $0))" } ?? "即將重試")", systemImage: "arrow.clockwise").font(.subheadline).foregroundStyle(.orange).monospacedDigit()
            case .pausedLogin:
                Text("已用 \(job.attempt)/\(job.maxAttempts) 次 · 重新登入後自動接續").font(.subheadline).foregroundStyle(.red)
            case .done:
                if let s = job.resultStatus { Label(DrawResultRecord(accountID: job.accountID, accountName: "", couponKey: "", status: s, updatedAt: job.updatedAt).statusTitle + (job.message.map { "（\($0)）" } ?? ""), systemImage: "checkmark.seal").font(.subheadline).foregroundStyle(resultColor(s)) }
            default: if let m = job.message { Text(m).font(.footnote).foregroundStyle(.secondary) }
            }
            if let advice = model.coordinator.loginAdvice(for: job) {
                Text(advice.message).font(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("loginAdvice")
            }
            if job.state == .waitingLogin || job.state == .pausedLogin || job.state == .skippedNeedsLogin {
                if let a = model.accountList.first(where: { $0.id == job.accountID }) {
                    Button("重新登入") { loginFor = a }.buttonStyle(.borderedProminent).controlSize(.small)
                }
            }
            if !job.state.isTerminal { Button("取消", role: .destructive) { model.cancel(job) }.font(.subheadline).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("cancelJob") }
        }.padding(.vertical, 4)
    }
    func countdown(to date: Date) -> String {
        let s = max(0, date.timeIntervalSince(model.correctedNow))
        let h = Int(s) / 3600, m = Int(s) % 3600 / 60, sec = Int(s) % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
