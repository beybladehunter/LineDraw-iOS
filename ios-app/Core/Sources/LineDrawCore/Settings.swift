import Foundation

/// 抽選設定（規格 §5）。所有欄位都必須在設定畫面看得到、可修改。
public struct LDSettings: Codable, Equatable, Sendable {
    public var retryEnabled = true
    public var retryIntervalSec = 3
    public var retryMaxAttempts = 30
    public var expiryWarnMin = 10
    public var reloginLeadMin = 15
    public var notificationsEnabled = true

    public static let retryIntervalRange = 1...120
    public static let retryMaxAttemptsRange = 1...999
    public static let expiryWarnRange = 1...50
    public static let reloginLeadRange = 1...55

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let d = LDSettings()
        retryEnabled = try c.decodeIfPresent(Bool.self, forKey: .retryEnabled) ?? d.retryEnabled
        retryIntervalSec = try c.decodeIfPresent(Int.self, forKey: .retryIntervalSec) ?? d.retryIntervalSec
        retryMaxAttempts = try c.decodeIfPresent(Int.self, forKey: .retryMaxAttempts) ?? d.retryMaxAttempts
        expiryWarnMin = try c.decodeIfPresent(Int.self, forKey: .expiryWarnMin) ?? d.expiryWarnMin
        reloginLeadMin = try c.decodeIfPresent(Int.self, forKey: .reloginLeadMin) ?? d.reloginLeadMin
        notificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? d.notificationsEnabled
        self = clamped()
    }
    private enum Keys: String, CodingKey { case retryEnabled, retryIntervalSec, retryMaxAttempts, expiryWarnMin, reloginLeadMin, notificationsEnabled }

    /// 把越界值夾回合法範圍。
    public func clamped() -> LDSettings {
        var s = self
        s.retryIntervalSec = min(max(s.retryIntervalSec, Self.retryIntervalRange.lowerBound), Self.retryIntervalRange.upperBound)
        s.retryMaxAttempts = min(max(s.retryMaxAttempts, Self.retryMaxAttemptsRange.lowerBound), Self.retryMaxAttemptsRange.upperBound)
        s.expiryWarnMin = min(max(s.expiryWarnMin, Self.expiryWarnRange.lowerBound), Self.expiryWarnRange.upperBound)
        s.reloginLeadMin = min(max(s.reloginLeadMin, Self.reloginLeadRange.lowerBound), Self.reloginLeadRange.upperBound)
        return s
    }

    /// 畫面文字（規格要求寫明「含第一次」）。
    public var retrySummary: String {
        retryEnabled ? "最多嘗試 \(retryMaxAttempts) 次（含第一次），每次間隔 \(retryIntervalSec) 秒" : "遇到暫時性錯誤不重試"
    }
    public var expiryWarn: TimeInterval { TimeInterval(expiryWarnMin * 60) }
    public var reloginLead: TimeInterval { TimeInterval(reloginLeadMin * 60) }
}
