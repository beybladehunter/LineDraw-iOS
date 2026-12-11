import XCTest
@testable import LineDrawCore

/// 規格 §3：PKCE、授權網址、導向攔截、token 交換、JWT、活動 key 解析。
final class ProtocolTests: XCTestCase {
    // MARK: PKCE

    func testPKCEChallengeMatchesRFC7636Vector() {
        // RFC 7636 附錄 B 的範例向量
        let s = PKCESession(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "s")
        XCTAssertEqual(s.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testGenerateUsesRequiredEntropySizesAndIsBase64URL() {
        struct Fixed: RandomBytesSource { func bytes(_ n: Int) -> Data { Data((0..<n).map { UInt8($0 & 0xff) }) } }
        let s = PKCESession.generate(random: Fixed())
        XCTAssertEqual(Base64URL.decode(s.verifier)?.count, 48)   // 48 隨機位元組
        XCTAssertEqual(Base64URL.decode(s.state)?.count, 16)      // 16 隨機位元組
        XCTAssertEqual(s.verifier.count, 64); XCTAssertEqual(s.state.count, 22)
        for v in [s.verifier, s.challenge, s.state] { XCTAssertNil(v.rangeOfCharacter(from: CharacterSet(charactersIn: "+/="))) }
        let a = PKCESession.generate(), b = PKCESession.generate()
        XCTAssertNotEqual(a.verifier, b.verifier); XCTAssertNotEqual(a.state, b.state)
    }

    func testAuthorizeURLExactShapeAndNoNonce() {
        let s = PKCESession(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "STATE123")
        let url = LineAuth.authorizeURL(s).absoluteString
        let expected = "https://access.line.me/oauth2/v2.1/authorize?app_id=1654883387-DxN9w07M&client_id=1654883387&scope=openid%20profile&state=STATE123"
            + "&response_type=code&code_challenge_method=S256&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&liff_sdk_version=2.31.1&type=L"
            + "&redirect_uri=https%3A%2F%2Fcoupon.line-apps.com%2Fliff%2F%3Fliff.state%3D%252Fc%252F01M8XYTGFHB9CY3A6K81EQ8YWC"
        XCTAssertEqual(url, expected)
        XCTAssertFalse(url.contains("nonce"))
        // 解碼後 redirect_uri 要等於規格常數
        let items = URLComponents(string: url)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "redirect_uri" }?.value, LineConstants.redirectURI)
        XCTAssertEqual(items.first { $0.name == "scope" }?.value, "openid profile")
    }

    // MARK: 導向攔截

    func testRedirectInterceptionAndStateValidation() {
        XCTAssertTrue(LineAuth.isRedirect(URL(string: "https://coupon.line-apps.com/liff/?code=abc&state=S")!))
        XCTAssertTrue(LineAuth.isRedirect(URL(string: "https://coupon.line-apps.com/liff?code=abc")!))
        XCTAssertFalse(LineAuth.isRedirect(URL(string: "https://access.line.me/oauth2/v2.1/authorize?x=1")!))
        XCTAssertFalse(LineAuth.isRedirect(URL(string: "https://coupon.line-apps.com/api/v2/coupon/x")!))
        XCTAssertFalse(LineAuth.isRedirect(URL(string: "http://coupon.line-apps.com/liff/?code=abc")!))
        XCTAssertFalse(LineAuth.isRedirect(URL(string: "https://evil.example/liff/?code=abc")!))

        func parse(_ q: String) -> LineAuth.RedirectOutcome { LineAuth.parseRedirect(URL(string: "https://coupon.line-apps.com/liff/?" + q)!, expectedState: "S") }
        XCTAssertEqual(parse("code=CODE1&state=S&liff.state=%2Fc%2Fx"), .code("CODE1"))
        XCTAssertEqual(parse("code=CODE1&state=OTHER"), .stateMismatch)
        XCTAssertEqual(parse("code=CODE1"), .stateMismatch)
        XCTAssertEqual(parse("state=S"), .missingCode)
        XCTAssertEqual(parse("error=access_denied&state=S"), .denied("access_denied"))
    }

    // MARK: Token 交換

