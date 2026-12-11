import Foundation
import CryptoKit

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

public protocol RandomBytesSource: Sendable { func bytes(_ count: Int) -> Data }
public struct SystemRandomBytes: RandomBytesSource {
    public init() {}
    public func bytes(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &g) })
    }
}

/// 一次登入嘗試的 PKCE 材料。`verifier` 用完即丟，不得寫進 log 或檔案。
public struct PKCESession: Sendable {
    public let verifier: String
    public let challenge: String
    public let state: String

    public init(verifier: String, state: String) {
        self.verifier = verifier
        self.state = state
        self.challenge = Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
    /// verifier = base64url(48 隨機位元組)；state = base64url(16 隨機位元組)；沒有 nonce。
    public static func generate(random: RandomBytesSource = SystemRandomBytes()) -> PKCESession {
        PKCESession(verifier: Base64URL.encode(random.bytes(48)), state: Base64URL.encode(random.bytes(16)))
    }
}

/// application/x-www-form-urlencoded 的值編碼（只保留 RFC 3986 unreserved）。
public enum FormEncoding {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    public static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }
    public static func query(_ pairs: [(String, String)]) -> String {
        pairs.map { "\($0.0)=\(encode($0.1))" }.joined(separator: "&")
    }
}

public enum LineAuth {
    /// 授權網址（參數順序與名稱照統一規格 §3.1）。
    public static func authorizeURL(_ session: PKCESession, endpoints: LineEndpoints = .production) -> URL {
        let q = FormEncoding.query([
            ("app_id", LineConstants.appID), ("client_id", LineConstants.clientID), ("scope", LineConstants.scope),
            ("state", session.state), ("response_type", "code"), ("code_challenge_method", "S256"),
            ("code_challenge", session.challenge), ("liff_sdk_version", LineConstants.liffSDKVersion), ("type", "L"),
            ("redirect_uri", LineConstants.redirectURI),
        ])
        return URL(string: endpoints.authorizeURL.absoluteString + "?" + q)!
    }

    public enum RedirectOutcome: Equatable, Sendable {
        case code(String)
        case denied(String)          // LINE 回報 error（例如 access_denied）
        case stateMismatch
        case missingCode
    }

    /// 這個網址是不是「授權結束的導向」（要阻止載入並攔截）。
    public static func isRedirect(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == LineConstants.redirectHost else { return false }
        return url.path == "/liff" || url.path.hasPrefix(LineConstants.redirectPath)
    }

    /// 解析導向網址：驗證 state 一致後取出 `code`（或 `error`）。
    public static func parseRedirect(_ url: URL, expectedState: String) -> RedirectOutcome {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        if let e = value("error"), !e.isEmpty { return .denied(e) }
        guard value("state") == expectedState else { return .stateMismatch }
        guard let code = value("code"), !code.isEmpty else { return .missingCode }
        return .code(code)
    }
}
