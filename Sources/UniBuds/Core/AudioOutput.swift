import CoreAudio
import Foundation

/// The Mac's audio output devices and which one is the default, kept current
/// through CoreAudio property listeners.
@MainActor
final class AudioOutput: ObservableObject {
    struct Device: Identifiable, Equatable {
        let id: AudioDeviceID
        let name: String
        let isBuiltIn: Bool
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var defaultDeviceID: AudioDeviceID = 0
    @Published private(set) var defaultInputDeviceID: AudioDeviceID = 0
    @Published private(set) var inputDevices: [Device] = []

    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    /// Called with the device name when a Bluetooth output refuses to start streaming.
    var onBluetoothStreamFailure: ((String) -> Void)?
    private var pendingSelection: DispatchWorkItem?

    init() {
        refresh()
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(systemObject, &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                    self?.enforceInputPolicy()
                }
            }
        }
    }

    /// The output device belonging to the named earbuds (CoreAudio uses the Bluetooth name).
    func device(named name: String) -> Device? {
        devices.first { $0.name == name } ?? devices.first { !$0.isBuiltIn && $0.name.localizedCaseInsensitiveContains(name) }
    }

    var builtInDevice: Device? {
        devices.first(where: \.isBuiltIn)
    }

    var builtInInputDevice: Device? {
        inputDevices.first(where: \.isBuiltIn)
    }

    /// Checks if input switched to Bluetooth and reverts to built-in mic if preventHFPSwitch is enabled.
    func enforceInputPolicy() {
        guard Preferences.shared.preventHFPSwitch else { return }
        let currentTransport = Self.transport(of: defaultInputDeviceID)
        // If default input is Bluetooth, switch back to built-in mic to preserve A2DP high quality.
        if currentTransport == kAudioDeviceTransportTypeBluetooth || currentTransport == kAudioDeviceTransportTypeBluetoothLE {
            if let builtIn = builtInInputDevice {
                selectInput(builtIn)
                connectionLog.info("Prevented HFP mic switch: restored default input to \(builtIn.name, privacy: .public)")
            }
        }
    }

    /// Makes `device` the default system input (microphone).
    func selectInput(_ device: Device) {
        var id = device.id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectSetPropertyData(systemObject, &address, 0, nil, size, &id)
        defaultInputDeviceID = id
    }

    /// Makes `device` the output for both media and system sounds (alerts).
    func select(_ device: Device) {
        pendingSelection?.cancel()
        let bluetooth = Self.isBluetooth(device.id)
        // Keep the Mac mic as input first, so macOS never flips the buds into
        // headset (HFP) mode on the way; some buds go silent after that flip.
        if bluetooth, Preferences.shared.preventHFPSwitch, let mic = builtInInputDevice,
           Self.isBluetooth(defaultInputDeviceID) {
            selectInput(mic)
        }
        var id = device.id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var address = Self.address(selector)
            let status = AudioObjectSetPropertyData(systemObject, &address, 0, nil, size, &id)
            if status != noErr {
                connectionLog.error("set output \(device.name, privacy: .public) failed: \(status)")
            }
        }
        refresh()
        if bluetooth { wakeStream(device) }
    }

    /// Selects the named output as soon as macOS publishes it; Bluetooth audio
    /// usually appears a moment after the link comes up.
    func selectWhenAvailable(named name: String, deadline: Date = Date().addingTimeInterval(10)) {
        pendingSelection?.cancel()
        refresh()
        if let device = device(named: name) {
            connectionLog.info("switching output to \(name, privacy: .public)")
            select(device)
            return
        }
        guard Date() < deadline else {
            connectionLog.info("no audio device for \(name, privacy: .public) yet; leaving output alone")
            return
        }
        let retry = DispatchWorkItem { [weak self] in self?.selectWhenAvailable(named: name, deadline: deadline) }
        pendingSelection = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: retry)
    }

    /// Plays a moment of silence so the buds start their audio stream right away.
    /// After a long idle, cheap buds can sleep through the first real audio;
    /// if the stream won't start at all, the owner gets to reconnect them.
    private func wakeStream(_ device: Device) {
        var procID: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&procID, device.id, nil) { _, _, _, output, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            for buffer in buffers where buffer.mData != nil {
                memset(buffer.mData, 0, Int(buffer.mDataByteSize))
            }
        }
        guard created == noErr, let procID else {
            connectionLog.error("wake \(device.name, privacy: .public): no IO proc (\(created))")
            return
        }
        let started = AudioDeviceStart(device.id, procID)
        connectionLog.info("wake \(device.name, privacy: .public): start returned \(started)")
        if started != noErr {
            AudioDeviceDestroyIOProcID(device.id, procID)
            onBluetoothStreamFailure?(device.name)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            AudioDeviceStop(device.id, procID)
            AudioDeviceDestroyIOProcID(device.id, procID)
        }
    }

    private static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        let transport = transport(of: id)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private func refresh() {
        var address = Self.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr else { return }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &ids) == noErr else { return }

        devices = ids.compactMap { id in
            guard Self.hasOutput(id), let name = Self.name(of: id), name != TheaterSound.deviceName else { return nil }
            return Device(id: id, name: name, isBuiltIn: Self.transport(of: id) == kAudioDeviceTransportTypeBuiltIn)
        }

        inputDevices = ids.compactMap { id in
            guard Self.hasInput(id), let name = Self.name(of: id) else { return nil }
            return Device(id: id, name: name, isBuiltIn: Self.transport(of: id) == kAudioDeviceTransportTypeBuiltIn)
        }

        var defaultID: AudioDeviceID = 0
        var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddress = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(systemObject, &defaultAddress, 0, nil, &defaultSize, &defaultID)
        defaultDeviceID = defaultID

        var defaultInID: AudioDeviceID = 0
        var defaultInSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultInAddress = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectGetPropertyData(systemObject, &defaultInAddress, 0, nil, &defaultInSize, &defaultInID)
        defaultInputDeviceID = defaultInID
    }

    // MARK: CoreAudio helpers

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var address = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    private static func transport(of id: AudioDeviceID) -> UInt32 {
        var address = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
        return transport
    }
}
