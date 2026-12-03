import XCTest
@testable import Peek

final class AnalyzeRemovalTests: XCTestCase {
    private func makeTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("peek-removal-\(UUID().uuidString)", isDirectory: true)
        for path in ["a/b/c", "other", "empty"] {
            let directory = root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if path != "empty" {
                try Data(repeating: 1, count: 8_192).write(to: directory.appendingPathComponent("data"))
            }
        }
        return root
    }

    @MainActor
    private func scannedModel(root: URL) async throws -> AnalyzeModel {
        let model = AnalyzeModel(
            cacheURL: root.appendingPathExtension("cache.json"), probeFullDiskAccess: { true })
        model.open(root)
        for _ in 0..<1_000 {
            if !model.isScanning { return model }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Directory scan did not finish")
        return model
    }

    func testScanRetainsEveryDirectoryIncludingEmptyLeaves() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = AnalyzeScanner.scan(root: root)
        for path in ["", "a", "a/b", "a/b/c", "other", "empty"] {
            let directory = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
            let snapshot = try XCTUnwrap(result.listings[directory.standardizedFileURL.path], path)
            XCTAssertEqual(snapshot.totalBytes, snapshot.items.reduce(0) { $0 &+ $1.size })
        }
        XCTAssertEqual(result.listings[root.appendingPathComponent("a/b/c").path]?.items.first?.name, "data")
    }

    @MainActor
    func testEnteringEachPreviouslyScannedLevelDoesNotStartScan() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await scannedModel(root: root)
        for name in ["a", "b", "c"] {
            let item = try XCTUnwrap(model.items.first { $0.name == name })
            model.enter(item)
            XCTAssertFalse(model.isScanning, name)
            XCTAssertNotNil(model.scannedAt, name)
        }
        XCTAssertEqual(model.items.first?.name, "data")
    }

    @MainActor
    func testPermanentDeletionRemovesListCacheAndAncestorSize() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await scannedModel(root: root)
        let item = try XCTUnwrap(model.items.first { $0.name == "a" })
        let before = model.totalBytes
        model.requestDelete(item)
        XCTAssertEqual(model.removalMode, .permanent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
        await model.confirmRemoval()
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
        XCTAssertFalse(model.items.contains { $0.url == item.url })
        XCTAssertEqual(model.totalBytes, before - item.size)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.errorMessage)
        model.open(root)
        XCTAssertFalse(model.isScanning)
        XCTAssertFalse(model.items.contains { $0.url == item.url })
        let restored = AnalyzeModel(cacheURL: root.appendingPathExtension("cache.json"))
        restored.open(root)
        XCTAssertFalse(restored.isScanning)
        XCTAssertFalse(restored.items.contains { $0.url == item.url })
    }

    @MainActor
    func testTrashRemovesItemWithoutRefreshing() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("trash-\(UUID().uuidString)")
        try Data([1, 2, 3]).write(to: marker)
        let model = try await scannedModel(root: root)
        let item = try XCTUnwrap(model.items.first { $0.url == marker })
        model.requestTrash(item)
        XCTAssertEqual(model.removalMode, .trash)
        await model.confirmRemoval()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(model.items.contains { $0.url == marker })
        // 只清理本测试创建的唯一标记，不碰废纸篓中的其他内容。
        let trashed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash").appendingPathComponent(marker.lastPathComponent)
        if FileManager.default.fileExists(atPath: trashed.path) {
            try FileManager.default.removeItem(at: trashed)
        }
    }

    @MainActor
    func testDeletionDuringScanCannotBeOverwrittenByOldResults() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await scannedModel(root: root)
        let item = try XCTUnwrap(model.items.first { $0.name == "a" })
        model.refresh()
        XCTAssertTrue(model.isScanning)
        model.requestDelete(item)
        await model.confirmRemoval()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.items.contains { $0.url == item.url })
        model.stop()
        model.open(root)
        model.start()
        defer { model.stop() }
        for _ in 0..<1_000 {
            if !model.isScanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isScanning)
        XCTAssertFalse(model.items.contains { $0.url == item.url })
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(model.items.contains { $0.url == item.url })
    }

    @MainActor
    func testFailedDeletionKeepsItemVisible() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await scannedModel(root: root)
        let item = try XCTUnwrap(model.items.first { $0.name == "a" })
        try FileManager.default.removeItem(at: item.url)
        model.requestDelete(item)
        await model.confirmRemoval()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.items.contains { $0.url == item.url })
    }

    @MainActor
    func testRescanSingleDirectoryUpdatesTargetAndParentTotal() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await scannedModel(root: root)
        let target = try XCTUnwrap(model.items.first { $0.name == "other" })
        let beforeTargetSize = target.size
        let beforeTotal = model.totalBytes

        try Data(repeating: 9, count: 32_768).write(to: target.url.appendingPathComponent("extra"))
        model.rescan(target)
        for _ in 0..<500 {
            if !model.isRescanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isRescanning)
        let updated = try XCTUnwrap(model.items.first { $0.name == "other" })
        XCTAssertGreaterThan(updated.size, beforeTargetSize)
        XCTAssertEqual(model.totalBytes, beforeTotal - beforeTargetSize + updated.size)
    }

    func testCheckpointForgetHandlesStartupDiskRoot() {
        var checkpoint = AnalyzeScanCheckpoint(
            finished: [
                AnalyzeItem(
                    url: URL(fileURLWithPath: "/Applications", isDirectory: true),
                    name: "Applications", isDirectory: true, size: 500, isInaccessible: false),
            ],
            frames: [
                .init(
                    path: "/",
                    doneNames: ["Applications", "Users"],
                    doneBytes: 1_500,
                    items: [
                        AnalyzeItem(
                            url: URL(fileURLWithPath: "/Users", isDirectory: true),
                            name: "Users", isDirectory: true, size: 1_000, isInaccessible: false),
                    ]),
            ],
            scannedBytes: 1_500,
            itemCount: 2)
        let users = AnalyzeItem(
            url: URL(fileURLWithPath: "/Users", isDirectory: true),
            name: "Users", isDirectory: true, size: 1_000, isInaccessible: false)
        XCTAssertTrue(checkpoint.forget(users))
        XCTAssertEqual(checkpoint.frames[0].doneNames, ["Applications"])
        XCTAssertEqual(checkpoint.frames[0].doneBytes, 500)
        XCTAssertEqual(checkpoint.frames[0].items?.count, 0)
        XCTAssertEqual(checkpoint.scannedBytes, 500)
    }

    @MainActor
    func testDeletionDoesNotPauseOrCancelActiveScan() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        // 制造足够多小文件让扫描持续一小段时间，便于覆盖并发删除窗口。
        let heavy = root.appendingPathComponent("heavy", isDirectory: true)
        try FileManager.default.createDirectory(at: heavy, withIntermediateDirectories: true)
        for index in 0..<250 {
            try Data(repeating: 1, count: 1_024).write(to: heavy.appendingPathComponent("f\(index)"))
        }
        let model = try await scannedModel(root: root)
        let target = try XCTUnwrap(model.items.first { $0.name == "a" })
        model.refresh()
        XCTAssertTrue(model.isScanning)
        model.requestDelete(target)
        // confirmRemoval 应立刻移除条目，且不中断正在跑的扫描。
        let deleteTask = Task { await model.confirmRemoval() }
        XCTAssertFalse(model.items.contains { $0.url == target.url })
        XCTAssertTrue(model.isScanning)
        await deleteTask.value
        for _ in 0..<1_000 {
            if !model.isScanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isScanning)
        XCTAssertFalse(model.items.contains { $0.url == target.url })
    }
}
