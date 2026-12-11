import Foundation
import SwiftSoup

public enum DrawSchedule {
    public static func parse(_ raw: String) throws -> (Date?,Date?) {
        let normalized=raw.replacingOccurrences(of:"：",with:":").replacingOccurrences(of:"／",with:"/").replacingOccurrences(of:"[（(](?:星期|週|周)?[一二三四五六日天][）)]",with:" ",options:.regularExpression)
        guard let clause=normalized.components(separatedBy:CharacterSet(charactersIn:"｜|；;\n")).first(where:{$0.range(of:"抽[選籤]",options:.regularExpression) != nil}),let startRange=clause.range(of:"抽[選籤]",options:.regularExpression) else { return (nil,nil) }
        let text=String(clause[startRange.lowerBound...]);let pattern="\\d{4}/\\d{1,2}/\\d{1,2}\\s+\\d{1,2}:\\d{2}"
        guard let first=text.range(of:pattern,options:.regularExpression) else { return (nil,nil) }
        let start=date(String(text[first]));let tail=String(text[first.upperBound...])
        let endMatch=tail.range(of:"^\\s*[~～至到－—–-]\\s*("+pattern+")",options:.regularExpression)
        let end=endMatch.flatMap { range -> Date? in let content=String(tail[range]);guard let r=content.range(of:pattern,options:.regularExpression) else { return nil };return date(String(content[r])) }
        if let start,let end,end<=start { throw LineDrawError.message("抽選起訖時間衝突，保留前次清單。") };return (start,end)
    }
    private static func date(_ raw: String) -> Date? {
        let values=raw.split(whereSeparator:{!$0.isNumber}).compactMap{Int($0)};guard values.count==5 else{return nil}
        var calendar=Calendar(identifier:.gregorian);calendar.timeZone=TimeZone(identifier:"Asia/Taipei")!
        let components=DateComponents(year:values[0],month:values[1],day:values[2],hour:values[3],minute:values[4])
        guard let date=calendar.date(from:components) else{return nil};let actual=calendar.dateComponents([.year,.month,.day,.hour,.minute],from:date)
        return actual==components ? date:nil
    }
}
public enum CatalogParser {
    public static let sourceURL=URL(string:"https://uxux11.github.io/funbox-line/")!
    public static func parse(_ html: String) throws -> [Draw] {
        guard html.utf8.count<=2_000_000 else{throw LineDrawError.message("來源頁面過大，保留前次清單。")}
        let doc=try SwiftSoup.parse(html);let stores=try doc.select("#page-draws .draw-store")
        guard !stores.isEmpty() else{throw LineDrawError.message("找不到抽選區，保留前次清單。")}
        var result:[Draw]=[];var seen=Set<String>()
        for store in stores.array() {
            let name=try store.select(".draw-store-name").first()?.text().trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            let city=try store.attr("data-draw-city");let label=try store.select(".draw-start").first()?.text() ?? ""
            let (start,end)=try DrawSchedule.parse(label);let rows=try store.select(".draw-item")
            guard !name.isEmpty,name.count<200,!rows.isEmpty() else{throw LineDrawError.message("店家抽選資料不完整，保留前次清單。")}
            for row in rows.array() {
                // 原站也列出「待補網址」（data-draw-pending）的預告列：還沒有抽選連結，不能抽，直接略過而不是整頁解析失敗
                // （2026/12 實測：真實頁面出現這種列，舊解析器會因此整次同步中止）。
                if row.hasAttr("data-draw-pending") || row.hasClass("draw-item-pending") { continue }
                // 原站也列出純販售商品；保留抽選操作標記的列仍須通過完整驗證。
                let role=try row.attr("role");let children=try row.select("a[href], button")
                let actionable=row.hasAttr("data-draw-id") || row.hasAttr("data-draw-href") || row.hasClass("draw-item-clickable") || row.hasAttr("onclick") || row.hasAttr("onkeydown") || role=="link" || !children.isEmpty()
                let display=try row.select(".draw-product").first()?.text().trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
                if !actionable,!display.isEmpty,display.count<500{continue}
                guard row.hasAttr("data-draw-id"),row.hasAttr("data-draw-href") else{throw LineDrawError.message("部分抽選列缺漏身份或網址，保留前次清單。")}

                let sourceID=try row.attr("data-draw-id").trimmingCharacters(in:.whitespacesAndNewlines)
                let url=try row.attr("data-draw-href").trimmingCharacters(in:.whitespacesAndNewlines)
                let product=try row.select(".draw-product").first()?.text() ?? ""
                guard !sourceID.isEmpty,seen.insert(sourceID).inserted,!product.isEmpty,product.count<500,LinkPolicy.allowed(url) else{throw LineDrawError.message("抽選列缺漏、重複或連結異常，保留前次清單。")}
                result.append(Draw(id:sourceID+":"+String(LinkPolicy.digest(url).prefix(16)),activityKey:LinkPolicy.key(url,store:name,period:label),store:name,city:city.isEmpty ? "未分類":city,product:product,url:url,canonicalURL:LinkPolicy.canonical(url),timeLabel:label,startsAt:start,endsAt:end,ordinal:result.count))
            }
        }
        guard (1...5000).contains(result.count) else{throw LineDrawError.message("抽選筆數異常。")};return result
    }
}
/// 清單抓取：GET 來源頁（Funbox HTML／陀螺獵人 JSON），再把 lin.ee 短網址解析成 liff 連結（取得活動 key）。
/// HTTP 層可注入；轉址一律手動跟隨並限制網域，來源連結不能把請求帶到不相干的主機。
public final class CatalogNetwork: @unchecked Sendable {
    public static let userAgent = "LineDraw-iOS/2.0 (+https://github.com/beybladehunter/LineDraw-iOS)"
    private let http: HTTPClient
    public init(http: HTTPClient = URLSessionHTTPClient()) { self.http = http }

