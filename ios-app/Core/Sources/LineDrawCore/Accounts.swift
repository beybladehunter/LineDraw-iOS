import Foundation

public struct Account: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    /// LINE 帳號識別（coupon 通道的 sub；通道隔離）。重新登入必須相同。
    public var sub: String
    public var displayName: String
    public var pictureURL: String?
    /// id_token 到期時間（伺服器時間軸）。token 本身只在 Keychain，不在這裡。
    public var expiresAt: Date?
    public var issuedAt: Date?
    public var createdAt: Date
    public var lastLoginAt: Date?
    /// API 回 401 或使用者尚未重新登入 → needs_login。
    public var tokenRejected = false
    /// 每帳號獨立的 WebView 資料區（`WKWebsiteDataStore(forIdentifier:)`）；與帳號 id 相同。
    public var webDataStoreID: UUID { id }

    public init(id: UUID = UUID(), sub: String, displayName: String, pictureURL: String? = nil, expiresAt: Date? = nil,
                issuedAt: Date? = nil, createdAt: Date, lastLoginAt: Date? = nil, tokenRejected: Bool = false) {
        self.id = id; self.sub = sub; self.displayName = displayName; self.pictureURL = pictureURL; self.expiresAt = expiresAt
        self.issuedAt = issuedAt; self.createdAt = createdAt; self.lastLoginAt = lastLoginAt; self.tokenRejected = tokenRejected
    }
}

public enum AuthStatus: String, Codable, Sendable { case needsLogin = "needs_login", active, expiring }

public struct Credential: Sendable, Equatable {
    public let token: String
    public let expiresAt: Date
}

