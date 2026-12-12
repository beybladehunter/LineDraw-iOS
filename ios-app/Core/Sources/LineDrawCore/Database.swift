import Foundation

public struct LocalDatabase {
    public private(set) var snapshot: DatabaseSnapshot
    public let file: URL
    public init(file:URL) throws {
        self.file=file
        if FileManager.default.fileExists(atPath:file.path){snapshot=try WireJSON.decoder().decode(DatabaseSnapshot.self,from:Data(contentsOf:file));guard snapshot.version==1 else{throw LineDrawError.message("資料版本不支援，原檔已保留。")}}
        else{snapshot=DatabaseSnapshot()}
    }
    /// 舊版（WDA 版）紀錄的範圍鍵；新版不再寫入，只讀取顯示。
    public static func scope(profile:String,area:DrawArea)->String { "\(profile.utf8.count):\(profile):\(area.rawValue)" }
    public func records(profile:String,area:DrawArea)->[String:ParticipationRecord] {
        let prefix=Self.scope(profile:profile,area:area)+"\n"
        return Dictionary(uniqueKeysWithValues:snapshot.records.filter{$0.key.hasPrefix(prefix)}.map{(String($0.key.dropFirst(prefix.count)),$0.value)})
    }
    /// 舊版網站清單（Funbox／陀螺獵人）的全部參加紀錄，依更新時間新到舊。
    public func legacyWebsiteRecords()->[ParticipationRecord] {
        snapshot.records.filter{$0.key.contains(":website\n")}.map(\.value).sorted{$0.updatedAt>$1.updatedAt}
    }
    public mutating func update(_ operation:(inout DatabaseSnapshot)throws->Void)throws{
        var candidate=snapshot;try operation(&candidate)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try WireJSON.encoder().encode(candidate).write(to:file,options:.atomic);snapshot=candidate
    }
    public mutating func merge(_ incoming:[Draw],area:DrawArea,source:CatalogSource = .funbox,selectSource:Bool=false,now:Date=Date())throws{
        let belongs:(Draw)->Bool={area == .website ? source.owns($0):$0.area==area}
        guard (!incoming.isEmpty || (area == .website && source == .beybladeHunter)),incoming.count<=5000,incoming.allSatisfy(belongs),Set(incoming.map(\.id)).count==incoming.count else{throw LineDrawError.message("同步清單不完整，保留前次資料。")}
        var incoming=incoming
        for i in incoming.indices where incoming[i].canonicalURL==nil{if let previous=snapshot.draws.first(where:{belongs($0) && $0.id==incoming[i].id && $0.url==incoming[i].url}),let canonical=previous.canonicalURL{incoming[i].canonicalURL=canonical;incoming[i].activityKey=previous.activityKey}}
        let current=snapshot.draws.filter{belongs($0) && !$0.archived};let ids=Set(incoming.map(\.id));let old=Dictionary(grouping:current,by:\.id)
        let added=incoming.filter{old[$0.id]==nil}.count;let removed=current.filter{!ids.contains($0.id)}.count
        // 清單、封存、來源與同步時間一起寫入；失敗時維持原快取與原來源。
        try update{ db in
            var archived=db.draws.filter{belongs($0) && !ids.contains($0.id)};for i in archived.indices{archived[i].archived=true}
            db.draws=db.draws.filter{!belongs($0)}+incoming+archived
            if area == .website {
                let info=CatalogSync(lastSync:now,summary:"\(incoming.count) 筆 · 新增 \(added) · 封存 \(removed)")
                var history=db.catalogSync ?? [:];history[source.rawValue]=info;db.catalogSync=history
                if source == .funbox{db.lastSync=now;db.syncSummary=info.summary}
                if selectSource{db.selectedCatalog=source}
            }
        }
    }
    /// 已解析過的連結（原連結 → 標準連結），同步時不重複連外解析。
    public func knownCanonicalURLs(for source:CatalogSource)->[String:String] {
        var map=[String:String]();for d in snapshot.draws where source.owns(d){if let c=d.canonicalURL{map[d.url]=c}};return map
    }

    // MARK: 手動新增的活動（貼上連結／編號）
    /// 同一個活動編號只會有一筆（id 由編號決定）；重複新增會就地更新並保留原本的排序位置。
    public mutating func addCustom(_ draw:Draw)throws{
        guard draw.area == .custom,draw.couponKey != nil else{throw LineDrawError.message("活動資料不完整。")}
        try update{db in
            var draw=draw
            if let i=db.draws.firstIndex(where:{$0.area == .custom && $0.id==draw.id}){draw.ordinal=db.draws[i].ordinal;db.draws[i]=draw}else{db.draws.append(draw)}
        }
    }
    /// 第一次啟動／從舊版升級時加入內建測試活動一次。旗標已設就什麼都不做（使用者刪掉後不會加回）；
    /// 已存在同編號的活動（手動新增或來源清單）不重複、不覆蓋。回傳這次新增了幾筆。
    @discardableResult
    public mutating func seedTestCampaignsIfNeeded()throws->Int{
        guard snapshot.testCampaignsSeeded == nil else{return 0}
        var added=0
        try update{db in
            let existing=Set(db.draws.filter{!$0.archived}.compactMap(\.couponKey))
            var ordinal=(db.draws.filter{$0.area == .custom}.map(\.ordinal).max() ?? -1)+1
            for e in TestCampaigns.entries where !existing.contains(e.key){db.draws.append(TestCampaigns.draw(e,ordinal:ordinal));ordinal+=1;added+=1}
            db.testCampaignsSeeded=TestCampaigns.version
        }
        return added
    }
    public mutating func removeCustom(id:String)throws{try update{db in db.draws.removeAll{$0.area == .custom && $0.id==id}}}

    // MARK: 抽選結果（每帳號每活動一筆；確定結果不被覆寫，只有 ERROR 可被覆寫）
    public func result(account:UUID,key:String)->DrawResultRecord?{snapshot.drawResults?[DrawResultRecord.key(account,key)]}
    /// 回傳是否寫入。
    @discardableResult
    public mutating func recordResult(_ record:DrawResultRecord)throws->Bool{
        if let old=result(account:record.accountID,key:record.couponKey),old.isDefinitive{return false}
        try update{db in var map=db.drawResults ?? [:];map[record.id]=record;db.drawResults=map}
        return true
    }
    public mutating func removeResults(account:UUID)throws{
        try update{db in db.drawResults=db.drawResults?.filter{$0.value.accountID != account}}
    }

    // MARK: 帳號／設定
    public mutating func saveAccounts(_ accounts:[Account])throws{try update{$0.accounts=accounts}}
    public mutating func saveSettings(_ settings:LDSettings)throws{try update{$0.drawSettings=settings.clamped()}}
}
public enum WireJSON {
    public static func date(_ date:Date)->String {let f=ISO8601DateFormatter();f.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return f.string(from:date)}
    public static func parseDate(_ string:String)->Date? {let f=ISO8601DateFormatter();f.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return f.date(from:string) ?? ISO8601DateFormatter().date(from:string)}
    public static func encoder()->JSONEncoder {let e=JSONEncoder();e.outputFormatting=[.sortedKeys];e.dateEncodingStrategy = .custom{date,encoder in var c=encoder.singleValueContainer();try c.encode(Self.date(date))};return e}
    public static func decoder()->JSONDecoder {let d=JSONDecoder();d.dateDecodingStrategy = .custom{decoder in let c=try decoder.singleValueContainer();let value=try c.decode(String.self);guard let date=Self.parseDate(value) else{throw DecodingError.dataCorruptedError(in:c,debugDescription:"Invalid timestamp")};return date};return d}
}
