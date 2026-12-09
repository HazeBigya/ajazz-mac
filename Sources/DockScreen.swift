import AppKit
import ImageIO
import IOKit.hid

// MARK: - AJ159 Apex charging dock screen
//
// The dock of the AJ159 Apex ("AJAZZ 2.4G 8K", 3151:5007) has a 128x128 colour
// TFT. It is driven over the same vendor collection as the battery read
// (usage page 0xFFFF, usage 2) with 64-byte feature reports. Every command
// carries a checksum at byte 7: 255 - (sum of bytes 0..6 & 0xFF).
//
// Clock (0x28): sets the dock's real-time clock. Nothing is stored in flash.
//   [28 00 00 00 00 00 00 ck | yearHi yearLo month day hour minute second]
//
// Firmware version (0xAD): reply [AD lo hi ...], e.g. AD 04 01 = v1.04.
//
// Image / animation upload (writes the dock's flash):
//   1. Handshake 0xA5 [A5 0 frames delay lenLo lenHi 0 ck | left top right bottom]
//      repeated until the reply has byte 1 == 1 (ready).
//   2. For each frame, 586 chunks of 56 bytes:
//      [25 frame frames delay idxLo idxHi len ck | 56 data bytes]
//   Pixels are RGB565, big-endian, column by column.
//
// Sources: Ajazz vendor driver code (setOLEDClock, getTFTLCDDataRGBImg,
// setTFTLCDDataRGBImg), alejpaa/open-ajazz PROTOCOL.md, and
// Aiacos/ajazz-control-center (hardware capture of the clock packet).

enum DockScreen {
    static let side = 128
    static let frameBytes = side * side * 2  // 32768
    static let chunkSize = 56
    static let maxFrames = 30
    static let matching = HID.match(vendor: 0x3151, product: 0x5007, usagePage: 0xFFFF, usage: 2)

    enum DockError: LocalizedError {
        case notConnected, write(IOReturn), read(IOReturn), notReady
        var errorDescription: String? {
            switch self {
            case .notConnected: return "The AJ159 Apex dock is not connected."
            case .write(let r): return "Writing to the dock failed (\(HID.hex(r)))."
            case .read(let r): return "Reading from the dock failed (\(HID.hex(r)))."
            case .notReady: return "The dock screen did not get ready for an upload. Nothing was written."
            }
        }
    }

    // MARK: Low level

    // One kept-open connection, so the once-a-second heartbeat does not set up
    // a new HID session every time. Dropped on any error and reopened on the
    // next call (covers unplug/replug). Callers must use a single serial queue.
    private static var openManager: IOHIDManager?
    private static var openDevice: IOHIDDevice?

