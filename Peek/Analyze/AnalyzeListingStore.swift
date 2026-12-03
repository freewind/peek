import Foundation
import SQLite3

/// 每层目录是一个压缩记录；索引由 SQLite 按路径查询，启动不解码整棵目录树。
/// 所有连接操作串行化，扫描线程直接分批写入，不把全量明细复制到主线程。
final class AnalyzeListingStore: @unchecked Sendable {
    static let defaultBudget = 512 * 1_024 * 1_024

    private struct Tombstone {
        let path: String
        var generation: UInt64
        var activeCount: Int
    }

    private let lock = NSLock()
    private var database: OpaquePointer?
    private var protectedRoots: Set<String> = []
    private let sessionStartedAt = Date().timeIntervalSince1970
    private var cancelledWriters: Set<UUID> = []
    private var writerGenerations: [UUID: UInt64] = [:]
    private var tombstones: [String: Tombstone] = [:]
    private(set) var openError: String?
    private let budget: Int
    private var writesSincePrune = 0
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, budget: Int = defaultBudget) {
        self.budget = budget
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            sqlite3_busy_timeout(database, 5_000)
            execute("PRAGMA auto_vacuum=INCREMENTAL")
            execute("PRAGMA journal_mode=WAL")
            execute("PRAGMA synchronous=NORMAL")
            execute("PRAGMA wal_autocheckpoint=256")
            execute("PRAGMA journal_size_limit=1048576")
            execute("PRAGMA cache_size=-8192")
            execute("PRAGMA mmap_size=0")
            execute("CREATE TABLE IF NOT EXISTS listings(path TEXT PRIMARY KEY, payload BLOB NOT NULL, bytes INTEGER NOT NULL, accessed REAL NOT NULL)")
            execute("CREATE INDEX IF NOT EXISTS listings_accessed ON listings(accessed)")
            execute("CREATE TABLE IF NOT EXISTS totals(id INTEGER PRIMARY KEY CHECK(id=1), bytes INTEGER NOT NULL)")
            execute("INSERT OR IGNORE INTO totals SELECT 1,coalesce(sum(bytes),0) FROM listings")
            execute("CREATE TRIGGER IF NOT EXISTS listings_insert AFTER INSERT ON listings BEGIN UPDATE totals SET bytes=bytes+new.bytes WHERE id=1; END")
            execute("CREATE TRIGGER IF NOT EXISTS listings_delete AFTER DELETE ON listings BEGIN UPDATE totals SET bytes=bytes-old.bytes WHERE id=1; END")
            execute("CREATE TRIGGER IF NOT EXISTS listings_update AFTER UPDATE OF bytes ON listings BEGIN UPDATE totals SET bytes=bytes+new.bytes-old.bytes WHERE id=1; END")
            execute("PRAGMA max_page_count=\(max(32, (budget - min(8 * 1_024 * 1_024, budget / 8)) / 4096))")
        } catch {
            openError = error.localizedDescription
        }
    }

    deinit { sqlite3_close(database) }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
        if root == "/" { return true }
        return path == root || path.hasPrefix(root + "/")
    }

    static func isStrictDescendant(_ path: String, of root: String) -> Bool {
        if root == "/" { return path != "/" }
        return path.hasPrefix(root + "/")
    }

    func flush() { lock.withLock { execute("PRAGMA wal_checkpoint(TRUNCATE)") } }

    func protect(_ url: URL) {
        guard url.isFileURL else { return }
        lock.withLock { _ = protectedRoots.insert(url.standardizedFileURL.path) }
    }

    func setProtectedRoots(_ urls: [URL]) {
        let paths = Set(urls.filter(\.isFileURL).map { $0.standardizedFileURL.path })
        lock.withLock { protectedRoots = paths }
    }

    func registerWriter(_ id: UUID, generation: UInt64) {
        lock.withLock { writerGenerations[id] = generation }
    }

    func cancelWriter(_ id: UUID) {
        lock.withLock { _ = cancelledWriters.insert(id) }
    }

    func finishWriter(_ id: UUID) {
        lock.withLock {
            execute("PRAGMA wal_checkpoint(TRUNCATE)")
            _ = cancelledWriters.remove(id)
            _ = writerGenerations.removeValue(forKey: id)
        }
    }

    func beginDeletion(path: String, generation: UInt64) {
        let key = Self.canonicalPath(path)
        lock.withLock {
            if var existing = tombstones[key] {
                existing.activeCount += 1
                existing.generation = max(existing.generation, generation)
                tombstones[key] = existing
            } else {
                tombstones[key] = Tombstone(path: key, generation: generation, activeCount: 1)
            }
            removeTree(key)
        }
    }

    func endDeletion(path: String, generation: UInt64, succeeded: Bool) {
        let key = Self.canonicalPath(path)
        lock.withLock {
            guard var entry = tombstones[key] else { return }
            entry.activeCount = max(0, entry.activeCount - 1)
            if !succeeded && entry.activeCount == 0 {
                tombstones[key] = nil
            } else {
                tombstones[key] = entry
            }
        }
    }

    func pruneTombstones(oldestActiveGeneration: UInt64?) {
        lock.withLock {
            tombstones = tombstones.filter { _, entry in
                if entry.activeCount > 0 { return true }
                guard let oldestActiveGeneration else { return false }
                return entry.generation > oldestActiveGeneration
            }
        }
    }

    func clearCompletedTombstones(under path: String) {
        let key = Self.canonicalPath(path)
        lock.withLock {
            tombstones = tombstones.filter { _, entry in
                if entry.activeCount > 0 { return true }
                return !Self.isSameOrDescendant(entry.path, of: key)
            }
        }
    }

    func isDeleted(_ path: String, writer: UUID? = nil) -> Bool {
        let key = Self.canonicalPath(path)
        return lock.withLock { isDeletedLocked(key, writer: writer) }
    }

    func isActivelyDeleting(_ path: String) -> Bool {
        let key = Self.canonicalPath(path)
        return lock.withLock {
            tombstones.values.contains { entry in
                entry.activeCount > 0
                    && (Self.isSameOrDescendant(key, of: entry.path) || Self.isSameOrDescendant(entry.path, of: key))
            }
        }
    }

    func listing(for path: String) -> AnalyzeCache.Listing? {
        lock.withLock { read(Self.canonicalPath(path), touchAccessed: true) }
    }

    /// 供扫描器在后台线程跳过已完成的子目录：不更新 `accessed` 避免大量写事务。
    func completedSnapshot(for path: String, writer: UUID? = nil) -> AnalyzeDirectorySnapshot? {
        let key = Self.canonicalPath(path)
        return lock.withLock {
            guard !isDeletedLocked(key, writer: writer) else { return nil }
            guard let listing = read(key, touchAccessed: false), listing.checkpoint == nil else { return nil }
            return AnalyzeDirectorySnapshot(
                items: listing.items,
                totalBytes: listing.totalBytes,
                rootInaccessible: listing.rootInaccessible,
                scannedAt: listing.scannedAt)
        }
    }

    @discardableResult
    func store(_ listing: AnalyzeCache.Listing, path: String, writer: UUID? = nil) -> Bool {
        lock.withLock {
            let path = Self.canonicalPath(path)
            if let writer, cancelledWriters.contains(writer) { return true }
            if isDeletedLocked(path, writer: writer) { return true }
            var sanitized = listing
            if !tombstones.isEmpty {
                var removedBytes: UInt64 = 0
                sanitized.items = listing.items.filter { entry in
                    let entryPath = entry.url.standardizedFileURL.path
                    if isDeletedLocked(entryPath, writer: writer) {
                        if !entry.isInaccessible { removedBytes &+= entry.size }
                        return false
                    }
                    return true
                }
                if removedBytes > 0 {
                    sanitized.totalBytes = sanitized.totalBytes > removedBytes ? sanitized.totalBytes - removedBytes : 0
                }
            }
            guard openError == nil,
                  let encoded = try? JSONEncoder().encode(sanitized),
                  let data = try? (encoded as NSData).compressed(using: .lzfse) else { return false }
            writesSincePrune += 1
            if writesSincePrune >= 128 {
                prune(reserving: data.count)
                writesSincePrune = 0
            }
            if write(data as Data, path: path) { return true }
            prune(reserving: max(data.count, budget / 16), reclaimAtLeast: max(data.count, budget / 8))
            return write(data as Data, path: path)
        }
    }

    func invalidateTree(at path: String) {
        lock.withLock {
            removeTree(Self.canonicalPath(path))
        }
    }

    func forget(_ item: AnalyzeItem) {
        lock.withLock {
            let path = item.url.standardizedFileURL.path
            removeTree(path)
            var parent = item.url.deletingLastPathComponent()
            while true {
                let key = parent.standardizedFileURL.path
                if var listing = read(key, touchAccessed: false) {
                    var reduced = false
                    listing.items = listing.items.compactMap { entry in
                        let entryPath = entry.url.standardizedFileURL.path
                        if entryPath == path {
                            reduced = true
                            return nil
                        }
                        guard Self.isStrictDescendant(path, of: entryPath) else { return entry }
                        reduced = true
                        return AnalyzeItem(
                            url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                            size: entry.size > item.size ? entry.size - item.size : 0,
                            isInaccessible: entry.isInaccessible)
                    }
                    let checkpointTouched = listing.checkpoint?.forget(item) ?? false
                    if reduced || checkpointTouched {
                        listing.totalBytes = listing.totalBytes > item.size ? listing.totalBytes - item.size : 0
                        if let encoded = try? JSONEncoder().encode(listing),
                           let data = try? (encoded as NSData).compressed(using: .lzfse) {
                            _ = write(data as Data, path: key)
                        }
                    }
                }
                if key == "/" { break }
                parent.deleteLastPathComponent()
            }
            execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    func restoreListing(_ listing: AnalyzeCache.Listing, at path: String) {
        _ = store(listing, path: path)
    }

    private func isDeletedLocked(_ path: String, writer: UUID?) -> Bool {
        guard !tombstones.isEmpty else { return false }
        let writerGeneration = writer.flatMap { writerGenerations[$0] }
        for entry in tombstones.values {
            guard Self.isSameOrDescendant(path, of: entry.path) else { continue }
            if entry.activeCount > 0 { return true }
            if let writerGeneration, entry.generation > writerGeneration { return true }
        }
        return false
    }

    private func read(_ path: String, touchAccessed: Bool) -> AnalyzeCache.Listing? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT payload FROM listings WHERE path=?", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, path, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let pointer = sqlite3_column_blob(statement, 0) else { return nil }
        let packed = Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let unpacked = try? (packed as NSData).decompressed(using: .lzfse),
              let listing = try? JSONDecoder().decode(AnalyzeCache.Listing.self, from: unpacked as Data) else { return nil }
        if touchAccessed {
            var touch: OpaquePointer?
            if sqlite3_prepare_v2(database, "UPDATE listings SET accessed=? WHERE path=?", -1, &touch, nil) == SQLITE_OK {
                sqlite3_bind_double(touch, 1, Date().timeIntervalSince1970)
                sqlite3_bind_text(touch, 2, path, -1, transient)
                sqlite3_step(touch)
            }
            sqlite3_finalize(touch)
        }
        return listing
    }

    private func write(_ data: Data, path: String) -> Bool {
        var statement: OpaquePointer?
        let sql = "INSERT INTO listings VALUES(?,?,?,?) ON CONFLICT(path) DO UPDATE SET payload=excluded.payload, bytes=excluded.bytes, accessed=excluded.accessed"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, path, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_bind_int64(statement, 3, Int64(data.count + path.utf8.count))
        sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970)
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private func removeTree(_ path: String) {
        var statement: OpaquePointer?
        if path == "/" {
            guard sqlite3_prepare_v2(database, "DELETE FROM listings", -1, &statement, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(statement) }
            sqlite3_step(statement)
            return
        }
        // '/' (0x2F) 的下一个 ASCII 字节是 '0' (0x30)，用索引区间匹配子树且避免字符计数差异。
        let prefix = path + "/"
        let upper = path + "0"
        guard sqlite3_prepare_v2(database, "DELETE FROM listings WHERE path=? OR (path>=? AND path<?)", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, path, -1, transient)
        sqlite3_bind_text(statement, 2, prefix, -1, transient)
        sqlite3_bind_text(statement, 3, upper, -1, transient)
        sqlite3_step(statement)
    }

    private func prune(reserving bytes: Int, reclaimAtLeast: Int = 0) {
        var statement: OpaquePointer?
        // 页数可能先于载荷触顶；写入失败时至少回收一批旧记录，不能只比较载荷预算。
        guard sqlite3_prepare_v2(database, "SELECT bytes FROM totals WHERE id=1", -1, &statement, nil) == SQLITE_OK else { return }
        var total = sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
        sqlite3_finalize(statement)
        let target = max(0, min(budget * 3 / 4 - bytes, total - reclaimAtLeast))
        guard total > target else { return }
        statement = nil
        guard sqlite3_prepare_v2(database, "SELECT path,bytes,accessed FROM listings ORDER BY accessed", -1, &statement, nil) == SQLITE_OK else { return }
        var expired: [String] = []
        while total > target, sqlite3_step(statement) == SQLITE_ROW {
            guard let pointer = sqlite3_column_text(statement, 0) else { continue }
            let path = String(cString: pointer)
            let usedThisSession = sqlite3_column_double(statement, 2) >= sessionStartedAt
            if usedThisSession && protectedRoots.contains(where: { Self.isSameOrDescendant(path, of: $0) }) { continue }
            expired.append(path)
            total -= Int(sqlite3_column_int64(statement, 1))
        }
        sqlite3_finalize(statement)
        for path in expired { removeExact(path) }
        execute("PRAGMA incremental_vacuum(256)")
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    private func removeExact(_ path: String) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "DELETE FROM listings WHERE path=?", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, path, -1, transient)
        sqlite3_step(statement)
    }

    private func execute(_ sql: String) { sqlite3_exec(database, sql, nil, nil, nil) }
}
