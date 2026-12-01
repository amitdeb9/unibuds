import AppKit
import Foundation
import IOBluetooth
import os

/// Connection timeline, visible with `log stream --predicate 'subsystem == "com.unifiedbuds.app"'`.
let connectionLog = Logger(subsystem: "com.unifiedbuds.app", category: "connection")

extension Brand {
    /// Matches the name macOS shows for a paired device. Users can rename
    /// devices, so this is best effort.
    static func detect(name: String) -> Brand? {
        let lower = name.lowercased()
        if lower.contains("qcy") || lower.hasPrefix("melobuds") || lower.hasPrefix("ailybuds") {
            return .qcy
        }
        if lower.hasPrefix("nothing") || lower.hasPrefix("ear (") || lower.hasPrefix("ear(")
            || lower.hasPrefix("cmf") {
            return .nothing
        }
        if lower.hasPrefix("realme") || lower.hasPrefix("oppo enco") {
            return .realme
        }
        if lower.hasPrefix("oneplus") {
            return .oneplus
        }
        if lower.hasPrefix("boat") || lower.contains("airdopes") || lower.contains("rockerz")
            || lower.contains("nirvana") {
            return .boat
        }
        if lower.contains("soundcore") || lower.contains("liberty") || lower.contains("space a") || lower.contains("life p") {
            return .soundcore
        }
        if lower.contains("galaxy buds") || (lower.hasPrefix("buds") && !lower.contains("melo") && !lower.contains("aily")) {
            return .samsung
        }
        if lower.hasPrefix("wf-") || lower.hasPrefix("wh-") || lower.hasPrefix("wf ") || lower.hasPrefix("wh ") || lower.contains("linkbuds") {
            return .sony
        }
        if lower.contains("redmi buds") || lower.contains("xiaomi buds") {
            return .xiaomi
        }
        return nil
    }
}

/// Watches macOS Bluetooth connections, picks the right driver for any
/// supported earbuds, and republishes driver state to the UI.
@MainActor
final class BudsManager: NSObject, ObservableObject {
    @Published private(set) var devices: [DeviceState] = []
    @Published var selectedAddress: String?
    /// Supported earbuds that have connected while the app was running, most recent first.
    @Published private(set) var history: [KnownDevice] = DeviceHistory.load()
    /// Addresses with a connect or disconnect in flight.
    @Published private(set) var pendingAddresses: Set<String> = []
    /// QCY devices whose SDP records are being refreshed before a driver is chosen.
    private var sdpQueried: Set<String> = []

    private var drivers: [String: EarbudDriver] = [:]
    /// Bluetooth addresses, parallel to `devices`.
    @Published private(set) var order: [String] = []
    private var pollTimer: Timer?
    private var batteryTimer: Timer?
    private var connectNotification: IOBluetoothUserNotification?
    /// Keeps App Nap from throttling the poll timer and Bluetooth callbacks while the
    /// menu bar panel is closed; otherwise new links can go unnoticed for many seconds.
    private var activity: NSObjectProtocol?
    /// Per-device link-down notifications, so a disconnect shows up at once instead of on the next poll.
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    /// Connect attempts per address; a page that fails while the buds wake up is retried once.
    private var connectAttempts: [String: Int] = [:]
    private var lastLinkReset: [String: Date] = [:]
    private var lastChannelRetry: [String: (Date, Int)] = [:]
    private var connectingSince: [String: Date] = [:]

    /// Address of the earbuds the panel's header shows.
    var currentAddress: String? {
        guard !order.isEmpty else { return nil }
        if let address = selectedAddress, order.contains(address) { return address }
        return order.first
    }

    /// Known earbuds other than the ones in the header.
    var otherDevices: [KnownDevice] {
        history.filter { $0.address != currentAddress }
    }

    func disconnectCurrent() {
        guard let address = currentAddress else { return }
        disconnectDevice(address: address)
    }

    var selected: DeviceState? {
        guard let address = selectedAddress, let index = order.firstIndex(of: address),
              index < devices.count else { return devices.first }
        return devices[index]
    }

    private var selectedDriver: EarbudDriver? {
        if let address = selectedAddress, let driver = drivers[address] { return driver }
        return order.first.flatMap { drivers[$0] }
    }

    override init() {
        super.init()
        // The menu bar label renders at launch; start watching right after.
        DispatchQueue.main.async { self.start() }
    }

