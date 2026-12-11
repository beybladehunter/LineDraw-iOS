import SwiftUI
import LineDrawCore

struct HistoryView: View {
    @EnvironmentObject var model: AppModel
    @State private var section = 0
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $section) { Text("結果").tag(0); Text("Log").tag(1); Text("舊版").tag(2) }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 8).accessibilityIdentifier("historyPicker")
                switch section {
                case 0: ResultsList()
                case 1: LogList()
                default: LegacyList()
                }
            }.background { AppBackdrop() }.navigationTitle("紀錄").safeAreaInset(edge: .top) { BannerStack() }
        }
    }
}

struct ResultsList: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        List {
            if model.results.isEmpty { ContentUnavailableView("還沒有抽選結果", systemImage: "clock.arrow.circlepath", description: Text("每個帳號對每個活動只會保存一筆確定結果；失敗（ERROR）可被之後的嘗試覆寫。")).listRowBackground(Color.clear) }
            ForEach(model.results) { r in
                VStack(alignment: .leading, spacing: 6) {
                    HStack { Text(r.title ?? "活動 \(r.couponKey.prefix(8))…").font(.body.weight(.semibold)); Spacer(); StatusBadge(text: r.statusTitle, color: resultColor(r.status)) }
                    Text("\(r.accountName) · \(dateText(r.updatedAt, seconds: true))\(r.existing ? " · 既有狀態" : "")").font(.caption).foregroundStyle(.secondary)
                    if !r.message.isEmpty { Text(r.message).font(.caption).foregroundStyle(.secondary) }
                }.padding(.vertical, 3)
            }
        }.listStyle(.insetGrouped).scrollContentBackground(.hidden)
    }
}

struct LogList: View {
    @EnvironmentObject var model: AppModel
    @State private var level: LogLevel?
    @State private var entries: [LogEntry] = []
    var shown: [LogEntry] { entries.reversed().filter { level == nil || $0.level == level } }
    func color(_ e: LogEntry) -> Color {
        switch e.event {
        case .resultWon: .green; case .resultLost, .resultReview, .resultAlready: .blue; case .gaveUp, .loginFail, .tokenExpired: .red
        case .retryWait, .tokenExpiring, .pausedLogin, .skipped, .clockSkew: .orange; default: .primary }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("等級", selection: $level) { Text("全部").tag(LogLevel?.none); ForEach(LogLevel.allCases, id: \.self) { Text($0.rawValue).tag(LogLevel?.some($0)) } }.pickerStyle(.menu)
                Spacer(); Text("\(entries.count) 筆（最多 2000）").font(.caption).foregroundStyle(.secondary)
                ShareLink(item: model.log.exportText()) { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("匯出 log（已遮罩）")
                Button(role: .destructive) { model.clearLog() } label: { Image(systemName: "trash") }
            }.padding(.horizontal, 16)
            List(shown) { e in
                Text(e.line).font(.system(size: 11, design: .monospaced)).foregroundStyle(color(e)).textSelection(.enabled).listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
            }.listStyle(.plain).accessibilityIdentifier("logList")
        }
        .onAppear { entries = model.log.entries }.onChange(of: model.logTick) { _, _ in entries = model.log.entries }
    }
}

struct LegacyList: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let list = model.legacyRecords
        List {
            Section { Text("這是舊版（WDA／畫面操作版）留在本機的參加紀錄，只供查看：舊版只記錄「已送出」，不代表中獎。新版的抽選結果以 LINE 回應為準，另外保存。").font(.footnote).foregroundStyle(.secondary) }
            if list.isEmpty { Section { Text("沒有舊版紀錄。").foregroundStyle(.secondary) } }
            ForEach(list, id: \.id) { r in
                VStack(alignment: .leading, spacing: 4) { HStack { Text(r.product).font(.body.weight(.semibold)); Spacer(); StatusBadge(text: r.title, color: .secondary) }
                    Text("\(r.store) · \(dateText(r.updatedAt))").font(.caption).foregroundStyle(.secondary) }
            }
        }.listStyle(.insetGrouped).scrollContentBackground(.hidden)
    }
}
