import CoreBluetooth
import Foundation
import IOBluetooth
import IOKit
import IOKit.hid

/// A Bluetooth (Classic or LE) mouse paired with this Mac.
struct BluetoothMouse: Identifiable, Equatable {
    /// Lowercase, colon-separated, as IOBluetooth prints it.
    let address: String
    let name: String
    var battery: Int?
    var connected: Bool

    var id: String { address }
}

/// Lists paired Bluetooth mice, connects and disconnects them, and controls the
/// system-wide pointer and scroll speed, the same settings as System Settings › Mouse.
@MainActor
final class MouseManager: NSObject, ObservableObject {
    static let trackingRange: ClosedRange<Double> = 0...3
    static let scrollRange: ClosedRange<Double> = 0...2

    private static let trackingDefaultsKey = "com.apple.mouse.scaling"
    private static let scrollDefaultsKey = "com.apple.scrollwheel.scaling"

    @Published private(set) var mice: [BluetoothMouse] = []
    @Published private(set) var trackingSpeed: Double
    @Published private(set) var scrollSpeed: Double
    /// Addresses with a connect or disconnect in flight.
    @Published private(set) var pendingAddresses: Set<String> = []
    /// Left-handed mode: the right button clicks and the left one opens menus.
    @Published var swapButtons = UserDefaults.standard.bool(forKey: "mouseSwapButtons") {
        didSet {
            UserDefaults.standard.set(swapButtons, forKey: "mouseSwapButtons")
            applyButtonMode()
        }
    }
    @Published var lowBatteryAlerts = UserDefaults.standard.object(forKey: "mouseLowBatteryAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lowBatteryAlerts, forKey: "mouseLowBatteryAlerts") }
    }
    static let lowBatteryLevel = 15
    /// Mice already warned about, so each low-battery alert is posted once per discharge.
    private var warnedLowBattery: Set<String> = []

    private let hidClient = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private var pollTimer: Timer?
    /// What System Information reports: battery levels (IOKit only has them for
    /// Apple mice) and paired mice that aren't connected right now.
    private var profiler = ProfilerReport()
    private var lastProfilerRun = Date.distantPast
    private var profilerRunning = false

    /// LE mice are connected through CoreBluetooth, which knows them by a per-Mac
    /// identifier rather than their address; it is learned while each mouse is connected.
    private var central: CBCentralManager?
    private var peripherals: [String: CBPeripheral] = [:]
    private static let peripheralIDsKey = "mousePeripheralIDs"
    private var peripheralIDs = UserDefaults.standard.dictionary(forKey: peripheralIDsKey) as? [String: String] ?? [:]
    /// The connection state each pending address is waiting for.
    private var pendingTarget: [String: Bool] = [:]

