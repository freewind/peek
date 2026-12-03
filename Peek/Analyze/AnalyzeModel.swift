import AppKit
import Foundation
import Observation

/// Analyze 窗口的状态：位置、逐层目录、Agent、下载。
///
/// "文件"和"Agent"两页各有一套逐层导航栈，切换页签不会打断另一页的扫描。扫描都在后台任务里做，界面只读结果。
///
/// 扫描可以停在检查点上，之后接着扫：
/// - 用户点暂停、离开正在扫的那一层（点进下一层、回上级、换位置）、关窗口，都是"停在检查点"。
///   检查点和已经量到的结果一起存进缓存，重启 Peek 后也在。
/// - 回到那一层、再打开窗口时自动接着扫；用户自己暂停的，在这次窗口里保持暂停，下次打开窗口自动继续。
/// - 只有点刷新才丢掉检查点从头扫。
@MainActor
@Observable
final class AnalyzeModel {
    enum Tab: String, CaseIterable, Identifiable {
        case items
        case agents
        case oldDownloads

        var id: String { rawValue }

        /// 能逐层进入、能切方块视图的页。
        var isBrowsable: Bool { self == .items || self == .agents }
    }

    /// 停下时的位置。
    enum Checkpoint: Sendable, Equatable {
        case directory(AnalyzeScanCheckpoint)
        case agents(AnalyzeAgentScan.Checkpoint)
    }

    /// 一层目录的扫描结果。栈里保留访问过的上级，返回时不用重扫。
    struct Listing {
        let url: URL
        var items: [AnalyzeItem] = []
        var totalBytes: UInt64 = 0
        var rootInaccessible = false
        /// 还没扫完（正在扫，或停在检查点上）。
        var isScanning = false
        /// 扫完的时间；没扫完时为 nil。
        var scannedAt: Date?
        /// 正在跑的那次扫描；nil 表示没在跑。
        var scanID: Int?
        /// 停下时的位置，接着扫用。
        var checkpoint: Checkpoint?
        /// 用户点了暂停：这次窗口里不自动接着扫。
        var pausedByUser = false
    }

    /// 一次正在跑的扫描。
    private struct Run {
        let target: Tab
        let gate: AnalyzePauseGate
        let writerID: UUID
        let generation: UInt64
        /// 结果不要了（点了刷新）：连检查点也不存。
        var discard = false
    }

    /// 针对单个目录或 Agent 块的原地重新扫描。
    private struct RescanRun {
        let key: String
        let url: URL
        let gate: AnalyzePauseGate
        let writerID: UUID
        let generation: UInt64
        var discard = false
    }

    private enum Outcome: Sendable {
        case directory(AnalyzeScanResult)
        case agents(AnalyzeAgentScan.Result)
        case agent(AnalyzeAgentScan.Result, AnalyzeAgent)
    }

    /// 上次的扫描结果（含重启前的、扫到一半的），再打开时直接用，点刷新才重扫。不参与界面观察。
    @ObservationIgnored private var cache: AnalyzeCache
    @ObservationIgnored private let cacheURL: URL
    @ObservationIgnored private let listingStore: AnalyzeListingStore
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let probeFullDiskAccess: @Sendable () -> Bool

    /// 是否已授予完全磁盘访问权限；首次打开 Analyze 时静默探测。
    private(set) var hasFullDiskAccess = true
    /// 用户主动选择“暂不授权，继续扫描”后放行（当前窗口会话内有效）。
    private var skippedFullDiskAccessGate = false

    /// 尚未获得完全磁盘访问权限且用户未选择跳过：先引导一次总授权，避免扫描时连环弹多个目录权限框。
    var needsFullDiskAccessPrompt: Bool {
        !hasFullDiskAccess && !skippedFullDiskAccessGate
    }

    init(
        cacheURL: URL = AnalyzeCache.defaultFileURL,
        probeFullDiskAccess: @escaping @Sendable () -> Bool = {
            CleanFS.probeFullDiskAccess(home: FileManager.default.homeDirectoryForCurrentUser)
        }
    ) {
        self.cacheURL = cacheURL
        listingStore = AnalyzeListingStore(url: cacheURL.deletingPathExtension().appendingPathExtension("v2.sqlite"))
        self.probeFullDiskAccess = probeFullDiskAccess
        cache = AnalyzeCache.load(from: cacheURL)
    }

    nonisolated static let homeURL = FileManager.default.homeDirectoryForCurrentUser
    nonisolated static let applicationsURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    nonisolated static let startupDiskURL = URL(fileURLWithPath: "/", isDirectory: true)

    private var itemsStack: [Listing] = []
    private var agentsStack: [Listing] = []
    private(set) var oldDownloads: [AnalyzeItem] = []
    private var progressByTab: [Tab: AnalyzeScanProgress] = [:]

    var tab: Tab = .items {
        didSet {
            selection = nil
            guard !needsFullDiskAccessPrompt else { return }
            if tab == .agents {
                if agentsStack.isEmpty { openAgents() } else { resumeIfNeeded(.agents) }
            }
        }
    }

    /// 当前列表选中的条目 URL。
    var selection: URL?
    /// 等待二次确认移到废纸篓的条目。
    var pendingTrash: AnalyzeItem?
    enum RemovalMode { case trash, permanent }
    private(set) var removalMode: RemovalMode = .trash
    /// 移到废纸篓或直接删除失败的提示。
    var errorMessage: String?

    @ObservationIgnored private var runs: [Int: Run] = [:]
    private var activeRescans: [String: RescanRun] = [:]
    @ObservationIgnored private var nextScanID = 1
    @ObservationIgnored private var nextGeneration: UInt64 = 1
    /// 窗口开着。关着时停下的扫描不自动接着扫。
    @ObservationIgnored private var isActive = false

    private var oldDownloadsTask: Task<AnalyzeScanResult, Never>?
    private var oldDownloadsWriterID: UUID?
    private var oldDownloadsGeneration: UInt64 = 0
    private var oldDownloadsToken = 0
    /// 旧下载扫完过一次（或从缓存读到了）。
    private var oldDownloadsLoaded = false
    private var oldDownloadsScannedAt: Date?

    /// 当前页的导航栈；"下载"页沿用"文件"页的。最后一个就是当前目录。
    var stack: [Listing] { tab == .agents ? agentsStack : itemsStack }
    var currentURL: URL? { stack.last?.url }
    var canGoBack: Bool { tab.isBrowsable && stack.count > 1 }
    var isScanning: Bool { stack.last?.isScanning ?? false }
    var isRescanning: Bool { !activeRescans.isEmpty }
    /// 当前这一层被用户暂停了。
    var isPaused: Bool { isScanning && stack.last?.pausedByUser == true }
    var items: [AnalyzeItem] { stack.last?.items ?? [] }
    var totalBytes: UInt64 { stack.last?.totalBytes ?? 0 }
    var rootInaccessible: Bool { stack.last?.rootInaccessible ?? false }
    /// 当前页的结果是什么时候扫的；没扫完或没有结果时为 nil。
    var scannedAt: Date? { tab == .oldDownloads ? oldDownloadsScannedAt : stack.last?.scannedAt }
    /// "下载"页正在扫。
    var isScanningDownloads: Bool { oldDownloadsTask != nil }
    var progress: AnalyzeScanProgress { progressByTab[browsableTab] ?? AnalyzeScanProgress() }
    /// 当前页能刷新。
    var canRefresh: Bool {
        tab.isBrowsable ? !stack.isEmpty : (oldDownloadsLoaded && oldDownloadsTask == nil)
    }

