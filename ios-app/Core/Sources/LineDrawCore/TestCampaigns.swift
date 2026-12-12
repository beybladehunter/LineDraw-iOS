import Foundation

extension Draw {
    /// 手動新增（自訂）活動的標準形式。id 由活動編號決定（`custom:{key}`），所以同一個編號不會有兩筆。
    public static func custom(key: String, title: String, input: String, store: String = "手動新增", timeLabel: String? = nil, ordinal: Int) -> Draw {
        let url = "https://liff.line.me/\(LineConstants.appID)/c/\(key)"
        return Draw(id: "custom:\(key)", activityKey: LinkPolicy.key(url), store: store, city: "自訂", product: title, url: input, canonicalURL: url,
                    timeLabel: timeLabel ?? "手動新增（沒有活動時間，可用「立即抽」或「指定時間」）", startsAt: nil, endsAt: nil, ordinal: ordinal, area: .custom)
    }
}

/// 內建的 10 個測試抽選活動（活動編號直接內建，不靠連網解析；離線也看得到）。
/// 以「手動新增（自訂）活動」形式出現；沒有起訖時間，只能立即抽或指定時間；**不會自動抽**。
/// 只在第一次啟動／從舊版升級時加入一次（資料庫旗標），之後使用者刪掉就不再加回。
public enum TestCampaigns {
    public struct Entry: Equatable, Sendable {
        public let index: Int
        public let shortURL: String
        public let key: String
        public var title: String { String(format: "測試抽選 %02d", index) }
    }

    /// 旗標值；之後若要再加一批測試活動，提高版本號即可（目前只在旗標為空時加入）。
    public static let version = 1
    public static let storeName = "測試活動"

    public static let entries: [Entry] = [
        ("https://lin.ee/xENPcUT", "01M8Y37N52YTJH5DVFW82WYTFD"),
        ("https://lin.ee/SqIrVmW", "01M8Y3957QHWZRYSZVX8N22TY4"),
        ("https://lin.ee/p6ZCIu7", "01M8Y39SHA9W01CXAV1GNP7F07"),
        ("https://lin.ee/Pb7KZZi", "01M8Y3A5Q9MFDQW13PS1RFSJGH"),
        ("https://lin.ee/V7HPOZG", "01M8Y3AJRQMM5K6S0DET2APCDF"),
        ("https://lin.ee/qcqE87f", "01M9N0W235JRJ8EMZ4RHPWJCK3"),
        ("https://lin.ee/wPRx2xg", "01M9N0XJNXWW96WTXWHVNPF9X0"),
        ("https://lin.ee/y3H6hk0", "01M9N0YEW3H4CVRHHHWFC70Q1B"),
        ("https://lin.ee/8xJUt0r", "01M9N0Z09M96JQJESQN5K5QXDF"),
        ("https://lin.ee/96fUUYg", "01M9N10J86W692HJWPR0Q4RX5C"),
    ].enumerated().map { Entry(index: $0.offset + 1, shortURL: $0.element.0, key: $0.element.1) }

    public static func draw(_ e: Entry, ordinal: Int) -> Draw {
        .custom(key: e.key, title: e.title, input: e.shortURL, store: storeName,
                timeLabel: "測試活動 · 原始短網址 \(e.shortURL) · 沒有起訖時間，只能「立即抽」或「指定時間」；不會自動抽。", ordinal: ordinal)
    }
}
