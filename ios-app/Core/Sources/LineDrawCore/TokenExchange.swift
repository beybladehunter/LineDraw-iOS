import Foundation

public struct LoginTokens: Sendable {
    /// 抽選 API 的 Bearer（不是 access_token）。只存 Keychain，不進 log。
    public let idToken: String
    public let claims: IDTokenClaims
    public init(idToken: String, claims: IDTokenClaims) { self.idToken = idToken; self.claims = claims }
}

public enum TokenExchangeError: Error, Equatable, LocalizedError {
    case transport(String)
    case http(status: Int, body: String)
    case noIDToken
    case invalidToken(IDTokenError)
    public var errorDescription: String? {
        switch self {
        case .transport(let m): return "換取授權失敗（網路）：\(m)"
        case .http(let s, let b): return "換取授權失敗 HTTP \(s)：\(b)"
        case .noIDToken: return "LINE 回應中沒有 id_token"
        case .invalidToken(let e): return e.errorDescription
        }
    }
}

public struct TokenExchanger: Sendable {
    public let http: HTTPClient
    public let endpoints: LineEndpoints
    public init(http: HTTPClient, endpoints: LineEndpoints = .production) { self.http = http; self.endpoints = endpoints }

    /// body 欄位照規格 §3.2；注意 `appId` 的大小寫不對稱是故意的。
    public static func requestBody(code: String, verifier: String) -> String {
        FormEncoding.query([
            ("grant_type", "authorization_code"), ("client_id", LineConstants.clientID), ("appId", LineConstants.appID),
            ("code", code), ("code_verifier", verifier), ("redirect_uri", LineConstants.redirectURI), ("id_token_key_type", "JWK"),
        ])
    }

    /// 授權碼換 token；授權碼與 verifier 用完即丟（呼叫端不得保存）。
    public func exchange(code: String, verifier: String) async throws -> LoginTokens {
        let req = HTTPRequest(method: "POST", url: endpoints.tokenURL,
                              headers: ["Content-Type": "application/x-www-form-urlencoded;charset=UTF-8", "Accept": "application/json"],
                              body: Data(Self.requestBody(code: code, verifier: verifier).utf8), timeout: 20)
        let res: HTTPResponse
        do { res = try await http.send(req) } catch { throw TokenExchangeError.transport(TransportFailure.from(error).description) }
        guard res.status == 200 else {
            throw TokenExchangeError.http(status: res.status, body: Mask.scrub(String(res.text.prefix(200))))
        }
        guard let idToken = res.json?["id_token"] as? String, !idToken.isEmpty else { throw TokenExchangeError.noIDToken }
        do { return LoginTokens(idToken: idToken, claims: try IDToken.parse(idToken)) }
        catch let e as IDTokenError { throw TokenExchangeError.invalidToken(e) }
    }
}
