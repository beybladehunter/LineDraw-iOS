import SwiftUI
import LineDrawCore

// MARK: 視覺語言（沿用既有：藍色主色、淡漸層背景、圓角面板；iOS 26 以上用 Liquid Glass，之前的系統用材質）

struct Panel: ViewModifier {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    func body(content: Content) -> some View {
        if model.data.settings.reduceTransparency || reduceTransparency {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        } else if #available(iOS 26, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: 20))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}
extension View { func panel() -> some View { modifier(Panel()) } }

struct AppBackdrop: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        LinearGradient(colors: scheme == .dark ? [Color(red: 0.04, green: 0.07, blue: 0.13), Color(red: 0.10, green: 0.09, blue: 0.17)]
                       : [Color(red: 0.92, green: 0.96, blue: 1), Color(red: 0.97, green: 0.95, blue: 1), Color(uiColor: .systemGroupedBackground)],
                       startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
    }
}

struct StatusBadge: View {
    let text: String; var color: Color = .blue
    var body: some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(color).padding(.horizontal, 9).padding(.vertical, 5)
            .background(color.opacity(0.12), in: Capsule()).fixedSize(horizontal: false, vertical: true)
    }
}

func dateText(_ date: Date?, seconds: Bool = false) -> String {
    guard let date else { return "時間未確認" }
    let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.timeZone = TimeZone(identifier: "Asia/Taipei")
    f.dateFormat = seconds ? "MM/dd HH:mm:ss" : "MM/dd HH:mm"
    return f.string(from: date)
}

extension AuthStatus {
    var title: String { switch self { case .active: "授權正常"; case .expiring: "即將到期"; case .needsLogin: "需要登入" } }
    var color: Color { switch self { case .active: .green; case .expiring: .orange; case .needsLogin: .red } }
}
extension JobState {
    var color: Color {
        switch self {
        case .waiting, .preflight: .blue; case .drawing: .indigo; case .retryWait: .orange; case .pausedLogin, .waitingLogin: .red
        case .done: .green; case .gaveUp, .skippedNeedsLogin: .red; case .cancelled: .secondary
        }
    }
}
func resultColor(_ status: String) -> Color { switch status { case "WON": .green; case "LOST": .secondary; case "REVIEW": .orange; case "ERROR": .red; default: .blue } }

/// 授權剩餘 mm:ss（三色）。
struct CountdownText: View {
    let remaining: TimeInterval?; let status: AuthStatus
    var body: some View {
        Text(remaining.map { Countdown.mmss($0) } ?? "--:--").font(.system(.title3, design: .monospaced).weight(.semibold)).foregroundStyle(status.color).monospacedDigit()
    }
}

struct AdaptiveStack<Content: View>: View {
    @Environment(\.dynamicTypeSize) var size
    @ViewBuilder var content: () -> Content
    var body: some View {
        let layout: AnyLayout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout())
        layout { content() }
    }
}

/// 整數設定列：可直接輸入，也可用 ± 調整；越界值夾回範圍。
struct NumberRow: View {
    let title: String; let unit: String; let range: ClosedRange<Int>; let id: String
    @Binding var value: Int
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            TextField("", text: $text).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 64).textFieldStyle(.roundedBorder)
                .focused($focused).accessibilityIdentifier("field:\(id)")
                .onChange(of: focused) { _, f in if !f { commit() } }
                .onSubmit(commit)
            Text(unit).foregroundStyle(.secondary).font(.subheadline)
            Stepper("", value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound); text = "\(value)" }), in: range).labelsHidden()
        }
        .onAppear { text = "\(value)" }
        .onChange(of: value) { _, v in if !focused { text = "\(v)" } }
    }
    private func commit() {
        let v = Int(text.trimmingCharacters(in: .whitespaces)) ?? value
        value = min(max(v, range.lowerBound), range.upperBound); text = "\(value)"
    }
}

struct ConsentView: View {
    @EnvironmentObject var model: AppModel
    @State private var declined = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Image(systemName: "ticket.fill").font(.system(size: 46)).foregroundStyle(.blue).padding(22).panel().frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 8) { Text("LineDraw").font(.largeTitle.bold()); Text("登入一次，直接對 LINE 抽選平台抽選").foregroundStyle(.secondary) }
                    ForEach(Array(UsageDeclaration.paragraphs.enumerated()), id: \.offset) { i, text in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: ["curlybraces", "person.badge.key", "lock.shield", "bell.badge"][i % 4]).foregroundStyle(.blue).frame(width: 24)
                            Text(text).font(.body).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("首次使用及說明更新時，需要重新同意。\nPolyForm Noncommercial 1.0.0 · 限非商業使用").font(.footnote).foregroundStyle(.secondary)
                    if declined { Text("你尚未同意，功能保持關閉。可直接關閉 App，或重新閱讀後同意。").foregroundStyle(.secondary).accessibilityIdentifier("consentDeclined") }
                    Button("同意並開始使用") { model.accept() }.buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity).accessibilityIdentifier("acceptConsent").disabled(model.fatalStorage)
                    Button("不同意") { model.decline(); declined = true }.frame(maxWidth: .infinity).accessibilityIdentifier("declineConsent")
                }.padding(24)
            }.background { AppBackdrop() }.navigationTitle("歡迎使用").navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 畫面頂端的通知橫幅（B3／B4：請重新登入、授權即將到期／已過期、抽選結果…）。
struct BannerStack: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if !model.banners.isEmpty {
            VStack(spacing: 8) {
                ForEach(model.banners.prefix(3)) { n in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(n.kind)).foregroundStyle(color(n.kind))
                        Text(n.message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if [.reloginNeeded, .tokenExpired, .tokenExpiring].contains(n.kind) { Button("帳號") { model.tab = 2; model.dismiss(n) }.font(.subheadline.weight(.semibold)) }
                        Button { model.dismiss(n) } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("關閉")
                    }.padding(12).panel().accessibilityIdentifier("banner:\(n.kind.rawValue)")
                }
            }.padding(.horizontal, 16).padding(.top, 6).transition(.move(edge: .top).combined(with: .opacity))
        }
    }
    private func icon(_ k: NoticeKind) -> String { switch k { case .result: "checkmark.seal.fill"; case .clockSkew: "clock.badge.exclamationmark"; default: "exclamationmark.triangle.fill" } }
    private func color(_ k: NoticeKind) -> Color { switch k { case .result: .green; case .tokenExpiring: .orange; default: .red } }
}
