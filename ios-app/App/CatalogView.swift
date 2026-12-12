import SwiftUI
import LineDrawCore

struct CatalogView: View {
    @EnvironmentObject var model: AppModel
    @State private var showFilters = false
    @State private var showSources = false
    @State private var showArm = false
    @State private var showPaste = false
    @State private var detail: Draw?
    var grouped: [String] { var v: [String] = []; for r in model.visible where !v.contains(r.store) { v.append(r.store) }; return v }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        Button { showSources = true } label: {
                            HStack { Label(model.catalogSource.title, systemImage: "globe"); Spacer(); Image(systemName: "chevron.up.chevron.down").font(.caption) }
                        }.buttonStyle(.bordered).accessibilityIdentifier("chooseCatalog")
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(model.readyCount)").font(.system(size: 46, weight: .bold, design: .rounded)).monospacedDigit().accessibilityIdentifier("readyCount")
                            Text("筆可抽選").font(.title3).foregroundStyle(.secondary); Spacer()
                            Image(systemName: "ticket.fill").font(.system(size: 32)).foregroundStyle(.blue.gradient).rotationEffect(.degrees(-15)).accessibilityHidden(true)
                        }
                        AdaptiveStack {
                            Text(model.catalogInfo.summary).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("syncSummary")
                            Spacer()
                            if model.syncing { ProgressView(); Button("取消") { model.cancelSync() } }
                            else { Button { model.sync() } label: { Label("同步", systemImage: "arrow.triangle.2.circlepath") }.font(.subheadline.weight(.semibold)).accessibilityIdentifier("syncCatalog") }
                        }
                        if let d = model.catalogInfo.lastSync { Text("更新於 \(dateText(d)) · 台北時間").font(.caption2).foregroundStyle(.tertiary) }
                        if model.accountList.isEmpty {
                            Label("還沒有 LINE 帳號：到「帳號」分頁登入後才能抽選。", systemImage: "person.crop.circle.badge.exclamationmark").font(.footnote).foregroundStyle(.orange)
                        }
                    }.padding(.vertical, 8)
                }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 10, trailing: 4))
                if let notice = model.notice {
                    Section { HStack(alignment: .top) { Image(systemName: "info.circle").foregroundStyle(.blue); Text(notice).font(.subheadline).accessibilityIdentifier("catalogNotice"); Spacer()
                        Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain) } }
                }
                Section {
                    AdaptiveStack {
                        Button { showFilters = true } label: { Label(model.filter.cities.isEmpty && model.filter.statuses.isEmpty ? "篩選" : "篩選 · \(model.filter.cities.count + model.filter.statuses.count)", systemImage: "line.3.horizontal.decrease") }
                            .buttonStyle(.bordered).accessibilityIdentifier("openFilters")
                        Spacer(); Text("\(model.visible.count) 筆").font(.subheadline).foregroundStyle(.secondary)
                        Button(model.selectedDraws.count == model.selectable.count && !model.selectable.isEmpty ? "取消全選" : "全選") {
                            if model.selectedDraws.count == model.selectable.count { model.clearSelection() } else { model.selectAll() }
                        }.disabled(model.selectable.isEmpty).accessibilityIdentifier("selectAll")
                    }
                }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                if model.visible.isEmpty {
                    Section { ContentUnavailableView(model.allDraws.isEmpty ? (model.catalogSource == .beybladeHunter ? "目前沒有進行中的抽選" : "還沒有抽選資料") : "沒有符合條件的活動", systemImage: "ticket",
                        description: Text(model.allDraws.isEmpty ? (model.catalogSource == .beybladeHunter ? "陀螺獵人只列出尚未結束的活動；也可以點右上角「＋」貼上連結。" : "點「同步」取得最新活動。") : "調整地區、狀態或搜尋條件。")) }.listRowBackground(Color.clear)
                }
                ForEach(grouped, id: \.self) { store in
                    Section {
                        ForEach(model.visible.filter { $0.store == store }) { DrawRow(draw: $0) { detail = $0 } }
                    } header: { Text(store).textCase(nil).font(.subheadline.weight(.semibold)) }
                }
            }
            .listStyle(.insetGrouped).scrollContentBackground(.hidden).background { AppBackdrop() }
            .safeAreaInset(edge: .top) { BannerStack() }
            .navigationTitle("抽選").searchable(text: $model.filter.query, prompt: "搜尋店家、商品或地區")
            .onChange(of: model.filter) { _, _ in model.clearSelection() }
            .refreshable { model.sync() }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showPaste = true } label: { Image(systemName: "plus") }.accessibilityLabel("貼上連結或編號新增活動").accessibilityIdentifier("addCustom") } }
            .safeAreaInset(edge: .bottom) {
                if !model.selectedDraws.isEmpty {
                    AdaptiveStack {
                        VStack(alignment: .leading, spacing: 3) { Text("已選 \(model.selectedDraws.count) 筆").font(.headline); Text("選擇帳號與時間").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button { showArm = true } label: { Label("抽選…", systemImage: "play.fill") }.buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("startBatch")
                    }.padding(14).panel().padding(.horizontal, 16).padding(.bottom, 8)
                }
            }
            .sheet(isPresented: $showFilters) { FilterSheet() }
            .sheet(isPresented: $showSources) { SourceSheet() }
            .sheet(isPresented: $showArm) { ArmSheet(draws: model.selectedDraws) }
            .sheet(isPresented: $showPaste) { PasteSheet() }
            .sheet(item: $detail) { DrawDetail(draw: $0) }
        }
    }
}