    override init() {
        trackingSpeed = Self.readSpeed(key: Self.trackingDefaultsKey, hidKey: kIOHIDMouseAccelerationType,
                                       client: hidClient) ?? 1
        scrollSpeed = Self.readSpeed(key: Self.scrollDefaultsKey, hidKey: kIOHIDMouseScrollAccelerationKey,
                                     client: hidClient) ?? 0.3125
        super.init()
        if swapButtons { applyButtonMode() }
        central = CBCentralManager(delegate: self, queue: .main)
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: Speed

    /// Applies immediately; `persist` also saves it so it survives logout (call once the drag ends).
    func setTrackingSpeed(_ value: Double, persist: Bool) {
        trackingSpeed = value.clamped(to: Self.trackingRange)
        apply(trackingSpeed, hidKey: kIOHIDMouseAccelerationType)
        if persist { save(trackingSpeed, key: Self.trackingDefaultsKey) }
    }

    func setScrollSpeed(_ value: Double, persist: Bool) {
        scrollSpeed = value.clamped(to: Self.scrollRange)
        apply(scrollSpeed, hidKey: kIOHIDMouseScrollAccelerationKey)
        if persist { save(scrollSpeed, key: Self.scrollDefaultsKey) }
    }

    private func apply(_ value: Double, hidKey: String) {
        // The HID system takes 16.16 fixed point.
        let fixed = NSNumber(value: Int((value * 65536).rounded()))
        IOHIDEventSystemClientSetProperty(hidClient, hidKey as NSString as CFString, fixed)
    }

    /// kIOHIDPointerButtonMode: 1 reverses left and right clicks, 2 is the normal two-button mode.
    /// The HID system applies it to every mouse, including ones that connect later.
    private func applyButtonMode() {
        IOHIDEventSystemClientSetProperty(hidClient, kIOHIDPointerButtonMode as NSString as CFString,
                                          NSNumber(value: swapButtons ? 1 : 2))
    }

    private func save(_ value: Double, key: String) {
        CFPreferencesSetValue(key as CFString, NSNumber(value: value), kCFPreferencesAnyApplication,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static func readSpeed(key: String, hidKey: String, client: IOHIDEventSystemClient) -> Double? {
        if let value = CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
                                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber {
            return value.doubleValue
        }
        if let fixed = IOHIDEventSystemClientCopyProperty(client, hidKey as NSString as CFString) as? NSNumber {
            return fixed.doubleValue / 65536
        }
        return nil
    }

    // MARK: Devices

    func refresh() {
        let connected = Self.connectedMice().map { mouse -> BluetoothMouse in
            var mouse = mouse
            if mouse.battery == nil { mouse.battery = profiler.battery[mouse.address] }
            return mouse
        }
        let connectedAddresses = Set(connected.map(\.address))
        let disconnected = profiler.pairedMice
            .filter { !connectedAddresses.contains($0.address) }
            .map { BluetoothMouse(address: $0.address, name: $0.name, battery: nil, connected: false) }
        let found = connected + disconnected
        if found != mice { mice = found }
        checkBattery(connected)

        for (address, target) in pendingTarget where connectedAddresses.contains(address) == target {
            finishPending(address)
        }
        learnPeripheralIDs()

        // Third-party mice only report battery through bluetoothd; ask it every couple of
        // minutes, or sooner when a mouse shows up that it hasn't reported yet.
        let sinceLastRun = Date().timeIntervalSince(lastProfilerRun)
        let unknown = connected.contains { $0.battery == nil }
        if sinceLastRun > (connected.isEmpty ? 300 : 120) || (unknown && sinceLastRun > 15) {
            refreshProfiler()
        }
    }

    private func checkBattery(_ connected: [BluetoothMouse]) {
        for mouse in connected {
            guard let battery = mouse.battery else { continue }
            if battery > Self.lowBatteryLevel + 5 {
                warnedLowBattery.remove(mouse.address)
            } else if battery <= Self.lowBatteryLevel, lowBatteryAlerts,
                      warnedLowBattery.insert(mouse.address).inserted {
                NotificationManager.shared.postLowBattery(title: "\(mouse.name) Low Battery",
                                                          body: "\(battery)% remaining. Consider charging soon.",
                                                          id: mouse.address)
            }
        }
    }

    /// LE mice connect the moment they advertise, so this also catches a mouse
    /// that is asleep: it links up as soon as it's moved or clicked.
    func connect(_ mouse: BluetoothMouse) {
        guard begin(mouse.address, target: true, timeout: 30) else { return }
        if let peripheral = peripheral(for: mouse.address) {
            connectionLog.info("mouse connect \(mouse.name, privacy: .public) via CoreBluetooth")
            central?.connect(peripheral)
        } else {
            let status = IOBluetoothDevice(addressString: mouse.address)?.openConnection()
            connectionLog.info("mouse connect \(mouse.name, privacy: .public) via IOBluetooth: \(status ?? -1)")
        }
    }

    func disconnect(_ mouse: BluetoothMouse) {
        guard begin(mouse.address, target: false, timeout: 10) else { return }
        if let peripheral = peripheral(for: mouse.address) {
            central?.cancelPeripheralConnection(peripheral)
        }
        let status = IOBluetoothDevice(addressString: mouse.address)?.closeConnection()
        connectionLog.info("mouse disconnect \(mouse.name, privacy: .public): \(status ?? -1)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh() }
    }

    private func begin(_ address: String, target: Bool, timeout: TimeInterval) -> Bool {
        guard pendingAddresses.insert(address).inserted else { return false }
        pendingTarget[address] = target
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.pendingTarget[address] == target else { return }
            connectionLog.info("mouse \(target ? "connect" : "disconnect", privacy: .public) \(address, privacy: .public) timed out")
            self.finishPending(address)
            // Stop waiting for an LE mouse that never woke up.
            if target, let peripheral = self.peripherals[address], peripheral.state != .connected {
                self.central?.cancelPeripheralConnection(peripheral)
            }
        }
        return true
    }

    private func finishPending(_ address: String) {
        pendingTarget[address] = nil
        pendingAddresses.remove(address)
    }

    private func peripheral(for address: String) -> CBPeripheral? {
        if let peripheral = peripherals[address] { return peripheral }
        guard let central, central.state == .poweredOn,
              let id = peripheralIDs[address].flatMap(UUID.init(uuidString:)),
              let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first else { return nil }
        peripherals[address] = peripheral
        return peripheral
    }

    /// Matches connected LE peripherals to mice by name and remembers their identifiers.
    private func learnPeripheralIDs() {
        guard let central, central.state == .poweredOn else { return }
        let unknown = mice.filter { $0.connected && peripheralIDs[$0.address] == nil }
        guard !unknown.isEmpty else { return }
        let services = [CBUUID(string: "1812"), CBUUID(string: "180F")]
        let connectedPeripherals = central.retrieveConnectedPeripherals(withServices: services)
        for mouse in unknown {
            guard let peripheral = connectedPeripherals.first(where: { $0.name == mouse.name }) else { continue }
            peripheralIDs[mouse.address] = peripheral.identifier.uuidString
            peripherals[mouse.address] = peripheral
        }
        UserDefaults.standard.set(peripheralIDs, forKey: Self.peripheralIDsKey)
    }

    /// Bluetooth HID devices whose primary usage is Generic Desktop › Mouse.
    private static func connectedMice() -> [BluetoothMouse] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [BluetoothMouse] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let transport = property(service, "Transport") as? String,
                  transport.localizedCaseInsensitiveContains("bluetooth"),
                  (property(service, kIOHIDPrimaryUsagePageKey) as? Int) == kHIDPage_GenericDesktop,
                  (property(service, kIOHIDPrimaryUsageKey) as? Int) == kHIDUsage_GD_Mouse,
                  let rawAddress = property(service, "DeviceAddress") as? String else { continue }
            let address = rawAddress.lowercased().replacingOccurrences(of: "-", with: ":")
            guard !result.contains(where: { $0.address == address }) else { continue }
            let name = property(service, kIOHIDProductKey) as? String ?? "Bluetooth Mouse"
            // Apple mice publish BatteryPercent on a child service.
            let battery = IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "BatteryPercent" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively)) as? Int
            result.append(BluetoothMouse(address: address, name: name, battery: battery, connected: true))
        }
        return result.sorted { $0.name < $1.name }
    }

    private static func property(_ service: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Reads System Information's Bluetooth report off the main thread.
    private func refreshProfiler() {
        guard !profilerRunning else { return }
        profilerRunning = true
        lastProfilerRun = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = Self.profilerReport()
            DispatchQueue.main.async {
                self?.profilerRunning = false
                if let report { self?.profiler = report }
                self?.refresh()
            }
        }
    }

    private struct ProfilerReport {
        var battery: [String: Int] = [:]
        var pairedMice: [(address: String, name: String)] = []
    }

    private nonisolated static func profilerReport() -> ProfilerReport? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controllers = json["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        var report = ProfilerReport()
        for controller in controllers {
            for key in ["device_connected", "device_not_connected"] {
                // Each entry is a one-item dictionary: device name → details.
                for entry in controller[key] as? [[String: [String: Any]]] ?? [] {
                    for (name, info) in entry {
                        guard let address = (info["device_address"] as? String)?.lowercased() else { continue }
                        if let level = (info["device_batteryLevelMain"] as? String).flatMap({ Int($0.filter(\.isNumber)) }) {
                            report.battery[address] = level
                        }
                        if info["device_minorType"] as? String == "Mouse" {
                            report.pairedMice.append((address, name))
                        }
                    }
                }
            }
        }
        return report
    }
}

extension MouseManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            connectionLog.info("mouse link up: \(peripheral.name ?? "?", privacy: .public)")
            self.refresh()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            connectionLog.info("mouse connect failed: \(error?.localizedDescription ?? "?", privacy: .public)")
            self.refresh()
        }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
