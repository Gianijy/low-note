// Unit tests for the protocol parsing. Run with ./test.sh
// Frames marked "captured" were recorded from a real JBL Go 4.

import Foundation

var failures = 0
var count = 0

func expect<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
    count += 1
    if actual == expected {
        print("ok    \(name)")
    } else {
        failures += 1
        print("FAIL  \(name): expected \(expected), got \(actual)")
    }
}

func reading(_ bytes: [UInt8]) -> BatteryReading? {
    JBLProtocol.batteryReading(fromNotification: Data(bytes))
}

func product(_ bytes: [UInt8]) -> String? {
    JBLProtocol.product(fromManufacturerData: Data(bytes))
}

// Battery notifications
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0xBC]), BatteryReading(percent: 60, charging: true),
       "captured: 60% while charging")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0x3C]), BatteryReading(percent: 60, charging: false),
       "60% on battery")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0x64]), BatteryReading(percent: 100, charging: false),
       "100%")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0x00]), BatteryReading(percent: 0, charging: false),
       "0%")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0xE4]), BatteryReading(percent: 100, charging: true),
       "100% while charging")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44, 0x7F]), BatteryReading(percent: 100, charging: false),
       "out-of-range value is capped at 100")

// Things that are not battery notifications
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x4F, 0x01]), nil, "captured: other token (0x4F) is ignored")
expect(reading([0xAA, 0x12, 0x04, 0x00, 0x42, 0x20, 0xE4]), nil, "captured: product ID token is ignored")
expect(reading([0xAA, 0xA2, 0x00]), nil, "captured: other frame type is ignored")
expect(reading([0xAA, 0x12, 0x03, 0x00, 0x44]), nil, "truncated frame is ignored")
expect(reading([0xAA, 0x12, 0x09, 0x00, 0x44, 0x3C]), nil, "length longer than the data is ignored")
expect(reading([0x00, 0x12, 0x03, 0x00, 0x44, 0x3C]), nil, "wrong header is ignored")
expect(reading([]), nil, "empty data is ignored")

// A Data slice does not start at index 0; parsing must still work.
let padded = Data([0xFF, 0xFF, 0xAA, 0x12, 0x03, 0x00, 0x44, 0xBC])
expect(JBLProtocol.batteryReading(fromNotification: padded.dropFirst(2)),
       BatteryReading(percent: 60, charging: true), "works on a Data slice")

// Packed frames in a single notification
expect(reading([0xAA, 0x12, 0x04, 0x00, 0x42, 0x20, 0xE3, 0xAA, 0x12, 0x03, 0x00, 0x44, 0xBC]),
       BatteryReading(percent: 60, charging: true), "packed notification finds battery token")

// Advertisements
// Trailing device-specific bytes are zeroed; only the first four matter here.
expect(product([0x57, 0x00, 0xE4, 0x20, 0x01, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]), "JBL Go 4",
       "Go 4 advertisement")
expect(product([0x57, 0x00, 0xE3, 0x20, 0x01, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]), "JBL Charge 6",
       "Charge 6 advertisement")
expect(product([0x57, 0x00, 0x40, 0x20, 0x01, 0x74, 0x00, 0x00]), nil, "unsupported Harman product is ignored")
expect(product([0x4C, 0x00, 0xE4, 0x20]), nil, "other manufacturer is ignored")
expect(product([0x57, 0x00, 0xE4]), nil, "short advertisement is ignored")

// The request the app sends
expect(JBLProtocol.batteryRequest, [0xAA, 0x13, 0x02, 0x00, 0x44], "battery request bytes")
expect(JBLProtocol.infoRequest, [0xAA, 0x11, 0x00], "fallback info request bytes")

// Low battery alert
func r(_ percent: Int, charging: Bool = false) -> BatteryReading {
    BatteryReading(percent: percent, charging: charging)
}

var alert = LowBatteryAlert()
expect(alert.threshold, 10, "alert threshold defaults to 10%")
expect(alert.shouldNotify(for: r(60)), false, "no alert at 60%")
expect(alert.shouldNotify(for: r(11)), false, "no alert at 11%")
expect(alert.shouldNotify(for: r(10)), true, "alert at 10%")
expect(alert.shouldNotify(for: r(10)), false, "no repeat at 10%")
expect(alert.shouldNotify(for: r(7)), false, "no repeat while it keeps dropping")
expect(alert.shouldNotify(for: r(8, charging: true)), false, "no alert while charging")
expect(alert.shouldNotify(for: r(9)), true, "alerts again if unplugged while still low")
expect(alert.shouldNotify(for: r(40, charging: true)), false, "no alert after charging up")
expect(alert.shouldNotify(for: r(40)), false, "no alert at 40%")
expect(alert.shouldNotify(for: r(5)), true, "alerts again on the next discharge")

var plugged = LowBatteryAlert()
expect(plugged.shouldNotify(for: r(3, charging: true)), false, "no alert when first seen low but charging")

var startsLow = LowBatteryAlert()
expect(startsLow.shouldNotify(for: r(4)), true, "alerts when first seen already low")

// Menu bar meter
expect(gaugeFraction(forLevel: nil), nil, "meter is empty when the level is unknown")
expect(gaugeFraction(forLevel: 0), 0.0, "meter at 0%")
expect(gaugeFraction(forLevel: 45), 0.45, "meter at 45%")
expect(gaugeFraction(forLevel: 100), 1.0, "meter at 100%")
expect(gaugeFraction(forLevel: 140), 1.0, "meter never overfills")
expect(gaugeFraction(forLevel: -5), 0.0, "meter never goes below empty")

print("\n\(count - failures)/\(count) passed")
exit(failures == 0 ? 0 : 1)
