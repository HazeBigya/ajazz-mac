import Foundation
import IOKit.hid

// MARK: - Ajazz AK820 MAX screen (USB cable)
//
// Wired AK820 MAX: SONiX, 0C45:8009, product string "AK820 MAX" (the AK820 Pro
// shares the PID but reports "AK820" and uses different image framing, so it
// is refused). 128x128 colour TFT. Unlike the mouse dock, the keyboard stores
// the picture itself, so nothing has to run in the background.
//
// Control pipe FF13:0001, 64-byte feature reports, report id 0, ~35 ms between
// every SET and GET. Commands are [04 cmd sub 00 00 00 00 00 arg8 arg9 ...];
// the GET after a command echoes it with byte 3 = 01 (FF = busy, retry once);
// a data packet is echoed back as sent.
//
// Clock: START 18, TIME 28 (arg8 1), data
//   [00 01 5A yy mm dd hh mm ss 00 weekday ... AA 55]  (byte 1 = screen page: 1 = clock)
//   then SAVE 02. Also switches the screen to the clock page.
// Image: START 18, IMAGE 72 (sub = slot 1, arg8..9 = chunk count), then the
//   payload as 4096-byte output reports on the data pipe FF68:0061 (each is
//   answered with a 64-byte input report 01 5A 02), then SAVE 02. No FINISH.
//   Payload: 256-byte header of FF, [0] = frame count, [1+i] = delay in 2 ms
//   units (min 1), then frames as RGB565 little-endian, row by row, padded
//   with FF to whole chunks.
//
// Sources: BakulBd/OpenKey (sonix-feature, from the official driver), checked
// on this project's keyboard (firmware 1.06): clock and still image both
// acknowledged at every step.

enum KeyboardScreen {
    static let side = 128
    static let maxFrames = 60
    static let productName = "AK820 MAX"

    enum KeyboardError: LocalizedError {
        case notConnected, write(String), notAcknowledged(String), wrongModel
        var errorDescription: String? {
            switch self {
            case .notConnected: return "The AK820 MAX is not connected by USB cable."
            case .write(let what): return "Writing to the keyboard failed (\(what))."
            case .notAcknowledged(let step): return "The keyboard did not confirm the \(step) step. Stopped there."
            case .wrongModel: return "This keyboard does not report itself as an AK820 MAX."
            }
        }
    }

    private static func match(_ page: Int, _ usage: Int) -> [String: Any] {
        HID.match(vendor: 0x0C45, product: 0x8009, usagePage: page, usage: usage)
    }

    /// Opens the control pipe (and the data pipe if asked) for the duration of `body`.
    private static func withKeyboard<T>(data: Bool, _ body: (IOHIDDevice, IOHIDDevice?) throws -> T) throws -> T {
        func open(_ page: Int, _ usage: Int) -> (IOHIDManager, IOHIDDevice)? {
            let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(m, match(page, usage) as CFDictionary)
            IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
            guard let d = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>)?.first else {
                IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
                return nil
            }
            return (m, d)
        }
        guard let control = open(0xFF13, 0x01) else { throw KeyboardError.notConnected }
        defer { IOHIDManagerClose(control.0, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard (IOHIDDeviceGetProperty(control.1, kIOHIDProductKey as CFString) as? String) == productName else {
            throw KeyboardError.wrongModel
        }
        var dataPipe: (IOHIDManager, IOHIDDevice)?
        if data {
            dataPipe = open(0xFF68, 0x61)
            guard dataPipe != nil else { throw KeyboardError.notConnected }
        }
        defer { if let m = dataPipe?.0 { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) } }
        return try body(control.1, dataPipe?.1)
    }

    static var isConnected: Bool {
        (try? withKeyboard(data: false) { _, _ in true }) ?? false
    }

    static func firmwareVersion() throws -> String {
        try withKeyboard(data: false) { control, _ in
            let bcd = (IOHIDDeviceGetProperty(control, kIOHIDVersionNumberKey as CFString) as? Int) ?? 0
            return String(format: "%d.%02x", bcd >> 8, bcd & 0xFF)
        }
    }

    // MARK: Control pipe

    private static func gap() { usleep(35_000) }

