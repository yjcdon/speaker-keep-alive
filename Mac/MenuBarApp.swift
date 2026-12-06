import AppKit
import Carbon
import ServiceManagement
import os

@main
@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let devices = AudioDevices()
    private let logger = Logger(subsystem: "com.yjcdon.speaker-keep-alive", category: "keep-alive")
    private let selectedDevicesKey = "selectedPlaybackDevices"
    private let alwaysShowKey = "alwaysShowMenuBarItem"
    private var outputs: [BluetoothOutput] = []
    private var streams: [String: SilentOutput] = [:]
    private var statusItem: NSStatusItem?
    private var retryTimer: Timer?
    private var retryDelay: TimeInterval = 2
    private var paused = false
    private var sleeping = false
    private var manuallyShown = false
    private var alwaysShow: Bool { UserDefaults.standard.bool(forKey: alwaysShowKey) }
    private var selectedDevices: [String: String] {
        UserDefaults.standard.dictionary(forKey: selectedDevicesKey) as? [String: String] ?? [:]
    }
    private lazy var runningIcon = menuIcon()
    private lazy var pausedIcon: NSImage? = {
        guard let runningIcon else { return nil }
        let image = NSImage(size: runningIcon.size, flipped: false) { rect in
            runningIcon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.5)
            return true
        }
        image.isTemplate = true
        return image
    }()

    static func main() {
        let app = NSApplication.shared
        let delegate = MenuBarApp()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        devices.onChange = { [weak self] restarted in self?.refresh(afterRestart: restarted) }
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        retryTimer?.invalidate()
        devices.onChange = nil
        devices.stopWatching()
        stopStreams()
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue != keyAELaunchedAsLogInItem {
            showDisconnectedMenu()
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showDisconnectedMenu()
        return false
    }

    /// Makes the normal menu available on demand while there is no Bluetooth output.
    private func showDisconnectedMenu() {
        guard outputs.isEmpty else { return }
        manuallyShown = true
        updateStatusItem()
    }

    @objc private func willSleep(_ notification: Notification) {
        sleeping = true
        retryTimer?.invalidate()
        stopStreams()
    }

    @objc private func didWake(_ notification: Notification) {
        sleeping = false
        refresh()
    }

    /// Runs a separate stream for each checked, connected output and keeps other devices idle.
    private func refresh(afterRestart: Bool = false) {
        retryTimer?.invalidate()
        retryTimer = nil
        if afterRestart { stopStreams() }
        do {
            outputs = try devices.scan(afterRestart: afterRestart)
        } catch {
            outputs = []
            stopStreams()
            retry("Could not read audio devices: \(error)")
            updateStatusItem()
            return
        }
        if !outputs.isEmpty { manuallyShown = false }

        let selection = selectedDevices
        let wanted = sleeping || paused ? [] : outputs.filter { selection[$0.uid] != nil }
        for uid in Array(streams.keys) {
            let deviceID = streams[uid]?.device.id
            if !wanted.contains(where: { $0.uid == uid && $0.id == deviceID }) {
                stopStream(for: uid)
            }
        }
        var failure: Error?
        for output in wanted where streams[output.uid] == nil {
            do {
                streams[output.uid] = try SilentOutput(device: output)
                logger.notice("Started silent output on \(output.name, privacy: .private)")
            } catch {
                failure = error
            }
        }
        if let failure {
            retry("Could not start a silent output: \(failure)")
        } else {
            retryDelay = 2
        }
        updateStatusItem()
    }

    private func stopStream(for uid: String) {
        guard let stream = streams.removeValue(forKey: uid) else { return }
        logger.notice("Stopped silent output on \(stream.device.name, privacy: .private)")
    }

    private func stopStreams() {
        for uid in Array(streams.keys) { stopStream(for: uid) }
    }

    /// Backs off repeated audio failures and logs once until a scan or playback succeeds.
    private func retry(_ message: String) {
        guard !sleeping else { return }
        if retryDelay == 2 { logger.error("\(message, privacy: .public)") }
        retryTimer = Timer.scheduledTimer(withTimeInterval: retryDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        retryDelay = min(retryDelay * 2, 30)
    }

    private func updateStatusItem() {
        guard !outputs.isEmpty || alwaysShow || manuallyShown else {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
                logger.notice("Removed menu bar item")
            }
            return
        }

        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            item.menu = menu
            statusItem = item
            logger.notice("Added menu bar item")
        }
        if let button = statusItem?.button {
            button.image = streams.isEmpty ? pausedIcon : runningIcon
            button.title = button.image == nil ? "音箱保活" : ""
            button.toolTip = "音箱静音保活 · \(statusText)"
            button.setAccessibilityLabel("音箱静音保活，\(statusText)")
        }
    }

    private var statusText: String {
        if outputs.isEmpty { return "等待蓝牙音频设备连接" }
        if paused { return "已暂停" }
        if !streams.isEmpty { return "静音流正在运行" }
        let selection = selectedDevices
        if selection.isEmpty { return "请选择保活设备" }
        return outputs.contains { selection[$0.uid] != nil } ? "正在尝试播放静音" : "等待所选设备连接"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let selection = selectedDevices
        if outputs.isEmpty { menu.addItem(label("等待蓝牙音频设备连接")) }
        for output in outputs {
            let selected = selection[output.uid] != nil
            let retrying = selected && !paused && !sleeping && streams[output.uid] == nil
            let item = action(retrying ? "\(output.name)（正在重试）" : output.name, #selector(toggleDevice))
            item.representedObject = output.uid
            item.state = selected ? .on : .off
            menu.addItem(item)
        }
        let connectedUIDs = Set(outputs.map(\.uid))
        for (uid, name) in selection.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending })
            where !connectedUIDs.contains(uid) {
            let item = action("\(name)（未连接）", #selector(toggleDevice))
            item.representedObject = uid
            item.state = .on
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let pauseItem = action(paused ? "继续保活" : "暂停保活", #selector(togglePause))
        pauseItem.isEnabled = !selection.isEmpty || paused
        menu.addItem(pauseItem)
        let alwaysShowItem = action("始终显示图标", #selector(toggleAlwaysShow))
        alwaysShowItem.state = alwaysShow ? .on : .off
        menu.addItem(alwaysShowItem)
        let loginStatus = SMAppService.mainApp.status
        let loginItem = action(loginStatus == .requiresApproval ? "在系统设置中允许登录时启动…" : "登录时启动",
                               #selector(toggleLoginItem))
        loginItem.state = loginStatus == .enabled ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(action("退出", #selector(quit), key: "q"))
    }

    private func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    private func menuIcon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "speaker-menu", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }

    @objc private func toggleDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        var selection = selectedDevices
        if selection.removeValue(forKey: uid) == nil {
            guard let output = outputs.first(where: { $0.uid == uid }) else { return }
            selection[uid] = output.name
        }
        UserDefaults.standard.set(selection, forKey: selectedDevicesKey)
        refresh()
    }

    @objc private func togglePause() {
        paused.toggle()
        refresh()
    }

    @objc private func toggleAlwaysShow() {
        UserDefaults.standard.set(!alwaysShow, forKey: alwaysShowKey)
        manuallyShown = false
        updateStatusItem()
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch {
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            let alert = NSAlert(error: error)
            alert.messageText = "无法更改登录时启动"
            NSApp.activate()
            alert.runModal()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