    func canEnterAgent(_ item: AnalyzeItem) -> Bool {
        guard let agentID = AnalyzeAgentScan.agentID(from: item.url) else { return true }
        return agentsStack.first?.isScanning == false || agentPaths[agentID] != nil
    }

    func isRescanning(_ item: AnalyzeItem) -> Bool {
        activeRescans[rescanKey(for: item.url)] != nil
    }

    var visibleItems: [AnalyzeItem] {
        switch tab {
        case .items, .agents: items
        case .oldDownloads: oldDownloads
        }
    }

    var selectedItem: AnalyzeItem? {
        guard let selection else { return nil }
        return visibleItems.first { $0.url == selection }
    }

    /// "下载"页沿用"文件"页的导航。
    private var browsableTab: Tab { tab == .agents ? .agents : .items }

    // MARK: - 生命周期与导航

    /// 窗口出现时调用。先静默检测完全磁盘访问权限：未授权时先展示引导页，不立刻触发多目录系统弹窗。
    func start() {
        isActive = true
        hasFullDiskAccess = probeFullDiskAccess()
        guard !needsFullDiskAccessPrompt else { return }
        beginScanning()
    }

    /// App 重新回到前台时重检完全磁盘访问权限；一旦授权成功，自动开始扫描。
    func recheckFullDiskAccess() {
        let wasPrompting = needsFullDiskAccessPrompt
        hasFullDiskAccess = probeFullDiskAccess()
        if wasPrompting, hasFullDiskAccess, isActive {
            beginScanning()
        }
    }

