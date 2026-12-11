import Foundation
import Network
@testable import LineDrawCore

/// 本機假伺服器（真實 TCP＋HTTP/1.1）：模擬 LINE token 端點與優惠券 API，可程式化回任何狀態、延遲、不回應、斷線。
final class LocalHTTPServer: @unchecked Sendable {
    struct Request {
        let method: String
        let target: String          // 路徑＋查詢
        let headers: [String: String]
        let body: Data
        var path: String { target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target }
        var query: String? { target.contains("?") ? String(target.split(separator: "?", maxSplits: 1)[1]) : nil }
    }
    enum Reply {
        case respond(status: Int, headers: [String: String] = [:], body: String = "", delay: TimeInterval = 0)
        case hang          // 收到請求後永遠不回（讓客戶端逾時）
        case drop          // 直接切斷連線
    }

    private let queue = DispatchQueue(label: "ld.local-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: NWConnection] = [:]
    private var log: [Request] = []
    private var _handler: (Request) -> Reply = { _ in .respond(status: 404) }
    /// 回應 Date 標頭相對真實時間的偏移（秒）。
    var dateSkew: TimeInterval = 0
    private(set) var port: UInt16 = 0

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return log }
    func requests(_ method: String) -> [Request] { requests.filter { $0.method == method } }
    func setHandler(_ h: @escaping (Request) -> Reply) { lock.lock(); _handler = h; lock.unlock() }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let l = try NWListener(using: params, on: .any)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let p = l.port else { throw URLError(.cannotConnectToHost) }
        listener = l; port = p.rawValue
    }

    func stop() {
        lock.lock(); let all = Array(conns.values); conns = [:]; lock.unlock()
        all.forEach { $0.cancel() }
        listener?.cancel(); listener = nil
    }

    private func accept(_ c: NWConnection) {
        lock.lock(); conns[ObjectIdentifier(c)] = c; lock.unlock()
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buf = buffer; if let data { buf.append(data) }
            if let req = Self.parse(buf) { self.handle(req, on: c); return }
            if complete || error != nil { c.cancel(); return }
            self.receive(c, buffer: buf)
        }
    }

    /// 解析到標頭結束＋Content-Length 的 body 才算完整。
    private static func parse(_ data: Data) -> Request? {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[range.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(first[0]), target: String(first[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func handle(_ req: Request, on c: NWConnection) {
        lock.lock(); log.append(req); let h = _handler; lock.unlock()
        switch h(req) {
        case .hang: return
        case .drop: c.cancel()
        case .respond(let status, let headers, let body, let delay):
            let send = { [weak self] in
                guard let self else { return }
                var hs = headers
                if hs["Date"] == nil { hs["Date"] = HTTPDate.format(Date().addingTimeInterval(self.dateSkew)) }
                if hs["Content-Type"] == nil { hs["Content-Type"] = "application/json" }
                let payload = Data(body.utf8)
                hs["Content-Length"] = "\(payload.count)"; hs["Connection"] = "close"
                var out = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
                for (k, v) in hs { out += "\(k): \(v)\r\n" }
                out += "\r\n"
                var data = Data(out.utf8); data.append(payload)
                c.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            }
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
        }
    }
}
