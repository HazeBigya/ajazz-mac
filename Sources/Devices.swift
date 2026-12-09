import Foundation
import IOKit.hid

/// Result of asking one device for its battery level.
enum Reading: Equatable {
    case percent(Int)
    /// Receiver is plugged in but the device did not report a level (asleep, off, out of range).
    case asleep
    /// Receiver is not plugged in.
    case notConnected
    case failed(String)
}

enum DeviceKind {
    case mouse, keyboard

    var symbol: String {
        switch self {
        case .mouse: return "computermouse.fill"
        case .keyboard: return "keyboard.fill"
        }
    }
}

/// One supported device. To add a device, write a type that conforms to this
/// and append it to `allDevices` below.
protocol BatteryDevice {
    /// Stable identifier, used as the settings key.
    var id: String { get }
    /// Name shown in the menu.
    var name: String { get }
    /// Optional remark shown next to the name in the Devices menu.
    var note: String? { get }
    var kind: DeviceKind { get }
    var enabledByDefault: Bool { get }
    /// IOKit matching dictionaries for the receiver's vendor collection.
    var matching: [[String: Any]] { get }
    /// Query the already-opened receiver. Must not change any device setting.
    func read(_ device: IOHIDDevice) -> Reading
}

let allDevices: [BatteryDevice] = [
    AJ159Apex(),
    AK820Max(),
]

// MARK: - HID helpers

enum HID {
    static func match(vendor: Int, product: Int, usagePage: Int, usage: Int) -> [String: Any] {
        [
            kIOHIDVendorIDKey: vendor,
            kIOHIDProductIDKey: product,
            kIOHIDDeviceUsagePageKey: usagePage,
            kIOHIDDeviceUsageKey: usage,
        ]
    }

    static func hex(_ result: IOReturn) -> String {
        "0x" + String(UInt32(bitPattern: result), radix: 16)
    }

    /// Finds the device's receiver, opens it, and runs the device's query.
    static func read(_ spec: BatteryDevice) -> Reading {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(manager, spec.matching as CFArray)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else { return .failed("HID open failed (\(hex(opened)))") }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let device = devices.first else {
            return .notConnected
        }
        return spec.read(device)
    }
}

// MARK: - Ajazz AJ159 Apex (mouse)
//
// "AJAZZ 2.4G 8K" receiver, VID 0x3151 (RongYuan firmware), PID 0x5007.
// The receiver only mirrors the mouse's charge into its status report after it
// gets the vendor status poll (opcode 0xF7) on the control collection
// (usage page 0xFFFF, usage 2):
//   1. SET_FEATURE  [F7 00 00 ...]   64 bytes, report id 0
//   2. wait ~40 ms
//   3. GET_FEATURE  -> [00 00 <percent> <flags...>]
// A zero percent means the 2.4G link is down.

struct AJ159Apex: BatteryDevice {
    let id = "aj159-apex"
    let name = "AJ159 Apex"
    let note: String? = nil
    let kind = DeviceKind.mouse
    let enabledByDefault = true
    let matching = [HID.match(vendor: 0x3151, product: 0x5007, usagePage: 0xFFFF, usage: 2)]

    private let reportSize = 64

    func read(_ device: IOHIDDevice) -> Reading {
        var lastError: String?
        for attempt in 0..<3 {
            if attempt > 0 { usleep(300_000) }

            var poll = [UInt8](repeating: 0, count: reportSize)
            poll[0] = 0xF7
            let setResult = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, poll, poll.count)
            guard setResult == kIOReturnSuccess else {
                lastError = "status poll failed (\(HID.hex(setResult)))"
                continue
            }
            usleep(40_000)

            var frame = [UInt8](repeating: 0, count: reportSize)
            var length = frame.count
            let getResult = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, &frame, &length)
            guard getResult == kIOReturnSuccess, length >= 3 else {
                lastError = "status read failed (\(HID.hex(getResult)))"
                continue
            }
            lastError = nil

            // Non-zero leading bytes are transient garbage seen during a reconnect.
            guard frame[0] == 0, frame[1] == 0 else { continue }
            let charge = Int(frame[2])
            if (1...100).contains(charge) { return .percent(charge) }
        }
        if let lastError { return .failed(lastError) }
        return .asleep
    }
}

// MARK: - Ajazz AK820 MAX (keyboard, 2.4G receiver)
//
// UNTESTED on hardware by this project. Protocol as documented by other
// open-source tools (see README credits).
//
// SONiX-based receiver. It ships as 05AC:024F (it reuses Apple's vendor id) or
// 0C45:FEFE, so it is matched together with its vendor collection: usage page
// 0xFF60, usage 0x61, 32-byte input and output reports.
//   request  [20 01 00 ... sum]     sum = byte sum of the first 31 bytes
//   reply    [20 01 00 <percent> ...]
// The keyboard only reports a level while switched to 2.4G mode; on the cable
// it is charging and this receiver is not involved.

struct AK820Max: BatteryDevice {
    let id = "ak820-max"
    let name = "AK820 MAX"
    let note: String? = "2.4G receiver, untested"
    let kind = DeviceKind.keyboard
    let enabledByDefault = false
    let matching = [
        HID.match(vendor: 0x05AC, product: 0x024F, usagePage: 0xFF60, usage: 0x61),
        HID.match(vendor: 0x0C45, product: 0xFEFE, usagePage: 0xFF60, usage: 0x61),
    ]

    private let reportSize = 32

    private final class Inbox {
        var reports: [[UInt8]] = []
    }

    func read(_ device: IOHIDDevice) -> Reading {
        let inbox = Inbox()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        let context = Unmanaged.passUnretained(inbox).toOpaque()
        let mode = CFRunLoopMode.defaultMode.rawValue

        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, _, report, length in
            guard let context else { return }
            let inbox = Unmanaged<Inbox>.fromOpaque(context).takeUnretainedValue()
            inbox.reports.append(Array(UnsafeBufferPointer(start: report, count: length)))
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), mode)
        defer {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), mode)
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
            buffer.deallocate()
        }

        var request = [UInt8](repeating: 0, count: reportSize)
        request[0] = 0x20
        request[1] = 0x01
        request[reportSize - 1] = UInt8(request[0..<(reportSize - 1)].reduce(0) { ($0 + Int($1)) & 0xFF })

        var lastError: String?
        // The first request after the receiver has been idle can get lost, so ask twice.
        for _ in 0..<2 {
            inbox.reports.removeAll()
            let sent = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, request, request.count)
            guard sent == kIOReturnSuccess else {
                lastError = "battery request failed (\(HID.hex(sent)))"
                continue
            }
            lastError = nil

            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, true)
                for report in inbox.reports where report.count >= 4 {
                    guard report[0] == 0x20, report[1] == 0x01, report[2] == 0x00 else { continue }
                    let level = Int(report[3])
                    if (1...100).contains(level) { return .percent(level) }
                    return .asleep
                }
            }
        }
        if let lastError { return .failed(lastError) }
        return .asleep
    }
}
