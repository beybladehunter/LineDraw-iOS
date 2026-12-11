import Foundation

/// 執行緒安全的資料庫包裝：排程引擎在背景執行緒寫入結果，UI 在主執行緒讀取。
public final class DatabaseStore: ResultSink, @unchecked Sendable {
    private let lock = NSLock()
    private var db: LocalDatabase
    /// 寫入後呼叫（可能在任何執行緒）。
    public var onChange: (@Sendable () -> Void)?

    public init(file: URL) throws { db = try LocalDatabase(file: file) }

    public var snapshot: DatabaseSnapshot { lock.lock(); defer { lock.unlock() }; return db.snapshot }
    public var file: URL { db.file }

    @discardableResult
    public func mutate<T>(_ body: (inout LocalDatabase) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        let value = try body(&db)
        let cb = onChange
        DispatchQueue.global().async { cb?() }
        return value
    }
    public func read<T>(_ body: (LocalDatabase) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(db) }

    // ResultSink
    public func hasDefinitiveResult(accountID: UUID, key: String) -> Bool { read { $0.result(account: accountID, key: key)?.isDefinitive == true } }
    public func record(_ record: DrawResultRecord) { _ = try? mutate { try $0.recordResult(record) } }
}

/// 排程任務持久化（獨立小檔案：重試期間狀態常變，不必每次重寫整份清單資料庫）。
public final class FileJobStore: JobStore, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    public init(url: URL) { self.url = url }
    public func load() -> [Job] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? WireJSON.decoder().decode([Job].self, from: data)) ?? []
    }
    public func save(_ jobs: [Job]) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? WireJSON.encoder().encode(jobs) { try? data.write(to: url, options: .atomic) }
    }
}
