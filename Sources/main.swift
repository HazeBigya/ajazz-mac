import AppKit
import IOKit.hid
import ServiceManagement
import UserNotifications

// MARK: - Command line helpers
//
//   --once               print one reading for every supported device and exit
//   --register-login     add the app to Login Items and exit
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

if CommandLine.arguments.contains("--register-login") {
    do {
        try SMAppService.mainApp.register()
        print("added to Login Items")
    } catch {
        print("could not add (\(error.localizedDescription))")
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

    private let hidQueue = DispatchQueue(label: "ajazz-for-mac.hid")
    private var hotplugManager: IOHIDManager?
    private var timer: Timer?

    // Dock screen (AJ159 Apex)
    private var dockWindow: DockScreenWindowController?
    private var keyboardWindow: DockScreenWindowController?
    private let clockSyncInterval: TimeInterval = 60 * 60
    private var lastClockSync: Date?  // only touched on hidQueue
    private let autoClockKey = "autoSyncDockClock"
    private var autoClock: Bool {
        get { UserDefaults.standard.object(forKey: autoClockKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: autoClockKey) }
    }
    // Custom dock picture: the dock only shows it while it gets a heartbeat about
    // once a second, and forgets it when the heartbeat stops (sleep, unplug, quit).
    private var hasPicture = DockScreen.savedPictureInfo() != nil
    private var heartbeatTimer: Timer?
    private var heartbeatPending = false   // main thread
    private var pictureLive = false        // hidQueue: the dock currently holds our picture
    private var lastUploadFailure: Date?   // hidQueue
    private let uploadRetryDelay: TimeInterval = 60
    private var dockShownPercent: Int?     // hidQueue: battery level currently drawn on the dock
    private var lastDockStatus: [UInt8] = []  // hidQueue: last status frame, for logging changes
    // The dock shows its own charging animation when the mouse is put on it, and
    // any upload would cover it. The status report has no charging flag, but the
    // level only rises while charging, so: rising -> leave the dock alone; first
    // drop (mouse lifted and in use) -> update again.
    private var lastSeenPercent: Int?      // hidQueue
    private var chargingLikely = false     // hidQueue
    private var lastBandUpdate: Date?      // hidQueue
    /// Each band update flashes the dock's loading screen, so limit how often it happens.
    private let bandUpdateInterval: TimeInterval = 120

    /// Battery level to draw on the dock picture, or nil for none.
    private var overlayPercent: Int? {
        guard DockScreen.overlayEnabled else { return nil }
        return devices.first(where: { $0.spec.id == "aj159-apex" })?.lastPercent
    }

    private var dockDeviceEnabled: Bool {
        devices.first(where: { $0.spec.id == "aj159-apex" })?.enabled ?? false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.trim()
        Log.write("launch, saved picture: \(DockScreen.savedPictureInfo()?.name ?? "none")")
        devices = allDevices.map(DeviceState.init)
        for state in devices { state.item.menu = makeMenu() }

        placeholder.autosaveName = "placeholder"
        placeholder.isVisible = false
        let image = NSImage(systemSymbolName: "battery.50percent", accessibilityDescription: "Ajazz for Mac")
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

        let beat = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.heartbeatTick() }
        beat.tolerance = 0.2
        RunLoop.main.add(beat, forMode: .common)
        heartbeatTimer = beat

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func wokeUp() {
        Log.write("mac woke")
        hidQueue.async { [weak self] in
            self?.lastClockSync = nil  // re-sync the dock clock after sleep
            self?.pictureLive = false  // the dock dropped the picture while the Mac slept
            self?.lastUploadFailure = nil
        }
        refresh()
    }

    private func heartbeatTick() {
        guard hasPicture, dockDeviceEnabled, !heartbeatPending else { return }
        heartbeatPending = true
        let percent = overlayPercent
        hidQueue.async { [weak self] in
            guard let self else { return }
            do {
                let status = Array(try DockScreen.heartbeat().prefix(16))
                if let p = percent {
                    if let last = self.lastSeenPercent, p != last {
                        let charging = p > last
                        if charging != self.chargingLikely {
                            Log.write(charging ? "battery rising (\(last)->\(p)%): charging, leaving dock alone"
                                               : "battery dropping (\(last)->\(p)%): in use, updating dock again")
                        }
                        self.chargingLikely = charging
                    }
                    self.lastSeenPercent = p
                }
                if status != self.lastDockStatus {
                    Log.write("dock status " + status.map { String(format: "%02x", $0) }.joined(separator: " "))
                    self.lastDockStatus = status
                }
                let mayRetry = self.lastUploadFailure.map { Date().timeIntervalSince($0) > self.uploadRetryDelay } ?? true
                if !self.pictureLive, mayRetry, let saved = DockScreen.loadSavedFrames() {
                    // Full send. The battery overlay is drawn on still pictures only.
                    let still = saved.frames.count == 1
                    let frames = still ? [DockScreen.compose(background: saved.frames[0], percent: percent)] : saved.frames
                    Log.write("upload start (\(frames.count) frame(s), battery \(still ? percent.map { "\($0)%" } ?? "off" : "off"))")
                    let start = Date()
                    do {
                        try DockScreen.upload(frames: frames, delayMs: saved.delayMs) { _ in }
                        self.pictureLive = true
                        self.lastUploadFailure = nil
                        self.dockShownPercent = still ? percent : nil
                        self.lastBandUpdate = Date()
                        Log.write(String(format: "upload done in %.1fs", Date().timeIntervalSince(start)))
                    } catch {
                        self.lastUploadFailure = Date()
                        Log.write("upload failed: \(error.localizedDescription)")
                    }
                } else if self.pictureLive, !self.chargingLikely, percent != self.dockShownPercent,
                          self.lastBandUpdate.map({ Date().timeIntervalSince($0) > self.bandUpdateInterval }) ?? true,
                          let saved = DockScreen.loadSavedFrames(), saved.frames.count == 1 {
                    // Battery changed: re-send only the bottom band.
                    let frame = DockScreen.compose(background: saved.frames[0], percent: percent)
                    let band = DockScreen.extract(frame, region: DockScreen.batteryRegion)
                    do {
                        try DockScreen.upload(frames: [band], delayMs: 0, region: DockScreen.batteryRegion) { _ in }
                        self.dockShownPercent = percent
                        Log.write("battery band updated: \(percent.map { "\($0)%" } ?? "off")")
                    } catch {
                        Log.write("battery band update failed: \(error.localizedDescription)")
                    }
                    self.lastBandUpdate = Date()
                }
            } catch {
                if self.pictureLive { Log.write("heartbeat failed: \(error.localizedDescription)") }
                self.pictureLive = false  // dock gone; it will need the picture again
            }
            DispatchQueue.main.async { self.heartbeatPending = false }
        }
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
        let syncClock = autoClock && dockDeviceEnabled
        hidQueue.async { [weak self] in
            if syncClock, let self {
                let due = self.lastClockSync.map { Date().timeIntervalSince($0) > self.clockSyncInterval } ?? true
                if due, (try? DockScreen.syncClock()) != nil {
                    self.lastClockSync = Date()
                    Log.write("dock clock synced")
                }
            }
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
            Log.write("receiver plugged in or removed")
            me.hidQueue.async {
                me.lastClockSync = nil  // a freshly plugged dock needs the time
                me.pictureLive = false  // and the picture
                me.lastUploadFailure = nil
            }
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

        if dockDeviceEnabled {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Dock Screen…", action: #selector(openDockScreen), keyEquivalent: "d").target = self
            let clock = NSMenuItem(title: "Keep Dock Clock in Sync", action: #selector(toggleAutoClock), keyEquivalent: "")
            clock.target = self
            clock.state = autoClock ? .on : .off
            menu.addItem(clock)
            menu.addItem(.separator())
        }

        if KeyboardScreen.isConnected {
            menu.addItem(withTitle: "Keyboard Screen…", action: #selector(openKeyboardScreen), keyEquivalent: "k").target = self
            menu.addItem(.separator())
        }

        menu.addItem(withTitle: "Refresh Now", action: #selector(refresh), keyEquivalent: "r").target = self
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit Ajazz for Mac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// Both screen windows can upload to the dock (directly or via "also"), so both
    /// tell the app when the saved dock picture changed.
    private func makeScreenWindow(_ target: DockScreenWindowController.Target) -> DockScreenWindowController {
        let controller = DockScreenWindowController(hidQueue: hidQueue, target: target)
        controller.onPictureChanged = { [weak self] justUploaded in
            guard let self else { return }
            self.hasPicture = DockScreen.savedPictureInfo() != nil
            self.hidQueue.async {
                self.pictureLive = justUploaded
                self.lastUploadFailure = nil
                self.dockShownPercent = nil  // the window uploads the plain picture
                self.lastBandUpdate = nil    // so draw the battery on it right away
            }
        }
        controller.onOverlayChanged = { [weak self] in
            guard let self else { return }
            self.hidQueue.async { self.lastBandUpdate = nil }
        }
        return controller
    }

    @objc private func openDockScreen() {
        if dockWindow == nil { dockWindow = makeScreenWindow(.dock) }
        NSApp.activate(ignoringOtherApps: true)
        dockWindow?.showWindow(nil)
        dockWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openKeyboardScreen() {
        if keyboardWindow == nil { keyboardWindow = makeScreenWindow(.keyboard) }
        NSApp.activate(ignoringOtherApps: true)
        keyboardWindow?.showWindow(nil)
        keyboardWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleAutoClock() {
        autoClock.toggle()
        if autoClock {
            hidQueue.async { [weak self] in self?.lastClockSync = nil }
            refresh()
        }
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