struct DrawRow: View {
    @EnvironmentObject var model: AppModel
    let draw: Draw; let onDetail: (Draw) -> Void
    var selectable: Bool { draw.drawable(at: model.now) }
    var body: some View {
        let records = model.resultRecords(for: draw)
        HStack(spacing: 14) {
            Button { model.toggle(draw) } label: {
                Image(systemName: model.selected.contains(draw.id) && selectable ? "checkmark.circle.fill" : "circle").font(.title2)
                    .foregroundStyle(selectable ? Color.accentColor : Color.secondary.opacity(0.35)).frame(width: 30, height: 48)
            }.buttonStyle(.borderless).disabled(!selectable).accessibilityLabel("選擇 \(draw.product)").accessibilityIdentifier("select:\(draw.id)")
            Button { onDetail(draw) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(draw.product).font(.body.weight(.semibold)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        let e = draw.eligibility(at: model.now)
                        StatusBadge(text: draw.couponKey == nil ? "連結待解析" : e.title, color: draw.couponKey == nil ? .orange : e == .ready ? .blue : e == .expired ? .secondary : .orange)
                        ForEach(records.prefix(3)) { StatusBadge(text: "\($0.accountName.prefix(4)) \($0.statusTitle)", color: resultColor($0.status)) }
                        Text(draw.city).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(draw.eligibility(at: model.now) == .notStarted ? "\(dateText(draw.startsAt)) 開始" : draw.endsAt != nil ? "\(dateText(draw.endsAt)) 截止" : "沒有活動時間").font(.caption).foregroundStyle(.secondary)
                    if draw.area == .custom { Text(draw.url).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).accessibilityIdentifier("detail:\(draw.id)")
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }.padding(.vertical, 8)
        .swipeActions(edge: .trailing) { if draw.area == .custom { Button("移除", role: .destructive) { model.removeCustom(draw) } } }
    }
}

struct SourceSheet: View {
    @EnvironmentObject var model: AppModel; @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(CatalogSource.allCases) { source in
                        Button { dismiss(); model.chooseSource(source) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) { Text(source.title).foregroundStyle(.primary); Text(source.pageURL.host ?? "").font(.caption).foregroundStyle(.secondary) }
                                Spacer(); if source == model.catalogSource { Image(systemName: "checkmark").foregroundStyle(.blue) }
                            }
                        }.accessibilityIdentifier("catalogSource:\(source.rawValue)")
                    }
                } footer: { Text("選擇會保存，並同步所選網站；同步失敗會保留原清單。兩個來源的清單分開保存，抽選結果以「帳號＋活動」記錄，兩個來源看到同一個活動時共用。") }
            }.navigationTitle("抽選來源").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct FilterSheet: View {
    @EnvironmentObject var model: AppModel; @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section { Button { model.filter.statuses = [] } label: { row("全部", model.filter.statuses.isEmpty) }
                    ForEach(DrawStatusFilter.allCases) { s in Button { if model.filter.statuses.contains(s) { model.filter.statuses.remove(s) } else { model.filter.statuses.insert(s) } } label: { row(s.title, model.filter.statuses.contains(s)) } }
                } header: { Text("活動狀態 · 可多選") }
                Section { Button { model.filter.cities = [] } label: { row("所有地區", model.filter.cities.isEmpty) }
                    ForEach(model.cities, id: \.self) { c in Button { if model.filter.cities.contains(c) { model.filter.cities.remove(c) } else { model.filter.cities.insert(c) } } label: { row(c, model.filter.cities.contains(c)) } }
                } header: { Text("地區 · 可多選") } footer: { Text("同一組符合任一條件即可；地區、狀態及搜尋需同時符合。") }
            }.navigationTitle("篩選").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("重設") { model.filter = CatalogFilter() } }; ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
    func row(_ t: String, _ on: Bool) -> some View { HStack { Text(t).foregroundStyle(.primary); Spacer(); if on { Image(systemName: "checkmark").foregroundStyle(.blue) } } }
}

