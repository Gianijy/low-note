// The parts of JBL's Bluetooth LE protocol this app relies on.
// Pure data handling with no Bluetooth calls, so it can be unit tested.
//
// Source: community reverse engineering of the JBL Portable app (see README),
// confirmed on a JBL Go 4. JBL does not document any of this.

import Foundation

struct BatteryReading: Equatable {
    let percent: Int
    let charging: Bool
}

enum JBLProtocol {
    /// JBL's GATT service and its two characteristics.
    static let serviceUUID = "65786365-6C70-6F69-6E74-2E636F6D0000"
    static let notifyUUID  = "65786365-6C70-6F69-6E74-2E636F6D0001"
    static let writeUUID   = "65786365-6C70-6F69-6E74-2E636F6D0002"

    /// "Send me device-info token 0x44 (battery)".
    static let batteryRequest: [UInt8] = [0xAA, 0x13, 0x02, 0x00, 0x44]
    /// Fallback: "Send all device-info tokens" (includes 0x44).
    static let infoRequest: [UInt8] = [0xAA, 0x11, 0x00]

    /// Product IDs as they appear in the advertisement (little-endian bytes).
    /// Only models listed here are picked up. Add a model only after it has
    /// been confirmed on real hardware.
    static let knownProducts: [[UInt8]: String] = [
        [0xe3, 0x20]: "JBL Charge 6",
        [0xe4, 0x20]: "JBL Go 4",
    ]

    /// Returns the model name if the advertisement's manufacturer data comes
    /// from a supported speaker. Layout: 57 00 (Harman) | product ID (2) | ...
    static func product(fromManufacturerData data: Data) -> String? {
        let b = [UInt8](data)
        guard b.count >= 4, b[0] == 0x57, b[1] == 0x00 else { return nil }
        return knownProducts[[b[2], b[3]]]
    }

    /// Parses one or more packed AA-framed notifications of the form
    ///   AA 12 <len> <device index> 44 <value>
    /// where value bit 7 = charging and bits 0-6 = percent.
    /// Returns nil for any other notification.
    static func batteryReading(fromNotification data: Data) -> BatteryReading? {
        let b = [UInt8](data)
        var offset = 0
        while offset + 3 <= b.count, b[offset] == 0xAA {
            let cmd = b[offset + 1]
            let length = Int(b[offset + 2])
            let end = offset + 3 + length
            guard end <= b.count else { return nil }
            if cmd == 0x12, length >= 3, b[offset + 4] == 0x44 {
                let value = b[offset + 5]
                return BatteryReading(percent: min(Int(value & 0x7f), 100), charging: value & 0x80 != 0)
            }
            offset = end
        }
        return nil
    }
}

/// How full the menu bar gauge should be for a battery level: 0.0 to 1.0, or
/// nil when the level is unknown. Out-of-range levels are clamped.
func gaugeFraction(forLevel level: Int?) -> Double? {
    guard let level else { return nil }
    return Double(min(max(level, 0), 100)) / 100
}
