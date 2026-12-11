import Foundation

public struct IDTokenClaims: Equatable, Sendable {
    public var exp: Date
    public var iat: Date?
    public var sub: String
    public var name: String?
    public var picture: String?
    /// 這顆 token 的總壽命（exp − iat）；沒有 iat 時用名義值 3600 秒。
    public var lifetime: TimeInterval { iat.map { exp.timeIntervalSince($0) } ?? LineConstants.nominalTokenLifetime }
}

public enum IDTokenError: Error, Equatable, LocalizedError {
    case malformed, missingExp, missingSub
    public var errorDescription: String? {
        switch self {
        case .malformed: return "id_token 格式不正確"
        case .missingExp: return "id_token 缺少到期時間（exp）"
        case .missingSub: return "id_token 缺少帳號識別（sub）"
        }
    }
}

public enum IDToken {
    /// 只解 payload（不驗簽章：簽章由 LINE 伺服器驗證；我們只需要 exp／sub／name／picture）。
    public static func parse(_ jwt: String) throws -> IDTokenClaims {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = Base64URL.decode(String(parts[1])),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw IDTokenError.malformed }
        func number(_ k: String) -> Double? { (obj[k] as? NSNumber)?.doubleValue }
        guard let exp = number("exp") else { throw IDTokenError.missingExp }
        guard let sub = obj["sub"] as? String, !sub.isEmpty else { throw IDTokenError.missingSub }
        return IDTokenClaims(exp: Date(timeIntervalSince1970: exp), iat: number("iat").map { Date(timeIntervalSince1970: $0) },
                             sub: sub, name: obj["name"] as? String, picture: obj["picture"] as? String)
    }
}