struct DrawDetail: View {
    @EnvironmentObject var model: AppModel; @Environment(\.dismiss) var dismiss
    let draw: Draw
    var body: some View {
        NavigationStack {
            List {
                Section { VStack(alignment: .leading, spacing: 12) { Text(draw.product).font(.title2.bold()); Text(draw.store).foregroundStyle(.secondary)
                    StatusBadge(text: draw.couponKey == nil ? "連結待解析" : draw.eligibility(at: model.now).title) } }
                Section("活動資訊") {
                    LabeledContent("地區", value: draw.city); LabeledContent("開始", value: dateText(draw.startsAt)); LabeledContent("截止", value: dateText(draw.endsAt))
                    if let k = draw.couponKey { LabeledContent("活動編號", value: String(k.prefix(8)) + "…") }
                    Text(draw.timeLabel).font(.footnote).foregroundStyle(.secondary)
                }
                let records = model.resultRecords(for: draw)
                if !records.isEmpty {
                    Section("各帳號結果") { ForEach(records) { r in HStack { Text(r.accountName); Spacer(); StatusBadge(text: r.statusTitle + (r.existing ? "（既有）" : ""), color: resultColor(r.status)) } } }
                }
                if let legacy = model.legacyRecords.first(where: { $0.id == draw.activityKey }) {
                    Section("舊版紀錄") { Text("\(legacy.title) · \(dateText(legacy.updatedAt))").font(.footnote); Text("舊版（WDA 版）只記錄「已送出」，不代表中獎；新版以 LINE 回應為準。").font(.caption).foregroundStyle(.secondary) }
                }
            }.navigationTitle("活動詳情").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

/// 貼上連結／編號（走規格 §3.3 的 key 解析：裸 key、liff 直鏈、lin.ee 短網址）。
struct PasteSheet: View {
    @EnvironmentObject var model: AppModel; @Environment(\.dismiss) var dismiss
    @State private var text = ""; @State private var title = ""; @State private var busy = false; @State private var message: String?
    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("lin.ee／liff.line.me 連結或 20–40 碼編號", text: $text, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("pasteField")
                    TextField("名稱（選填）", text: $title) } footer: { Text("短網址會連線解析轉址（最多 8 次、20 秒）。手動新增的活動沒有活動時間，可用「立即抽」或「指定時間」。") }
                if let message { Section { Text(message).foregroundStyle(.red).font(.subheadline) } }
            }.navigationTitle("新增活動").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if busy { ProgressView() } else { Button("新增") { busy = true; Task { message = await model.addCustom(text, title: title); busy = false; if message == nil { dismiss() } } }.disabled(text.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("pasteAdd") }
                    }
                }
        }.presentationDetents([.medium])
    }
}