    private func start() {
        guard pollTimer == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Watching for earbuds connecting and disconnecting"
        )
        BudRinger.shared.onAutoStop = { [weak self] in
            guard let self, let device = self.selected else { return }
            if device.isRingingLeft { self.ringBud(left: true, start: false) }
            if device.isRingingRight { self.ringBud(left: false, start: false) }
        }
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
        // Disconnect notifications are per device; a slow poll also catches
        // anything the notifications miss (sleep/wake, renamed devices).
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshConnectedDevices() }
        }
        // Some buds (JieLi QCY) never push battery changes, so poll.
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            // Only connected drivers: sending on a closed channel would mark the device failed.
            Task { @MainActor in
                self?.drivers.values.filter { $0.state.connection == .connected }.forEach { $0.requestBattery() }
            }
        }

        // Sleep / Wake auto-reconnect: re-establishes control channel without manual reconnect
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            connectionLog.info("Mac woke from sleep — scheduling Bluetooth auto-reconnect")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                Task { @MainActor in
                    self?.refreshConnectedDevices()
                    // A channel that died during sleep only shows when something is sent;
                    // ask for battery now so it's rebuilt in seconds, not at the next poll.
                    self?.drivers.values.filter { $0.state.connection == .connected }.forEach { $0.requestBattery() }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                Task { @MainActor in self?.refreshConnectedDevices() }
            }
        }

        refreshConnectedDevices()
    }

    func refreshConnectedDevices() {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let connected = paired.filter { $0.isConnected() }
        let connectedAddresses = Set(connected.compactMap { $0.addressString })

        for address in order where !connectedAddresses.contains(address) {
            removeDriver(address: address)
        }
        reopenFailedChannels()
        for device in connected {
            guard let address = device.addressString, drivers[address] == nil,
                  let name = device.name, let brand = Brand.detect(name: name) else { continue }
            // QCY's JieLi-vs-BLE choice reads the SDP records, which can be missing on a
            // first connection. Refresh them once; sdpQueryComplete picks the device up after.
            if brand == .qcy, (device.services ?? []).isEmpty, !sdpQueried.contains(address) {
                sdpQueried.insert(address)
                device.performSDPQuery(self)
                continue
            }
            addDriver(makeDriver(brand: brand, device: device, name: name), device: device, address: address)
        }
    }

    /// The Bluetooth link is up but the control channel isn't (it failed while the
    /// buds were still waking up, or the buds dropped it): reopen it in the background
    /// instead of waiting for the user to press reload.
    private func reopenFailedChannels() {
        for (address, driver) in drivers {
            switch driver.state.connection {
            case .failed, .disconnected:
                connectingSince[address] = nil
            case .connected:
                lastChannelRetry[address] = nil
                connectingSince[address] = nil
                continue
            case .connecting:
                // Every step under "connecting" has its own timeout, so this only
                // catches something stuck that nothing else will retry.
                let since = connectingSince[address] ?? Date()
                connectingSince[address] = since
                guard Date().timeIntervalSince(since) > 20 else { continue }
                connectionLog.error("\(driver.state.name, privacy: .public) stuck connecting; restarting")
                connectingSince[address] = nil
            }
            // Back off (5, 10, 20, 40, 60 s) in case the phone app is holding the channel.
            let (last, count) = lastChannelRetry[address] ?? (.distantPast, 0)
            guard Date().timeIntervalSince(last) >= min(5 * pow(2, Double(count)), 60) else { continue }
            lastChannelRetry[address] = (Date(), count + 1)
            // Refused twice in a row with the link up: macOS can keep the channel reserved
            // for a process that already quit, and only a fresh link clears that. A
            // reconnect takes under a second, and the channel opens right after.
            let name = driver.state.name
            if count >= 1, canResetLink(address) {
                connectionLog.info("control channel refused again for \(name, privacy: .public); resetting link")
                reconnectLink(named: name, restoreAudio: isAudioOutput(name))
                continue
            }
            connectionLog.info("reopening control channel for \(name, privacy: .public), try \(count + 1)")
            driver.disconnect()
            driver.connect()
        }
    }

    func closeAllChannels() {
        drivers.values.forEach { $0.disconnect() }
    }

    func refreshSelected() {
        selectedDriver?.requestBattery()
    }

    func setANCMode(_ mode: ANCMode) {
        selectedDriver?.setANCMode(mode)
    }

    func setEQ(_ preset: EQPreset) {
        selectedDriver?.setEQ(preset)
    }

    func setANCLevel(_ level: Int) {
        selectedDriver?.setANCLevel(level)
    }

    func setCustomEQ(_ eq: CustomEQ) {
        selectedDriver?.setCustomEQ(eq)
    }

    func setTouchAction(_ action: UInt8, forGesture gesture: UInt8) {
        selectedDriver?.setTouchAction(action, forGesture: gesture)
    }

    func setGamingMode(_ enabled: Bool) {
        selectedDriver?.setGamingMode(enabled)
    }

    func setInEarDetection(_ enabled: Bool) {
        selectedDriver?.setInEarDetection(enabled)
    }

    func setMultipoint(_ enabled: Bool) {
        selectedDriver?.setMultipoint(enabled)
    }

    func ringBud(left: Bool, start: Bool) {
        if start, let buds = selected {
            if let audio = AppDelegate.shared?.audio, let dev = audio.device(named: buds.name) {
                audio.select(dev)
            }
        }
        selectedDriver?.ringBud(left: left, start: start)
        BudRinger.shared.ring(left: left, start: start, deviceName: selected?.name)
        let addr = selectedAddress ?? order.first
        if let idx = order.firstIndex(where: { $0 == addr }) {
            if left { devices[idx].isRingingLeft = start }
            else { devices[idx].isRingingRight = start }
        }
    }

    /// Reopens the control channel. If the Bluetooth link itself is down, pages the
    /// buds instead, which is what "reconnect" means to someone pressing the button.
    func reconnectSelected() {
        guard let address = selectedAddress ?? order.first, let driver = drivers[address] else { return }
        guard IOBluetoothDevice(addressString: address)?.isConnected() == true else {
            connectDevice(address: address)
            return
        }
        lastChannelRetry[address] = nil
        driver.disconnect()
        // The transport waits out the close before reopening.
        driver.connect()
    }

    // MARK: Connect / disconnect

    func isConnected(_ address: String) -> Bool {
        drivers[address] != nil
    }

    /// Asks macOS to drop the Bluetooth link, the same as Disconnect in System Settings.
    func disconnectDevice(address: String) {
        BudRinger.shared.stopAll()
        guard let device = IOBluetoothDevice(addressString: address) else { return }
        connectionLog.info("disconnect \(address, privacy: .public) requested")
        pendingAddresses.insert(address)
        device.closeConnection()
        // deviceDisconnected normally clears this sooner; this is the fallback.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.pendingAddresses.remove(address)
            self?.refreshConnectedDevices()
        }
    }

    /// Opens the Bluetooth link to a paired device; macOS then brings up audio.
    /// Buds that were just disconnected, or are still waking up in the case, often
    /// miss the first page, so failed or silent attempts are retried a few times.
    func connectDevice(address: String, handOver: Bool = true) {
        guard IOBluetoothDevice(addressString: address) != nil,
              pendingAddresses.insert(address).inserted else { return }
        connectAttempts[address] = 0
        guard handOver else {
            attemptConnect(address)
            return
        }
        // The Mac plays to one pair at a time, and paging new buds while another pair
        // is streaming often times out. Hand over the way AirPods do: drop the other
        // buds first, then page.
        let others = order.filter { $0 != address }
        guard !others.isEmpty else {
            attemptConnect(address)
            return
        }
        connectionLog.info("switching to \(address, privacy: .public): disconnecting other earbuds")
        BudRinger.shared.stopAll()
        for other in others { IOBluetoothDevice(addressString: other)?.closeConnection() }
        connectWhenLinksDown(others, then: address, deadline: Date().addingTimeInterval(3))
    }

    private func connectWhenLinksDown(_ others: [String], then address: String, deadline: Date, reset: Bool = false) {
        let stillUp = others.contains { IOBluetoothDevice(addressString: $0)?.isConnected() == true }
        guard stillUp, Date() < deadline else {
            if reset {
                // Reconnecting the same buds: leave any other connected pair alone.
                connectDevice(address: address, handOver: false)
            } else {
                attemptConnect(address)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.connectWhenLinksDown(others, then: address, deadline: deadline, reset: reset)
        }
    }

    private static let maxConnectAttempts = 4
    /// A page lasts about 5 s and bluetoothd retries it up to three times on its own
    /// before calling back, so an attempt is only treated as lost well after that.
    /// Starting another while one is in flight slows the link down instead.
    private static let connectWatchdog: TimeInterval = 30

    private func attemptConnect(_ address: String) {
        guard pendingAddresses.contains(address), let device = IOBluetoothDevice(addressString: address) else { return }
        if device.isConnected() {
            finishConnect(address)
            return
        }
        let attempt = (connectAttempts[address] ?? 0) + 1
        connectAttempts[address] = attempt
        let status = device.openConnection(self)
        connectionLog.info("connect \(address, privacy: .public) attempt \(attempt): open returned \(status)")
        if status == kIOReturnSuccess { watchForLink(address, attempt: attempt, deadline: Date().addingTimeInterval(8)) }
        // No callback comes when the open is refused outright, and sometimes none comes at all.
        let delay = status == kIOReturnSuccess ? Self.connectWatchdog : 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.connectAttempts[address] == attempt else { return }
            connectionLog.info("connect \(address, privacy: .public) attempt \(attempt): no answer")
            self.retryConnect(address)
        }
    }

    /// macOS reports a finished page about half a second after the radio link is
    /// actually up. Watch the link directly so the control channel starts right away.
    private func watchForLink(_ address: String, attempt: Int, deadline: Date) {
        guard connectAttempts[address] == attempt, Date() < deadline else { return }
        if drivers[address] == nil, IOBluetoothDevice(addressString: address)?.isConnected() == true {
            connectionLog.info("link up for \(address, privacy: .public) (seen directly)")
            refreshConnectedDevices()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.watchForLink(address, attempt: attempt, deadline: deadline)
        }
    }

    private func retryConnect(_ address: String) {
        guard pendingAddresses.contains(address) else { return }
        if IOBluetoothDevice(addressString: address)?.isConnected() == true {
            finishConnect(address)
        } else if (connectAttempts[address] ?? 0) < Self.maxConnectAttempts {
            attemptConnect(address)
        } else {
            connectionLog.error("connect \(address, privacy: .public): gave up after \(Self.maxConnectAttempts) attempts")
            finishConnect(address)
        }
    }

    private func finishConnect(_ address: String) {
        connectAttempts[address] = nil
        pendingAddresses.remove(address)
        refreshConnectedDevices()
    }

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        connectionLog.info("link up: \(device.name ?? "?", privacy: .public) status \(status)")
        // IOBluetooth may call back off the main thread; a second concurrent refresh
        // would start a duplicate driver racing for the same RFCOMM channel.
        DispatchQueue.main.async { [weak self] in
            guard let self, let address = device.addressString else { return }
            guard self.connectAttempts[address] != nil else {
                self.refreshConnectedDevices()
                return
            }
            if status == kIOReturnSuccess || device.isConnected() {
                // The transport retries quickly if the buds aren't ready for a control channel yet.
                self.finishConnect(address)
            } else {
                // Invalidate this attempt's watchdog, then try again after a short pause.
                let attempt = self.connectAttempts[address] ?? 0
                self.connectAttempts[address] = -attempt
                // The link sometimes comes up just after a failed page reports back, so
                // give it a moment before paging again.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.connectAttempts[address] == -attempt else { return }
                    self.connectAttempts[address] = attempt
                    self.retryConnect(address)
                }
            }
        }
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        DispatchQueue.main.async { [weak self] in self?.refreshConnectedDevices() }
    }

    /// Drops and re-opens the link of the named buds when their audio stream is stuck,
    /// then routes sound back to them. At most once a minute per device, so a pair
    /// that keeps failing can't loop.
    func reconnectLink(named name: String, restoreAudio: Bool = true) {
        guard let index = devices.firstIndex(where: { $0.name == name }),
              let device = IOBluetoothDevice(addressString: order[index]) else { return }
        let address = order[index]
        guard canResetLink(address) else { return }
        lastLinkReset[address] = Date()
        connectionLog.error("resetting link to \(name, privacy: .public)")
        device.closeConnection()
        // Re-page as soon as the link is down rather than after a fixed wait.
        connectWhenLinksDown([address], then: address, deadline: Date().addingTimeInterval(3), reset: true)
        if restoreAudio {
            AppDelegate.shared?.audio.selectWhenAvailable(named: name, deadline: Date().addingTimeInterval(25))
        }
    }

    /// At most one link reset per device every two minutes, so buds that keep
    /// refusing (held by a phone, for example) can't be bounced in a loop.
    private func canResetLink(_ address: String) -> Bool {
        guard let last = lastLinkReset[address] else { return true }
        return Date().timeIntervalSince(last) > 120
    }

    private func isAudioOutput(_ name: String) -> Bool {
        guard let audio = AppDelegate.shared?.audio, let device = audio.device(named: name) else { return false }
        return audio.defaultDeviceID == device.id
    }

    /// Removes a disconnected device from the history list (it stays paired in macOS).
    func forget(address: String) {
        guard drivers[address] == nil else { return }
        history.removeAll { $0.address == address }
        DeviceHistory.save(history)
    }

    // MARK: History

    private func recordConnection(address: String, name: String) {
        if let index = history.firstIndex(where: { $0.address == address }) {
            history[index].name = name
            history[index].lastConnected = Date()
        } else {
            history.append(KnownDevice(address: address, name: name, lastConnected: Date()))
        }
        history.sort { $0.lastConnected > $1.lastConnected }
        DeviceHistory.save(history)
    }

    private func recordBattery(address: String, battery: BatteryStatus) {
        guard let index = history.firstIndex(where: { $0.address == address }) else { return }
        var entry = history[index]
        entry.left = battery.left?.percent ?? entry.left
        entry.right = battery.right?.percent ?? entry.right
        entry.caseBattery = battery.caseBattery?.percent ?? entry.caseBattery
        entry.combined = battery.combined?.percent ?? entry.combined
        entry.lastConnected = Date()
        guard entry.left != history[index].left || entry.right != history[index].right
            || entry.caseBattery != history[index].caseBattery || entry.combined != history[index].combined else { return }
        history[index] = entry
        DeviceHistory.save(history)
    }

    private func makeDriver(brand: Brand, device: IOBluetoothDevice, name: String) -> EarbudDriver {
        switch brand {
        case .qcy:
            if QCYJieLiDriver.matches(device) { return QCYJieLiDriver(device: device, name: name) }
            return QCYDriver(name: name)
        case .nothing: return NothingDriver(device: device, name: name)
        case .realme: return RealmeDriver(device: device, name: name, brand: .realme)
        // OnePlus Buds use the same HeyMelody protocol as realme and OPPO.
        case .oneplus: return RealmeDriver(device: device, name: name, brand: .oneplus)
        // boAt's protocol isn't documented, and models use different chips.
        case .boat: return GenericDriver(device: device, name: name, brand: .boat)
        case .soundcore: return SoundcoreDriver(device: device, name: name)
        case .samsung: return GalaxyBudsDriver(device: device, name: name)
        case .sony: return SonyDriver(device: device, name: name)
        case .xiaomi: return XiaomiDriver(device: device, name: name)
        }
    }

    private func addDriver(_ driver: EarbudDriver, device: IOBluetoothDevice, address: String) {
        drivers[address] = driver
        disconnectNotifications[address] = device.register(
            forDisconnectNotification: self,
            selector: #selector(deviceDisconnected(_:device:))
        )
        order.append(address)
        devices.append(driver.state)
        recordConnection(address: address, name: driver.state.name)
        driver.onStateChange = { [weak self] state in
            guard let self, let index = self.order.firstIndex(of: address) else { return }
            self.devices[index] = state
            self.recordBattery(address: address, battery: state.battery)
            NotificationManager.shared.checkBattery(for: state, address: address)
        }
        if selectedAddress == nil { selectedAddress = address }
        driver.connect()

        // Auto-switch sound output to the earbuds as soon as macOS publishes their audio device.
        if Preferences.shared.autoSwitchAudioOutput {
            AppDelegate.shared?.audio.selectWhenAvailable(named: driver.state.name)
        }

        // Buds that are still tied up with another device (or stuck after a disconnect)
        // accept the link but refuse audio and control. Dropping and re-opening the link
        // once usually clears it.
        let name = driver.state.name
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, let driver = self.drivers[address], driver.state.connection != .connected,
                  AppDelegate.shared?.audio.device(named: name) == nil else { return }
            connectionLog.error("\(name, privacy: .public) linked but refused audio and control")
            self.reconnectLink(named: name)
        }
    }

    private func removeDriver(address: String) {
        guard let index = order.firstIndex(of: address) else { return }
        // Buds dropping out of range is when Find My gets used; don't leave the
        // alarm blaring from the Mac speakers that audio falls back to.
        if devices[index].isRingingLeft || devices[index].isRingingRight { BudRinger.shared.stopAll() }
        NotificationManager.shared.reset(for: address)
        disconnectNotifications.removeValue(forKey: address)?.unregister()
        lastChannelRetry[address] = nil
        if let entry = history.firstIndex(where: { $0.address == address }) {
            history[entry].lastConnected = Date()
            DeviceHistory.save(history)
        }
        drivers[address]?.onStateChange = nil
        drivers[address]?.disconnect()
        drivers[address] = nil
        order.remove(at: index)
        devices.remove(at: index)
        if selectedAddress == address { selectedAddress = order.first }
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        connectionLog.info("link up: \(device.name ?? "?", privacy: .public)")
        // Open the control channel right away (the transport retries if the buds
        // aren't ready), on the main thread so refreshes never overlap.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let address = device.addressString, self.connectAttempts[address] != nil {
                self.finishConnect(address)
            } else {
                self.refreshConnectedDevices()
            }
        }
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        connectionLog.info("link down: \(device.name ?? "?", privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            if let address = device.addressString { self?.pendingAddresses.remove(address) }
            self?.refreshConnectedDevices()
        }
    }

    /// Dumps a formatted diagnostic report of connected Bluetooth devices, advertised SDP records, and battery status.
    func exportBluetoothDebugInfo() -> String {
        var report = "=== UniBuds Bluetooth Diagnostics ===\n"
        report += "Date: \(ISO8601DateFormatter().string(from: Date()))\n"
        report += "OS: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n\n"

        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let connected = paired.filter { $0.isConnected() }

        report += "Connected Devices (\(connected.count)):\n"
        if connected.isEmpty {
            report += "  (None connected)\n"
        }

        for dev in connected {
            report += "----------------------------------------\n"
            report += "Name: \(dev.name ?? "Unknown")\n"
            report += "Address: \(dev.addressString ?? "Unknown")\n"
            report += "Paired: \(dev.isPaired())\n"
            report += "Connected: \(dev.isConnected())\n"
            if let brand = Brand.detect(name: dev.name ?? "") {
                report += "Detected Brand: \(brand.rawValue)\n"
            } else {
                report += "Detected Brand: None (unrecognized)\n"
            }

            if let services = dev.services as? [IOBluetoothSDPServiceRecord] {
                report += "SDP Services (\(services.count)):\n"
                for s in services {
                    let name = s.getServiceName() ?? "(unnamed)"
                    var channel: BluetoothRFCOMMChannelID = 0
                    if s.getRFCOMMChannelID(&channel) == kIOReturnSuccess {
                        report += "  • \(name) (RFCOMM Channel \(channel))\n"
                    } else {
                        report += "  • \(name)\n"
                    }
                }
            } else {
                report += "SDP Services: none queried or available\n"
            }
        }

        report += "\nActive Drivers in UniBuds (\(devices.count)):\n"
        for (idx, devState) in devices.enumerated() {
            report += "[\(idx + 1)] \(devState.name) (\(devState.brand.rawValue))\n"
            report += "  Connection: \(devState.connection)\n"
            report += "  Battery: L: \(devState.battery.left?.percent.description ?? "-")%  R: \(devState.battery.right?.percent.description ?? "-")%  Case: \(devState.battery.caseBattery?.percent.description ?? "-")%  Combined: \(devState.battery.combined?.percent.description ?? "-")%\n"
            report += "  ANC: \(devState.ancMode?.rawValue ?? "-") (Supported: \(devState.supportedANCModes.map(\.rawValue).joined(separator: ", ")))\n"
            report += "  Gaming: \(devState.supportsGamingMode ? (devState.gamingModeEnabled ? "On" : "Off") : "N/A")\n"
            report += "  In-Ear: \(devState.supportsInEarDetection ? (devState.inEarDetectionEnabled ? "On" : "Off") : "N/A")\n"
            report += "  Multipoint: \(devState.supportsMultipoint ? (devState.multipointEnabled ? "On" : "Off") : "N/A")\n"
        }
        report += "========================================\n"
        return report
    }
}
