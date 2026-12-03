import AppKit
import ApplicationServices
import Foundation

/// 应用切换功能模块：启用时注册应用激活/退出通知并（有权限时）建立事件监听，停用时全部拆掉。
/// 关闭状态下这个类不做任何事，也不碰辅助功能授权接口。行为见 docs/app-switcher.md。
@MainActor
final class SwitcherModule: FeatureModule {
    static let shared = SwitcherModule()
    static let moduleID = "switcher"

    let id = SwitcherModule.moduleID
    private let store = SettingsStore()
    private var tap: SwitcherEventTap?
    private var observers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var mru = MRUList<Int32>()
    private var initialsCache: [String: Character?] = [:]
    private let panel = SwitcherPanel()
    private var running = false
    private let windowService = WindowQueryService()
    /// 按 pid 缓存的上一次窗口结果和颜色编号，呼出时先用缓存画圆点。
    private var windowCache: [Int32: [SwitcherWindowItem]] = [:]
    private var expandTimer: Timer?

    /// 事件监听是否已经建立（设置页据此区分“已生效”和“等待授权”）。
    var isListening: Bool { tap?.isRunning ?? false }

    private init() {}

    // MARK: - FeatureModule

    func enable() {
        guard !running else { return }
        running = true
        seedMRU()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appActivated(app) }
        })
        observers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appTerminated(app) }
        })
        ensureListening()
    }

    func disable() {
        running = false
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
        stopPolling()
        tap?.stop()
        tap = nil
        closePanel()
        mru.removeAll()
        initialsCache.removeAll()
        windowCache.removeAll()
    }

    // MARK: - 设置

    /// 改呼出键，立即生效。
    func setTrigger(_ trigger: SwitcherTrigger) {
        store.switcherTrigger = trigger
        tap?.machine.trigger = trigger
        tap?.machine.reset()
        closePanel()
    }

    // MARK: - 权限

    /// 从设置里刚打开模块、还没授权时调用：说明原因，并给一键打开系统设置的入口。
    func promptForPermissionIfNeeded() {
        guard running, !AccessibilityPermission.isTrusted else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("Accessibility permission needed")
        alert.informativeText = L10n.text(
            "Peek uses Accessibility only to recognize the app switcher shortcut and the keys you press while the switcher is open. Nothing is recorded or uploaded.\n\nTurn on Peek in System Settings → Privacy & Security → Accessibility. It takes effect right away, no restart needed.")
        alert.addButton(withTitle: L10n.text("Open System Settings"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { Self.openAccessibilitySettings() }
    }

    static func openAccessibilitySettings() {
        AccessibilityPermission.register()
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        else { return }
        NSWorkspace.shared.open(url)
    }

    /// 有权限就建立监听，否则开始轮询等授权（授权后自动生效，不用重启）。
    private func ensureListening() {
        guard running else { return }
        if tap == nil, AccessibilityPermission.isTrusted {
            let new = SwitcherEventTap(trigger: store.switcherTrigger)
            new.onCommand = { [weak self] command in self?.perform(command) }
            new.onReenabled = { [weak self] in self?.tapReenabled() }
            if new.start() { tap = new }
        }
        if tap?.isRunning == true {
            stopPolling()
        } else if pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.ensureListening() }
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 监听被系统禁用又启用：授权被撤销就回到等待；面板还开着而修饰键已松开，按松开处理。
    private func tapReenabled() {
        guard AccessibilityPermission.isTrusted else {
            tap?.stop()
            tap = nil
            closePanel()
            ensureListening()
            return
        }
        guard panel.isVisible, let tap else { return }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let held = SwitcherEventTap.modifiers(from: flags)
        if !held.contains(tap.machine.trigger.modifier) {
            tap.machine.deactivate()
            perform(.commit)
        }
    }

    private func closePanel() {
        cancelAutoExpand()
        tap?.machine.windowsExpanded = false
        panel.close()
    }

    // MARK: - 最近使用

    private func seedMRU() {
        let apps = NSWorkspace.shared.runningApplications.filter(Self.isListed)
        let sorted = apps.sorted { ($0.launchDate ?? .distantPast) > ($1.launchDate ?? .distantPast) }
        mru = MRUList(sorted.map(\.processIdentifier))
        if let front = NSWorkspace.shared.frontmostApplication, Self.isListed(front) {
            mru.activated(front.processIdentifier)
        }
    }

    private func appActivated(_ app: NSRunningApplication?) {
        guard let app, Self.isListed(app) else { return }
        mru.activated(app.processIdentifier)
    }

    private func appTerminated(_ app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier
        mru.remove(pid)
        windowCache[pid] = nil
        guard panel.isVisible, let model = panel.model else { return }
        model.windows.remove(pid: pid)
        model.selection.remove(id: pid)
        syncExpansion()
        if model.selection.isEmpty {
            tap?.machine.deactivate()
            closePanel()
        }
    }

    /// 只列有 Dock 图标的普通应用。
    nonisolated private static func isListed(_ app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular && !app.isTerminated
    }

    // MARK: - 命令

    private func perform(_ command: SwitcherCommand) {
        guard running else { return }
        switch command {
        case .open(let reverse):
            open(reverse: reverse)
        case .next:
            collapseWindows()
            panel.model?.selection.next()
            scheduleAutoExpand()
        case .previous:
            collapseWindows()
            panel.model?.selection.previous()
            scheduleAutoExpand()
        case .commit:
            commit()
        case .cancel:
            closePanel()
        case .quit:
            quitSelected()
        case .letter(let letter):
            guard let model = panel.model else { return }
            collapseWindows()
            if !model.selection.jump(to: letter) { model.shakeTick += 1 }
            scheduleAutoExpand()
        case .expand:
            expandSelected()
        case .collapse:
            collapseWindows()
        case .windowNext:
            panel.model?.windows.windowNext()
        case .windowPrevious:
            panel.model?.windows.windowPrevious()
        case .windowUp:
            panel.model?.windows.windowUp()
            syncExpansion()
        case .closeWindow:
            closeSelectedWindow()
        case .number(let number):
            guard let model = panel.model, let entry = model.selection.current else { return }
            cancelAutoExpand()
            if model.windows.selectNumber(number, pid: entry.id) {
                syncExpansion()
            } else {
                model.shakeTick += 1
            }
        }
    }

    // MARK: - 窗口查询与展开

    /// 机器的“展开”标志和面板尺寸跟随展开状态。
    private func syncExpansion() {
        let expanded = panel.model?.windows.isExpanded ?? false
        if tap?.machine.windowsExpanded != expanded { tap?.machine.windowsExpanded = expanded }
        if panel.model != nil { panel.refit() }
    }

    private func collapseWindows() {
        cancelAutoExpand()
        guard let model = panel.model, model.windows.isExpanded else { return }
        model.windows.collapse()
        syncExpansion()
    }

    private func expandSelected(windowIndex: Int = 0) {
        cancelAutoExpand()
        guard let model = panel.model, let entry = model.selection.current else { return }
        guard model.windows.expand(pid: entry.id, selecting: windowIndex) else { return }
        syncExpansion()
    }

    /// 展开态下 ⌫：按选中窗口的关闭按钮，稍后重新查这个应用的窗口。面板不关。
    private func closeSelectedWindow() {
        guard let model = panel.model, model.windows.isExpanded,
              let pid = model.windows.expandedPID, let ref = model.windows.selectedWindow?.key
        else { return }
        let names = Dictionary(model.selection.entries.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        windowService.run({ WindowSwitchAX.close(ref) }, completion: { [weak self] closed in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if closed {
                        // 给应用一点时间关窗口；还在（比如弹了保存提示）就保持原样。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            MainActor.assumeIsolated { self.fetchWindows(for: [pid], names: names) }
                        }
                    } else {
                        self.panel.model?.shakeTick += 1
                    }
                }
            }
        })
    }

    private func cancelAutoExpand() {
        expandTimer?.invalidate()
        expandTimer = nil
    }

    /// 选中项停在多窗口应用上，停够延迟后自动展开。选中项一变就重新计时。
    private func scheduleAutoExpand() {
        cancelAutoExpand()
        guard let model = panel.model, !model.windows.isExpanded,
              let entry = model.selection.current, model.windows.canExpand(pid: entry.id)
        else { return }
        let delay = Double(store.switcherExpandDelay) / 1000
        expandTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.expandSelected() }
        }
    }

    /// 后台查所有应用的窗口，查完一个补一个。
    private func fetchWindows(for pids: [Int32], names: [Int32: String]) {
        var targets: [(pid: Int32, allowsTabFallback: Bool)] = []
        for pid in pids {
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            targets.append((pid: pid, allowsTabFallback: WindowQuery.nativeTabBundleIDs.contains(bundleID)))
        }
        windowService.fetch(targets: targets) { [weak self] pid, descriptors in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.windowsFetched(pid: pid, descriptors: descriptors, name: names[pid] ?? "")
                }
            }
        }
    }

    private func windowsFetched(pid: Int32, descriptors: [WindowDescriptor<WindowRef>], name: String) {
        guard running, NSRunningApplication(processIdentifier: pid)?.isTerminated == false else { return }
        let items = WindowListBuilder.build(descriptors) { number in
            String(format: L10n.text("%@ Window %@"), name, String(number))
        }
        windowCache[pid] = items
        guard let model = panel.model else { return }
        model.windows.update(pid: pid, items: items)
        syncExpansion()
        // 选中项正是这个应用：窗口信息到了才开始计时。
        if model.selection.current?.id == pid { scheduleAutoExpand() }
    }

    private func open(reverse: Bool) {
        let apps = NSWorkspace.shared.runningApplications.filter(Self.isListed)
        let byPID = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let order = mru.sorted(live: apps.map(\.processIdentifier))
        var entries: [SwitcherEntry] = []
        var icons: [Int32: NSImage] = [:]
        for pid in order {
            guard let app = byPID[pid] else { continue }
            let name = app.localizedName ?? app.bundleIdentifier ?? "?"
            entries.append(SwitcherEntry(id: pid, name: name, letter: firstLetter(of: name, app: app)))
            if let icon = app.icon { icons[pid] = icon }
        }
        guard !entries.isEmpty else {
            tap?.machine.deactivate()
            return
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let skipsFirst = entries.first?.id == frontPID
        let selection = SwitcherSelection(entries: entries, reverse: reverse, skipsFirst: skipsFirst)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let model = SwitcherViewModel(
            selection: selection, icons: icons,
            columns: SwitcherPanel.columns(forScreenWidth: screen.frame.width))
        model.windows = SwitcherWindowState(windows: windowCache.filter { byPID[$0.key] != nil })
        model.onClick = { [weak self] index in self?.click(index) }
        model.onClickBadge = { [weak self] index in self?.clickBadge(index) }
        model.onClickWindow = { [weak self] window in self?.clickWindow(window) }
        panel.show(model: model, on: screen)
        let names = Dictionary(entries.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        fetchWindows(for: entries.map(\.id), names: names)
        scheduleAutoExpand()
    }

    private func firstLetter(of name: String, app: NSRunningApplication) -> Character? {
        let key = "\(app.bundleIdentifier ?? "")|\(name)"
        if let cached = initialsCache[key] { return cached }
        let letter = PinyinInitials.firstLetter(of: name)
        initialsCache[key] = .some(letter)
        return letter
    }

    private func click(_ index: Int) {
        panel.model?.windows.collapse()
        panel.model?.selection.select(index)
        tap?.machine.deactivate()
        commit()
    }

    /// 点左下角数字角标：选中这个应用并展开窗口列表。
    private func clickBadge(_ index: Int) {
        guard let model = panel.model else { return }
        collapseWindows()
        model.selection.select(index)
        expandSelected()
    }

    /// 点展开列表里的一行：切到这个窗口。
    private func clickWindow(_ window: Int) {
        panel.model?.windows.selectWindow(window)
        tap?.machine.deactivate()
        commit()
    }

    private func commit() {
        let target = panel.model?.selection.current
        let window = panel.model?.windows.selectedWindow?.key
        closePanel()
        guard let target else { return }
        activate(pid: target.id, window: window)
    }

    private func quitSelected() {
        guard panel.model?.windows.isExpanded != true,
              let entry = panel.model?.selection.current,
              let app = NSRunningApplication(processIdentifier: entry.id),
              Self.canQuit(app)
        else { return }
        app.terminate()
    }

    /// Finder 和 Peek 自己不能退出。
    static func canQuit(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier != "com.apple.finder" && app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }

    // MARK: - 激活

    /// 切到应用，或（`window` 非空时）切到具体窗口。先在后台做辅助功能操作（恢复、raise），再回主线程激活。
    private func activate(pid: Int32, window: WindowRef?) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if isFront, window == nil { return }

        windowService.perform({
            if let window {
                WindowSwitchAX.raise(window)
            } else {
                WindowSwitchAX.restoreIfAllMinimized(pid: pid)
            }
            WindowSwitchAX.setFrontmost(pid: pid)
        }, then: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishActivation(pid: pid, allWindows: window == nil) }
            }
        })
    }

    private func finishActivation(pid: Int32, allWindows: Bool) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        if !app.isActive {
            // 切到具体窗口时不带上同一应用的其他窗口。
            app.activate(options: allWindows ? [.activateAllWindows] : [])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard !app.isTerminated, !app.isActive, let url = app.bundleURL else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        }
    }
}