    private func get(_ url: URL, limit: Int) async throws -> HTTPResponse {
        let res: HTTPResponse
        do { res = try await http.send(HTTPRequest(method: "GET", url: url, headers: ["User-Agent": Self.userAgent, "Accept": "*/*"], timeout: 20)) }
        catch { throw LineDrawError.message("來源連線失敗：\(TransportFailure.from(error).description)") }
        guard res.body.count <= limit else { throw LineDrawError.message("來源回應過大。") }
        return res
    }

    public func resolve(_ raw: String) async throws -> String {
        if let canonical = LinkPolicy.canonical(raw) { return canonical }
        var current = raw; var seen = Set<String>()
        for _ in 0..<5 {
            guard LinkPolicy.allowed(current), seen.insert(current).inserted, let url = URL(string: current) else { throw LineDrawError.message("抽選連結導向異常。") }
            let res = try await get(url, limit: 200_000)
            guard (300...399).contains(res.status), let location = res.header("location"),
                  let next = URL(string: location, relativeTo: url)?.absoluteURL.absoluteString, LinkPolicy.allowed(next) else {
                throw LineDrawError.message("連結尚無法解析，請稍後同步。")
            }
            if let canonical = LinkPolicy.canonical(next) { return canonical }
            current = next
        }
        throw LineDrawError.message("抽選連結重新導向過多。")
    }

    /// `known`：先前已解析過的（原連結 → 標準連結），已知的不再重複連外。
    public func fetch(source: CatalogSource = .funbox, known: [String: String] = [:]) async throws -> [Draw] {
        let res = try await get(source.dataURL, limit: 2_000_000)
        guard res.status == 200, let html = String(data: res.body, encoding: .utf8) else { throw LineDrawError.message("同步失敗，保留前次清單。") }
        var rows = try source.parse(html)
        var resolved = known
        // 同時解析四個連結並保留來源順序；解析失敗的項目保持可見，但不執行。
        let unique = Array(Set(rows.map(\.url)).subtracting(known.keys)).sorted()
        for offset in stride(from: 0, to: unique.count, by: 4) {
            try Task.checkCancellation()
            let chunk = Array(unique[offset..<min(offset + 4, unique.count)])
            await withTaskGroup(of: (String, String?).self) { group in
                for url in chunk { group.addTask { (url, try? await self.resolve(url)) } }
                for await (url, value) in group { if let value { resolved[url] = value } }
            }
        }
        try Task.checkCancellation()
        for i in rows.indices { if let url = resolved[rows[i].url] { rows[i].canonicalURL = url; rows[i].activityKey = LinkPolicy.key(url) } }
        let grouped = Dictionary(grouping: rows, by: \.activityKey)
        guard grouped.values.allSatisfy({ Set($0.map(\.store)).count == 1 }) else { throw LineDrawError.message("同一活動的店家資料衝突。") }
        return rows
    }
}
