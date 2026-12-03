import XCTest
@testable import Peek

final class AnalyzeListingStoreTests: XCTestCase {
    private func listing(path: String, count: Int = 1) -> AnalyzeCache.Listing {
        AnalyzeCache.Listing(items: (0..<count).map { index in
            AnalyzeItem(url: URL(fileURLWithPath: path).appendingPathComponent("\(index)"),
                        name: "\(index)", isDirectory: false, size: 4_096, isInaccessible: false)
        }, totalBytes: UInt64(count) * 4_096, rootInaccessible: false, scannedAt: Date())
    }

    func testDiskStorePreservesMoreThanMemoryLimitsAcrossReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-listings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("v2.sqlite")
        let store = AnalyzeListingStore(url: database)
        XCTAssertNil(store.openError)
        for index in 0..<250 {
            XCTAssertTrue(store.store(listing(path: "/root/\(index)"), path: "/root/\(index)"))
        }
        let longPath = "/中文/" + Array(repeating: "很长的目录名字", count: 80).joined(separator: "/")
        XCTAssertTrue(store.store(listing(path: longPath, count: 5_001), path: longPath))
        store.flush()
        let reopened = AnalyzeListingStore(url: database)
        XCTAssertEqual(reopened.listing(for: longPath)?.items.count, 5_001)
        XCTAssertNotNil(reopened.listing(for: "/root/0"))
        XCTAssertNotNil(reopened.listing(for: "/root/249"))
    }

    func testInvalidatingTreePreservesSiblingAndHandlesUnicode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-listings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        for path in ["/中文/a", "/中文/a/b", "/中文/ab"] {
            XCTAssertTrue(store.store(listing(path: path), path: path))
        }
        store.invalidateTree(at: "/中文/a")
        XCTAssertNil(store.listing(for: "/中文/a"))
        XCTAssertNil(store.listing(for: "/中文/a/b"))
        XCTAssertNotNil(store.listing(for: "/中文/ab"))
    }

    func testPausedScanRetainsCompletedDetailsAcrossResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-listings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        for name in ["a/b", "a/c", "d/e"] {
            let directory = tree.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for index in 0..<30 {
                try Data(repeating: 1, count: 4_096).write(to: directory.appendingPathComponent("\(index)"))
            }
        }
        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        let callback: @Sendable (URL, AnalyzeDirectorySnapshot) -> Void = { url, value in
            _ = store.store(AnalyzeCache.Listing(
                items: value.items, totalBytes: value.totalBytes,
                rootInaccessible: value.rootInaccessible, scannedAt: value.scannedAt), path: url.path)
        }
        final class Counter: @unchecked Sendable { var count = 0 }
        let counter = Counter()
        let first = AnalyzeScanner.scan(root: tree, isCancelled: {
            counter.count += 1
            return counter.count > 100
        }, onListing: callback)
        XCTAssertTrue(first.wasCancelled)
        let checkpoint = try XCTUnwrap(first.checkpoint)
        let second = AnalyzeScanner.scan(root: tree, resume: checkpoint, onListing: callback)
        XCTAssertFalse(second.wasCancelled)
        for name in ["a", "a/b", "a/c", "d", "d/e"] {
            XCTAssertNotNil(store.listing(for: tree.appendingPathComponent(name).path), name)
        }
        // 生产回调路径不在返回值里累积整棵明细树。
        XCTAssertTrue(first.listings.isEmpty)
        XCTAssertTrue(second.listings.isEmpty)
    }

    func testCancelledWriterCannotRestoreInvalidatedDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-listings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        let writer = UUID()
        store.cancelWriter(writer)
        _ = store.store(listing(path: "/a"), path: "/a", writer: writer)
        XCTAssertNil(store.listing(for: "/a"))
    }

    func testBudgetEvictsOldRecordsButKeepsProtectedTree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-listings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("v2.sqlite")
        let budget = 256 * 1_024
        let store = AnalyzeListingStore(url: database, budget: budget)
        store.protect(URL(fileURLWithPath: "/active"))
        XCTAssertTrue(store.store(listing(path: "/active/keep", count: 20), path: "/active/keep"))
        for index in 0..<2_000 {
            _ = store.store(listing(path: "/old/\(index)", count: 20), path: "/old/\(index)")
        }
        XCTAssertNotNil(store.listing(for: "/active/keep"))
        XCTAssertNil(store.listing(for: "/old/0"))
        store.flush()
        let bytes = try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int ?? 0
        XCTAssertLessThanOrEqual(bytes, budget)
    }

    func testScannerReusesCompletedSubtreesUntilInvalidated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-reuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sub1 = root.appendingPathComponent("sub1", isDirectory: true)
        let sub2 = root.appendingPathComponent("sub2", isDirectory: true)
        try FileManager.default.createDirectory(at: sub1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sub2, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: sub1.appendingPathComponent("f1"))
        try Data(repeating: 2, count: 8_192).write(to: sub2.appendingPathComponent("f2"))

        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        let firstSub1 = AnalyzeScanner.scan(root: sub1, onListing: { url, snap in
            _ = store.store(AnalyzeCache.Listing(
                items: snap.items, totalBytes: snap.totalBytes,
                rootInaccessible: snap.rootInaccessible, scannedAt: snap.scannedAt),
                path: url.standardizedFileURL.path)
        })
        // 在已扫完的 sub1 里新增文件，父扫描应直接复用缓存结果而不重走 sub1。
        try Data(repeating: 3, count: 16_384).write(to: sub1.appendingPathComponent("f1-new"))
        let parentScan = AnalyzeScanner.scan(
            root: root,
            cachedListing: { store.completedSnapshot(for: $0.standardizedFileURL.path) })
        let sub1Item = try XCTUnwrap(parentScan.items.first { $0.name == "sub1" })
        let sub2Item = try XCTUnwrap(parentScan.items.first { $0.name == "sub2" })
        XCTAssertEqual(sub1Item.size, firstSub1.totalBytes)
        XCTAssertGreaterThan(sub2Item.size, 0)

        // 清掉 sub1 缓存后（模拟右键重扫），才会看到新增文件。
        store.invalidateTree(at: sub1.standardizedFileURL.path)
        let rescanned = AnalyzeScanner.scan(
            root: sub1,
            cachedListing: { store.completedSnapshot(for: $0.standardizedFileURL.path) })
        XCTAssertGreaterThan(rescanned.totalBytes, firstSub1.totalBytes)
    }

    func testScannerSkipsDeletedSubtreeMidScan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-skip-del-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let doomed = root.appendingPathComponent("doomed/inner", isDirectory: true)
        let keeper = root.appendingPathComponent("keeper", isDirectory: true)
        try FileManager.default.createDirectory(at: doomed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keeper, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: doomed.appendingPathComponent("a"))
        try Data(repeating: 2, count: 4_096).write(to: keeper.appendingPathComponent("b"))

        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        let writer = UUID()
        store.registerWriter(writer, generation: 1)
        let doomedRoot = root.appendingPathComponent("doomed", isDirectory: true)
        let result = AnalyzeScanner.scan(
            root: root,
            onListing: { url, snap in
                _ = store.store(AnalyzeCache.Listing(
                    items: snap.items, totalBytes: snap.totalBytes,
                    rootInaccessible: snap.rootInaccessible, scannedAt: snap.scannedAt),
                    path: url.standardizedFileURL.path, writer: writer)
            },
            isDeleted: { url in
                if url.lastPathComponent == "a" {
                    store.beginDeletion(path: doomedRoot.standardizedFileURL.path, generation: 2)
                }
                return store.isDeleted(url.standardizedFileURL.path, writer: writer)
            })
        XCTAssertFalse(result.wasCancelled)
        XCTAssertFalse(result.items.contains { $0.name == "doomed" })
        XCTAssertTrue(result.items.contains { $0.name == "keeper" })
        XCTAssertNil(store.listing(for: doomedRoot.path))
        XCTAssertNil(store.listing(for: doomed.path))
    }

    func testTombstoneBlocksOlderWriterButAllowsLaterRescan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peek-tombstone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AnalyzeListingStore(url: root.appendingPathComponent("v2.sqlite"))
        let oldWriter = UUID()
        let newWriter = UUID()
        store.registerWriter(oldWriter, generation: 1)
        store.beginDeletion(path: "/a/b", generation: 2)
        store.endDeletion(path: "/a/b", generation: 2, succeeded: true)

        _ = store.store(listing(path: "/a/b"), path: "/a/b", writer: oldWriter)
        XCTAssertNil(store.listing(for: "/a/b"))

        store.clearCompletedTombstones(under: "/a/b")
        store.registerWriter(newWriter, generation: 3)
        _ = store.store(listing(path: "/a/b"), path: "/a/b", writer: newWriter)
        XCTAssertNotNil(store.listing(for: "/a/b"))
    }
}
