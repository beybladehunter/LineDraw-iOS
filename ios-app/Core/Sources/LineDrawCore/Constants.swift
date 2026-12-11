import Foundation

/// 協定常數（來源：統一規格 §3，不可擅自增減）。
public enum LineConstants {
    public static let clientID = "1654883387"
    public static let appID = "1654883387-DxN9w07M"
    /// 只是用來攔截授權碼的固定值，與要抽的活動無關。
    public static let redirectURI = "https://coupon.line-apps.com/liff/?liff.state=%2Fc%2F01M8XYTGFHB9CY3A6K81EQ8YWC"
    public static let scope = "openid profile"
    public static let liffSDKVersion = "2.31.1"
    /// WebView 導向這個前綴＝授權流程結束，要攔截而不是載入。
    public static let redirectHost = "coupon.line-apps.com"
    public static let redirectPath = "/liff/"
    /// id_token 實際只活 3600 秒（以 exp 為準）。
    public static let nominalTokenLifetime: TimeInterval = 3600
}

/// 對外端點；測試時把它們指向本機假伺服器。
public struct LineEndpoints: Sendable, Equatable {
    public var authorizeURL: URL
    public var tokenURL: URL
    public var couponBase: URL
    public init(authorizeURL: URL, tokenURL: URL, couponBase: URL) {
        self.authorizeURL = authorizeURL; self.tokenURL = tokenURL; self.couponBase = couponBase
    }
    public static let production = LineEndpoints(
        authorizeURL: URL(string: "https://access.line.me/oauth2/v2.1/authorize")!,
        tokenURL: URL(string: "https://api.line.me/oauth2/v2.1/token")!,
        couponBase: URL(string: "https://coupon.line-apps.com")!)
    /// 全部指向同一個本機假伺服器（只供測試與除錯版使用）。
    public static func local(_ base: URL) -> LineEndpoints {
        LineEndpoints(authorizeURL: base.appendingPathComponent("oauth2/v2.1/authorize"),
                      tokenURL: base.appendingPathComponent("oauth2/v2.1/token"),
                      couponBase: base)
    }
}
