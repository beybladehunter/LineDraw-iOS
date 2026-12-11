import SwiftUI
import WebKit
import LineDrawCore

/// LINE 登入：在 WKWebView 載入 LINE 官方授權頁，由使用者自己完成 QR／Email 登入與同意。
/// App 不自動點擊、不注入腳本、不讀取或記錄輸入的帳號密碼；只攔截導向 `coupon.line-apps.com/liff/` 的請求取得授權碼。
/// 每個帳號使用獨立的 `WKWebsiteDataStore(forIdentifier:)`（cookie／storage 隔離）。
struct LoginSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// 重新登入既有帳號；nil＝新增帳號。
    let relogin: Account?
    @State private var pkce = PKCESession.generate()
    @State private var pendingID = UUID()
    @State private var exchanging = false
    @State private var failure: String?
    @State private var succeeded = false
    @State private var loading = true

    var dataStoreID: UUID { relogin?.webDataStoreID ?? pendingID }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(relogin.map { "重新登入：\($0.displayName)" } ?? "新增 LINE 帳號").font(.headline)
                    Text("登入由 LINE 官方網頁處理：可用 QR Code 或 Email／密碼。若頁面要求在手機 LINE 輸入 4 位數「登入者身分認證」碼，請照畫面指示。LineDraw 不會讀取或記錄你輸入的帳號密碼。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if relogin != nil { Text("這個帳號的登入狀態保留在 App 內，通常一鍵「許可」即可完成。必須登入同一個 LINE 帳號。").font(.caption).foregroundStyle(.secondary) }
                }.padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
                if let failure {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(failure).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        Spacer(); Button("重試") { restart() }.buttonStyle(.bordered)
                    }.padding(12).background(Color.orange.opacity(0.12))
                }
                ZStack {
                    LoginWebView(url: LineAuth.authorizeURL(pkce, endpoints: model.endpoints), dataStoreID: dataStoreID, loading: $loading) { url in
                        handleRedirect(url)
                    }.id(pkce.state)
                    if loading && !exchanging { ProgressView().controlSize(.large) }
                    if exchanging { Color.black.opacity(0.25); VStack(spacing: 10) { ProgressView(); Text("正在取得授權…").font(.subheadline) }.padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
                }
            }
            .navigationTitle("登入 LINE").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.accessibilityIdentifier("cancelLogin") } }
            .onDisappear { if !succeeded { model.loginCancelled(pendingID: pendingID, wasNew: relogin == nil) } }
        }
        .interactiveDismissDisabled(exchanging)
        .accessibilityIdentifier("loginSheet")
    }

    private func restart() { failure = nil; pkce = PKCESession.generate(); loading = true }

    private func handleRedirect(_ url: URL) {
        guard !exchanging else { return }
        exchanging = true
        let outcome = LineAuth.parseRedirect(url, expectedState: pkce.state)
        Task {
            let result = await model.completeLogin(outcome, pkce: pkce, relogin: relogin, pendingID: pendingID)
            exchanging = false
            switch result {
            case .success: succeeded = true; dismiss()
            case .failure(let m): failure = m
            }
        }
    }
}

struct LoginWebView: UIViewRepresentable {
    let url: URL
    let dataStoreID: UUID
    @Binding var loading: Bool
    let onRedirect: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: dataStoreID)     // 每帳號獨立資料區（iOS 17+）
        config.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        #if DEBUG
        web.isInspectable = true
        #endif
        web.accessibilityIdentifier = "loginWebView"
        web.load(URLRequest(url: url))
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) { context.coordinator.parent = self }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: LoginWebView
        init(_ p: LoginWebView) { parent = p }
        /// 導向 coupon.line-apps.com/liff/ 的請求：阻止載入，改由 App 讀取 code／state。
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, LineAuth.isRedirect(url) {
                decisionHandler(.cancel)
                DispatchQueue.main.async { self.parent.onRedirect(url) }
                return
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { DispatchQueue.main.async { self.parent.loading = true } }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { DispatchQueue.main.async { self.parent.loading = false } }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { DispatchQueue.main.async { self.parent.loading = false } }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { DispatchQueue.main.async { self.parent.loading = false } }
    }
}
