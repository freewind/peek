import Foundation

/// Analyze 扫描结果的缓存：再打开窗口（包括重启 Peek 后）直接显示上次的结果，用户点刷新才重扫。
///
/// 存在 `~/Library/Caches/Peek/analyze-cache.json`。只是缓存：读不出、版本不对就当没有，重扫即可。
/// 各个 worktree 的开发版和正式版共用这一份，格式变了就升 `currentVersion`，旧文件自动作废。
struct AnalyzeCache: Codable, Sendable {
    static let currentVersion = 1
    /// JSON 仅保留导航热点；完整目录明细在按需查询的 v2 SQLite 存储中。
    static let maxListings = 200
    static let maxItemsPerListing = 5_000
    static let maxResidentItems = 20_000
    struct Listing: Codable, Sendable, Equatable {
        var items: [AnalyzeItem]
        var totalBytes: UInt64
        var rootInaccessible: Bool
        /// 扫完（或停下）的时间。
        var scannedAt: Date
        /// 没扫完，停在这里；`items` 是停下时界面上的样子。
        var checkpoint: AnalyzeScanCheckpoint?
    }

    /// "Agent"页第一层量到一半停下的样子。
    struct AgentsPartial: Codable, Sendable, Equatable {
        var items: [AnalyzeItem]
        var checkpoint: AnalyzeAgentScan.Checkpoint
    }

    struct Agents: Codable, Sendable, Equatable {
        /// 第一层：每个 Agent 一块（虚拟 URL）。
        var agents: [AnalyzeItem]
        /// 第二层：每个 Agent 的目录，键是 Agent id。
        var paths: [String: [AnalyzeItem]]
        var scannedAt: Date
    }

    struct Downloads: Codable, Sendable, Equatable {
        var items: [AnalyzeItem]
        var scannedAt: Date
    }

    var version = currentVersion
    /// 键是目录路径。
    var listings: [String: Listing] = [:]
    var agents: Agents?
    /// 上次量到一半停下的；有它时优先接着量。
    var agentsPartial: AgentsPartial?
    var downloads: Downloads?

    // MARK: - 目录

    func listing(for url: URL) -> Listing? {
        guard url.isFileURL else { return nil }
        return listings[Self.key(url)]
    }

    mutating func store(_ listing: Listing, for url: URL) {
        guard url.isFileURL else { return }
        let key = Self.key(url)
        guard listing.items.count <= Self.maxItemsPerListing else {
            listings[key] = nil
            return
        }
        listings[key] = listing
        while listings.count > Self.maxListings
            || listings.values.reduce(0, { $0 + $1.items.count }) > Self.maxResidentItems {
            guard let oldest = listings.min(by: { $0.value.scannedAt < $1.value.scannedAt })?.key else { break }
            listings[oldest] = nil
        }
    }

    mutating func store(_ snapshots: [String: AnalyzeDirectorySnapshot]) {
        for (path, snapshot) in snapshots {
            store(Listing(
                items: snapshot.items, totalBytes: snapshot.totalBytes,
                rootInaccessible: snapshot.rootInaccessible, scannedAt: snapshot.scannedAt),
                for: URL(fileURLWithPath: path))
        }
    }

    mutating func invalidateTree(at url: URL) {
        let path = Self.key(url)
        let prefix = path.hasSuffix("/") ? path : path + "/"
        for key in Array(listings.keys) where key == path || key.hasPrefix(prefix) {
            listings[key] = nil
        }
    }

