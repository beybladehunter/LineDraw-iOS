import Foundation
import CryptoKit

/// 清單區域。舊版的 test／demo 只為了能讀取既有資料而保留；新版只使用 website（來源清單）與 custom（手動貼上）。
public enum DrawArea: String, Codable, CaseIterable, Sendable { case website, test, demo, custom
    public var title: String { switch self { case .website: "來源清單"; case .test: "舊版測試清單"; case .demo: "舊版示範"; case .custom: "手動新增" } }
}
public enum Eligibility: String, Codable, Sendable { case ready, notStarted, expired, unknown, archived
    public var title: String { switch self { case .ready: "可抽選"; case .notStarted: "尚未開始"; case .expired: "已截止"; case .unknown: "時間未確認"; case .archived: "已封存" } }
}
public struct Draw: Codable, Identifiable, Hashable, Sendable {
    public var id: String; public var activityKey: String; public var store: String; public var city: String
    public var product: String; public var url: String; public var canonicalURL: String?; public var timeLabel: String
    public var startsAt: Date?; public var endsAt: Date?; public var ordinal: Int; public var archived: Bool; public var area: DrawArea
    public init(id: String, activityKey: String, store: String, city: String, product: String, url: String, canonicalURL: String? = nil, timeLabel: String = "", startsAt: Date?, endsAt: Date?, ordinal: Int, archived: Bool = false, area: DrawArea = .website) {
        self.id=id; self.activityKey=activityKey; self.store=store; self.city=city; self.product=product; self.url=url; self.canonicalURL=canonicalURL; self.timeLabel=timeLabel; self.startsAt=startsAt; self.endsAt=endsAt; self.ordinal=ordinal; self.archived=archived; self.area=area
    }
    public func eligibility(at now: Date = Date()) -> Eligibility {
        if archived { return .archived }; if let start=startsAt, now < start { return .notStarted }; if let end=endsAt, now >= end { return .expired }
        return startsAt == nil || endsAt == nil ? .unknown : .ready
    }
    public func runnable(at now: Date = Date()) -> Bool { eligibility(at: now) == .ready && canonicalURL != nil }

