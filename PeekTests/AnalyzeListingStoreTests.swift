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
}
