import SwiftUI

@main
struct UniBudsApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuPopoverView()
                .environmentObject(appDelegate.manager)
                .environmentObject(appDelegate.audio)
                .environmentObject(appDelegate.mouse)
        } label: {
            MenuBarLabel()
                .environmentObject(appDelegate.manager)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar glyph, redrawn whenever the selected device's state changes.
private struct MenuBarLabel: View {
    @EnvironmentObject private var manager: BudsManager
    @AppStorage("menuBarIconStyle") private var iconStyle = MenuBarIconStyle.appLogo
    @AppStorage("showBatteryInMenuBar") private var showBattery = false

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: MenuBarIcon.image(for: status, style: effectiveStyle))
            if showBattery, let text = batteryText {
                Text(text)
                    .font(.system(.caption2, design: .rounded).monospacedDigit())
            }
        }
    }

    /// Lowest-bud battery percentage or combined headset battery.
    private var batteryText: String? {
        guard let device = manager.selected, device.connection == .connected else { return nil }
        let bat = device.battery
        var levels: [Int] = []
        if let l = bat.left?.percent, l > 0 { levels.append(l) }
        if let r = bat.right?.percent, r > 0 { levels.append(r) }
        if let c = bat.combined?.percent, c > 0 { levels.append(c) }
        guard let lowest = levels.min() else { return nil }
        return "\(lowest)%"
    }

    /// Automatically uses neckband icon for neckband models if default icon style is active.
    private var effectiveStyle: MenuBarIconStyle {
        if iconStyle == .earbuds, manager.selected?.formFactor == .neckband {
            return .neckband
        }
        return iconStyle
    }

    /// Charging wins over noise mode; noise modes update the glyph dynamically.
    private var status: MenuBarIcon.Status {
        guard let device = manager.selected, device.connection == .connected else { return .disconnected }
        let battery = device.battery
        if [battery.left, battery.right].contains(where: { $0?.charging == true }) { return .charging }
        if device.ancMode == .transparency { return .transparency }
        if device.ancMode == .noiseCancellation { return .ancOn }
        if device.ancMode == .adaptive { return .adaptive }
        if device.ancMode == .off { return .off }
        return .connected
    }
}