    private static func closeDock() {
        if let manager = openManager { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
        openManager = nil
        openDevice = nil
    }

    private static func withDock<T>(_ body: (IOHIDDevice) throws -> T) throws -> T {
        if openDevice == nil {
            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
            IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            guard let device = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first else {
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
                throw DockError.notConnected
            }
            openManager = manager
            openDevice = device
        }
        do {
            return try body(openDevice!)
        } catch {
            closeDock()
            throw error
        }
    }

    private static func packet(_ head: [UInt8]) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 64)
        p.replaceSubrange(0..<head.count, with: head)
        return p
    }

    private static func sign(_ p: inout [UInt8]) {
        p[7] = UInt8(255 - (p[0..<7].reduce(0) { $0 + Int($1) } & 0xFF))
    }

    private static func send(_ device: IOHIDDevice, _ p: [UInt8]) throws {
        let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, p, p.count)
        guard r == kIOReturnSuccess else { throw DockError.write(r) }
    }

    private static func receive(_ device: IOHIDDevice) throws -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 64)
        var n = b.count
        let r = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, &b, &n)
        guard r == kIOReturnSuccess else { throw DockError.read(r) }
        return b
    }

    // MARK: Commands

    static var isConnected: Bool {
        (try? withDock { _ in true }) ?? false
    }

    static func firmwareVersion() throws -> String {
        try withDock { device in
            var p = packet([0xAD])
            sign(&p)
            try send(device, p)
            usleep(60_000)
            let r = try receive(device)
            guard r[0] == 0xAD else { return "unknown" }
            return String(format: "%d.%02d", r[2], r[1])
        }
    }

    /// The "driver is running" heartbeat (same 0xF7 poll as the battery read).
    /// The dock only keeps showing an uploaded picture while this arrives about
    /// once a second; without it the screen falls back to its default, and the
    /// picture has to be uploaded again.
    /// Sends the poll and reads the status back, exactly like the battery read
    /// (a poll without the read-back did not keep the picture up reliably).
    @discardableResult
    static func heartbeat() throws -> [UInt8] {
        try withDock { device in
            try send(device, packet([0xF7]))
            usleep(40_000)
            return try receive(device)
        }
    }

    static func syncClock(_ date: Date = Date()) throws {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        try withDock { device in
            var p = packet([0x28])
            p[8] = UInt8((c.year! >> 8) & 0xFF)
            p[9] = UInt8(c.year! & 0xFF)
            p[10] = UInt8(c.month!)
            p[11] = UInt8(c.day!)
            p[12] = UInt8(c.hour!)
            p[13] = UInt8(c.minute!)
            p[14] = UInt8(c.second!)
            sign(&p)
            try send(device, p)
        }
    }

    /// Uploads frames (each `frameBytes` long, already in dock pixel format).
    /// `progress` is called from the calling thread with 0...1.
    /// A screen rectangle in dock pixels; `right` and `bottom` are exclusive.
    struct Region: Equatable {
        var left = 0, top = 0, right = 128, bottom = 128
        static let full = Region()
        var byteCount: Int { (right - left) * (bottom - top) * 2 }
    }

    /// `frames` must each be `region.byteCount` long, column by column within the region.
    static func upload(frames: [[UInt8]], delayMs: Int, region: Region = .full,
                       progress: (Double) -> Void) throws {
        precondition(!frames.isEmpty && frames.count <= maxFrames)
        let count = UInt8(frames.count)
        let delay = UInt8(frames.count > 1 ? min(max(delayMs, 10), 255) : 0)
        let bytes = region.byteCount

        try withDock { device in
            // 1. Handshake; do not write any image data unless the dock says it is ready.
            var hello = packet([0xA5, 0, count, delay,
                                UInt8(bytes & 0xFF), UInt8((bytes >> 8) & 0xFF), 0])
            sign(&hello)
            hello[8] = UInt8(region.left & 0xFF)
            hello[9] = UInt8(region.top & 0xFF)
            hello[10] = UInt8(region.right & 0xFF)
            hello[11] = UInt8(region.bottom & 0xFF)
            hello[12] = UInt8(region.left >> 8)
            hello[13] = UInt8(region.top >> 8)
            hello[14] = UInt8(region.right >> 8)
            hello[15] = UInt8(region.bottom >> 8)
            var ready = false
            for _ in 0..<10 {
                try send(device, hello)
                usleep(100_000)
                if let reply = try? receive(device), reply[1] == 0x01 {
                    ready = true
                    break
                }
            }
            guard ready else { throw DockError.notReady }
            usleep(100_000)

            // 2. Pixel data.
            let chunksPerFrame = (bytes + chunkSize - 1) / chunkSize
            let total = Double(chunksPerFrame * frames.count)
            for (f, frame) in frames.enumerated() {
                for c in 0..<chunksPerFrame {
                    let start = c * chunkSize
                    let chunk = frame[start..<min(start + chunkSize, frame.count)]
                    var p = packet([0x25, UInt8(f), count, delay,
                                    UInt8(c & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(chunk.count)])
                    sign(&p)
                    p.replaceSubrange(8..<(8 + chunk.count), with: chunk)
                    try send(device, p)
                    usleep(9_000)  // vendor driver waits 9 ms between chunks
                    if c % 20 == 0 { progress(Double(f * chunksPerFrame + c) / total) }
                }
                usleep(20_000)
            }
            usleep(100_000)
            progress(1)
        }
    }

    // MARK: Saved picture

    /// The picture the user chose, kept so it can be re-sent whenever the dock
    /// forgets it (app start, dock plugged in, Mac wakes).
    struct SavedPicture: Codable {
        var name: String
        var frameCount: Int
        var delayMs: Int
    }

    private static var storeDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AjazzForMac", isDirectory: true)
        // One-time move from the folder used before the app was renamed.
        let old = base.appendingPathComponent("AjazzBatteryMonitor", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path), FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.moveItem(at: old, to: dir)
        }
        return dir
    }
    private static var metaURL: URL { storeDir.appendingPathComponent("dock-picture.json") }
    private static var framesURL: URL { storeDir.appendingPathComponent("dock-picture.bin") }

    static func savePicture(name: String, frames: [[UInt8]], delayMs: Int) throws {
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try Data(frames.flatMap { $0 }).write(to: framesURL, options: .atomic)
        let meta = SavedPicture(name: name, frameCount: frames.count, delayMs: delayMs)
        try JSONEncoder().encode(meta).write(to: metaURL, options: .atomic)
    }

    static func savedPictureInfo() -> SavedPicture? {
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? JSONDecoder().decode(SavedPicture.self, from: data)
    }

    static func loadSavedFrames() -> (frames: [[UInt8]], delayMs: Int)? {
        guard let meta = savedPictureInfo(), let data = try? Data(contentsOf: framesURL),
              meta.frameCount > 0, data.count == meta.frameCount * frameBytes else { return nil }
        let bytes = [UInt8](data)
        let frames = (0..<meta.frameCount).map { Array(bytes[($0 * frameBytes)..<(($0 + 1) * frameBytes)]) }
        return (frames, meta.delayMs)
    }

    static func deleteSavedPicture() {
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: framesURL)
    }

    // MARK: Battery overlay

    /// Bottom band the battery is drawn into; re-sent alone when the level changes.
    static let batteryRegion = Region(left: 0, top: 100, right: 128, bottom: 128)

    static let overlayKey = "dockBatteryOverlay"
    static var overlayEnabled: Bool {
        get { UserDefaults.standard.object(forKey: overlayKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: overlayKey) }
    }

    /// Background frame (dock format) with the battery drawn on top, as a full dock-format frame.
    /// With `percent == nil` the background is returned unchanged.
    static func compose(background: [UInt8], percent: Int?) -> [UInt8] {
        guard let percent else { return background }
        var rgba = fromDockFormat(background)
        rgba.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            // Memory row 0 is the top of the screen; in CG user space y = 0 is the bottom.
            let bandHeight = CGFloat(batteryRegion.bottom - batteryRegion.top)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
            ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(side), height: bandHeight))

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let color: NSColor = percent <= 10 ? .systemRed : (percent <= 20 ? .systemOrange : .systemGreen)
            let symbolName = percent > 87 ? "battery.100percent" : percent > 62 ? "battery.75percent"
                : percent > 37 ? "battery.50percent" : percent > 12 ? "battery.25percent" : "battery.0percent"
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, color]))
            let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            let text = NSAttributedString(string: "\(percent)%", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
                .foregroundColor: NSColor.white,
            ])
            let textSize = text.size()
            let symbolSize = symbol?.size ?? .zero
            let gap: CGFloat = symbol == nil ? 0 : 5
            let totalWidth = symbolSize.width + gap + textSize.width
            var x = (CGFloat(side) - totalWidth) / 2
            if let symbol {
                symbol.draw(in: CGRect(x: x, y: (bandHeight - symbolSize.height) / 2,
                                       width: symbolSize.width, height: symbolSize.height))
                x += symbolSize.width + gap
            }
            text.draw(at: CGPoint(x: x, y: (bandHeight - textSize.height) / 2))
            NSGraphicsContext.restoreGraphicsState()
        }
        return toDockFormat(rgba)
    }

    /// Cuts a region out of a full dock-format frame (column by column).
    static func extract(_ frame: [UInt8], region: Region) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(region.byteCount)
        for x in region.left..<region.right {
            let column = x * side
            for y in region.top..<region.bottom {
                let i = (column + y) * 2
                out.append(frame[i])
                out.append(frame[i + 1])
            }
        }
        return out
    }

    /// Dock format (column-major RGB565 BE) back to row-major RGBA.
    private static func fromDockFormat(_ frame: [UInt8]) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: side * side * 4)
        for x in 0..<side {
            for y in 0..<side {
                let i = (x * side + y) * 2
                let v = (UInt16(frame[i]) << 8) | UInt16(frame[i + 1])
                let o = (y * side + x) * 4
                let r = UInt8((v >> 11) & 0x1F), g = UInt8((v >> 5) & 0x3F), b = UInt8(v & 0x1F)
                rgba[o] = (r << 3) | (r >> 2)
                rgba[o + 1] = (g << 2) | (g >> 4)
                rgba[o + 2] = (b << 3) | (b >> 2)
            }
        }
        return rgba
    }

    // MARK: Image conversion

    struct Prepared {
        var previews: [NSImage]
        var frames: [[UInt8]]       // dock format
        var rgbaFrames: [[UInt8]]   // 128x128 RGBA, top row first
        var delayMs: Int
        var droppedFrames: Bool
    }

    /// Loads a still image or animated GIF, crops it to a centred square,
    /// scales to 128x128 and converts to the dock's pixel format.
    static func prepare(url: URL, maxFrames: Int = DockScreen.maxFrames) -> Prepared? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let total = CGImageSourceGetCount(source)
        guard total > 0 else { return nil }

        // Keep at most maxFrames, evenly spaced, and stretch the delay to match.
        let step = max(1, Int((Double(total) / Double(maxFrames)).rounded(.up)))
        var delay = 0.1
        if total > 1,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            let d = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            delay = d > 0.01 ? d : 0.1
        }

        var previews: [NSImage] = []
        var frames: [[UInt8]] = []
        var rgbaFrames: [[UInt8]] = []
        for i in stride(from: 0, to: total, by: step) {
            guard let image = CGImageSourceCreateImageAtIndex(source, i, nil),
                  let rgba = render(image) else { continue }
            frames.append(toDockFormat(rgba))
            rgbaFrames.append(rgba)
            previews.append(preview(rgba))
            if frames.count == maxFrames { break }
        }
        guard !frames.isEmpty else { return nil }
        return Prepared(previews: previews, frames: frames, rgbaFrames: rgbaFrames,
                        delayMs: Int((delay * Double(step) * 1000).rounded()),
                        droppedFrames: step > 1)
    }

    /// Draws into a 128x128 RGBA buffer (row-major, top row first), aspect-fill.
    private static func render(_ image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let ok = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            ctx.interpolationQuality = .high
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let scale = max(CGFloat(side) / w, CGFloat(side) / h)
            let size = CGSize(width: w * scale, height: h * scale)
            ctx.draw(image, in: CGRect(x: (CGFloat(side) - size.width) / 2,
                                       y: (CGFloat(side) - size.height) / 2,
                                       width: size.width, height: size.height))
            return true
        }
        return ok ? pixels : nil
    }

    private static func toDockFormat(_ rgba: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(frameBytes)
        for x in 0..<side {
            for y in 0..<side {
                let i = (y * side + x) * 4
                let v = (UInt16(rgba[i] >> 3) << 11) | (UInt16(rgba[i + 1] >> 2) << 5) | UInt16(rgba[i + 2] >> 3)
                out.append(UInt8(v >> 8))
                out.append(UInt8(v & 0xFF))
            }
        }
        return out
    }

    private static func preview(_ rgba: [UInt8]) -> NSImage {
        let copy = rgba
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: side * 4, bitsPerPixel: 32)!
        copy.withUnsafeBytes { rep.bitmapData!.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: copy.count) }
        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        return image
    }
}