/// 選帳號與抽選時間 → 建立任務（立即抽／活動開始時／指定時間）。
struct ArmSheet: View {
    @EnvironmentObject var model: AppModel; @Environment(\.dismiss) var dismiss
    let draws: [Draw]
    @State private var picked = Set<UUID>()
    @State private var mode: JobMode = .atStart
    @State private var fireAt = Date().addingTimeInterval(600)
    @State private var result: String?
    var allHaveStart: Bool { draws.allSatisfy { $0.startsAt != nil } }
    var body: some View {
        NavigationStack {
            Form {
                Section("帳號（可多選；不同帳號並行，同一帳號依序）") {
                    if model.accountList.isEmpty { Text("尚未登入任何 LINE 帳號。請先到「帳號」分頁登入。").foregroundStyle(.secondary) }
                    ForEach(model.accountList) { a in
                        let st = model.status(a)
                        Button { if picked.contains(a.id) { picked.remove(a.id) } else { picked.insert(a.id) } } label: {
                            HStack { Image(systemName: picked.contains(a.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(picked.contains(a.id) ? Color.accentColor : .secondary)
                                Text(a.displayName).foregroundStyle(.primary); Spacer(); StatusBadge(text: st.title, color: st.color) }
                        }.accessibilityIdentifier("pickAccount:\(a.displayName)")
                    }
                }
                Section("時間") {
                    Picker("模式", selection: $mode) { ForEach(JobMode.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented).accessibilityIdentifier("modePicker")
                    switch mode {
                    case .atStart: Text(allHaveStart ? "在各活動的開始時間（台北時間）第一次送出。" : "有些活動沒有開始時間，無法使用此模式。").font(.footnote).foregroundStyle(allHaveStart ? Color.secondary : Color.red)
                    case .atTime: DatePicker("開火時間", selection: $fireAt, in: Date()...).accessibilityIdentifier("fireAtPicker")
                    case .now: Text("立刻送出。活動尚未開始時仍會嘗試（由你明確指定）。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section { Text(model.settings.retrySummary).font(.footnote).foregroundStyle(.secondary)
                    Text("預檢在開火前 90 秒；請把 App 保持在前景、螢幕保持喚醒——iOS 無法在背景準時抽選。").font(.footnote).foregroundStyle(.secondary) }
                if let result { Section { Text(result).font(.subheadline) } }
            }
            .navigationTitle("抽選 \(draws.count) 筆").navigationBarTitleDisplayMode(.inline)
            .onAppear { if picked.isEmpty { picked = Set(model.accountList.map(\.id)) }; if !allHaveStart { mode = .now } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .now ? "立即抽" : "排程") {
                        let s = model.arm(draws: draws, accountIDs: model.accountList.map(\.id).filter(picked.contains), mode: mode, fireAt: mode == .atTime ? fireAt : nil)
                        var lines: [String] = ["已建立 \(s.created) 個任務。"]; lines += s.skipped; lines += s.errors
                        if s.errors.isEmpty && s.created > 0 { model.tab = 1; model.notice = nil; dismiss() } else { result = lines.joined(separator: "\n") }
                    }.disabled(picked.isEmpty || (mode == .atStart && !allHaveStart)).accessibilityIdentifier("confirmArm")
                }
            }
        }.presentationDetents([.large])
    }
}