    /// API 用的活動編號（20–40 位英數）；連結尚未解析時為 nil。
    public var couponKey: String? {
        guard let canonicalURL, let url = URL(string: canonicalURL) else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 3, parts[1] == "c", CampaignKey.isKey(String(parts[2])) else { return nil }
        return String(parts[2])
    }
    /// 可以排進抽選：有 key、沒封存、還沒結束（開始前可定時、時間未知可立即抽）。
    public func drawable(at now: Date = Date()) -> Bool {
        guard !archived, couponKey != nil else { return false }
        let e = eligibility(at: now)
        return e == .ready || e == .notStarted || e == .unknown
    }
}
public enum DrawStatusFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case ready, notStarted, unknown, recorded, expired, archived
    public var id: String { rawValue }
    public var title: String { switch self { case .ready: "可抽選"; case .notStarted: "尚未開始"; case .unknown: "時間未確認"; case .recorded: "已有紀錄"; case .expired: "已截止"; case .archived: "已封存" } }
}
public struct CatalogFilter: Codable, Equatable, Sendable {
    public var cities: Set<String> = []; public var statuses: Set<DrawStatusFilter> = []; public var query = ""
    public init() {}
    public func matches(_ draw: Draw, recorded: Bool, now: Date = Date()) -> Bool {
        guard cities.isEmpty || cities.contains(draw.city) else { return false }
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !"\(draw.store) \(draw.product) \(draw.city)".localizedCaseInsensitiveContains(query) { return false }
        if statuses.isEmpty { return !draw.archived }
        return statuses.contains { status in
            if status == .archived { return draw.archived }; if draw.archived { return false }
            switch status { case .ready: return draw.runnable(at: now) && !recorded; case .notStarted: return draw.eligibility(at: now) == .notStarted; case .unknown: return draw.eligibility(at: now) == .unknown; case .recorded: return recorded; case .expired: return draw.eligibility(at: now) == .expired; case .archived: return false }
        }
    }
}
/// 舊版（WDA 版）的參加紀錄；新版只讀取顯示，不再寫入。
public struct ParticipationRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: String; public var product: String; public var store: String; public var status: String; public var evidence: String; public var updatedAt: Date
    public init(id: String, product: String, store: String, status: String, evidence: String, updatedAt: Date = Date()) { self.id=id;self.product=product;self.store=store;self.status=status;self.evidence=evidence;self.updatedAt=updatedAt }
    public var blocksRepeat: Bool { ["SUBMITTED","COMPLETE","ALREADY","MANUAL","REVIEW","ENDED"].contains(status) || status.hasSuffix("_INTENT") }
    public var title: String { ["SUBMITTED":"已送出","COMPLETE":"已完成","ALREADY":"已抽過／已領取","MANUAL":"已完成（手動）","REVIEW":"待確認","ENDED":"活動已結束","LOAD_TIMEOUT":"載入逾時","SKIPPED":"已略過","FRIEND_ADDED":"已加入好友"][status] ?? (status.hasSuffix("_INTENT") ? "操作中" : status) }
    public var canMarkManually: Bool { ["SUBMITTED","REVIEW","LOAD_TIMEOUT","ENDED","SKIPPED"].contains(status) }
}
public struct AppSettings: Codable, Sendable {
    public var profile = "預設"; public var profiles = ["預設"]; public var autoFriend = true; public var autoContinue = true
    public var appearance = "system"; public var reduceTransparency = false; public var reduceMotion = false
    public init() {}
}
/// 每帳號每活動的抽選結果（規格 §7）。確定結果不被覆寫，只有 ERROR 可被後續嘗試覆寫。
public struct DrawResultRecord: Codable, Identifiable, Equatable, Sendable {
    public var accountID: UUID
    public var accountName: String
    public var couponKey: String
    public var title: String?
    /// WON／LOST／REVIEW／其他大寫狀態；抽選失敗為 ERROR。
    public var status: String
    /// 這個結果是 GET 查到的既有狀態（不是這次 POST 抽出來的）。
    public var existing: Bool
    public var ticketID: String?
    public var httpStatus: Int?
    public var message: String
    public var updatedAt: Date
    public var id: String { DrawResultRecord.key(accountID, couponKey) }
    public static func key(_ account: UUID, _ couponKey: String) -> String { "\(account.uuidString)\n\(couponKey)" }
    public var isDefinitive: Bool { status != "ERROR" }
    public var statusTitle: String {
        switch status {
        case "WON": return "中獎"; case "LOST": return "未中獎"; case "REVIEW": return "審核中"; case "ERROR": return "失敗"
        default: return status
        }
    }
    public init(accountID: UUID, accountName: String, couponKey: String, title: String? = nil, status: String, existing: Bool = false,
                ticketID: String? = nil, httpStatus: Int? = nil, message: String = "", updatedAt: Date) {
        self.accountID = accountID; self.accountName = accountName; self.couponKey = couponKey; self.title = title; self.status = status
        self.existing = existing; self.ticketID = ticketID; self.httpStatus = httpStatus; self.message = message; self.updatedAt = updatedAt
    }
}

public struct Diagnostic: Codable, Identifiable, Sendable { public var id = UUID(); public var at = Date(); public var code: String; public var message: String }
public struct ManualUndo: Codable, Sendable { public var previous: ParticipationRecord? }

/// 本機資料。版本仍為 1：新增欄位都是選用，舊版（WDA 版）檔案可直接讀取，既有清單與紀錄不遺失。
public struct DatabaseSnapshot: Codable, Sendable {
    public var version=1; public var draws: [Draw]=[]; public var records: [String:ParticipationRecord]=[:]; public var manualUndo: [String:ManualUndo]=[:]
    public var settings=AppSettings(); public var consentVersion=0; public var lastSync: Date?; public var syncSummary="尚未同步"; public var diagnostics: [Diagnostic]=[]
    // 選用欄位讓舊版資料可直接升級；舊網站清單與同步資訊屬於 Funbox。
    public var selectedCatalog: CatalogSource?
    public var catalogSync: [String:CatalogSync]?
    // API 版新增。
    public var accounts: [Account]?
    public var drawSettings: LDSettings?
    public var drawResults: [String: DrawResultRecord]?
    /// 內建測試活動已加入過（值＝TestCampaigns.version）；有值就不再自動加入，使用者刪掉後不會加回。
    public var testCampaignsSeeded: Int?
    public var catalog: CatalogSource { selectedCatalog ?? .funbox }
    public var ldSettings: LDSettings { drawSettings ?? LDSettings() }
    public func syncInfo(for source:CatalogSource)->CatalogSync {
        catalogSync?[source.rawValue] ?? CatalogSync(lastSync:source == .funbox ? lastSync:nil,summary:source == .funbox ? syncSummary:"尚未同步")
    }
    public init() {}