/// 加密儲存：iOS 用 Keychain（ThisDeviceOnly）；測試用記憶體實作。
public protocol SecretStore: Sendable {
    func read(_ key: String) -> String?
    func write(_ value: String, for key: String) throws
    func delete(_ key: String)
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    public init() {}
    public func read(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public func write(_ value: String, for key: String) throws { lock.lock(); values[key] = value; lock.unlock() }
    public func delete(_ key: String) { lock.lock(); values[key] = nil; lock.unlock() }
    public var keys: [String] { lock.lock(); defer { lock.unlock() }; return Array(values.keys) }
}

/// 引擎向帳號層索取憑證／回報授權失效。
public protocol AuthProviding: Sendable {
    func credential(for accountID: UUID) -> Credential?
    func markNeedsLogin(_ accountID: UUID)
}

public enum LoginError: Error, Equatable, LocalizedError {
    case limitReached(Int)
    case differentAccount
    case accountMissing
    case secretStorage(String)
    public var errorDescription: String? {
        switch self {
        case .limitReached(let n): return "已達帳號上限（\(n) 個 LINE 帳號）。"
        case .differentAccount: return "登入的是另一個 LINE 帳號。請用這個帳號原本的 LINE 帳號登入，或新增為另一個帳號。"
        case .accountMissing: return "找不到要重新登入的帳號。"
        case .secretStorage(let m): return "無法安全保存登入憑證：\(m)"
        }
    }
}

public struct LoginResult: Equatable, Sendable {
    public enum Kind: String, Sendable { case added, relogin, refreshedExisting }
    public var account: Account
    public var kind: Kind
}

public final class AccountManager: AuthProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Account]
    private let secrets: SecretStore
    private let sync: SyncedClock
    private let settings: @Sendable () -> LDSettings
    private let persist: @Sendable ([Account]) -> Void
    /// 帳號上限只在「新增帳號」處強制；nil＝不限（iOS、Windows、Android VIP）。
    public let maxAccounts: Int?
    private var observers: [UUID: @Sendable () -> Void] = [:]
    static func secretKey(_ id: UUID) -> String { "idtoken.\(id.uuidString)" }

    public init(secrets: SecretStore, sync: SyncedClock, settings: @escaping @Sendable () -> LDSettings = { LDSettings() },
                maxAccounts: Int? = nil, initial: [Account] = [], persist: @escaping @Sendable ([Account]) -> Void = { _ in }) {
        self.secrets = secrets; self.sync = sync; self.settings = settings; self.maxAccounts = maxAccounts
        self.list = initial; self.persist = persist
    }

    public var accounts: [Account] { lock.lock(); defer { lock.unlock() }; return list }
    public func account(_ id: UUID) -> Account? { accounts.first { $0.id == id } }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID(); lock.lock(); observers[id] = handler; lock.unlock(); return id
    }
    private func changed() {
        lock.lock(); let snapshot = list; let handlers = Array(observers.values); lock.unlock()
        persist(snapshot); handlers.forEach { $0() }
    }

    // MARK: 授權狀態

    /// 剩餘秒數（校正後時間）；沒有有效 token 為 nil。
    public func remaining(of account: Account, now: Date? = nil) -> TimeInterval? {
        guard !account.tokenRejected, let exp = account.expiresAt, secrets.read(Self.secretKey(account.id)) != nil else { return nil }
        return exp.timeIntervalSince(now ?? sync.now())
    }
    public func status(of account: Account, now: Date? = nil) -> AuthStatus {
        guard let r = remaining(of: account, now: now), r > 0 else { return .needsLogin }
        return r <= settings().expiryWarn ? .expiring : .active
    }
    public func status(of id: UUID) -> AuthStatus { account(id).map { status(of: $0) } ?? .needsLogin }

    public func credential(for accountID: UUID) -> Credential? {
        guard let a = account(accountID), !a.tokenRejected, let exp = a.expiresAt,
              let token = secrets.read(Self.secretKey(accountID)) else { return nil }
        return Credential(token: token, expiresAt: exp)
    }

    /// 401 或確認到期：丟掉 token、標記 needs_login（保留帳號與 WebView 資料區，方便一鍵重新登入）。
    public func markNeedsLogin(_ accountID: UUID) {
        lock.lock()
        guard let i = list.firstIndex(where: { $0.id == accountID }) else { lock.unlock(); return }
        list[i].tokenRejected = true
        lock.unlock()
        secrets.delete(Self.secretKey(accountID))
        changed()
    }

    // MARK: 登入結果

    /// 登入成功：保存 token 與到期時間。`reloginOf`＝要重新登入的帳號（sub 必須相同）。
    @discardableResult
    public func applyLogin(_ tokens: LoginTokens, reloginOf: UUID?, newAccountID: UUID? = nil, now: Date? = nil) throws -> LoginResult {
        let claims = tokens.claims
        let stamp = now ?? sync.clock.now()
        lock.lock()
        var target: Account?
        var kind: LoginResult.Kind = .added
        if let reloginOf {
            guard let a = list.first(where: { $0.id == reloginOf }) else { lock.unlock(); throw LoginError.accountMissing }
            guard a.sub == claims.sub else { lock.unlock(); throw LoginError.differentAccount }
            target = a; kind = .relogin
        } else if let same = list.first(where: { $0.sub == claims.sub }) {
            target = same; kind = .refreshedExisting   // 同一個 LINE 帳號不重複新增
        } else if let max = maxAccounts, list.count >= max {
            lock.unlock(); throw LoginError.limitReached(max)
        }
        var account = target ?? Account(id: newAccountID ?? UUID(), sub: claims.sub, displayName: claims.name ?? "LINE 使用者", createdAt: stamp)
        account.displayName = claims.name ?? account.displayName
        account.pictureURL = claims.picture ?? account.pictureURL
        account.expiresAt = claims.exp
        account.issuedAt = claims.iat
        account.lastLoginAt = stamp
        account.tokenRejected = false
        lock.unlock()
        do { try secrets.write(tokens.idToken, for: Self.secretKey(account.id)) }
        catch { throw LoginError.secretStorage("\(error)") }
        lock.lock()
        if let i = list.firstIndex(where: { $0.id == account.id }) { list[i] = account } else { list.append(account) }
        lock.unlock()
        changed()
        return LoginResult(account: account, kind: kind)
    }

    public func remove(_ id: UUID) {
        lock.lock(); list.removeAll { $0.id == id }; lock.unlock()
        secrets.delete(Self.secretKey(id))
        changed()
    }
}

public enum Countdown {
    /// 「授權剩餘 mm:ss」；超過 99 分鐘仍以分鐘計（例如 60:00）。負數顯示 00:00。
    public static func mmss(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
