import AppKit
import CoreAudio
import Foundation

/// Spatial Sound: Dual Stereo, Theater (virtual 7.1) and 4D (rotating) for whatever the Mac plays.
/// Earbuds don't expose a spatial mode over their control channel, so the processing
/// happens here: a Core Audio process tap captures (and mutes) all system audio, and a
/// private aggregate device plays the processed signal on the current output.
/// Needs macOS 14.2 and the "System Audio Recording" permission, asked once.
@MainActor
final class TheaterSound: ObservableObject {
    static let shared = TheaterSound()
    /// Name of the private aggregate device, so the output list can leave it out.
    static let deviceName = "UniBuds Theater"

    enum Mode: String, CaseIterable, Identifiable {
        case dualStereo, theater, fourD
        var id: String { rawValue }

        var title: String {
            switch self {
            case .dualStereo: return "Dual Stereo"
            case .theater: return "Theater"
            case .fourD: return "4D"
            }
        }

        var summary: String {
            switch self {
            case .dualStereo: return "Two stereo speaker pairs, front and sides: wide, clear music."
            case .theater: return "Seven virtual speakers around you with a cinema-sized room."
            case .fourD: return "The surround speakers slowly circle around your head."
            }
        }

        var dspMode: SpatialRenderer.Mode {
            switch self {
            case .dualStereo: return .dualStereo
            case .theater: return .theater
            case .fourD: return .fourD
            }
        }
    }

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "theaterSoundEnabled")
            isEnabled ? restart() : stop()
            if !isEnabled { problem = nil }
        }
    }
    @Published var mode: Mode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "theaterSoundMode")
            renderer?.mode.pointee = mode.dspMode.rawValue
            renderer?.place(rotation: rotation)
            updateMotion()
        }
    }
    /// 0...1: how far the sound spreads around you and how big the room feels.
    @Published var strength: Double {
        didSet {
            UserDefaults.standard.set(strength, forKey: "theaterSoundStrength")
            renderer?.strength.pointee = Float(strength)
            renderer?.place(rotation: rotation)
        }
    }
    /// Why Theater Sound isn't running while switched on, if anything went wrong.
    @Published private(set) var problem: String?
    /// macOS refused system audio access; the UI offers a way to Privacy settings.
    @Published private(set) var needsPermission = false

    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var outputID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var renderer: SpatialRenderer?
    /// 4D: where the speaker ring has turned to, and the timer turning it.
    private var rotation: Float = 0
    private var motion: Timer?
    private var pendingRestart: DispatchWorkItem?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private static let outputSelectors = [kAudioDevicePropertyDeviceIsAlive,
                                          kAudioDevicePropertyNominalSampleRate,
                                          kAudioDevicePropertyStreamConfiguration]
    private var watchdog: Timer?
    private var lastCallbacks: UInt64 = 0
    private var stalls = 0
    /// Watchdog ticks in a row where other apps were playing but no audio reached the tap.
    private var unheardTicks = 0
    private var loggedLayout = false

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: "theaterSoundEnabled")
        mode = Mode(rawValue: UserDefaults.standard.string(forKey: "theaterSoundMode") ?? "") ?? .theater
        strength = UserDefaults.standard.object(forKey: "theaterSoundStrength") as? Double ?? 0.7
        // Follow the output: switching to the earbuds (or away) rebuilds the chain there.
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRestart() }
        }
        // Audio devices are torn down during sleep; start fresh after waking.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRestart(after: 1.5) }
        }
        if isEnabled { scheduleRestart() }
    }

    func openPrivacySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }

    private func scheduleRestart(after delay: TimeInterval = 0.4) {
        guard isEnabled else { return }
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        pendingRestart = work
        // Bluetooth outputs settle a moment after they become the default.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restart() {
        stop()
        guard isEnabled else { return }
        guard #available(macOS 14.2, *) else {
            problem = "Spatial Sound needs macOS 14.2 or later."
            return
        }
        // Without permission the tap would hand over silence while still muting the
        // Mac, so never start the chain until macOS has said yes.
        switch AudioCapturePermission.status {
        case .denied:
            needsPermission = true
            problem = "Allow UniBuds under Privacy & Security → Screen & System Audio Recording."
            return
        case .unknown:
            AudioCapturePermission.request { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.restart()
                } else {
                    self.needsPermission = true
                    self.problem = "Allow UniBuds under Privacy & Security → Screen & System Audio Recording."
                }
            }
            return
        case .granted:
            needsPermission = false
        }
        do {
            try start()
            problem = nil
        } catch {
            stop()
            problem = error.localizedDescription
            connectionLog.error("theater sound: \(error.localizedDescription, privacy: .public)")
        }
    }

    @available(macOS 14.2, *)
    private func start() throws {
        outputID = try read(kAudioHardwarePropertyDefaultOutputDevice, of: systemObject, as: AudioDeviceID.self)
        let outputUID = try readString(kAudioDevicePropertyDeviceUID, of: outputID)

        // Leave our own sounds (Find My Buds, stream wake-ups) out of the tap,
        // or the processed output would be fed back into itself.
        var pid = getpid()
        var ownProcess = AudioObjectID(kAudioObjectUnknown)
        var address = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(systemObject, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &ownProcess)
        let excluded = ownProcess == kAudioObjectUnknown ? [] : [ownProcess]

        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tap.name = Self.deviceName
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "Couldn't capture system audio")

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: Self.deviceName,
            kAudioAggregateDeviceUIDKey: "com.unifiedbuds.theater.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tap.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
                  "Couldn't open the sound output")

        let sampleRate = (try? read(kAudioDevicePropertyNominalSampleRate, of: aggregateID, as: Float64.self)) ?? 48_000
        let renderer = try SpatialRenderer(sampleRate: sampleRate, strength: Float(strength), mode: mode.dspMode)
        self.renderer = renderer
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, _, output, _ in
            renderer.process(input: input, output: output)
        }, "Couldn't start audio processing")
        disableOutputDeviceInputs(outputID: outputID)
        try check(AudioDeviceStart(aggregateID, procID), "Couldn't start audio processing")

        // A new sample rate (Bluetooth switching to headset mode) or the output going
        // away invalidates the chain; rebuild it.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRestart() }
        }
        outputListener = listener
        for selector in Self.outputSelectors {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(outputID, &address, .main, listener)
        }
        startWatchdog()
        updateMotion()
        unheardTicks = 0
        loggedLayout = false
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = Self.address(kAudioTapPropertyFormat)
        AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &formatSize, &format)
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        connectionLog.notice("theater sound on \(outputUID, privacy: .public) at \(sampleRate) Hz; tap \(format.mSampleRate) Hz × \(format.mChannelsPerFrame) ch, flags \(format.mFormatFlags); \(system, privacy: .public)")
    }

    /// The aggregate carries every stream of the output device, including the earbuds'
    /// microphone. Running it would switch Bluetooth earbuds into headset (HFP) mode:
    /// 16 kHz, low-quality sound. Tell the HAL this IOProc only reads the tap's input
    /// streams, so the earbuds' microphone stays off and they keep high-quality audio.
    private func disableOutputDeviceInputs(outputID: AudioDeviceID) {
        guard let procID else { return }
        let deviceInputs = Self.streamCount(of: outputID, scope: kAudioObjectPropertyScopeInput)
        let aggregateInputs = Self.streamCount(of: aggregateID, scope: kAudioObjectPropertyScopeInput)
        guard deviceInputs > 0, aggregateInputs > deviceInputs else { return }
        // AudioHardwareIOProcStreamUsage: the IOProc, a stream count, then one on/off flag per stream.
        let flagsOffset = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let size = flagsOffset + MemoryLayout<UInt32>.size * aggregateInputs
        let usage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { usage.deallocate() }
        usage.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        usage.storeBytes(of: UInt32(aggregateInputs), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for stream in 0..<aggregateInputs {
            // The output device's own input streams come first; the tap's come last.
            let on: UInt32 = stream < deviceInputs ? 0 : 1
            usage.storeBytes(of: on, toByteOffset: flagsOffset + stream * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(size), usage)
        connectionLog.notice("theater sound: \(deviceInputs) of \(aggregateInputs) input streams belong to the output device; turned off (\(status))")
    }

    private static func streamCount(of device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    /// If the audio callbacks stop arriving, the tap may be muting the Mac with nothing
    /// playing the result. Rebuild; after repeated stalls switch off so sound comes back.
    private func startWatchdog() {
        lastCallbacks = 0
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let renderer = self.renderer else { return }
                let count = renderer.callbacks.pointee
                defer { self.lastCallbacks = count }
                if count != self.lastCallbacks {
                    self.stalls = 0
                    self.checkHealth(renderer)
                    return
                }
                self.stalls += 1
                connectionLog.error("theater sound stalled (\(self.stalls))")
                if self.stalls >= 3 {
                    self.stalls = 0
                    self.isEnabled = false
                    self.problem = "Spatial Sound stopped because the output didn't respond. Turn it on to try again."
                } else {
                    self.restart()
                }
            }
        }
    }

    /// Makes sure Spatial Sound never leaves the Mac silent. If other apps have been
    /// playing for ~8 s and not one non-silent sample reached the tap, macOS isn't
    /// sharing the audio (permission): switch off so the sound comes back, and say why.
    /// If the spatial engine itself renders silence, the renderer already plays the
    /// plain signal; switch off and say so.
    private func checkHealth(_ renderer: SpatialRenderer) {
        if !loggedLayout, renderer.callbacks.pointee > 50 {
            loggedLayout = true
            connectionLog.notice("theater sound input: \(renderer.inputLayout[0]) buffers, \(renderer.inputLayout[1]) channels in the last, heard audio: \(renderer.heardInput.pointee)")
        }
        if renderer.renderBroken.pointee {
            connectionLog.error("theater sound: spatial engine rendered silence; switching off")
            isEnabled = false
            problem = "Spatial Sound can't run with this Mac's audio setup, so it was turned off and normal sound is playing."
            return
        }
        guard !renderer.heardInput.pointee else {
            unheardTicks = 0
            return
        }
        guard #available(macOS 14.2, *), Self.otherAppIsPlaying() else { return }
        unheardTicks += 1
        connectionLog.error("theater sound: apps are playing but the tap is silent (\(self.unheardTicks))")
        if unheardTicks >= 4 {
            unheardTicks = 0
            isEnabled = false
            needsPermission = true
            problem = "macOS isn't sharing your Mac's sound with UniBuds, so Spatial Sound was turned off. Allow UniBuds under Privacy & Security → Screen & System Audio Recording (System Audio Recording Only), then turn it on again."
        }
    }

    /// Whether any other process is sending audio to an output right now.
    @available(macOS 14.2, *)
    private static func otherAppIsPlaying() -> Bool {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        let ownPID = getpid()
        return processes.contains { process in
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = Self.address(kAudioProcessPropertyPID)
            AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid)
            guard pid != ownPID else { return false }
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddress = Self.address(kAudioProcessPropertyIsRunningOutput)
            AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &runningSize, &running)
            return running != 0
        }
    }

    /// 4D turns the speaker ring once every 12 seconds; the other modes hold still.
    private func updateMotion() {
        motion?.invalidate()
        motion = nil
        guard renderer != nil, mode == .fourD else {
            rotation = 0
            renderer?.place(rotation: 0)
            return
        }
        let step: TimeInterval = 1 / 60
        motion = Timer.scheduledTimer(withTimeInterval: step, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let renderer = self.renderer else { return }
                self.rotation = remainderf(self.rotation + 2 * .pi * Float(step) / 12, 4 * .pi)
                renderer.place(rotation: self.rotation)
            }
        }
        RunLoop.main.add(motion!, forMode: .common)
    }

    /// Tears the chain down; system audio goes straight to the output again.
    func stop() {
        motion?.invalidate()
        motion = nil
        watchdog?.invalidate()
        watchdog = nil
        if let outputListener {
            for selector in Self.outputSelectors {
                var address = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(outputID, &address, .main, outputListener)
            }
            self.outputListener = nil
        }
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        renderer = nil
    }

    // MARK: CoreAudio helpers

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw Failure(errorDescription: "\(message) (\(status)).") }
    }

    private func read<T>(_ selector: AudioObjectPropertySelector, of object: AudioObjectID, as _: T.Type) throws -> T {
        var address = Self.address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, value), "Couldn't read the sound output")
        return value.pointee
    }

    private func readString(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) throws -> String {
        var address = Self.address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), "Couldn't read the sound output")
        guard let string = value?.takeRetainedValue() as String? else {
            throw Failure(errorDescription: "The sound output has no identifier.")
        }
        return string
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}

/// The system audio recording permission. macOS has no public call to check it, so this
/// uses TCC's lookup the same way Apple's own capture samples do; if that isn't
/// available it reports `.granted` and lets macOS prompt on first use.
private enum AudioCapturePermission {
    enum Status { case granted, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let symbol = dlsym(framework, "TCCAccessPreflight") else { return .granted }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the macOS prompt; `completion` runs on the main thread.
    @MainActor
    static func request(_ completion: @escaping @MainActor (Bool) -> Void) {
        guard let symbol = dlsym(framework, "TCCAccessRequest") else {
            completion(true)
            return
        }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }
}