    /// 删除后：它自己和里面的缓存作废；缓存里的上级去掉它（或把包含它的子项缩小），总量减掉。
    mutating func forget(_ removed: AnalyzeItem) {
        let path = removed.url.standardizedFileURL.path
        let prefix = path.hasSuffix("/") ? path : path + "/"
        for key in Array(listings.keys) {
            if key == path || key.hasPrefix(prefix) {
                listings[key] = nil
                continue
            }
            let parentPrefix = key.hasSuffix("/") ? key : key + "/"
            guard path.hasPrefix(parentPrefix), var listing = listings[key] else { continue }
            listing.items = listing.items.compactMap { entry in
                let entryPath = entry.url.standardizedFileURL.path
                if entryPath == path { return nil }
                guard AnalyzeListingStore.isStrictDescendant(path, of: entryPath) else { return entry }
                return AnalyzeItem(
                    url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                    size: entry.size > removed.size ? entry.size - removed.size : 0,
                    isInaccessible: entry.isInaccessible)
            }
            listing.totalBytes = listing.totalBytes > removed.size ? listing.totalBytes - removed.size : 0
            _ = listing.checkpoint?.forget(removed)
            listings[key] = listing
        }
        if var downloads {
            downloads.items.removeAll { entry in
                let entryPath = entry.url.standardizedFileURL.path
                return entryPath == path || entryPath.hasPrefix(prefix)
            }
            self.downloads = downloads
        }
    }

    static func key(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    // MARK: - 读写

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        return base
            .appendingPathComponent("Peek", isDirectory: true)
            .appendingPathComponent("analyze-cache.json")
    }

    /// 读不到、解不开、版本不对都返回空缓存。
    static func load(from url: URL = defaultFileURL) -> AnalyzeCache {
        guard
            let data = try? Data(contentsOf: url),
            let cache = try? JSONDecoder().decode(AnalyzeCache.self, from: data),
            cache.version == currentVersion
        else { return AnalyzeCache() }
        var bounded = cache
        bounded.listings = [:]
        for (path, listing) in cache.listings {
            bounded.store(listing, for: URL(fileURLWithPath: path))
        }
        return bounded
    }

    func save(to url: URL = defaultFileURL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

extension AnalyzeScanCheckpoint {
    /// 文件移到废纸篓后：检查点里扫完的子项和各层的已量合计都把它去掉，接着扫时不会算回来。
    @discardableResult
    mutating func forget(_ removed: AnalyzeItem) -> Bool {
        let path = removed.url.standardizedFileURL.path
        var touched = false
        finished = finished.compactMap { entry in
            let entryPath = entry.url.standardizedFileURL.path
            if entryPath == path {
                touched = true
                return nil
            }
            guard AnalyzeListingStore.isStrictDescendant(path, of: entryPath) else { return entry }
            touched = true
            return AnalyzeItem(
                url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                size: entry.size > removed.size ? entry.size - removed.size : 0,
                isInaccessible: entry.isInaccessible)
        }
        let frameCountBefore = frames.count
        frames.removeAll { AnalyzeListingStore.isSameOrDescendant($0.path, of: path) }
        if frames.count != frameCountBefore { touched = true }
        for index in frames.indices where AnalyzeListingStore.isStrictDescendant(path, of: frames[index].path) {
            frames[index].items = frames[index].items?.compactMap { entry in
                let entryPath = entry.url.standardizedFileURL.path
                if entryPath == path {
                    touched = true
                    return nil
                }
                guard AnalyzeListingStore.isStrictDescendant(path, of: entryPath) else { return entry }
                touched = true
                return AnalyzeItem(
                    url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                    size: entry.size > removed.size ? entry.size - removed.size : 0,
                    isInaccessible: entry.isInaccessible)
            }
            // 它在这一层已经量完（或在某个量完的子项里）才算进了合计。
            let dropCount = frames[index].path == "/" ? 1 : frames[index].path.count + 1
            let rest = path.dropFirst(dropCount)
            let child = String(rest.split(separator: "/").first ?? "")
            guard frames[index].doneNames.contains(child) else { continue }
            touched = true
            frames[index].doneBytes = frames[index].doneBytes > removed.size ? frames[index].doneBytes - removed.size : 0
            if rest == child { frames[index].doneNames.removeAll { $0 == child } }
        }
        if touched {
            scannedBytes = scannedBytes > removed.size ? scannedBytes - removed.size : 0
        }
        return touched
    }
}