    private static func command(_ cmd: UInt8, sub: UInt8 = 0, arg: Int = 0) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 64)
        p[0] = 0x04
        p[1] = cmd
        p[2] = sub
        p[8] = UInt8(arg & 0xFF)
        p[9] = UInt8((arg >> 8) & 0xFF)
        return p
    }

    /// Sends one packet and checks the keyboard's confirmation.
    private static func step(_ control: IOHIDDevice, _ name: String, _ packet: [UInt8]) throws {
        let isCommand = packet[0] == 0x04
        for attempt in 0..<2 {
            gap()
            let r = IOHIDDeviceSetReport(control, kIOHIDReportTypeFeature, 0, packet, packet.count)
            guard r == kIOReturnSuccess else { throw KeyboardError.write("\(name), \(HID.hex(r))") }
            gap()
            var reply = [UInt8](repeating: 0, count: 64)
            var length = reply.count
            guard IOHIDDeviceGetReport(control, kIOHIDReportTypeFeature, 0, &reply, &length) == kIOReturnSuccess else {
                throw KeyboardError.notAcknowledged(name)
            }
            if isCommand {
                if reply[3] == 0xFF && attempt == 0 { continue }
                if reply[1] == packet[1] && reply[3] == 0x01 { return }
            } else if Array(reply[0..<11]) == Array(packet[0..<11]) {
                return
            }
            throw KeyboardError.notAcknowledged(name)
        }
        throw KeyboardError.notAcknowledged(name)
    }

    // MARK: Commands

    /// Sets the keyboard clock. Note: also switches the screen to its clock page.
    static func syncClock(_ date: Date = Date()) throws {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        var data = [UInt8](repeating: 0, count: 64)
        data[1] = 0x01
        data[2] = 0x5A
        data[3] = UInt8(c.year! % 2000)
        data[4] = UInt8(c.month!)
        data[5] = UInt8(c.day!)
        data[6] = UInt8(c.hour!)
        data[7] = UInt8(c.minute!)
        data[8] = UInt8(c.second!)
        data[10] = UInt8(c.weekday! - 1)  // 0 = Sunday
        data[62] = 0xAA
        data[63] = 0x55
        try withKeyboard(data: false) { control, _ in
            try step(control, "start", command(0x18))
            try step(control, "clock", command(0x28, arg: 1))
            try step(control, "clock data", data)
            try step(control, "save", command(0x02))
        }
    }

    private final class Inbox { var count = 0 }

    /// Uploads a still image or animation (frames are 128x128 RGBA, top row first).
    static func upload(rgbaFrames: [[UInt8]], delayMs: Int, progress: (Double) -> Void) throws {
        let frames = Array(rgbaFrames.prefix(maxFrames))
        precondition(!frames.isEmpty)
        var payload = [UInt8](repeating: 0xFF, count: 256)
        payload[0] = UInt8(frames.count)
        let delayUnits = UInt8(min(255, max(1, delayMs / 2)))
        for i in 0..<frames.count { payload[1 + i] = frames.count > 1 ? delayUnits : 1 }
        payload.reserveCapacity(256 + frames.count * side * side * 2 + 4096)
        for rgba in frames {
            for i in stride(from: 0, to: side * side * 4, by: 4) {
                let v = (UInt16(rgba[i] >> 3) << 11) | (UInt16(rgba[i + 1] >> 2) << 5) | UInt16(rgba[i + 2] >> 3)
                payload.append(UInt8(v & 0xFF))
                payload.append(UInt8(v >> 8))
            }
        }
        let chunks = (payload.count + 4095) / 4096
        payload += [UInt8](repeating: 0xFF, count: chunks * 4096 - payload.count)

        try withKeyboard(data: true) { control, dataPipe in
            let data = dataPipe!
            let inbox = Inbox()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
            let mode = CFRunLoopMode.defaultMode.rawValue
            IOHIDDeviceRegisterInputReportCallback(data, buffer, 64, { context, _, _, _, _, _, _ in
                Unmanaged<Inbox>.fromOpaque(context!).takeUnretainedValue().count += 1
            }, Unmanaged.passUnretained(inbox).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(data, CFRunLoopGetCurrent(), mode)
            defer {
                IOHIDDeviceUnscheduleFromRunLoop(data, CFRunLoopGetCurrent(), mode)
                IOHIDDeviceRegisterInputReportCallback(data, buffer, 64, nil, nil)
                buffer.deallocate()
            }

            try step(control, "start", command(0x18))
            try step(control, "image header", command(0x72, sub: 1, arg: chunks))
            for c in 0..<chunks {
                inbox.count = 0
                let chunk = Array(payload[(c * 4096)..<((c + 1) * 4096)])
                let r = IOHIDDeviceSetReport(data, kIOHIDReportTypeOutput, 0, chunk, chunk.count)
                guard r == kIOReturnSuccess else { throw KeyboardError.write("image chunk \(c + 1), \(HID.hex(r))") }
                let deadline = Date().addingTimeInterval(3)
                while inbox.count == 0 && Date() < deadline {
                    CFRunLoopRunInMode(.defaultMode, 0.02, true)
                }
                guard inbox.count > 0 else { throw KeyboardError.notAcknowledged("image chunk \(c + 1)") }
                progress(Double(c + 1) / Double(chunks))
            }
            try step(control, "save", command(0x02))
        }
    }
}
