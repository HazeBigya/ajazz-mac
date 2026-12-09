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

    private static func withDock<T>(_ body: (IOHIDDevice) throws -> T) throws -> T {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard let device = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first else {
            throw DockError.notConnected
        }
        return try body(device)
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
    static func heartbeat() throws {
        try withDock { device in try send(device, packet([0xF7])) }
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
    static func upload(frames: [[UInt8]], delayMs: Int, progress: (Double) -> Void) throws {
        precondition(!frames.isEmpty && frames.count <= maxFrames)
        let count = UInt8(frames.count)
        let delay = UInt8(frames.count > 1 ? min(max(delayMs, 10), 255) : 0)

        try withDock { device in
            // 1. Handshake; do not write any image data unless the dock says it is ready.
            var hello = packet([0xA5, 0, count, delay,
                                UInt8(frameBytes & 0xFF), UInt8((frameBytes >> 8) & 0xFF), 0])
            sign(&hello)
            hello[8] = 0
            hello[9] = 0
            hello[10] = UInt8(side)
            hello[11] = UInt8(side)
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
            let chunksPerFrame = (frameBytes + chunkSize - 1) / chunkSize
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
        return base.appendingPathComponent("AjazzBatteryMonitor", isDirectory: true)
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

    // MARK: Image conversion

    struct Prepared {
        var previews: [NSImage]
        var frames: [[UInt8]]
        var delayMs: Int
        var droppedFrames: Bool
    }

    /// Loads a still image or animated GIF, crops it to a centred square,
    /// scales to 128x128 and converts to the dock's pixel format.
    static func prepare(url: URL) -> Prepared? {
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
        for i in stride(from: 0, to: total, by: step) {
            guard let image = CGImageSourceCreateImageAtIndex(source, i, nil),
                  let rgba = render(image) else { continue }
            frames.append(toDockFormat(rgba))
            previews.append(preview(rgba))
            if frames.count == maxFrames { break }
        }
        guard !frames.isEmpty else { return nil }
        return Prepared(previews: previews, frames: frames,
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
    private let hidQueue: DispatchQueue
    private let preview = NSImageView()
    private let info = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let chooseButton = NSButton(title: "Choose Image or GIF…", target: nil, action: nil)
    private let uploadButton = NSButton(title: "Upload to Dock", target: nil, action: nil)
    private let clockButton = NSButton(title: "Sync Clock Now", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove Picture", target: nil, action: nil)
    private let currentLabel = NSTextField(labelWithString: "")

    /// Called on the main thread after the saved picture is set or removed.
    var onPictureChanged: ((_ justUploaded: Bool) -> Void)?

    private var prepared: DockScreen.Prepared?
    private var preparedName = ""
    private var animation: Timer?
    private var frameIndex = 0
    private var busy = false

    init(hidQueue: DispatchQueue) {
        self.hidQueue = hidQueue
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 470),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "AJ159 Apex Dock Screen"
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
        let stack = NSStackView(views: [preview, info, buttons, progressBar, status, currentLabel, lower])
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
            let text = (try? DockScreen.firmwareVersion()).map { "Dock connected · screen firmware v\($0)" }
                ?? "Dock not connected"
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
        guard let result = DockScreen.prepare(url: url) else {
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
        let seconds = Int((Double(n) * 586 * 0.0095).rounded(.up))
        info.stringValue = n == 1
            ? "\(url.lastPathComponent) · still image"
            : "\(url.lastPathComponent) · \(n) frames, \(result.delayMs) ms each"
            + (result.droppedFrames ? " (thinned to fit)" : "")
        status.stringValue = "Upload takes about \(seconds) s. The dock forgets the picture whenever it loses "
            + "power or the Mac sleeps, so the app re-sends it then, which takes the same time."
        uploadButton.isEnabled = true
    }

    @objc private func upload() {
        guard let p = prepared, !busy else { return }
        setBusy(true)
        progressBar.doubleValue = 0
        status.stringValue = "Uploading…"
        let name = preparedName
        hidQueue.async { [weak self] in
            do {
                try DockScreen.upload(frames: p.frames, delayMs: p.delayMs) { value in
                    DispatchQueue.main.async { self?.progressBar.doubleValue = value }
                }
                try DockScreen.savePicture(name: name, frames: p.frames, delayMs: p.delayMs)
                DispatchQueue.main.async {
                    self?.finish("Done. The dock keeps showing it while this app is running.")
                    self?.updateCurrentLabel()
                    self?.onPictureChanged?(true)
                }
            } catch {
                DispatchQueue.main.async { self?.finish(error.localizedDescription) }
            }
        }
    }

    @objc private func syncClock() {
        hidQueue.async { [weak self] in
            let message: String
            do {
                try DockScreen.syncClock()
                message = "Clock set to \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))."
            } catch {
                message = error.localizedDescription
            }
            DispatchQueue.main.async { self?.status.stringValue = message }
        }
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