/// Owns the shared state and shows the full settings window when the app is opened
/// from Finder or Launchpad (a crowded menu bar or the notch can hide the menu bar
/// icon) or from the gear in the menu bar panel.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// SwiftUI wraps the delegate, so `NSApp.delegate` isn't this object; views reach it here.
    private(set) static weak var shared: AppDelegate?

    let manager = BudsManager()
    let audio = AudioOutput()
    let mouse = MouseManager()
    private var window: NSWindow?
    /// The app that was in front before the window opened; it gets focus back on close.
    private var previousApp: NSRunningApplication?

    override init() {
        super.init()
        Self.shared = self
        // Earbuds accept a single control connection, so two running copies lock each
        // other out. A second launch (Finder, login item, an update racing a relaunch)
        // hands over to the copy that's already running. Command-line calls are exempt.
        // This runs before BudsManager's deferred start, so the extra copy never opens a channel.
        guard let other = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated })
        else { return }
        if Self.isCommandLineCall {
            // Opening a second control channel would kick the running app off the
            // earbuds, so pass the command to it instead.
            forwardToRunningCopy()
        }
        connectionLog.info("another copy is running (pid \(other.processIdentifier)); handing over")
        other.activate()
        exit(0)
    }

    /// Command-line calls while the app is running: settings go to the running copy
    /// as distributed notifications, and battery levels come from the saved history.
    private func forwardToRunningCopy() -> Never {
        let args = CommandLine.arguments
        let center = DistributedNotificationCenter.default()
        func value(after flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
            return args[index + 1].lowercased()
        }
        if let mode = value(after: "--anc") {
            guard let target = Self.ancMode(from: mode) else {
                print("Unknown mode \(mode). Use off, transparency, anc or adaptive.")
                exit(1)
            }
            // A menu bar app is never the active app, so ask for immediate delivery;
            // otherwise macOS holds the notification until the app is activated.
            center.postNotificationName(.init("com.unifiedbuds.setANC"), object: nil,
                                        userInfo: ["mode": Self.ipcName(for: target)], deliverImmediately: true)
            print("Set ANC mode to \(target.rawValue)")
        }
        if let name = value(after: "--eq") {
            center.postNotificationName(.init("com.unifiedbuds.setEQ"), object: nil,
                                        userInfo: ["preset": name], deliverImmediately: true)
            print("Equalizer set to \(name)")
        }
        if args.contains("--reconnect") {
            center.postNotificationName(.init("com.unifiedbuds.reconnect"), object: nil,
                                        userInfo: nil, deliverImmediately: true)
            print("Reconnecting")
        }
        for (flag, name) in [("--connect", "connect"), ("--disconnect", "disconnect")] {
            if let device = value(after: flag) {
                center.postNotificationName(.init("com.unifiedbuds.\(name)"), object: nil,
                                            userInfo: ["device": device], deliverImmediately: true)
                print("\(name == "connect" ? "Connecting" : "Disconnecting") \(device)")
            }
        }
        if let state = value(after: "--gaming") {
            let enabled = ["on", "true", "1", "enable"].contains(state)
            center.postNotificationName(.init("com.unifiedbuds.setGaming"), object: nil,
                                        userInfo: ["enabled": enabled ? "on" : "off"], deliverImmediately: true)
            print("Gaming mode set to \(enabled)")
        }
        if args.contains("--battery") {
            if let device = DeviceHistory.load().first {
                let levels = [("L", device.left), ("R", device.right), ("Case", device.caseBattery), ("Battery", device.combined)]
                    .compactMap { label, value in value.map { "\(label): \($0)%" } }
                print("\(device.name): \(levels.isEmpty ? "no battery reported yet" : levels.joined(separator: "  "))")
            } else {
                print("No supported earbuds connected")
            }
        }
        if args.contains("--diagnostics") {
            print(manager.exportBluetoothDebugInfo())
        }
        if args.contains("--help") || args.contains("-h") {
            print(Self.helpText)
        }
        exit(0)
    }

    private static let helpText = """
    UniBuds CLI & Apple Shortcuts Helper
    Usage:
      UniBuds [options]

    Options:
      --anc <off|transparency|anc|adaptive>   Set active noise cancellation mode
      --eq <preset>                           Set the equalizer, e.g. "bass boost"
      --reconnect                             Reopen the earbuds' control connection
      --connect <name>                        Connect paired earbuds by name
      --disconnect <name>                     Disconnect earbuds by name
      --gaming <on|off>                       Toggle gaming/low-latency mode
      --battery                               Print current earbud battery levels
      --diagnostics                           Print Bluetooth debug report
      --help, -h                              Show this help message
    """

    private static func ancMode(from name: String) -> ANCMode? {
        switch name {
        case "off": return .off
        case "transparency", "ambient": return .transparency
        case "anc", "cancellation", "on": return .noiseCancellation
        case "adaptive", "smart": return .adaptive
        default: return nil
        }
    }

    private static func ipcName(for mode: ANCMode) -> String {
        switch mode {
        case .off: return "off"
        case .transparency: return "transparency"
        case .noiseCancellation: return "anc"
        case .adaptive: return "adaptive"
        }
    }

    /// Runs `action` once the selected earbuds' control channel is open, or gives up after 10 s.
    private func whenConnected(_ action: @escaping () -> Void, deadline: Date = Date().addingTimeInterval(10)) {
        if manager.selected?.connection == .connected {
            action()
            // Give the write a moment to leave before the process exits.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
        } else if Date() > deadline {
            print("No supported earbuds connected")
            exit(1)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.whenConnected(action, deadline: deadline)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Release the control channels, or macOS can keep them reserved for this
        // process after it exits and the next launch is refused.
        manager.closeAllChannels()
        TheaterSound.shared.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if moveToNewBundleName() { return }
        audio.onBluetoothStreamFailure = { [weak manager] name in manager?.reconnectLink(named: name) }

        // Install global shortcuts and per-app automation
        KeyboardShortcutManager.shared.install(manager: manager)
        AppAutomationManager.shared.start(manager: manager)

        // Setup DistributedNotificationCenter for CLI / Apple Shortcuts integration
        setupIPC()

        // Picks Theater Sound back up if it was on.
        _ = TheaterSound.shared

        // Handle direct command-line arguments if passed
        handleCLIArguments()

        // Login-item launches stay quiet in the menu bar; any other launch (Finder,
        // Launchpad, `open`) shows the window. SwiftUI menu bar apps don't receive the
        // launch Apple event, so a login launch is recognised by timing instead.
        if !launchedAsLoginItem && !isCLIInvocation { showWindow() }
    }

    /// Before the rename the app lived at UnifiedBuds.app, and older updaters still
    /// install there. Move this copy to UniBuds.app and relaunch from the new place.
    /// Returns true when the app is about to quit for that.
    private func moveToNewBundleName() -> Bool {
        let fileManager = FileManager.default
        let current = Bundle.main.bundleURL
        if UserDefaults.standard.bool(forKey: "reregisterLoginItem") {
            // The login item still points at the old path; register this copy instead.
            UserDefaults.standard.removeObject(forKey: "reregisterLoginItem")
            LaunchAtLogin.set(false)
            LaunchAtLogin.set(true)
        }
        guard current.lastPathComponent == "UnifiedBuds.app" else { return false }
        let target = current.deletingLastPathComponent().appendingPathComponent("UniBuds.app")
        do {
            if fileManager.fileExists(atPath: target.path) {
                // A newer UniBuds.app is already installed; this old-named copy is redundant.
                try fileManager.trashItem(at: current, resultingItemURL: nil)
            } else {
                try fileManager.moveItem(at: current, to: target)
            }
        } catch {
            connectionLog.error("could not rename app bundle: \(error.localizedDescription, privacy: .public)")
            return false
        }
        if LaunchAtLogin.isEnabled { UserDefaults.standard.set(true, forKey: "reregisterLoginItem") }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 1; open \"$0\"", target.path]
        try? relaunch.run()
        NSApp.terminate(nil)
        return true
    }

    private var isCLIInvocation: Bool { Self.isCommandLineCall }

    private static var isCommandLineCall: Bool {
        let args = CommandLine.arguments
        return args.contains("--anc") || args.contains("--eq") || args.contains("--reconnect") || args.contains("--connect") || args.contains("--disconnect") || args.contains("--battery") || args.contains("--gaming") || args.contains("--diagnostics") || args.contains("--help") || args.contains("-h")
    }

    private func handleCLIArguments() {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") {
            print(Self.helpText)
            exit(0)
        }

        // The app isn't running: this process connects to the earbuds itself, which
        // takes a moment, so wait for the control channel instead of a fixed delay.
        if let ancIdx = args.firstIndex(of: "--anc"), ancIdx + 1 < args.count {
            guard let targetMode = Self.ancMode(from: args[ancIdx + 1].lowercased()) else {
                print("Unknown mode \(args[ancIdx + 1]). Use off, transparency, anc or adaptive.")
                exit(1)
            }
            whenConnected { [weak self] in
                self?.manager.setANCMode(targetMode)
                print("Set ANC mode to \(targetMode.rawValue)")
            }
        }

        if let eqIdx = args.firstIndex(of: "--eq"), eqIdx + 1 < args.count {
            let name = args[eqIdx + 1].lowercased()
            whenConnected { [weak self] in
                guard let preset = self?.manager.selected?.supportedEQPresets.first(where: { $0.name.lowercased() == name }) else {
                    print("Unknown preset \(name)")
                    return
                }
                self?.manager.setEQ(preset)
                print("Equalizer set to \(preset.name)")
            }
        }

        if args.contains("--connect") || args.contains("--disconnect") {
            print("Open UniBuds first; --connect and --disconnect go through the running app.")
            exit(1)
        }

        if args.contains("--reconnect") {
            // Starting the app already opens a fresh connection.
            print("UniBuds wasn't running; it connects when it starts.")
            exit(0)
        }

        if let gamingIdx = args.firstIndex(of: "--gaming"), gamingIdx + 1 < args.count {
            let enabled = ["on", "true", "1", "enable"].contains(args[gamingIdx + 1].lowercased())
            whenConnected { [weak self] in
                self?.manager.setGamingMode(enabled)
                print("Gaming mode set to \(enabled)")
            }
        }

        if args.contains("--battery") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if let dev = self?.manager.selected {
                    let b = dev.battery
                    print("\(dev.name): L: \(b.left?.percent.description ?? "-")%  R: \(b.right?.percent.description ?? "-")%  Case: \(b.caseBattery?.percent.description ?? "-")%  Combined: \(b.combined?.percent.description ?? "-")%")
                } else {
                    print("No supported earbuds connected")
                }
                exit(0)
            }
        }

        if args.contains("--diagnostics") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if let info = self?.manager.exportBluetoothDebugInfo() {
                    print(info)
                }
                exit(0)
            }
        }
    }

    private func setupIPC() {
        // Apple Shortcuts & external scripts can post distributed notifications:
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.unifiedbuds.setANC"),
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let modeStr = notif.userInfo?["mode"] as? String else { return }
            Task { @MainActor [weak self] in
                if let mode = Self.ancMode(from: modeStr.lowercased()) { self?.manager.setANCMode(mode) }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.unifiedbuds.setEQ"),
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let name = notif.userInfo?["preset"] as? String else { return }
            Task { @MainActor [weak self] in
                guard let device = self?.manager.selected,
                      let preset = device.supportedEQPresets.first(where: { $0.name.lowercased() == name.lowercased() })
                else { return }
                self?.manager.setEQ(preset)
            }
        }
        for name in ["connect", "disconnect"] {
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.unifiedbuds.\(name)"),
                object: nil,
                queue: .main
            ) { [weak self] notif in
                guard let query = (notif.userInfo?["device"] as? String)?.lowercased() else { return }
                Task { @MainActor [weak self] in
                    guard let manager = self?.manager,
                          let device = manager.history.first(where: { $0.name.lowercased().contains(query) })
                    else { return }
                    if name == "connect" {
                        manager.connectDevice(address: device.address)
                    } else {
                        manager.disconnectDevice(address: device.address)
                    }
                }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.unifiedbuds.reconnect"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.manager.reconnectSelected() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.unifiedbuds.setGaming"),
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let state = notif.userInfo?["enabled"] as? String else { return }
            Task { @MainActor [weak self] in self?.manager.setGamingMode(state == "on") }
        }
    }

    /// True when macOS started the app at login. loginwindow and the Dock are started by
    /// launchd, so NSRunningApplication has no launch date for them; the Dock's process
    /// start time (it starts with the user session) comes from the kernel instead.
    private var launchedAsLoginItem: Bool {
        guard LaunchAtLogin.isEnabled,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, dock.processIdentifier]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return false }
        let start = info.kp_proc.p_starttime
        let sessionStart = Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
        return Date().timeIntervalSince(sessionStart) < 180
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func showWindow() {
        if window == nil {
            let content = MainWindowView()
                .environmentObject(manager)
                .environmentObject(audio)
                .environmentObject(mouse)
            let window = NSWindow(contentViewController: NSHostingController(rootView: content))
            window.title = "UniBuds"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 760, height: 560))
            window.isReleasedWhenClosed = false
            window.center()
            window.delegate = self
            self.window = window
        }
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            previousApp = front
        }
        // A menu bar app has no Dock icon; give it one while the window is open so
        // it shows in the Dock and the app switcher like a normal app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Back to a menu bar-only app once the window is gone. Switching while the
        // window is still closing can leave the Dock icon behind, so wait a turn,
        // and hand focus back so the Dock drops the tile right away.
        DispatchQueue.main.async { [weak self] in self?.leaveDock() }
    }

    /// Drops the Dock icon. Some macOS versions keep the tile while the app is still
    /// frontmost, so focus goes back to the previous app, and the switch is repeated
    /// shortly after in case the first one didn't take.
    private func leaveDock() {
        guard window?.isVisible != true else { return }
        NSApp.setActivationPolicy(.accessory)
        if let previousApp, !previousApp.isTerminated {
            previousApp.activate()
        } else {
            NSApp.hide(nil)
        }
        previousApp = nil
        for delay in [0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard self?.window?.isVisible != true, NSApp.activationPolicy() != .accessory else { return }
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}