// MARK: - Window

final class DockScreenWindowController: NSWindowController, NSWindowDelegate {
    /// Which screen this window drives.
    enum Target { case dock, keyboard }

    private let hidQueue: DispatchQueue
    private let target: Target
    private let preview = NSImageView()
    private let info = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let chooseButton = NSButton(title: "Choose Image or GIF…", target: nil, action: nil)
    private let uploadButton = NSButton(title: "Upload to Dock", target: nil, action: nil)
    private let clockButton = NSButton(title: "Sync Clock Now", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove Picture", target: nil, action: nil)
    private let currentLabel = NSTextField(labelWithString: "")

    private let overlayCheckbox = NSButton(checkboxWithTitle: "Show mouse battery on the picture (still pictures)",
                                           target: nil, action: nil)

    private let alsoCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private static let alsoKey = "uploadToBothScreens"

    /// Called on the main thread after the saved picture is set or removed.
    var onPictureChanged: ((_ justUploaded: Bool) -> Void)?
    /// Called on the main thread when the battery overlay is switched on or off.
    var onOverlayChanged: (() -> Void)?

    private var prepared: DockScreen.Prepared?
    private var preparedName = ""
    private var animation: Timer?
    private var frameIndex = 0
    private var busy = false

    init(hidQueue: DispatchQueue, target: Target = .dock) {
        self.hidQueue = hidQueue
        self.target = target
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = target == .dock ? "AJ159 Apex Dock Screen" : "AK820 MAX Keyboard Screen"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        window.center()
        refreshVersion()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        guard let content = window?.contentView else { return }

        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.layer?.cornerRadius = 8
        preview.layer?.magnificationFilter = .nearest

        info.textColor = .secondaryLabelColor
        info.alignment = .center
        status.alignment = .center
        status.preferredMaxLayoutWidth = 330
        status.stringValue = "Pick a picture or GIF. It is cropped to a square and shrunk to 128 × 128."

        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.isHidden = true

        chooseButton.target = self
        chooseButton.action = #selector(choose)
        uploadButton.target = self
        uploadButton.action = #selector(upload)
        uploadButton.keyEquivalent = "\r"
        uploadButton.isEnabled = false
        clockButton.target = self
        clockButton.action = #selector(syncClock)
        removeButton.target = self
        removeButton.action = #selector(removePicture)
        currentLabel.textColor = .secondaryLabelColor
        currentLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        updateCurrentLabel()

        let buttons = NSStackView(views: [chooseButton, uploadButton])
        buttons.spacing = 8
        let lower = NSStackView(views: [removeButton, clockButton])
        lower.spacing = 8
        overlayCheckbox.target = self
        overlayCheckbox.action = #selector(toggleOverlay)
        overlayCheckbox.state = DockScreen.overlayEnabled ? .on : .off

        alsoCheckbox.title = target == .dock ? "Also put it on the AK820 MAX keyboard" : "Also put it on the AJ159 Apex dock"
        alsoCheckbox.state = UserDefaults.standard.bool(forKey: Self.alsoKey) ? .on : .off
        alsoCheckbox.target = self
        alsoCheckbox.action = #selector(toggleAlso)
        if target == .keyboard {
            uploadButton.title = "Upload to Keyboard"
            clockButton.title = "Sync Keyboard Clock"
            removeButton.isHidden = true
            overlayCheckbox.isHidden = true
            currentLabel.isHidden = true
        }

        let stack = NSStackView(views: [preview, info, buttons, progressBar, status, alsoCheckbox, overlayCheckbox, currentLabel, lower])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.widthAnchor.constraint(equalToConstant: 256),
            preview.heightAnchor.constraint(equalToConstant: 256),
            progressBar.widthAnchor.constraint(equalToConstant: 300),
        ])
    }

    private func refreshVersion() {
        hidQueue.async { [weak self] in
            let text: String
            if self?.target == .keyboard {
                text = (try? KeyboardScreen.firmwareVersion()).map { "Keyboard connected · firmware v\($0)" }
                    ?? "AK820 MAX not connected by USB cable"
            } else {
                text = (try? DockScreen.firmwareVersion()).map { "Dock connected · screen firmware v\($0)" }
                    ?? "Dock not connected"
            }
            DispatchQueue.main.async { if self?.prepared == nil { self?.info.stringValue = text } }
        }
    }

    func windowWillClose(_ notification: Notification) {
        animation?.invalidate()
    }

    @objc private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let result = DockScreen.prepare(url: url, maxFrames: target == .dock ? DockScreen.maxFrames : KeyboardScreen.maxFrames) else {
            status.stringValue = "Could not read that file as an image."
            return
        }
        prepared = result
        preparedName = url.lastPathComponent
        animation?.invalidate()
        frameIndex = 0
        preview.image = result.previews[0]
        if result.previews.count > 1 {
            let t = Timer(timeInterval: Double(result.delayMs) / 1000, repeats: true) { [weak self] _ in
                guard let self, let p = self.prepared else { return }
                self.frameIndex = (self.frameIndex + 1) % p.previews.count
                self.preview.image = p.previews[self.frameIndex]
            }
            RunLoop.main.add(t, forMode: .common)
            animation = t
        }
        let n = result.frames.count
        let seconds = target == .dock ? Int((Double(n) * 586 * 0.0095).rounded(.up)) : max(2, n * 8 / 10)
        info.stringValue = n == 1
            ? "\(url.lastPathComponent) · still image"
            : "\(url.lastPathComponent) · \(n) frames, \(result.delayMs) ms each"
            + (result.droppedFrames ? " (thinned to fit)" : "")
        status.stringValue = target == .dock
            ? "Upload takes about \(seconds) s. The dock forgets the picture whenever it loses "
                + "power or the Mac sleeps, so the app re-sends it then, which takes the same time."
            : "Upload takes about \(seconds) s. The keyboard keeps the picture, even unplugged. "
                + "If you don't see it, press Fn+Del to switch to the picture page."
        uploadButton.isEnabled = true
    }

    @objc private func toggleAlso() {
        UserDefaults.standard.set(alsoCheckbox.state == .on, forKey: Self.alsoKey)
    }

    @objc private func upload() {
        guard let p = prepared, !busy else { return }
        setBusy(true)
        progressBar.doubleValue = 0
        status.stringValue = "Uploading…"
        let name = preparedName
        let both = alsoCheckbox.state == .on
        let order: [Target] = both ? [target, target == .dock ? .keyboard : .dock] : [target]
        hidQueue.async { [weak self] in
            var messages: [String] = []
            var dockUpdated = false
            for (index, screen) in order.enumerated() {
                let share = 1.0 / Double(order.count)
                let report: (Double) -> Void = { value in
                    DispatchQueue.main.async { self?.progressBar.doubleValue = (Double(index) + value) * share }
                }
                do {
                    switch screen {
                    case .dock:
                        // The dock holds at most DockScreen.maxFrames frames.
                        let frames = Array(p.frames.prefix(DockScreen.maxFrames))
                        try DockScreen.upload(frames: frames, delayMs: p.delayMs, progress: report)
                        try DockScreen.savePicture(name: name, frames: frames, delayMs: p.delayMs)
                        dockUpdated = true
                        messages.append("Dock: done, kept on screen while this app runs.")
                    case .keyboard:
                        try KeyboardScreen.upload(rgbaFrames: p.rgbaFrames, delayMs: p.delayMs, progress: report)
                        messages.append("Keyboard: done. If it shows its clock, press Fn+Del.")
                    }
                } catch {
                    messages.append("\(screen == .dock ? "Dock" : "Keyboard"): \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                self?.finish(messages.joined(separator: "\n"))
                if dockUpdated {
                    self?.updateCurrentLabel()
                    self?.onPictureChanged?(true)
                }
            }
        }
    }

    @objc private func syncClock() {
        let keyboard = target == .keyboard
        hidQueue.async { [weak self] in
            let message: String
            do {
                if keyboard { try KeyboardScreen.syncClock() } else { try DockScreen.syncClock() }
                message = "Clock set to \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))."
            } catch {
                message = error.localizedDescription
            }
            DispatchQueue.main.async { self?.status.stringValue = message }
        }
    }

    @objc private func toggleOverlay() {
        DockScreen.overlayEnabled = overlayCheckbox.state == .on
        onOverlayChanged?()
    }

    @objc private func removePicture() {
        DockScreen.deleteSavedPicture()
        updateCurrentLabel()
        status.stringValue = "Picture removed. The dock goes back to its default screen in a few seconds."
        onPictureChanged?(false)
    }

    private func updateCurrentLabel() {
        if let saved = DockScreen.savedPictureInfo() {
            currentLabel.stringValue = "On the dock: \(saved.name)"
            removeButton.isEnabled = !busy
        } else {
            currentLabel.stringValue = "On the dock: default screen"
            removeButton.isEnabled = false
        }
    }

    private func finish(_ message: String) {
        setBusy(false)
        status.stringValue = message
    }

    private func setBusy(_ value: Bool) {
        busy = value
        progressBar.isHidden = !value
        chooseButton.isEnabled = !value
        uploadButton.isEnabled = !value && prepared != nil
        clockButton.isEnabled = !value
        removeButton.isEnabled = !value && DockScreen.savedPictureInfo() != nil
        window?.standardWindowButton(.closeButton)?.isEnabled = !value
    }
}