    func testTokenRequestBodyIsExactIncludingAppIdCase() {
        let body = TokenExchanger.requestBody(code: "CODE", verifier: "VER-ifier_1")
        XCTAssertEqual(body, "grant_type=authorization_code&client_id=1654883387&appId=1654883387-DxN9w07M&code=CODE&code_verifier=VER-ifier_1"
            + "&redirect_uri=https%3A%2F%2Fcoupon.line-apps.com%2Fliff%2F%3Fliff.state%3D%252Fc%252F01M8XYTGFHB9CY3A6K81EQ8YWC&id_token_key_type=JWK")
        XCTAssertTrue(body.contains("&appId=")); XCTAssertFalse(body.contains("app_id"))
    }

    func testExchangeParsesIDTokenAndSendsCorrectRequest() async throws {
        let clock = ManualClock(); let http = FakeHTTP(clock: clock)
        let exp = clock.now().addingTimeInterval(3600)
        let jwt = makeJWT(exp: exp, iat: clock.now(), sub: "ub8b35", name: "王小明", picture: "https://profile.line-scdn.net/x")
        http.scripts["POST"] = [.json(200, #"{"access_token":"AT-NEVER-STORED","expires_in":43200,"id_token":"\#(jwt)","refresh_token":"RT-NEVER-STORED","scope":"openid profile","token_type":"Bearer"}"#)]
        let ex = TokenExchanger(http: http, endpoints: .local(URL(string: "http://fake.local")!))
        let tokens = try await ex.exchange(code: "CODE", verifier: "VERIFIER")
        XCTAssertEqual(tokens.idToken, jwt)      // Bearer 用的是 id_token，不是 access_token
        XCTAssertEqual(tokens.claims.sub, "ub8b35"); XCTAssertEqual(tokens.claims.name, "王小明")
        XCTAssertEqual(tokens.claims.exp, Date(timeIntervalSince1970: exp.timeIntervalSince1970.rounded(.down)))
        XCTAssertEqual(tokens.claims.lifetime, 3600)
        let req = http.requests.first!
        XCTAssertEqual(req.method, "POST"); XCTAssertEqual(req.path, "/oauth2/v2.1/token")
        XCTAssertEqual(req.headers["Content-Type"], "application/x-www-form-urlencoded;charset=UTF-8")
        XCTAssertEqual(req.body, TokenExchanger.requestBody(code: "CODE", verifier: "VERIFIER"))
    }

    func testExchangeFailuresAreReportedAndScrubbed() async throws {
        let clock = ManualClock(); let http = FakeHTTP(clock: clock)
        let ex = TokenExchanger(http: http, endpoints: .local(URL(string: "http://fake.local")!))
        http.scripts["POST"] = [.json(400, #"{"error":"invalid_grant","error_description":"code=SECRETCODE123 used"}"#)]
        do { _ = try await ex.exchange(code: "c", verifier: "v"); XCTFail() }
        catch let TokenExchangeError.http(status, body) { XCTAssertEqual(status, 400); XCTAssertFalse(body.contains("SECRETCODE123")) }
        http.scripts["POST"] = [.json(200, #"{"access_token":"x"}"#)]
        do { _ = try await ex.exchange(code: "c", verifier: "v"); XCTFail() } catch TokenExchangeError.noIDToken {}
        http.scripts["POST"] = [.json(200, #"{"id_token":"not-a-jwt"}"#)]
        do { _ = try await ex.exchange(code: "c", verifier: "v"); XCTFail() } catch TokenExchangeError.invalidToken(.malformed) {}
        http.scripts["POST"] = [.fail(.offline)]
        do { _ = try await ex.exchange(code: "c", verifier: "v"); XCTFail() } catch TokenExchangeError.transport {}
    }

    // MARK: JWT

    func testJWTClaims() throws {
        let iat = Date(timeIntervalSince1970: 1_800_000_000)
        let c = try IDToken.parse(makeJWT(exp: iat.addingTimeInterval(3600), iat: iat, sub: "uABC", name: "名字"))
        XCTAssertEqual(c.exp, iat.addingTimeInterval(3600)); XCTAssertEqual(c.iat, iat)
        XCTAssertEqual(c.sub, "uABC"); XCTAssertEqual(c.name, "名字"); XCTAssertEqual(c.lifetime, 3600)
        XCTAssertNil(try IDToken.parse(makeJWT(exp: iat, iat: nil, name: nil)).name)
        XCTAssertEqual(try IDToken.parse(makeJWT(exp: iat, iat: nil)).lifetime, 3600)   // 沒有 iat 用名義值
    }

    func testJWTRejectsBadInput() {
        XCTAssertThrowsError(try IDToken.parse("abc")) { XCTAssertEqual($0 as? IDTokenError, .malformed) }
        XCTAssertThrowsError(try IDToken.parse("a.b.c")) { XCTAssertEqual($0 as? IDTokenError, .malformed) }
        let noExp = "e30." + Base64URL.encode(Data(#"{"sub":"x"}"#.utf8)) + ".s"
        XCTAssertThrowsError(try IDToken.parse(noExp)) { XCTAssertEqual($0 as? IDTokenError, .missingExp) }
        let noSub = "e30." + Base64URL.encode(Data(#"{"exp":1800000000}"#.utf8)) + ".s"
        XCTAssertThrowsError(try IDToken.parse(noSub)) { XCTAssertEqual($0 as? IDTokenError, .missingSub) }
    }

    // MARK: 活動 key 解析

    func testKeyClassificationOfBareDirectAndShortLinks() {
        XCTAssertEqual(CampaignKey.classify(" 01M8Y3957QHWZRYSZVX8N22TY4 \n"), .key("01M8Y3957QHWZRYSZVX8N22TY4"))
        XCTAssertEqual(CampaignKey.classify("https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4"), .direct("01M8Y3957QHWZRYSZVX8N22TY4"))
        XCTAssertEqual(CampaignKey.classify("liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4"), .direct("01M8Y3957QHWZRYSZVX8N22TY4"))
        XCTAssertEqual(CampaignKey.classify("https://liff.line.me/1654883387-DxN9w07M/?liff.state=%2Fc%2F01M8Y3957QHWZRYSZVX8N22TY4"), .direct("01M8Y3957QHWZRYSZVX8N22TY4"))
        XCTAssertEqual(CampaignKey.classify("https://lin.ee/SqIrVmW"), .shortLink(URL(string: "https://lin.ee/SqIrVmW")!))
        for bad in ["", "abc", "https://evil.example/c/01M8Y3957QHWZRYSZVX8N22TY4", "https://lin.ee", "https://user:pw@lin.ee/x", "http://lin.ee/x",
                    "https://lin.ee.evil.test/abc", "短", String(repeating: "A", count: 41)] {
            XCTAssertNil(CampaignKey.classify(bad), bad)
        }
        XCTAssertTrue(CampaignKey.isKey(String(repeating: "a", count: 20))); XCTAssertTrue(CampaignKey.isKey(String(repeating: "9", count: 40)))
        XCTAssertFalse(CampaignKey.isKey(String(repeating: "a", count: 19)))
    }

    func testResolverFollowsRedirectsAndStopsAtKey() async throws {
        let clock = ManualClock(); let http = ChainHTTP()
        http.routes["https://lin.ee/abc"] = .redirect("https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3957QHWZRYSZVX8N22TY4")
        let r = CampaignKeyResolver(http: http, clock: clock)
        let key = try await r.resolve("https://lin.ee/abc")
        XCTAssertEqual(key, "01M8Y3957QHWZRYSZVX8N22TY4")
        XCTAssertEqual(http.hits, ["https://lin.ee/abc"])           // 第一跳就取得 key，不多打請求
        XCTAssertEqual(http.userAgents.first, "Mozilla/5.0")

        // 多跳、最終網址帶 urlencode 的 liff.state
        http.hits = []
        http.routes["https://lin.ee/two"] = .redirect("https://a.example.line.me/h1")
        http.routes["https://a.example.line.me/h1"] = .redirect("/h2")
        http.routes["https://a.example.line.me/h2"] = .redirect("https://access.line.me/login?next=https%3A%2F%2Fliff.line.me%2Fx%3Fliff.state%3D%252Fc%252F01M8Y3A5Q9MFDQW13PS1RFSJGH")
        let k2 = try await r.resolve("https://lin.ee/two")
        XCTAssertEqual(k2, "01M8Y3A5Q9MFDQW13PS1RFSJGH"); XCTAssertEqual(http.hits.count, 3)

        // 直鏈與裸 key 不連外
        http.hits = []
        let k3 = try await r.resolve("https://liff.line.me/1654883387-DxN9w07M/c/01M8Y3AJRQMM5K6S0DET2APCDF")
        XCTAssertEqual(k3, "01M8Y3AJRQMM5K6S0DET2APCDF")
        let k4 = try await r.resolve("01M8Y39SHA9W01CXAV1GNP7F07")
        XCTAssertEqual(k4, "01M8Y39SHA9W01CXAV1GNP7F07")
        XCTAssertTrue(http.hits.isEmpty)
    }

    func testResolverLimitsAndFailures() async throws {
        let clock = ManualClock(); let http = ChainHTTP()
        let r = CampaignKeyResolver(http: http, clock: clock)
        // 轉址迴圈：最多 8 次
        for i in 0..<20 { http.routes["https://lin.ee/l\(i)"] = .redirect("https://lin.ee/l\(i + 1)") }
        do { _ = try await r.resolve("https://lin.ee/l0"); XCTFail() } catch CampaignKeyError.tooManyRedirects {}
        XCTAssertEqual(http.hits.count, 8)
        // 沒有 key 的終點
        http.routes["https://lin.ee/none"] = .status(200)
        do { _ = try await r.resolve("https://lin.ee/none"); XCTFail() } catch CampaignKeyError.unresolved {}
        // 非 https 轉址不跟
        http.routes["https://lin.ee/plain"] = .redirect("http://evil.example/c/01M8Y3957QHWZRYSZVX8N22TY4")
        do { _ = try await r.resolve("https://lin.ee/plain"); XCTFail() } catch CampaignKeyError.unresolved {}
        // 連線失敗
        http.routes["https://lin.ee/down"] = .fail
        do { _ = try await r.resolve("https://lin.ee/down"); XCTFail() } catch CampaignKeyError.transport {}
        // 無法辨識的輸入
        do { _ = try await r.resolve("hello"); XCTFail() } catch CampaignKeyError.invalidInput {}
    }

    /// 規格 §11：4 筆真實 lin.ee 會對 lin.ee 做真實轉址查詢（只送 GET，不碰抽選）。離線時設 LINEDRAW_OFFLINE=1 略過。
    func testRealShortLinksResolveToTheFourExpectedKeys() async throws {
        if ProcessInfo.processInfo.environment["LINEDRAW_OFFLINE"] == "1" { throw XCTSkip("LINEDRAW_OFFLINE=1") }
        let cases = [("https://lin.ee/SqIrVmW", "01M8Y3957QHWZRYSZVX8N22TY4"), ("https://lin.ee/p6ZCIu7", "01M8Y39SHA9W01CXAV1GNP7F07"),
                     ("https://lin.ee/Pb7KZZi", "01M8Y3A5Q9MFDQW13PS1RFSJGH"), ("https://lin.ee/V7HPOZG", "01M8Y3AJRQMM5K6S0DET2APCDF")]
        let resolver = CampaignKeyResolver(http: URLSessionHTTPClient())
        for (link, expected) in cases {
            let key = try await resolver.resolve(link)
            XCTAssertEqual(key, expected, link)
        }
    }
}

/// 以 URL 為鍵的轉址表（測 CampaignKeyResolver）。
final class ChainHTTP: HTTPClient, @unchecked Sendable {
    enum Route { case redirect(String), status(Int), fail, body(String) }
    var routes: [String: Route] = [:]
    var hits: [String] = []
    var userAgents: [String] = []
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        hits.append(request.url.absoluteString); userAgents.append(request.headers["User-Agent"] ?? "")
        switch routes[request.url.absoluteString] ?? .status(404) {
        case .redirect(let to): return HTTPResponse(status: 302, headers: ["Location": to])
        case .status(let s): return HTTPResponse(status: s)
        case .fail: throw TransportFailure.offline
        case .body(let b): return HTTPResponse(status: 200, body: Data(b.utf8))
        }
    }
}