    /// 打开系统设置 → 隐私与安全性 → 完全磁盘访问权限。
    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        else { return }
        NSWorkspace.shared.open(url)
    }

    /// 用户选择暂不授予完全磁盘访问权限，直接开始扫描（可能会触发系统的逐目录授权弹窗）。
    func continueWithoutFullDiskAccess() {
        skippedFullDiskAccessGate = true
        if isActive {
            beginScanning()
        }
    }

    private func beginScanning() {
        if itemsStack.isEmpty {
            open(Self.homeURL)
        } else {
            mutateLast(.items) { $0.pausedByUser = false }
            resumeIfNeeded(.items)
        }
        if tab == .agents {
            if agentsStack.isEmpty {
                openAgents()
            } else {
                mutateLast(.agents) { $0.pausedByUser = false }
                resumeIfNeeded(.agents)
            }
        }
        if !oldDownloadsLoaded { refreshOldDownloads() }
    }

    /// 窗口关闭时调用：所有扫描停在检查点上（存进缓存），不在后台继续读盘。
    func stop() {
        isActive = false
        for id in runs.keys { runs[id]?.gate.requestStop() }
        for key in activeRescans.keys { activeRescans[key]?.gate.requestStop() }
        oldDownloadsTask?.cancel()
        if let writer = oldDownloadsWriterID { listingStore.cancelWriter(writer) }
        oldDownloadsWriterID = nil
        oldDownloadsTask = nil
        oldDownloadsToken &+= 1
        selection = nil
        pendingTrash = nil
        persist(immediate: true)
        listingStore.flush()
    }

    /// 暂停或继续当前这一层。暂停就是停在检查点上（存进缓存），继续从检查点接着扫。
    func togglePause() {
        let target = browsableTab
        guard let last = (target == .agents ? agentsStack : itemsStack).last, last.isScanning else { return }
        if last.pausedByUser {
            mutateLast(target) { $0.pausedByUser = false }
            // 还没停稳的，停稳后会自动接着扫。
            resumeIfNeeded(target)
        } else {
            mutateLast(target) { $0.pausedByUser = true }
            if let id = last.scanID { runs[id]?.gate.requestStop() }
        }
    }

    /// 从"选择位置"打开一个位置，总是在"文件"页里看。
    func open(_ url: URL) {
        if tab != .items { tab = .items }
        selection = nil
        stopRuns(in: itemsStack)
        itemsStack = [cachedListing(for: url) ?? Listing(url: url, isScanning: true)]
        updateProtectedRoots()
        resumeIfNeeded(.items)
    }

    /// 刷新当前页：丢掉当前这一层的结果和检查点，从头扫（"下载"页重扫下载）。上级同步刷新变化。
    func refresh() {
        selection = nil
        guard tab.isBrowsable else {
            refreshOldDownloads(force: true)
            return
        }
        let target = tab
        guard let last = stack.last else { return }
        if let id = last.scanID {
            runs[id]?.discard = true
            if let writerID = runs[id]?.writerID { listingStore.cancelWriter(writerID) }
            runs[id]?.gate.requestStop()
        }
        mutateLast(target) { listing in
            listing = Listing(url: listing.url, isScanning: true)
        }
        if last.url == AnalyzeAgentScan.rootURL {
            cache.agentsPartial = nil
            for paths in agentPaths.values {
                for path in paths { invalidateListings(at: path.url) }
            }
            agentPaths = [:]
            for agent in AnalyzeClassifier.agents {
                for path in agent.paths {
                    invalidateListings(at: Self.homeURL.appendingPathComponent(path, isDirectory: true))
                }
            }
        } else if let agentID = AnalyzeAgentScan.agentID(from: last.url) {
            for path in agentPaths[agentID] ?? [] { invalidateListings(at: path.url) }
            if let agent = AnalyzeClassifier.agents.first(where: { $0.id == agentID }) {
                for path in agent.paths {
                    invalidateListings(at: Self.homeURL.appendingPathComponent(path, isDirectory: true))
                }
            }
        } else {
            invalidateListings(at: last.url)
        }
        launch(target)
    }

    private func invalidateListings(at url: URL) {
        cache.invalidateTree(at: url)
        listingStore.invalidateTree(at: url.standardizedFileURL.path)
        listingStore.clearCompletedTombstones(under: url.standardizedFileURL.path)
    }

    private func cachedListing(for url: URL) -> Listing? {
        let key = AnalyzeCache.key(url)
        // 比较完整明细与暂停检查点的时间，避免刷新后又读回旧层。
        let memory = cache.listing(for: url)
        let disk = listingStore.listing(for: key)
        let cached = [memory, disk].compactMap { $0 }.max { $0.scannedAt < $1.scannedAt }
        guard let cached else { return nil }
        var listing = Listing(
            url: url, items: cached.items, totalBytes: cached.totalBytes,
            rootInaccessible: cached.rootInaccessible)
        if let checkpoint = cached.checkpoint {
            listing.isScanning = true
            listing.checkpoint = .directory(checkpoint)
        } else {
            listing.scannedAt = cached.scannedAt
        }
        return listing
    }

    func enter(_ item: AnalyzeItem) {
        guard item.isDirectory, !item.isInaccessible else { return }
        let target = browsableTab
        selection = nil

        // Agent 页第一层点进某个 Agent：该 Agent 目录量完即可进入，不必等全部 Agent 结束。
        if let agentID = AnalyzeAgentScan.agentID(from: item.url) {
            guard target == .agents, canEnterAgent(item) else { return }
            if let first = agentsStack.first, first.isScanning { stopRuns(in: [first]) }
            let paths = agentPaths[agentID] ?? []
            agentsStack.append(Listing(
                url: item.url,
                items: paths,
                totalBytes: paths.reduce(UInt64(0)) { $0 &+ $1.size },
                scannedAt: agentsStack.first?.scannedAt ?? Date()))
            return
        }

        if let rescan = activeRescans.removeValue(forKey: rescanKey(for: item.url)) {
            rescan.gate.requestStop()
            listingStore.cancelWriter(rescan.writerID)
        }

        // 正在扫的这一层停在检查点上，回来时接着扫；内部已扫完的子目录仍会被新扫描跳过复用。
        if let last = (target == .agents ? agentsStack : itemsStack).last { stopRuns(in: [last]) }
        mutateStack(target) { $0.append(cachedListing(for: item.url) ?? Listing(url: item.url, isScanning: true)) }
        updateProtectedRoots()
        resumeIfNeeded(target)
    }

    func goBack() {
        navigate(to: stack.count - 2)
    }

    /// 点面包屑回到第 `index` 层。
    func navigate(to index: Int) {
        guard tab.isBrowsable, stack.indices.contains(index), index < stack.count - 1 else { return }
        let target = browsableTab
        // 离开的几层停在检查点上（存进缓存），以后再进来接着扫。
        stopRuns(in: Array(stack[(index + 1)...]))
        mutateStack(target) { $0.removeSubrange((index + 1)...) }
        selection = nil
        updateProtectedRoots()
        resumeIfNeeded(target)
    }

    /// 当前层没扫完、没在扫、用户也没暂停时，从检查点（没有就从头）接着扫。
    private func resumeIfNeeded(_ target: Tab) {
        guard
            let last = (target == .agents ? agentsStack : itemsStack).last,
            last.isScanning, last.scanID == nil, !last.pausedByUser
        else { return }
        launch(target)
    }

    /// 任意文件夹。
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = L10n.text("Choose")
        panel.directoryURL = currentURL?.isFileURL == true ? currentURL : Self.homeURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    // MARK: - Agent 页

    /// 每个 Agent 量好的目录（第二层的条目），键是 Agent id。
    private var agentPaths: [String: [AnalyzeItem]] = [:]

    /// 第一层：有上次量完的结果就直接用；上次量到一半的接着量；都没有就从头量。
    private func openAgents() {
        if let partial = cache.agentsPartial {
            agentPaths = partial.checkpoint.paths
            agentsStack = [Listing(
                url: AnalyzeAgentScan.rootURL,
                items: partial.items,
                totalBytes: partial.items.reduce(UInt64(0)) { $0 &+ $1.size },
                isScanning: true,
                checkpoint: .agents(partial.checkpoint))]
        } else if let cached = cache.agents {
            agentPaths = cached.paths
            agentsStack = [Listing(
                url: AnalyzeAgentScan.rootURL,
                items: cached.agents,
                totalBytes: cached.agents.reduce(UInt64(0)) { $0 &+ $1.size },
                scannedAt: cached.scannedAt)]
        } else {
            agentsStack = [Listing(url: AnalyzeAgentScan.rootURL, isScanning: true)]
        }
        resumeIfNeeded(.agents)
    }

    // MARK: - 扫描

    /// 扫当前这一层：从它的检查点接着扫，没有就从头扫。
    private func launch(_ target: Tab) {
        guard let listing = (target == .agents ? agentsStack : itemsStack).last else { return }
        let url = listing.url
        let id = nextScanID
        nextScanID += 1
        let gate = AnalyzePauseGate()
        let writerID = UUID()
        let generation = nextGeneration
        nextGeneration += 1
        let store = listingStore
        store.registerWriter(writerID, generation: generation)
        runs[id] = Run(target: target, gate: gate, writerID: writerID, generation: generation)
        updateProtectedRoots()
        let listingHandler: @Sendable (URL, AnalyzeDirectorySnapshot) -> Void = { [weak self] directory, snapshot in
            let listing = AnalyzeCache.Listing(
                items: snapshot.items, totalBytes: snapshot.totalBytes,
                rootInaccessible: snapshot.rootInaccessible, scannedAt: snapshot.scannedAt)
            if !store.store(listing, path: directory.standardizedFileURL.path, writer: writerID) {
                gate.requestStop()
                Task { @MainActor in
                    self?.errorMessage = L10n.text("The analysis cache is full or unavailable. Scanning was paused to preserve directory details.")
                    self?.mutateLast(target) { $0.pausedByUser = true }
                }
            }
        }
        let cachedSubtree: @Sendable (URL) -> AnalyzeDirectorySnapshot? = { directory in
            store.completedSnapshot(for: directory.standardizedFileURL.path, writer: writerID)
        }
        let deletedCheck: @Sendable (URL) -> Bool = { directory in
            store.isDeleted(directory.standardizedFileURL.path, writer: writerID)
        }
        mutateLast(target) { listing in
            listing.scanID = id
            listing.isScanning = true
            listing.pausedByUser = false
            listing.scannedAt = nil
        }
        progressByTab[target] = Self.progress(of: listing.checkpoint)

        let progressHandler: @Sendable (AnalyzeScanProgress) -> Void = { [weak self] value in
            Task { @MainActor in self?.applyProgress(value, scanID: id) }
        }
        let shouldStop: @Sendable () -> Bool = { gate.shouldStop() }
        let home = Self.homeURL
        let work: Task<Outcome, Never>
        if url == AnalyzeAgentScan.rootURL {
            var resume: AnalyzeAgentScan.Checkpoint?
            if case .agents(let checkpoint)? = listing.checkpoint { resume = checkpoint }
            work = Task.detached(priority: .userInitiated) {
                .agents(AnalyzeAgentScan.scan(
                    home: home, resume: resume, progress: progressHandler,
                    isCancelled: shouldStop, onListing: listingHandler,
                    cachedListing: cachedSubtree, isDeleted: deletedCheck))
            }
        } else if let agentID = AnalyzeAgentScan.agentID(from: url) {
            guard let agent = AnalyzeClassifier.agents.first(where: { $0.id == agentID }) else { return }
            var resume: AnalyzeAgentScan.Checkpoint?
            if case .agents(let checkpoint)? = listing.checkpoint { resume = checkpoint }
            // 这一层列的是目录，扫描给的快照是第一层的 Agent 块，用不上。
            let stripped: @Sendable (AnalyzeScanProgress) -> Void = { value in
                var value = value
                value.items = nil
                progressHandler(value)
            }
            work = Task.detached(priority: .userInitiated) {
                .agent(
                    AnalyzeAgentScan.scan(
                        home: home, agents: [agent], resume: resume, progress: stripped,
                        isCancelled: shouldStop, onListing: listingHandler,
                        cachedListing: cachedSubtree, isDeleted: deletedCheck),
                    agent)
            }
        } else {
            var resume: AnalyzeScanCheckpoint?
            if case .directory(let checkpoint)? = listing.checkpoint { resume = checkpoint }
            work = Task.detached(priority: .userInitiated) {
                .directory(AnalyzeScanner.scan(
                    root: url, resume: resume, progress: progressHandler,
                    isCancelled: shouldStop, onListing: listingHandler,
                    cachedListing: cachedSubtree, isDeleted: deletedCheck))
            }
        }
        // 强引用 self：窗口关了也要等扫描停稳，把检查点存下来。
        Task {
            let outcome = await work.value
            self.finish(outcome, scanID: id, url: url)
        }
    }

    private static func progress(of checkpoint: Checkpoint?) -> AnalyzeScanProgress {
        switch checkpoint {
        case .directory(let value)?:
            AnalyzeScanProgress(scannedBytes: value.scannedBytes, itemCount: value.itemCount)
        case .agents(let value)?:
            AnalyzeScanProgress(scannedBytes: value.scannedBytes, itemCount: value.itemCount)
        case nil:
            AnalyzeScanProgress()
        }
    }

    /// 一次扫描结束（扫完，或停在检查点上）。这一层可能已经不在栈里了，结果照样进缓存。
    private func finish(_ outcome: Outcome, scanID id: Int, url: URL) {
        guard let run = runs.removeValue(forKey: id) else { return }
        defer {
            listingStore.finishWriter(run.writerID)
            pruneCompletedTombstones()
            updateProtectedRoots()
        }
        let target = run.target
        let index = (target == .agents ? agentsStack : itemsStack).lastIndex { $0.scanID == id }
        func update(_ body: (inout Listing) -> Void) {
            guard let index else { return }
            mutateStack(target) { body(&$0[index]) }
        }
        guard !run.discard else {
            update { $0.scanID = nil }
            return
        }
        let now = Date()

        switch outcome {
        case .directory(let result):
            cache.store(result.listings)
            if result.wasCancelled {
                guard var checkpoint = result.checkpoint else {
                    update { $0.scanID = nil }
                    return
                }
                var shown = checkpoint.finished.filter {
                    !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
                }
                update { listing in
                    listing.scanID = nil
                    listing.checkpoint = .directory(checkpoint)
                    shown = listing.items.filter {
                        !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
                    }
                    listing.items = shown
                    listing.totalBytes = shown.filter { !$0.isInaccessible }.reduce(0) { $0 &+ $1.size }
                }
                let partial = AnalyzeCache.Listing(
                    items: shown, totalBytes: shown.filter { !$0.isInaccessible }.reduce(UInt64(0)) { $0 &+ $1.size },
                    rootInaccessible: false, scannedAt: now, checkpoint: checkpoint)
                _ = listingStore.store(partial, path: AnalyzeCache.key(url), writer: run.writerID)
                if !listingStore.isDeleted(AnalyzeCache.key(url), writer: run.writerID) {
                    cache.store(partial, for: url)
                }
            } else {
                let filteredItems = result.items.filter {
                    !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
                }
                let filteredTotal = filteredItems.filter { !$0.isInaccessible }.reduce(UInt64(0)) { $0 &+ $1.size }
                update { listing in
                    listing.items = filteredItems
                    listing.totalBytes = filteredTotal
                    listing.rootInaccessible = result.rootInaccessible
                    listing.isScanning = false
                    listing.scannedAt = now
                    listing.scanID = nil
                    listing.checkpoint = nil
                }
                if !listingStore.isDeleted(AnalyzeCache.key(url), writer: run.writerID) {
                    cache.store(
                        AnalyzeCache.Listing(
                            items: filteredItems, totalBytes: filteredTotal,
                            rootInaccessible: result.rootInaccessible, scannedAt: now),
                        for: url)
                }
                if url.isFileURL, !result.rootInaccessible {
                    syncAncestors(for: url, newSize: filteredTotal, persistToCache: true)
                }
                if index == (target == .agents ? agentsStack : itemsStack).indices.last {
                    progressByTab[target] = AnalyzeScanProgress(
                        scannedBytes: filteredTotal, itemCount: filteredItems.count)
                }
            }

        case .agents(let result):
            cache.store(result.listings)
            if result.wasCancelled {
                guard let checkpoint = result.checkpoint else {
                    update { $0.scanID = nil }
                    return
                }
                for (agentID, paths) in checkpoint.paths {
                    let filtered = paths.filter {
                        !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
                    }
                    if !filtered.isEmpty { agentPaths[agentID] = filtered }
                }
                var shown = checkpoint.agents
                update { listing in
                    listing.scanID = nil
                    listing.checkpoint = .agents(checkpoint)
                    shown = listing.items
                }
                cache.agentsPartial = AnalyzeCache.AgentsPartial(items: shown, checkpoint: checkpoint)
            } else {
                agentPaths = result.paths.mapValues { paths in
                    paths.filter { !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID) }
                }.filter { !$0.value.isEmpty }
                let filteredAgents = result.agents.filter { item in
                    guard let id = AnalyzeAgentScan.agentID(from: item.url) else { return true }
                    return agentPaths[id] != nil
                }
                update { listing in
                    listing.items = filteredAgents
                    listing.totalBytes = filteredAgents.reduce(UInt64(0)) { $0 &+ $1.size }
                    listing.isScanning = false
                    listing.scannedAt = now
                    listing.scanID = nil
                    listing.checkpoint = nil
                }
                cache.agents = AnalyzeCache.Agents(agents: filteredAgents, paths: agentPaths, scannedAt: now)
                cache.agentsPartial = nil
                progressByTab[.agents] = AnalyzeScanProgress(
                    scannedBytes: filteredAgents.reduce(UInt64(0)) { $0 &+ $1.size }, itemCount: filteredAgents.count)
            }

        case .agent(let result, let agent):
            cache.store(result.listings)
            if result.wasCancelled {
                // 只重量一个 Agent 时停下的位置只记在内存里。
                update { listing in
                    listing.scanID = nil
                    listing.checkpoint = result.checkpoint.map { .agents($0) }
                }
            } else {
                applyAgentRefresh(result, agent: agent, update: update)
            }
        }
        persist(immediate: !isActive)
        if !isActive { listingStore.flush() }
        // 离开后又回到这一层、点了继续但还没停稳的：现在接着扫。
        if isActive, let index, index == (target == .agents ? agentsStack : itemsStack).indices.last {
            resumeIfNeeded(target)
        }
    }

    /// 在某个 Agent 的目录列表里刷新：只重量这一个 Agent，第一层它的块跟着更新。
    private func applyAgentRefresh(
        _ result: AnalyzeAgentScan.Result, agent: AnalyzeAgent, update: ((inout Listing) -> Void) -> Void
    ) {
        let paths = result.paths[agent.id] ?? []
        agentPaths[agent.id] = paths.isEmpty ? nil : paths
        let total = paths.reduce(UInt64(0)) { $0 &+ $1.size }
        update { listing in
            listing.items = paths
            listing.totalBytes = total
            listing.isScanning = false
            listing.scannedAt = Date()
            listing.scanID = nil
            listing.checkpoint = nil
        }
        guard !agentsStack.isEmpty, !agentsStack[0].isScanning else { return }
        // 第一层这个 Agent 的块换成新量的大小（量出来是 0 就去掉）。
        let agentURL = AnalyzeAgentScan.url(for: agent)
        var roots = agentsStack[0].items.filter { $0.url != agentURL } + result.agents
        roots.sort { $0.size > $1.size }
        agentsStack[0].items = roots
        agentsStack[0].totalBytes = roots.reduce(UInt64(0)) { $0 &+ $1.size }
        cache.agents = AnalyzeCache.Agents(
            agents: roots, paths: agentPaths, scannedAt: agentsStack[0].scannedAt ?? Date())
        progressByTab[.agents] = AnalyzeScanProgress(scannedBytes: total, itemCount: paths.count)
    }

    /// 进度带着中途快照时，直接替换那一层的条目，方块边扫边长。
    private func applyProgress(_ value: AnalyzeScanProgress, scanID id: Int) {
        guard let run = runs[id], !run.discard else { return }
        cache.store(value.listings)
        for (agentID, paths) in value.completedAgentPaths {
            let filtered = paths.filter {
                !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
            }
            if !filtered.isEmpty {
                agentPaths[agentID] = filtered
            }
        }
        let target = run.target
        let stack = target == .agents ? agentsStack : itemsStack
        guard let index = stack.lastIndex(where: { $0.scanID == id }) else { return }
        if index == stack.count - 1 { progressByTab[target] = value }
        guard let partial = value.items else { return }
        let filtered = partial.filter {
            !$0.url.isFileURL || !listingStore.isDeleted($0.url.standardizedFileURL.path, writer: run.writerID)
        }
        let sorted = filtered.sorted { lhs, rhs in
            lhs.size == rhs.size ? lhs.name < rhs.name : lhs.size > rhs.size
        }
        mutateStack(target) { stack in
            stack[index].items = sorted
            stack[index].totalBytes = sorted.reduce(UInt64(0)) { $0 &+ $1.size }
        }
    }

    /// 让这些层正在跑的扫描停在检查点上。
    private func stopRuns(in listings: [Listing]) {
        for listing in listings {
            if let id = listing.scanID { runs[id]?.gate.requestStop() }
        }
    }

    private func updateProtectedRoots() {
        var roots: [URL] = []
        if let root = itemsStack.first?.url, root.isFileURL { roots.append(root) }
        if oldDownloadsTask != nil {
            roots.append(Self.homeURL.appendingPathComponent("Downloads", isDirectory: true))
        }
        if !agentsStack.isEmpty {
            for agent in AnalyzeClassifier.agents {
                for path in agent.paths {
                    roots.append(Self.homeURL.appendingPathComponent(path, isDirectory: true))
                }
            }
        }
        for rescan in activeRescans.values where rescan.url.isFileURL {
            roots.append(rescan.url)
        }
        listingStore.setProtectedRoots(roots)
    }

    private func pruneCompletedTombstones() {
        var oldest = runs.values.map(\.generation).min()
        if let rescanOldest = activeRescans.values.map(\.generation).min() {
            oldest = min(oldest ?? rescanOldest, rescanOldest)
        }
        if oldDownloadsTask != nil {
            oldest = min(oldest ?? oldDownloadsGeneration, oldDownloadsGeneration)
        }
        listingStore.pruneTombstones(oldestActiveGeneration: oldest)
    }

    private func mutateStack(_ target: Tab, _ body: (inout [Listing]) -> Void) {
        if target == .agents { body(&agentsStack) } else { body(&itemsStack) }
    }

    private func mutateLast(_ target: Tab, _ body: (inout Listing) -> Void) {
        mutateStack(target) { stack in
            guard !stack.isEmpty else { return }
            body(&stack[stack.count - 1])
        }
    }

    /// 缓存写盘放后台，连着几次改动只写最后一次；关闭窗口或删除后立即落盘。
    private func persist(immediate: Bool = false) {
        saveTask?.cancel()
        let snapshot = cache
        let url = cacheURL
        if immediate {
            saveTask = nil
            snapshot.save(to: url)
            return
        }
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            snapshot.save(to: url)
        }
    }

    /// 旧下载固定看 `~/Downloads`，和当前选的位置无关。有上次的结果就直接用，`force` 时重扫。
    private func refreshOldDownloads(force: Bool = false) {
        if !force, let cached = cache.downloads {
            oldDownloads = cached.items
            oldDownloadsScannedAt = cached.scannedAt
            oldDownloadsLoaded = true
            return
        }
        oldDownloadsTask?.cancel()
        if let writer = oldDownloadsWriterID { listingStore.cancelWriter(writer) }
        let writerID = UUID()
        let generation = nextGeneration
        nextGeneration += 1
        oldDownloadsWriterID = writerID
        oldDownloadsGeneration = generation
        oldDownloadsToken &+= 1
        let token = oldDownloadsToken

        let store = listingStore
        store.registerWriter(writerID, generation: generation)
        let gate = AnalyzePauseGate()
        let cachedSubtree: @Sendable (URL) -> AnalyzeDirectorySnapshot? = { directory in
            store.completedSnapshot(for: directory.standardizedFileURL.path, writer: writerID)
        }
        let deletedCheck: @Sendable (URL) -> Bool = { directory in
            store.isDeleted(directory.standardizedFileURL.path, writer: writerID)
        }
        let task = Task.detached(priority: .utility) {
            AnalyzeScanner.oldDownloadsResult(
                isCancelled: { Task.isCancelled || gate.shouldStop() },
                onListing: { url, snapshot in
                    if !store.store(AnalyzeCache.Listing(
                        items: snapshot.items, totalBytes: snapshot.totalBytes,
                        rootInaccessible: snapshot.rootInaccessible, scannedAt: snapshot.scannedAt),
                        path: url.standardizedFileURL.path, writer: writerID) {
                        gate.requestStop()
                    }
                },
                cachedListing: cachedSubtree,
                isDeleted: deletedCheck)
        }
        oldDownloadsTask = task
        updateProtectedRoots()

        Task { [weak self] in
            let result = await task.value
            store.finishWriter(writerID)
            guard let self else { return }
            defer {
                self.pruneCompletedTombstones()
                self.updateProtectedRoots()
            }
            guard token == self.oldDownloadsToken else { return }
            self.oldDownloadsWriterID = nil
            self.oldDownloadsTask = nil
            if gate.shouldStop() {
                self.errorMessage = L10n.text("The analysis cache is full or unavailable. Scanning was paused to preserve directory details.")
            }
            guard !result.wasCancelled else { return }
            let items = result.items.filter {
                !store.isDeleted($0.url.standardizedFileURL.path, writer: writerID)
            }
            self.cache.store(result.listings)
            let now = Date()
            self.oldDownloads = items
            self.oldDownloadsScannedAt = now
            self.oldDownloadsLoaded = true
            self.cache.downloads = AnalyzeCache.Downloads(items: items, scannedAt: now)
            self.persist(immediate: !self.isActive)
        }
    }

    // MARK: - 操作

    func revealSelected() {
        guard let item = selectedItem else { return }
        reveal(item)
    }

    func requestTrashSelected() {
        guard let item = selectedItem else { return }
        requestTrash(item)
    }

    /// 条目在磁盘上对应的文件夹：普通条目就是它自己；Agent 页第一层的 Agent 块是它量到的各个目录
    /// （还没量完时为空）。
    func directories(of item: AnalyzeItem) -> [AnalyzeItem] {
        if let agentID = AnalyzeAgentScan.agentID(from: item.url) {
            return agentPaths[agentID] ?? []
        }
        return item.url.isFileURL ? [item] : []
    }

    /// 右键菜单"在访达中显示"。Agent 块一次选中它的所有目录。
    func reveal(_ item: AnalyzeItem) {
        let urls = directories(of: item).map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// 右键菜单"重新扫描"：只重扫选中的这一个目录（或 Agent 块），不重扫整页。
    func rescan(_ item: AnalyzeItem) {
        if let agentID = AnalyzeAgentScan.agentID(from: item.url) {
            guard canEnterAgent(item),
                  let agent = AnalyzeClassifier.agents.first(where: { $0.id == agentID })
            else { return }
            rescanAgent(agent, item: item)
            return
        }
        guard item.isDirectory, item.url.isFileURL, !item.isInaccessible else { return }
        rescanDirectory(item.url)
    }

    private func rescanKey(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private func rescanDirectory(_ url: URL) {
        let key = rescanKey(for: url)
        guard !listingStore.isActivelyDeleting(key) else { return }
        if let existing = activeRescans.removeValue(forKey: key) {
            var old = existing
            old.discard = true
            old.gate.requestStop()
            listingStore.cancelWriter(old.writerID)
        }
        invalidateListings(at: url)

        let writerID = UUID()
        let generation = nextGeneration
        nextGeneration += 1
        let gate = AnalyzePauseGate()
        let store = listingStore
        store.registerWriter(writerID, generation: generation)
        activeRescans[key] = RescanRun(key: key, url: url, gate: gate, writerID: writerID, generation: generation)
        updateProtectedRoots()

        let listingHandler: @Sendable (URL, AnalyzeDirectorySnapshot) -> Void = { [weak self] directory, snapshot in
            let listing = AnalyzeCache.Listing(
                items: snapshot.items, totalBytes: snapshot.totalBytes,
                rootInaccessible: snapshot.rootInaccessible, scannedAt: snapshot.scannedAt)
            if !store.store(listing, path: directory.standardizedFileURL.path, writer: writerID) {
                gate.requestStop()
                Task { @MainActor in
                    self?.errorMessage = L10n.text("The analysis cache is full or unavailable. Scanning was paused to preserve directory details.")
                }
            }
        }
        let deletedCheck: @Sendable (URL) -> Bool = { directory in
            store.isDeleted(directory.standardizedFileURL.path, writer: writerID)
        }
        let progressHandler: @Sendable (AnalyzeScanProgress) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, let active = self.activeRescans[key], active.writerID == writerID, !active.discard else { return }
                guard !store.isDeleted(key, writer: writerID) else { return }
                self.syncAncestors(for: url, newSize: value.scannedBytes)
            }
        }

        let work = Task.detached(priority: .userInitiated) {
            AnalyzeScanner.scan(
                root: url,
                progress: progressHandler,
                isCancelled: { gate.shouldStop() },
                onListing: listingHandler,
                cachedListing: nil,
                isDeleted: deletedCheck)
        }

        Task {
            let result = await work.value
            store.finishWriter(writerID)
            defer {
                self.pruneCompletedTombstones()
                self.updateProtectedRoots()
            }
            guard let finished = self.activeRescans[key], finished.writerID == writerID else { return }
            self.activeRescans.removeValue(forKey: key)
            guard !finished.discard, !result.wasCancelled else { return }
            guard !store.isDeleted(key, writer: writerID) else { return }
            let filteredItems = result.items.filter {
                !store.isDeleted($0.url.standardizedFileURL.path, writer: writerID)
            }
            let total = filteredItems.filter { !$0.isInaccessible }.reduce(UInt64(0)) { $0 &+ $1.size }
            let now = Date()
            self.cache.store(
                AnalyzeCache.Listing(
                    items: filteredItems, totalBytes: total,
                    rootInaccessible: result.rootInaccessible, scannedAt: now),
                for: url)
            self.syncAncestors(for: url, newSize: total, persistToCache: true)
            self.persist(immediate: !self.isActive)
        }
    }

    private func rescanAgent(_ agent: AnalyzeAgent, item: AnalyzeItem) {
        let key = rescanKey(for: item.url)
        if let existing = activeRescans.removeValue(forKey: key) {
            var old = existing
            old.discard = true
            old.gate.requestStop()
            listingStore.cancelWriter(old.writerID)
        }
        for existingPath in agentPaths[agent.id] ?? [] {
            invalidateListings(at: existingPath.url)
        }
        for path in agent.paths {
            invalidateListings(at: Self.homeURL.appendingPathComponent(path, isDirectory: true))
        }

        let writerID = UUID()
        let generation = nextGeneration
        nextGeneration += 1
        let gate = AnalyzePauseGate()
        let store = listingStore
        store.registerWriter(writerID, generation: generation)
        activeRescans[key] = RescanRun(key: key, url: item.url, gate: gate, writerID: writerID, generation: generation)
        updateProtectedRoots()

        let listingHandler: @Sendable (URL, AnalyzeDirectorySnapshot) -> Void = { [weak self] directory, snapshot in
            let listing = AnalyzeCache.Listing(
                items: snapshot.items, totalBytes: snapshot.totalBytes,
                rootInaccessible: snapshot.rootInaccessible, scannedAt: snapshot.scannedAt)
            if !store.store(listing, path: directory.standardizedFileURL.path, writer: writerID) {
                gate.requestStop()
                Task { @MainActor in
                    self?.errorMessage = L10n.text("The analysis cache is full or unavailable. Scanning was paused to preserve directory details.")
                }
            }
        }
        let deletedCheck: @Sendable (URL) -> Bool = { directory in
            store.isDeleted(directory.standardizedFileURL.path, writer: writerID)
        }
        let home = Self.homeURL
        let work = Task.detached(priority: .userInitiated) {
            AnalyzeAgentScan.scan(
                home: home,
                agents: [agent],
                isCancelled: { gate.shouldStop() },
                onListing: listingHandler,
                cachedListing: nil,
                isDeleted: deletedCheck)
        }

        Task {
            let result = await work.value
            store.finishWriter(writerID)
            defer {
                self.pruneCompletedTombstones()
                self.updateProtectedRoots()
            }
            guard let finished = self.activeRescans[key], finished.writerID == writerID else { return }
            self.activeRescans.removeValue(forKey: key)
            guard !finished.discard, !result.wasCancelled else { return }

            let paths = (result.paths[agent.id] ?? []).filter {
                !store.isDeleted($0.url.standardizedFileURL.path, writer: writerID)
            }
            self.agentPaths[agent.id] = paths.isEmpty ? nil : paths
            let agentURL = AnalyzeAgentScan.url(for: agent)
            if !self.agentsStack.isEmpty {
                var roots = self.agentsStack[0].items.filter { $0.url != agentURL } + result.agents
                roots.sort { $0.size > $1.size }
                self.agentsStack[0].items = roots
                self.agentsStack[0].totalBytes = roots.reduce(UInt64(0)) { $0 &+ $1.size }
                self.cache.agents = AnalyzeCache.Agents(
                    agents: roots, paths: self.agentPaths,
                    scannedAt: self.agentsStack[0].scannedAt ?? Date())
            }
            if let index = self.agentsStack.firstIndex(where: { $0.url == agentURL }) {
                let total = paths.reduce(UInt64(0)) { $0 &+ $1.size }
                self.agentsStack[index].items = paths
                self.agentsStack[index].totalBytes = total
                self.agentsStack[index].scannedAt = Date()
            }
            self.persist(immediate: !self.isActive)
        }
    }

    /// 某个目录（重新）扫完后，同步更新导航栈、Agent 块、下载页和上级缓存里已经显示的对应条目与总计。
    private func syncAncestors(for url: URL, newSize: UInt64, persistToCache: Bool = false) {
        let targetPath = url.standardizedFileURL.path
        func updateList(_ items: inout [AnalyzeItem]) -> Int64? {
            var delta: Int64?
            for idx in items.indices {
                let entryPath = items[idx].url.standardizedFileURL.path
                if items[idx].url.isFileURL, entryPath == targetPath {
                    let oldSize = items[idx].size
                    delta = Int64(clamping: newSize) - Int64(clamping: oldSize)
                    items[idx] = AnalyzeItem(
                        url: items[idx].url, name: items[idx].name, isDirectory: items[idx].isDirectory,
                        size: newSize, isInaccessible: items[idx].isInaccessible)
                }
            }
            if delta != nil {
                items.sort { $0.size == $1.size ? $0.name < $1.name : $0.size > $1.size }
            }
            return delta
        }

        for target in [Tab.items, .agents] {
            mutateStack(target) { stack in
                for index in stack.indices {
                    var updatedFrame = false
                    if let delta = updateList(&stack[index].items) {
                        stack[index].totalBytes = applyDelta(stack[index].totalBytes, delta)
                        updatedFrame = true
                    } else if stack[index].url.isFileURL,
                              AnalyzeListingStore.isStrictDescendant(targetPath, of: stack[index].url.standardizedFileURL.path) {
                        for itemIndex in stack[index].items.indices {
                            let entry = stack[index].items[itemIndex]
                            if entry.url.isFileURL,
                               AnalyzeListingStore.isStrictDescendant(targetPath, of: entry.url.standardizedFileURL.path),
                               let updated = listingStore.completedSnapshot(for: entry.url.standardizedFileURL.path) {
                                let delta = Int64(clamping: updated.totalBytes) - Int64(clamping: entry.size)
                                stack[index].items[itemIndex] = AnalyzeItem(
                                    url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                                    size: updated.totalBytes, isInaccessible: updated.rootInaccessible)
                                stack[index].totalBytes = applyDelta(stack[index].totalBytes, delta)
                                updatedFrame = true
                            }
                        }
                        if updatedFrame {
                            stack[index].items.sort { $0.size == $1.size ? $0.name < $1.name : $0.size > $1.size }
                        }
                    }
                    if persistToCache, updatedFrame, stack[index].url.isFileURL, !stack[index].isScanning {
                        let frame = stack[index]
                        let listing = AnalyzeCache.Listing(
                            items: frame.items,
                            totalBytes: frame.totalBytes,
                            rootInaccessible: frame.rootInaccessible,
                            scannedAt: frame.scannedAt ?? Date())
                        cache.store(listing, for: frame.url)
                        _ = listingStore.store(listing, path: frame.url.standardizedFileURL.path)
                    }
                }
            }
        }

        if let delta = updateList(&oldDownloads) {
            if var cachedDownloads = cache.downloads {
                cachedDownloads.items = oldDownloads
                cache.downloads = cachedDownloads
            }
            _ = delta
        }

        if let agent = AnalyzeClassifier.agent(for: url, home: Self.homeURL),
           var paths = agentPaths[agent.id],
           let delta = updateList(&paths) {
            agentPaths[agent.id] = paths
            if !agentsStack.isEmpty {
                let agentURL = AnalyzeAgentScan.url(for: agent)
                if let idx = agentsStack[0].items.firstIndex(where: { $0.url == agentURL }) {
                    let entry = agentsStack[0].items[idx]
                    agentsStack[0].items[idx] = AnalyzeItem(
                        url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                        size: applyDelta(entry.size, delta), isInaccessible: entry.isInaccessible)
                    agentsStack[0].items.sort { $0.size == $1.size ? $0.name < $1.name : $0.size > $1.size }
                    agentsStack[0].totalBytes = applyDelta(agentsStack[0].totalBytes, delta)
                }
            }
            if var agents = cache.agents {
                agents.paths = agentPaths
                if !agentsStack.isEmpty { agents.agents = agentsStack[0].items }
                cache.agents = agents
            }
        }
    }

    private func applyDelta(_ value: UInt64, _ delta: Int64) -> UInt64 {
        if delta >= 0 { return value &+ UInt64(delta) }
        let abs = UInt64(-delta)
        return value > abs ? value - abs : 0
    }

    /// 右键菜单"删除…"：选中它，走和底部按钮一样的二次确认，确认后移到废纸篓。
    func requestTrash(_ item: AnalyzeItem) {
        requestRemoval(item, mode: .trash)
    }

    func requestDelete(_ item: AnalyzeItem) {
        requestRemoval(item, mode: .permanent)
    }

    private func requestRemoval(_ item: AnalyzeItem, mode: RemovalMode) {
        let dirs = directories(of: item)
        guard !dirs.isEmpty,
              dirs.contains(where: { !listingStore.isActivelyDeleting($0.url.standardizedFileURL.path) })
        else { return }
        selection = item.url
        removalMode = mode
        pendingTrash = item
    }

    private struct RemovalTarget: Sendable {
        let item: AnalyzeItem
        let diskBackup: AnalyzeCache.Listing?
        let memoryBackup: AnalyzeCache.Listing?
    }

    /// 确认删除后立即在视图和缓存中移除并标记墓碑（不阻塞界面和现有扫描），实际磁盘删除在后台并行执行。
    func confirmRemoval(_ confirmedItem: AnalyzeItem? = nil, mode: RemovalMode? = nil) async {
        guard let item = confirmedItem ?? pendingTrash else { return }
        let rawDirectories = directories(of: item)
        guard !rawDirectories.isEmpty else { return }
        let permanent = (mode ?? removalMode) == .permanent
        pendingTrash = nil

        let deleteGen = nextGeneration
        nextGeneration += 1
        var targets: [RemovalTarget] = []

        for original in rawDirectories {
            let path = original.url.standardizedFileURL.path
            guard !listingStore.isActivelyDeleting(path) else { continue }
            let diskBackup = listingStore.listing(for: path)
            let memoryBackup = cache.listing(for: original.url)
            let measured = diskBackup?.totalBytes
                ?? memoryBackup?.totalBytes
                ?? cache.listing(for: original.url.deletingLastPathComponent())?.items
                    .first(where: { $0.url.standardizedFileURL.path == path })?.size
                ?? currentVisibleSize(for: original.url)
                ?? original.size
            let directory = AnalyzeItem(
                url: original.url, name: original.name, isDirectory: original.isDirectory,
                size: measured, isInaccessible: original.isInaccessible)

            cancelRescans(covering: original.url)
            listingStore.beginDeletion(path: path, generation: deleteGen)
            forget(directory)
            targets.append(RemovalTarget(item: directory, diskBackup: diskBackup, memoryBackup: memoryBackup))
        }

        guard !targets.isEmpty else { return }

        if let agentID = AnalyzeAgentScan.agentID(from: item.url), agentPaths[agentID]?.isEmpty != false {
            removeEmptyAgentBlock(agentID: agentID, agentURL: item.url)
        }
        persist(immediate: true)

        let results = await Task.detached(priority: .utility) { () -> [(RemovalTarget, String?)] in
            var outcomes: [(RemovalTarget, String?)] = []
            outcomes.reserveCapacity(targets.count)
            for target in targets {
                do {
                    if permanent {
                        try FileManager.default.removeItem(at: target.item.url)
                    } else {
                        try FileManager.default.trashItem(at: target.item.url, resultingItemURL: nil)
                    }
                    outcomes.append((target, nil))
                } catch {
                    outcomes.append((target, target.item.url.path + ": " + error.localizedDescription))
                }
            }
            return outcomes
        }.value

        var failures: [String] = []
        for (target, failure) in results {
            let path = target.item.url.standardizedFileURL.path
            listingStore.endDeletion(path: path, generation: deleteGen, succeeded: failure == nil)
            if let failure {
                failures.append(failure)
                restoreFailedRemoval(target)
            }
        }
        pruneCompletedTombstones()
        persist(immediate: !isActive)

        if !failures.isEmpty {
            let title = permanent
                ? L10n.text("Couldn’t permanently delete the item.")
                : L10n.text("Couldn’t move the item to the Trash.")
            errorMessage = title + "\n\n" + failures.joined(separator: "\n")
        }
    }

    private func currentVisibleSize(for url: URL) -> UInt64? {
        let path = url.standardizedFileURL.path
        for listing in itemsStack + agentsStack {
            if let match = listing.items.first(where: { $0.url.isFileURL && $0.url.standardizedFileURL.path == path }) {
                return match.size
            }
        }
        return oldDownloads.first(where: { $0.url.standardizedFileURL.path == path })?.size
    }

    private func cancelRescans(covering url: URL) {
        let deletedPath = url.standardizedFileURL.path
        for (key, rescan) in activeRescans where rescan.url.isFileURL {
            let rescanPath = rescan.url.standardizedFileURL.path
            if AnalyzeListingStore.isSameOrDescendant(rescanPath, of: deletedPath)
                || AnalyzeListingStore.isStrictDescendant(deletedPath, of: rescanPath) {
                if AnalyzeListingStore.isSameOrDescendant(rescanPath, of: deletedPath) {
                    var cancelled = rescan
                    cancelled.discard = true
                    cancelled.gate.requestStop()
                    listingStore.cancelWriter(cancelled.writerID)
                    activeRescans.removeValue(forKey: key)
                }
            }
        }
    }

    private func removeEmptyAgentBlock(agentID: String, agentURL: URL) {
        agentPaths.removeValue(forKey: agentID)
        mutateStack(.agents) { stack in
            for index in stack.indices { stack[index].items.removeAll { $0.url == agentURL } }
        }
        cache.agents?.agents.removeAll { $0.url == agentURL }
        if selection == agentURL { selection = nil }
    }

    private func restoreFailedRemoval(_ target: RemovalTarget) {
        let item = target.item
        let path = item.url.standardizedFileURL.path
        let parentPath = item.url.deletingLastPathComponent().standardizedFileURL.path
        if let diskBackup = target.diskBackup {
            listingStore.restoreListing(diskBackup, at: path)
        }
        if let memoryBackup = target.memoryBackup {
            cache.store(memoryBackup, for: item.url)
        }
        for targetTab in [Tab.items, .agents] {
            mutateStack(targetTab) { stack in
                for index in stack.indices where stack[index].url.isFileURL {
                    let framePath = stack[index].url.standardizedFileURL.path
                    if framePath == parentPath {
                        if !stack[index].items.contains(where: { $0.url.standardizedFileURL.path == path }) {
                            stack[index].items.append(item)
                            stack[index].items.sort { $0.size == $1.size ? $0.name < $1.name : $0.size > $1.size }
                            stack[index].totalBytes &+= item.size
                        }
                    } else if AnalyzeListingStore.isStrictDescendant(path, of: framePath) {
                        for idx in stack[index].items.indices {
                            let entry = stack[index].items[idx]
                            if entry.url.isFileURL,
                               AnalyzeListingStore.isStrictDescendant(path, of: entry.url.standardizedFileURL.path) {
                                stack[index].items[idx] = AnalyzeItem(
                                    url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                                    size: entry.size &+ item.size, isInaccessible: entry.isInaccessible)
                            }
                        }
                        stack[index].totalBytes &+= item.size
                    }
                }
            }
        }
    }

    /// 从各个列表里去掉已经移走的条目，并把包含它的条目和上级目录的总量减掉（两页都要改）。
    private func forget(_ item: AnalyzeItem) {
        let url = item.url
        let deletedPath = url.standardizedFileURL.path
        let home = Self.homeURL

        /// 一层列表：去掉它本身，包含它的条目缩小；列表总量在它属于这一层时减掉。
        func prune(_ items: inout [AnalyzeItem]) -> Bool {
            var touched = false
            items = items.compactMap { entry in
                if entry.url.isFileURL, url.isFileURL,
                   AnalyzeListingStore.isSameOrDescendant(entry.url.standardizedFileURL.path, of: deletedPath) {
                    touched = true
                    return nil
                }
                guard Self.covers(entry, url, home: home) else { return entry }
                touched = true
                return AnalyzeItem(
                    url: entry.url, name: entry.name, isDirectory: entry.isDirectory,
                    size: Self.subtract(entry.size, item.size), isInaccessible: entry.isInaccessible)
            }
            return touched
        }

        for target in [Tab.items, .agents] {
            mutateStack(target) { stack in
                if let deadIndex = stack.firstIndex(where: {
                    $0.url.isFileURL && url.isFileURL
                        && AnalyzeListingStore.isSameOrDescendant($0.url.standardizedFileURL.path, of: deletedPath)
                }) {
                    for dead in stack[deadIndex...] {
                        if let id = dead.scanID {
                            runs[id]?.discard = true
                            if let writerID = runs[id]?.writerID { listingStore.cancelWriter(writerID) }
                            runs[id]?.gate.requestStop()
                        }
                    }
                    if deadIndex > 0 {
                        stack.removeSubrange(deadIndex...)
                    } else {
                        stack[0].items = []
                        stack[0].totalBytes = 0
                        stack[0].isScanning = false
                        stack[0].scanID = nil
                        stack[0].checkpoint = nil
                        stack[0].rootInaccessible = true
                    }
                }

                for index in stack.indices {
                    // 停在检查点上的层：检查点里记的也去掉，接着扫时才不会把它算回来。
                    if case .directory(var checkpoint)? = stack[index].checkpoint {
                        checkpoint.forget(item)
                        stack[index].checkpoint = .directory(checkpoint)
                    } else if case .agents(var checkpoint)? = stack[index].checkpoint {
                        checkpoint.forget(item, home: home)
                        stack[index].checkpoint = .agents(checkpoint)
                    }
                    let touched = prune(&stack[index].items)
                    if touched || (url.isFileURL && Self.isDescendant(url, of: stack[index].url)) {
                        stack[index].totalBytes = Self.subtract(stack[index].totalBytes, item.size)
                    }
                }
            }
        }
        for key in Array(agentPaths.keys) {
            _ = prune(&agentPaths[key, default: []])
            if agentPaths[key]?.isEmpty == true, agentsStack.first?.isScanning == false {
                if let agent = AnalyzeClassifier.agents.first(where: { $0.id == key }) {
                    removeEmptyAgentBlock(agentID: key, agentURL: AnalyzeAgentScan.url(for: agent))
                }
            }
        }
        // 缓存里的也改掉，免得下次打开又看到已经删掉的东西。
        listingStore.forget(item)
        cache.forget(item)
        cache.agentsPartial?.checkpoint.forget(item, home: home)
        if var partial = cache.agentsPartial {
            _ = prune(&partial.items)
            cache.agentsPartial = partial
        }
        if var agents = cache.agents {
            _ = prune(&agents.agents)
            for key in agents.paths.keys { _ = prune(&agents.paths[key, default: []]) }
            cache.agents = agents
        }
        if url.isFileURL {
            oldDownloads.removeAll {
                AnalyzeListingStore.isSameOrDescendant($0.url.standardizedFileURL.path, of: deletedPath)
            }
        }
        if let selection, selection.isFileURL, url.isFileURL,
           AnalyzeListingStore.isSameOrDescendant(selection.standardizedFileURL.path, of: deletedPath) {
            self.selection = nil
        }
    }

    /// `entry` 是否包含 `url`：普通文件夹看路径；Agent 页第一层的 Agent 块看 `url` 是不是这个 Agent 的。
    private static func covers(_ entry: AnalyzeItem, _ url: URL, home: URL) -> Bool {
        if let agentID = AnalyzeAgentScan.agentID(from: entry.url) {
            return AnalyzeClassifier.agent(for: url, home: home)?.id == agentID
        }
        return isDescendant(url, of: entry.url)
    }

    private static func isDescendant(_ url: URL, of directory: URL) -> Bool {
        guard directory.isFileURL, url.isFileURL else { return false }
        return AnalyzeListingStore.isStrictDescendant(
            url.standardizedFileURL.path,
            of: directory.standardizedFileURL.path)
    }

    private static func subtract(_ total: UInt64, _ size: UInt64) -> UInt64 {
        total > size ? total - size : 0
    }
}

/// 扫描的停止开关。扫描器每处理一个条目问一次 `shouldStop()`，要停时扫描停在检查点上返回。
final class AnalyzePauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopRequested: Bool { lock.withLock { stopped } }

    func requestStop() {
        lock.withLock { stopped = true }
    }

    /// 在扫描任务里调用：要停了，或任务被取消了。
    func shouldStop() -> Bool {
        isStopRequested || Task.isCancelled
    }
}