    private enum Keys: String, CodingKey {
        case version, draws, records, manualUndo, settings, consentVersion, lastSync, syncSummary, diagnostics
        case selectedCatalog, catalogSync, accounts, drawSettings, drawResults, testCampaignsSeeded
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        draws = try c.decodeIfPresent([Draw].self, forKey: .draws) ?? []
        records = try c.decodeIfPresent([String:ParticipationRecord].self, forKey: .records) ?? [:]
        manualUndo = try c.decodeIfPresent([String:ManualUndo].self, forKey: .manualUndo) ?? [:]
        settings = try c.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
        consentVersion = try c.decodeIfPresent(Int.self, forKey: .consentVersion) ?? 0
        lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
        syncSummary = try c.decodeIfPresent(String.self, forKey: .syncSummary) ?? "尚未同步"
        diagnostics = try c.decodeIfPresent([Diagnostic].self, forKey: .diagnostics) ?? []
        selectedCatalog = try c.decodeIfPresent(CatalogSource.self, forKey: .selectedCatalog)
        catalogSync = try c.decodeIfPresent([String:CatalogSync].self, forKey: .catalogSync)
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts)
        drawSettings = try c.decodeIfPresent(LDSettings.self, forKey: .drawSettings)
        drawResults = try c.decodeIfPresent([String:DrawResultRecord].self, forKey: .drawResults)
        testCampaignsSeeded = try c.decodeIfPresent(Int.self, forKey: .testCampaignsSeeded)
    }
}
public enum LineDrawError: LocalizedError, Equatable { case message(String)
    public var errorDescription: String? { if case .message(let message)=self { return message };return nil }
}
public enum LinkPolicy {
    public static func digest(_ text: String) -> String { SHA256.hash(data:Data(text.utf8)).map { String(format:"%02x",$0) }.joined() }
    public static func allowed(_ raw: String) -> Bool {
        guard let c=URLComponents(string:raw),c.scheme=="https",["lin.ee","liff.line.me","line.me"].contains(c.host ?? ""),c.user==nil,c.password==nil,c.port==nil || c.port==443,!c.path.isEmpty,c.path != "/" else { return false };return true
    }
    public static func canonical(_ raw: String) -> String? {
        guard allowed(raw),let c=URLComponents(string:raw),c.host=="liff.line.me",c.query==nil,c.fragment==nil,
              c.path.range(of:"^/[A-Za-z0-9_-]+/c/[A-Za-z0-9_-]+$",options:.regularExpression) != nil else { return nil }
        return "https://liff.line.me"+c.path
    }
    public static func key(_ raw: String, store: String="", period: String="") -> String {
        if let canonical=canonical(raw),let url=URL(string:canonical) { let parts=url.path.split(separator:"/");return "coupon:\(parts[0]):\(parts[2])" }
        return "url:"+digest(store+"\n"+raw+"\n"+period)
    }
}
public enum UsageDeclaration {
    /// 說明內容與舊版（WDA／畫面操作）完全不同，所以版本號提高，更新後需重新同意。
    public static let version=3
    public static let paragraphs=[
        "LineDraw 是公開原始碼、限非商業使用的 LINE 抽選輔助工具，無需註冊或 VIP 資格。",
        "登入在 App 內的網頁進行，由 LINE 自己的頁面處理帳密、QR 與驗證碼；LineDraw 不會讀取、記錄或自動輸入你的帳號密碼。",
        "登入後取得的授權只保存在這支 iPhone 的鑰匙圈（僅限此裝置），不會上傳。授權約 1 小時後過期，到期必須重新登入。",
        "抽選會直接呼叫 LINE 優惠券平台；結果以 LINE 回應為準。iOS 無法在背景準時執行，定時抽選需讓 App 停留在前景、螢幕保持喚醒。"
    ]
}
