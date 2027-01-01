import AppKit
import Combine
import SwiftUI

@main @MainActor
enum DesktopApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    static func requestQuit() {
        // AppKit waits in a nested event loop for terminateLater. Enter it
        // outside the main dispatch queue so the shutdown task can drain.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0, inModes: [.common])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var model: DesktopModel?
    private let navigation = Navigation()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var window: NSWindow?
    private var subscription: AnyCancellable?
    private var refresh: Task<Void, Never>?
    private var signalSources: [DispatchSourceSignal] = []
    private var shuttingDown = false
    private var display = StatusDisplay(rawValue: UserDefaults.standard.string(forKey: "statusDisplay") ?? "") ?? .icon

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let files = FileManager.default
            let env = ProcessInfo.processInfo.environment
            let isolated = env["VSR_DESKTOP_STATE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            let state = try isolated ?? files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true).appendingPathComponent("vSR Desktop")
            let home = isolated?.appendingPathComponent(".codex")
                ?? env["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? files.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            guard let resources = Bundle.main.resourceURL else { throw DesktopError("无法定位应用资源。") }
            let model = try DesktopModel(resources: resources, state: state, codexHome: home)
            self.model = model
            installMenus()
            installStatusItem(model, resources: resources)
            installWindow(model)
            show(.overview)
            refresh = Task {
                if model.settings.startOnOpen, !model.settings.models.isEmpty { await model.toggleGateway() }
                while !Task.isCancelled {
                    await model.refresh()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler { DesktopApp.requestQuit() }
                source.resume()
                signalSources.append(source)
            }
        } catch {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开 vSR Desktop"
            alert.informativeText = DesktopModel.message(error)
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func installWindow(_ model: DesktopModel) {
        let window = DesktopSplitController.make(model: model, navigation: navigation)
        window.delegate = self
        window.setFrameAutosaveName("VSRDesktopWindow")
        self.window = window
    }

    @objc private func toggleSidebar() {
        (window?.contentViewController as? NSSplitViewController)?.toggleSidebar(nil)
    }

    private func installStatusItem(_ model: DesktopModel, resources: URL) {
        let icon = NSImage(contentsOf: resources.appendingPathComponent("dist/favicon.svg"))
            ?? NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "vSR Desktop")
        icon?.size = NSSize(width: 17, height: 17)
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.setAccessibilityLabel("vSR Desktop")
        popover.behavior = .transient
        let selection = Binding(get: { [weak self] in self?.display ?? .icon }, set: { [weak self] next in
            self?.display = next
            UserDefaults.standard.set(next.rawValue, forKey: "statusDisplay")
            self?.updateStatus()
        })
        let panel = StatusView(model: model, display: selection) { [weak self] page in self?.show(page) }
        popover.contentViewController = NSHostingController(rootView: panel)
        subscription = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateStatus() }
        }
        updateStatus()
    }

    private func updateStatus() {
        guard let model else { return }
        let label = display.title(model)
        let tip = "vSR Desktop · \(model.phase.rawValue) · \(model.settings.title(for: .desktop))"
        if item.button?.title != label { item.button?.title = label }
        if item.button?.toolTip != tip { item.button?.toolTip = tip }
    }

    @objc private func togglePopover() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func show(_ page: Page) {
        popover.performClose(nil)
        if navigation.edit == nil { navigation.open(page) }
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model?.refreshClients()
    }

    @objc private func showMainWindow() { show(.overview) }

    @objc private func openPanel() { item.button?.performClick(nil) }

    private func installMenus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            bar.addItem(item)
            return submenu
        }
        let app = menu("vSR Desktop")
        app.addItem(withTitle: "关于 vSR Desktop", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 vSR Desktop", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 vSR Desktop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = menu("编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let view = menu("显示")
        let sidebar = view.addItem(withTitle: "显示或隐藏侧边栏", action: #selector(toggleSidebar), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        sidebar.target = self
        let window = menu("窗口")
        window.addItem(withTitle: "主窗口", action: #selector(showMainWindow), keyEquivalent: "1").target = self
        window.addItem(withTitle: "状态栏面板", action: #selector(openPanel), keyEquivalent: "P").target = self
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = window
        NSApp.mainMenu = bar
    }

    func windowWillClose(_ notification: Notification) {
        if !shuttingDown { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { show(navigation.page) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if !shuttingDown {
            shuttingDown = true
            refresh?.cancel()
            Task {
                await model.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

@MainActor
final class DesktopSplitController: NSSplitViewController, NSToolbarDelegate {
    private let sidebarItem = NSToolbarItem.Identifier("DesktopSidebar")

    static func make(model: DesktopModel, navigation: Navigation) -> NSWindow {
        let split = DesktopSplitController()
        let sidebar = NSHostingController(rootView: Sidebar(model: model, navigation: navigation))
        let detail = NSHostingController(rootView: DesktopView(model: model, navigation: navigation))
        sidebar.sizingOptions = []
        detail.sizingOptions = []
        let source = NSSplitViewItem(sidebarWithViewController: sidebar)
        source.minimumThickness = 180
        source.maximumThickness = 284
        source.preferredThicknessFraction = 0.21
        source.canCollapse = true
        split.addSplitViewItem(source)
        let content = NSSplitViewItem(viewController: detail)
        content.minimumThickness = 396
        split.addSplitViewItem(content)

        let window = NSWindow(contentViewController: split)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "vSR Desktop"
        window.isReleasedWhenClosed = false
        let toolbar = NSToolbar(identifier: "Desktop")
        toolbar.delegate = split
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        toolbar.isVisible = true
        window.contentMinSize = NSSize(width: 680, height: 480)
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1130, height: 730)
        window.setContentSize(NSSize(width: min(1080, screen.width * 0.85), height: min(740, screen.height * 0.85)))
        window.center()
        return window
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [sidebarItem, .sidebarTrackingSeparator]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == sidebarItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "显示或隐藏侧边栏"
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.label)
        item.toolTip = item.label
        item.target = self
        item.action = #selector(toggleSidebar(_:))
        return item
    }
}
