#if DEBUG
import Foundation
import Security
import LineDrawCore

/// 除錯／驗證用的啟動參數（只存在於 Debug 組態；Release 沒有）。
///   --ui-testing            使用獨立資料夾與 Keychain service；搭配 --reset-state 清空
///   --accept-consent        直接同意使用說明
///   --fake-line <url>       LINE 端點改指向本機假伺服器（scripts/fake_line_server.py）
///   --seed-accounts <n>     以本機產生的假 token 建立 n 個帳號（只能搭配 --fake-line 使用，真實 LINE 一律 401）
///   --tab <n>               啟動時顯示的分頁
///   --keychain-selftest     Keychain 寫入／讀取／刪除與 ThisDeviceOnly 屬性自我檢查，結果寫到 Documents/keychain-selftest.txt
enum DebugHooks {
    @MainActor static func apply(to model: AppModel, args: [String]) {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        if args.contains("--accept-consent") { model.accept() }
        if let t = value("--tab").flatMap(Int.init) { model.tab = t }
        if let n = value("--seed-accounts").flatMap(Int.init), model.endpoints != .production, model.accountList.isEmpty {
            let now = Date()
            let names = ["小華", "Alice", "陀螺玩家", "Bey 太郎", "阿志"]
            for i in 0..<min(n, names.count) {
                let life: TimeInterval = [3300, 540, 3600, 1800, 7200][i % 5]
                let jwt = SeedToken.make(sub: "seed-\(i)", name: names[i], exp: now.addingTimeInterval(life), iat: now.addingTimeInterval(life - 3600))
                if let claims = try? IDToken.parse(jwt) { _ = try? model.accounts.applyLogin(LoginTokens(idToken: jwt, claims: claims), reloginOf: nil) }
            }
            model.refresh()
        }
        if args.contains("--keychain-selftest") { keychainSelfTest(model) }
    }

    @MainActor private static func keychainSelfTest(_ model: AppModel) {
        let store = KeychainSecretStore(service: "com.beybladehunter.linedraw.ios.selftest")
        var lines: [String] = []
        let key = "selftest.\(UUID().uuidString)"
        do {
            try store.write("secret-value-1", for: key); lines.append("write: ok")
            lines.append("read: \(store.read(key) == "secret-value-1" ? "ok" : "MISMATCH")")
            try store.write("secret-value-2", for: key); lines.append("update: \(store.read(key) == "secret-value-2" ? "ok" : "MISMATCH")")
            let acc = store.accessibility(of: key) ?? "nil"
            lines.append("accessible: \(acc) \(acc == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String) ? "= AfterFirstUnlockThisDeviceOnly（僅此裝置）" : "不符預期")")
            store.delete(key); lines.append("delete: \(store.read(key) == nil ? "ok" : "STILL PRESENT")")
        } catch { lines.append("ERROR \(error)") }
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("keychain-selftest.txt")
        try? lines.joined(separator: "\n").write(to: doc, atomically: true, encoding: .utf8)
    }
}

/// 本機假 JWT（沒有簽章；只給本機假伺服器流程使用）。
enum SeedToken {
    static func make(sub: String, name: String, exp: Date, iat: Date) -> String {
        func b64(_ o: [String: Any]) -> String { Base64URL.encode((try? JSONSerialization.data(withJSONObject: o)) ?? Data()) }
        return b64(["alg": "none", "typ": "JWT"]) + "." + b64(["sub": sub, "name": name, "exp": Int(exp.timeIntervalSince1970), "iat": Int(iat.timeIntervalSince1970)]) + ".seed"
    }
}
#endif
