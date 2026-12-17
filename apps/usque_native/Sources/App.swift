import AppKit
import SwiftUI
import Combine

@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = Store()
    private var window: NSWindow!
    private var tray: NSStatusItem!
    private var subscription: AnyCancellable?
    private var rateSubscription: AnyCancellable?
    private var quitting = false
    private var menuLanguage: AppLanguage?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if UI_CHECK
        observePreferences()
        renderFixtures(store: store)
        exit(0)
        #else
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            other.activate(options: [.activateAllWindows])
            exit(0)
        }
        installTray()
        observePreferences()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1216, height: 850),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Usque Native"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.contentView = NSHostingView(rootView: Shell(store: store))
        window.minSize = NSSize(width: 976, height: 616)
        window.center()
        window.setFrameAutosaveName("UsqueNativeMain")
        NotificationCenter.default.addObserver(self, selector: #selector(updateVisibility),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        show()
        updateVisibility()
        store.start()
        #endif
    }

    @objc private func updateVisibility() {
        store.monitor.visible = window.occlusionState.contains(.visible)
    }

    private func observePreferences() {
        applyPreferences()
        NotificationCenter.default.addObserver(self, selector: #selector(applyPreferences),
            name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
    }

    @objc private func applyPreferences() {
        if menuLanguage != AppLanguage.current {
            menuLanguage = AppLanguage.current
            installMenu()
        }
        let choice = UserDefaults.standard.integer(forKey: "appearance")
        let next: NSAppearance? = choice == 0 ? nil : NSAppearance(named: choice == 1 ? .aqua : .darkAqua)
        if NSApp.appearance?.name != next?.name { NSApp.appearance = next }
    }

    @objc private func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func settings() { store.section = .preferences; show() }
    @objc private func toggle() { store.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    private func installMenu() {
        let bar = NSMenu()
        let app = NSMenu()
        bar.addItem(withTitle: "Usque Native", action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: L("关于 Usque Native"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: L("偏好设置…"), action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: L("隐藏 Usque Native"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: L("退出 Usque Native"), action: #selector(quit), keyEquivalent: "q").target = self

        let edit = NSMenu(title: L("编辑"))
        bar.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        for (title, action, shortcut) in [(L("撤销"), "undo:", "z"), (L("剪切"), "cut:", "x"),
            (L("复制"), "copy:", "c"), (L("粘贴"), "paste:", "v"), (L("全选"), "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: shortcut)
        }
        let view = NSMenu(title: L("窗口"))
        bar.addItem(withTitle: view.title, action: nil, keyEquivalent: "").submenu = view
        view.addItem(withTitle: L("显示主窗口"), action: #selector(show), keyEquivalent: "0").target = self
        view.addItem(withTitle: L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        view.addItem(withTitle: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = bar
    }

    private func installTray() {
        tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        tray.menu = NSMenu()
        tray.menu?.delegate = self
        subscription = store.$session.map(\.connected).removeDuplicates().sink { [weak self] connected in
            self?.tray.button?.image = TrayIcon.image(connected: connected)
            self?.tray.button?.toolTip = "Usque Native"
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        rateSubscription = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Usque · " + store.session.label, action: nil, keyEquivalent: "").isEnabled = false
        let rate = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        rate.isEnabled = false
        rateSubscription = store.$session.map(\.menuRate).removeDuplicates().sink { [weak rate] title in
            rate?.title = title
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: L("显示主窗口"), action: #selector(show), keyEquivalent: "").target = self
        let action = menu.addItem(withTitle: store.actionTitle, action: #selector(toggle), keyEquivalent: "")
        action.target = self
        action.isEnabled = !store.busy && !store.starting && store.session.phase != 8
        menu.addItem(withTitle: L("偏好设置…"), action: #selector(settings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("退出 Usque Native"), action: #selector(quit), keyEquivalent: "").target = self
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        guard !store.busy, window?.attachedSheet == nil else { show(); NSSound.beep(); return .terminateCancel }
        quitting = true
        Task {
            do {
                try await store.stop()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                quitting = false
                sender.reply(toApplicationShouldTerminate: false)
                show()
                store.message(L("引擎未确认退出，请检查连接状态。"), error: true)
                store.start()
            }
        }
        return .terminateLater
    }
}
