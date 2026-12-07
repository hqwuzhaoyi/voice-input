// Adapted from Airband by Kaeden Murphy (https://tangled.org/kaeden.codes/airband), MIT License.

import Foundation
import IOKit
import IOKit.hid

/// The IORegistry properties of one `IOHIDDevice` service that matter for `'shal'` blocking.
struct HIDDeviceRecord: Equatable, Sendable {
    var product: String?
    var transport: String?
    var primaryUsagePage: Int?
    var primaryUsage: Int?
}

enum BluetoothHID {
    static let genericDesktopPage = kHIDPage_GenericDesktop
    static let digitizerPage = kHIDPage_Digitizer
    /// Pointer, Mouse, Joystick, GamePad, Keyboard, Keypad.
    static let genericDesktopUsages: Set<Int> = [
        kHIDUsage_GD_Pointer, kHIDUsage_GD_Mouse, kHIDUsage_GD_Joystick,
        kHIDUsage_GD_GamePad, kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad
    ]

    /// Keyboards, mice, trackpads and game controllers on a Bluetooth transport: the devices
    /// BTAudioHALPlugin clears `'shal'` for. Names are deduplicated (one keyboard publishes several
    /// `IOHIDDevice` services) in registry order.
    static func connectedDeviceNames(from records: [HIDDeviceRecord]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for record in records where isBluetoothInputDevice(record) {
            guard let name = record.product?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                continue
            }
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    static func isBluetoothInputDevice(_ record: HIDDeviceRecord) -> Bool {
        guard let transport = record.transport, transport.lowercased().contains("bluetooth"),
              let page = record.primaryUsagePage else {
            return false
        }
        if page == digitizerPage { return true }
        guard page == genericDesktopPage, let usage = record.primaryUsage else { return false }
        return genericDesktopUsages.contains(usage)
    }
}

protocol BluetoothHIDDeviceListing: AnyObject, Sendable {
    /// Names of connected Bluetooth keyboards, mice, trackpads and controllers.
    /// `nil` when the lookup itself failed.
    func connectedHIDDeviceNames() -> [String]?
}

/// Lists connected Bluetooth HID devices from the IORegistry. No subprocess, no Bluetooth
/// permission prompt, and it works inside the App Sandbox.
final class IORegistryBluetoothHIDLister: BluetoothHIDDeviceListing, Sendable {
    func connectedHIDDeviceNames() -> [String]? {
        guard let records = Self.hidDeviceRecords() else { return nil }
        return BluetoothHID.connectedDeviceNames(from: records)
    }

    static func hidDeviceRecords() -> [HIDDeviceRecord]? {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator)
        guard result == KERN_SUCCESS else {
            AirbandEventLog.shared.log("IOHIDDevice lookup failed: \(result)")
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var records: [HIDDeviceRecord] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            records.append(HIDDeviceRecord(
                product: property(service, kIOHIDProductKey) as? String,
                transport: property(service, kIOHIDTransportKey) as? String,
                primaryUsagePage: (property(service, kIOHIDPrimaryUsagePageKey) as? NSNumber)?.intValue,
                primaryUsage: (property(service, kIOHIDPrimaryUsageKey) as? NSNumber)?.intValue
            ))
        }
        return records
    }

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
