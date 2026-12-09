import AppKit
import IOKit.hid
import ServiceManagement
import UserNotifications

// MARK: - Command line helpers
//
//   --once               print one reading for every supported device and exit
//   --unregister-login   remove the app from Login Items and exit (for uninstalling)

if CommandLine.arguments.contains("--once") {
    for spec in allDevices {
        let text: String
        switch HID.read(spec) {
        case .percent(let p): text = "\(p)%"
        case .asleep: text = "asleep or off"
        case .notConnected: text = "receiver not connected"
        case .failed(let message): text = "error: \(message)"
        }
        print("\(spec.name): \(text)")
    }
    exit(0)
}

if CommandLine.arguments.contains("--unregister-login") {
    do {
        try SMAppService.mainApp.unregister()
        print("removed from Login Items")
    } catch {
        print("nothing to remove (\(error.localizedDescription))")
    }
    exit(0)
}

// MARK: - Per-device state

final class DeviceState {
    let spec: BatteryDevice
    let item: NSStatusItem
    var reading: Reading = .notConnected
    var lastPercent: Int?
    var lastPercentDate: Date?
    var notifiedLevel = 0  // 0 none, 1 low, 2 critical

    init(spec: BatteryDevice) {
        self.spec = spec
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "device.\(spec.id)"
        item.isVisible = false
    }

