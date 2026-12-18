// Low Note: shows a JBL speaker's battery level in the macOS menu bar.
//
// How one reading works
//   1. Scan for a Bluetooth LE advertisement from a supported speaker.
//   2. Connect for about a second and ask for the battery over JBL's own
//      service, the same way the JBL Portable app does.
//   3. Disconnect.
//
// The advertisement also carries a status byte, but on the Go 4 it did not
// track the real level (it read 48 while the speaker reported 60), so it is
// not used. Protocol details live in BatteryProtocol.swift.

import AppKit
import CoreBluetooth
import UserNotifications

let serviceID = CBUUID(string: JBLProtocol.serviceUUID)
let notifyID  = CBUUID(string: JBLProtocol.notifyUUID)
let writeID   = CBUUID(string: JBLProtocol.writeUUID)

let pollInterval: TimeInterval = 180   // seconds between readings
let attemptTimeout: TimeInterval = 20  // give up on one reading after this
let staleAfter: TimeInterval = 600     // no reading for this long = speaker off
let speakerKey = "speakerID"
let speakerModelKey = "speakerModel"

final class App: NSObject, NSApplicationDelegate, CBCentralManagerDelegate, CBPeripheralDelegate,
                 UNUserNotificationCenterDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var central: CBCentralManager!
    let infoItem = NSMenuItem(title: "Looking for speaker…", action: nil, keyEquivalent: "")
    let seenItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var peripheral: CBPeripheral?
    var speakerName = "JBL speaker"
    var busy = false
    var attempt = 0
    var lastRead: Date?
    var lowBattery = LowBatteryAlert()
    var testAlertPending = CommandLine.arguments.contains("--test-notification")
    // Shown only while macOS is blocking this app's notifications.
    let alertsOffItem = NSMenuItem(title: "Low Battery Alerts Are Off. Open Notification Settings…",
                                   action: #selector(openNotificationSettings), keyEquivalent: "")

    func applicationDidFinishLaunching(_ n: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // Ask once, up front, so the low battery alert can be delivered later.
        // The app works without it; only the alert is lost.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            log("notifications \(granted ? "allowed" : "not allowed")" + (error.map { ": \($0.localizedDescription)" } ?? ""))
            self.refreshNotificationState()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = MenuBarIcon.image(level: nil)
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        menu.addItem(infoItem)
        menu.addItem(seenItem)
        menu.addItem(.separator())
        menu.addItem(item("Refresh Now", #selector(refreshNow), key: "r"))
        menu.addItem(item("Forget This Speaker", #selector(forgetSpeaker), key: ""))
        menu.addItem(.separator())
        alertsOffItem.target = self
        alertsOffItem.isHidden = true
        menu.addItem(alertsOffItem)
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Quit Low Note", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        show(title: " –", info: "Looking for speaker…")

        if CommandLine.arguments.contains("--test-open-menu") {
            // For checking the alert-click behaviour without clicking an alert.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.openMenu() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.statusItem.menu?.cancelTracking() }
        }

        central = CBCentralManager(delegate: self, queue: nil)
        Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in self?.poll() }
    }

    func item(_ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: poll()
        case .unauthorized:
            show(title: " !", info: "Bluetooth access is off. Allow it in System Settings > Privacy & Security > Bluetooth.")
        case .poweredOff: show(title: " –", info: "Bluetooth is off")
        case .unsupported: show(title: " !", info: "This Mac does not support Bluetooth LE")
        default: break
        }
    }

    @objc func refreshNow() {
        finish()
        seenItem.title = "Refreshing…"
        poll()
    }

    // One reading: scan -> connect -> ask -> disconnect.
    @objc func poll() {
        guard central.state == .poweredOn, !busy else { return }
        busy = true
        attempt += 1
        let thisAttempt = attempt
        central.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + attemptTimeout) { [weak self] in
            guard let self, self.busy, self.attempt == thisAttempt else { return }
            log("no answer within \(Int(attemptTimeout))s")
            self.finish()
            self.markStaleIfNeeded()
            self.sendTestAlertIfRequested()
        }
    }

    /// Lets the user switch to a different speaker: the next one found is kept.
    @objc func forgetSpeaker() {
        UserDefaults.standard.removeObject(forKey: speakerKey)
        UserDefaults.standard.removeObject(forKey: speakerModelKey)
        finish()
        lastRead = nil
        seenItem.title = ""
        show(title: " –", info: "Looking for speaker…")
        poll()
    }

    func finish() {
        central.stopScan()
        if let p = peripheral, p.state != .disconnected { central.cancelPeripheralConnection(p) }
        peripheral = nil
        busy = false
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData adv: [String: Any], rssi: NSNumber) {
        guard busy, peripheral?.state != .connecting, peripheral?.state != .connected,
              let data = adv[CBAdvertisementDataManufacturerDataKey] as? Data,
              let model = JBLProtocol.product(fromManufacturerData: data) else { return }

        // Stick to the saved speaker model across BLE address rotations (Charge 6 rotates its random address).
        if let savedModel = UserDefaults.standard.string(forKey: speakerModelKey) {
            if savedModel != model { return }
        } else {
            UserDefaults.standard.set(model, forKey: speakerModelKey)
        }
        UserDefaults.standard.set(p.identifier.uuidString, forKey: speakerKey)

        speakerName = model
        peripheral = p
        p.delegate = self
        c.stopScan()
        c.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([serviceID])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect failed: \(error?.localizedDescription ?? "unknown")")
        finish()
        markStaleIfNeeded()
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == serviceID }) else { finish(); return }
        p.discoverCharacteristics([notifyID, writeID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let n = s.characteristics?.first(where: { $0.uuid == notifyID }),
              let w = s.characteristics?.first(where: { $0.uuid == writeID }) else { finish(); return }
        p.setNotifyValue(true, for: n)
        let thisAttempt = attempt
        // Give the subscription a moment to take effect before asking.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.busy, self.attempt == thisAttempt, p.state == .connected else { return }
            p.writeValue(Data(JBLProtocol.batteryRequest), for: w, type: .withResponse)
        }
        // Fallback: if a model (e.g. Charge 6) ignores single-token 0x13, request all info tokens (0x11).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.busy, self.attempt == thisAttempt, p.state == .connected else { return }
            p.writeValue(Data(JBLProtocol.infoRequest), for: w, type: .withResponse)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let value = ch.value, let reading = JBLProtocol.batteryReading(fromNotification: value) else { return }
        lastRead = Date()
        log("battery \(reading.percent)%\(reading.charging ? " charging" : "")")
        show(level: reading.percent, title: " \(reading.percent)%" + (reading.charging ? "⚡" : ""),
             info: "\(speakerName): \(reading.percent)%" + (reading.charging ? ", charging" : ""))
        if lowBattery.shouldNotify(for: reading) { notifyLowBattery(reading) }
        finish()
        sendTestAlertIfRequested()
    }

    /// With --test-notification, shows one sample alert. It waits for the first
    /// reading (or the first failed attempt) so the alert names the real speaker.
    func sendTestAlertIfRequested() {
        guard testAlertPending else { return }
        testAlertPending = false
        notifyLowBattery(BatteryReading(percent: 10, charging: false))
    }

    func notifyLowBattery(_ reading: BatteryReading) {
        let content = UNMutableNotificationContent()
        content.title = "\(speakerName) battery low"
        content.body = "\(reading.percent)% remaining. Plug it in to keep listening."
        content.sound = .default
        // A fixed identifier means a newer alert replaces an older one.
        let request = UNNotificationRequest(identifier: "low-battery", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            log("low battery notification " + (error.map { "failed: \($0.localizedDescription)" } ?? "requested"))
            guard CommandLine.arguments.contains("--test-notification") else { return }
            // Troubleshooting details for the test alert: how macOS is set to
            // show this app's notifications, and whether it kept this one.
            let center = UNUserNotificationCenter.current()
            center.getNotificationSettings { s in
                let style = ["none", "banner", "alert"][min(Int(s.alertStyle.rawValue), 2)]
                let status = ["not asked", "denied", "authorized", "provisional", "ephemeral"][min(Int(s.authorizationStatus.rawValue), 4)]
                log("permission: \(status)")
                log("alert style: \(style), alerts \(s.alertSetting == .enabled ? "on" : "off"), "
                    + "notification center \(s.notificationCenterSetting == .enabled ? "on" : "off")")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                center.getDeliveredNotifications { log("in Notification Center: \($0.count)") }
            }
        }
    }

    /// Shows or hides the "alerts are off" menu item to match macOS's setting.
    func refreshNotificationState() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async { self.alertsOffItem.isHidden = settings.authorizationStatus != .denied }
        }
    }

    // Re-check each time the menu opens, so the item disappears once fixed.
    func menuWillOpen(_ menu: NSMenu) {
        refreshNotificationState()
        if CommandLine.arguments.contains("--test-open-menu") { log("menu opened") }
    }

    @objc func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // Clicking the alert opens Low Note's menu and takes a fresh reading, so the
    // click leads somewhere: the current level and the app's controls.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            log("alert clicked")
            self.poll()
            self.openMenu()
        }
        completionHandler()
    }

    /// Opens the menu under the menu bar item, as if it had been clicked.
    /// The short delay lets macOS finish bringing the app forward first;
    /// without it the menu does not appear.
    func openMenu() {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let button = self.statusItem.button, let menu = self.statusItem.menu else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
        }
    }

    // Show the alert even if the app's menu happens to be open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func markStaleIfNeeded() {
        guard let t = lastRead else { show(title: " –", info: "Speaker not found. Is it on and nearby?"); return }
        let f = DateFormatter(); f.timeStyle = .short
        seenItem.title = "Last read \(f.string(from: t))"
        if Date().timeIntervalSince(t) > staleAfter { show(title: " –", info: "Speaker off or out of range") }
    }

    /// Updates the menu bar item. `level` drives the icon's meter; leave it
    /// nil when there is no current reading, and the meter is drawn empty.
    func show(level: Int? = nil, title: String, info: String) {
        statusItem.button?.image = MenuBarIcon.image(level: level)
        statusItem.button?.title = title
        statusItem.button?.toolTip = info
        // VoiceOver reads this instead of the icon plus "⚡".
        statusItem.button?.setAccessibilityLabel("Low Note. \(info)")
        infoItem.title = info
        if let t = lastRead {
            let f = DateFormatter(); f.timeStyle = .short
            seenItem.title = "Last read \(f.string(from: t))"
        }
    }
}

func log(_ s: String) { print(s); fflush(stdout) }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