    private var enabledKey: String { "enabled.\(spec.id)" }

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? spec.enabledByDefault }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let pollInterval: TimeInterval = 30
    /// Devices doze off when idle; keep the item up this long after the last good reading.
    private let asleepGrace: TimeInterval = 10 * 60
    /// How long the placeholder item stays up after the app is opened by hand with nothing connected.
    private let reopenGrace: TimeInterval = 60
    private let lowThreshold = 20
    private let criticalThreshold = 10

    private var devices: [DeviceState] = []
    /// Shown only when no device item is visible but the user needs something to click.
    private let placeholder = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var forceVisibleUntil: Date?
    private var openMenu: NSMenu?

    private let hidQueue = DispatchQueue(label: "ajazz-battery-monitor.hid")
    private var hotplugManager: IOHIDManager?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        devices = allDevices.map(DeviceState.init)
        for state in devices { state.item.menu = makeMenu() }

        placeholder.autosaveName = "placeholder"
        placeholder.isVisible = false
        let image = NSImage(systemSymbolName: "battery.50percent", accessibilityDescription: "Ajazz Battery Monitor")
        image?.isTemplate = true
        placeholder.button?.image = image
        placeholder.menu = makeMenu()

        watchReceivers()
        enableLoginOnFirstRun()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        render()
        refresh()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refresh), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// Opening the app again (Launchpad, Spotlight, Finder) while it is running hidden:
    /// show the placeholder for a moment so there is something to click.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        forceVisibleUntil = Date().addingTimeInterval(reopenGrace)
        render()
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + reopenGrace + 1) { [weak self] in self?.render() }
        return false
    }

    // MARK: Reading

    @objc private func refresh() {
        let specs = devices.filter(\.enabled).map(\.spec)
        hidQueue.async { [weak self] in
            for spec in specs {
                let reading = HID.read(spec)
                DispatchQueue.main.async { self?.apply(reading, to: spec.id) }
            }
        }
    }

    private func apply(_ reading: Reading, to id: String) {
        guard let state = devices.first(where: { $0.spec.id == id }) else { return }
        state.reading = reading
        if case .percent(let p) = reading {
            state.lastPercent = p
            state.lastPercentDate = Date()
            notifyIfNeeded(state, percent: p)
        }
        render()
    }

    /// Refresh the moment a receiver is plugged in or pulled out, instead of waiting for the timer.
    private func watchReceivers() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(manager, allDevices.flatMap(\.matching) as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let changed: IOHIDDeviceCallback = { context, _, _, _ in
            guard let context else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            me.refresh()
            // A receiver needs a moment after plug-in before the wireless link is up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { me.refresh() }
        }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, changed, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, changed, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hotplugManager = manager
    }

    // MARK: Rendering

    private func isLive(_ state: DeviceState) -> Bool {
        if case .percent = state.reading { return true }
        return false
    }

    private func shouldShow(_ state: DeviceState, now: Date) -> Bool {
        guard state.enabled else { return false }
        switch state.reading {
        case .percent:
            return true
        case .asleep:
            return state.lastPercentDate.map { now.timeIntervalSince($0) < asleepGrace } ?? false
        case .notConnected, .failed:
            return false
        }
    }

    private func render() {
        let now = Date()
        var anyVisible = false

        for state in devices {
            let visible = shouldShow(state, now: now)
            anyVisible = anyVisible || visible
            if state.item.isVisible != visible { state.item.isVisible = visible }
            guard visible, let button = state.item.button else { continue }

            let live = isLive(state)
            let symbol = live ? state.spec.kind.symbol : state.spec.kind.symbol.replacingOccurrences(of: ".fill", with: "")
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: state.spec.name)
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.toolTip = statusText(state, now: now)

            var color = NSColor.labelColor
            if !live {
                color = .secondaryLabelColor
            } else if let p = state.lastPercent {
                if p <= criticalThreshold { color = .systemRed } else if p <= lowThreshold { color = .systemOrange }
            }
            button.attributedTitle = NSAttributedString(
                string: " " + (state.lastPercent.map { "\($0)%" } ?? "–"),
                attributes: [
                    .foregroundColor: color,
                    .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                ])
        }

        // Nothing to show: stay out of the menu bar, unless the user just opened the app
        // by hand or has switched every device off (otherwise there is no way back in).
        let forced = forceVisibleUntil.map { now < $0 } ?? false
        let noneEnabled = !devices.contains(where: \.enabled)
        let showPlaceholder = !anyVisible && (forced || noneEnabled)
        if placeholder.isVisible != showPlaceholder { placeholder.isVisible = showPlaceholder }

        if let openMenu { populate(openMenu) }
    }

    private func statusText(_ state: DeviceState, now: Date) -> String {
        let name = state.spec.name
        func ago(_ date: Date) -> String {
            if now.timeIntervalSince(date) < 5 { return "just now" }
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            return formatter.localizedString(for: date, relativeTo: now)
        }
        switch state.reading {
        case .percent(let p):
            return "\(name): \(p)%" + (state.lastPercentDate.map { "  (updated \(ago($0)))" } ?? "")
        case .asleep:
            if let p = state.lastPercent, let date = state.lastPercentDate {
                return "\(name): asleep or off, last \(p)% \(ago(date))"
            }
            return "\(name): asleep or off"
        case .notConnected:
            return "\(name): receiver not connected"
        case .failed(let message):
            return "\(name): error, \(message)"
        }
    }

    // MARK: Menu

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        if openMenu === menu { openMenu = nil }
    }

    private func populate(_ menu: NSMenu) {
        let now = Date()
        menu.removeAllItems()

        let enabled = devices.filter(\.enabled)
        if enabled.isEmpty {
            menu.addItem(NSMenuItem(title: "No devices enabled", action: nil, keyEquivalent: ""))
        }
        for state in enabled {
            menu.addItem(NSMenuItem(title: statusText(state, now: now), action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())

        let devicesItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for state in devices {
            var title = state.spec.name
            if let note = state.spec.note { title += "  (\(note))" }
            let item = NSMenuItem(title: title, action: #selector(toggleDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = state.spec.id
            item.state = state.enabled ? .on : .off
            submenu.addItem(item)
        }
        devicesItem.submenu = submenu
        menu.addItem(devicesItem)

        menu.addItem(withTitle: "Refresh Now", action: #selector(refresh), keyEquivalent: "r").target = self
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit Ajazz Battery Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let state = devices.first(where: { $0.spec.id == id }) else { return }
        state.enabled.toggle()
        if !state.enabled {
            state.reading = .notConnected
            state.lastPercent = nil
            state.lastPercentDate = nil
            state.notifiedLevel = 0
        }
        render()
        refresh()
    }

    // MARK: Notifications

    private func notifyIfNeeded(_ state: DeviceState, percent: Int) {
        let level = percent <= criticalThreshold ? 2 : (percent <= lowThreshold ? 1 : 0)
        if percent > lowThreshold + 5 { state.notifiedLevel = 0 }
        guard level > state.notifiedLevel else { return }
        state.notifiedLevel = level

        let content = UNMutableNotificationContent()
        content.title = level == 2 ? "\(state.spec.name) battery critical" : "\(state.spec.name) battery low"
        content.body = "\(state.spec.name) is at \(percent)%. Time to charge."
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "low-\(state.spec.id)-\(level)", content: content, trigger: nil))
    }

    // MARK: Login item

    /// Once installed in /Applications, start at login by default. Only done once,
    /// so switching it off in the menu sticks.
    private func enableLoginOnFirstRun() {
        let key = "didSetUpLoginItem"
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change Launch at Login"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
