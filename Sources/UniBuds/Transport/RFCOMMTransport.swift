import Foundation
import IOBluetooth

/// Opens an RFCOMM channel to a paired Classic Bluetooth device, locating the
/// channel through SDP by service UUID. All callbacks arrive on the main run loop.
final class RFCOMMTransport: NSObject, IOBluetoothRFCOMMChannelDelegate {
    enum TransportError: LocalizedError {
        case serviceNotFound
        case openFailed(IOReturn)
        case busy
        case notOpen

        var errorDescription: String? {
            switch self {
            case .serviceNotFound:
                return "Control service not found. Close the brand's phone app and reconnect."
            case .openFailed(let code):
                return "Could not open control channel (0x\(String(UInt32(bitPattern: code), radix: 16)))."
            case .busy:
                return "The earbuds refused the connection. Disconnect them from your phone, or put them in the case for 5 seconds, then press reload."
            case .notOpen:
                return "Control channel is not open."
            }
        }
    }

    var onOpen: (() -> Void)?
    var onData: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private let device: IOBluetoothDevice
    private let serviceUUIDs: [UUID]
    private let fallbackChannel: BluetoothRFCOMMChannelID?
    private var channel: IOBluetoothRFCOMMChannel?
    private var didRetrySDP = false
    /// Right after the Bluetooth link comes up the buds can refuse a channel for
    /// a moment, so failed opens are retried quickly instead of waiting up front.
    private var openAttempts = 0
    private static let maxOpenAttempts = 4
    private static let retryDelay: TimeInterval = 0.3
    /// An open that hasn't completed by then is abandoned and retried; reopening
    /// right after a close can otherwise hang with no callback at all. A healthy open
    /// takes about 0.6 s, but right after the link comes up (while macOS is still
    /// setting up encryption and audio) it can take a couple of seconds, so later
    /// attempts wait longer instead of cutting off an open that was about to succeed.
    private func openTimeout(attempt: Int) -> TimeInterval {
        attempt == 1 ? 1.5 : 3
    }
    private var openTimer: DispatchWorkItem?
    /// Set by open(), cleared by close(): late SDP or retry callbacks for a transport
    /// that was closed in the meantime must not open a channel nobody owns.
    private var isActive = false
    /// Our own record of whether `channel` finished opening. IOBluetooth can hand back
    /// the same channel object that is still closing from a moment ago, so its
    /// isOpen() can't be trusted while a new open is pending.
    private var channelOpen = false
    /// Reopening right after a close tends to hang with no callback, so a new open
    /// waits until this long after the last close.
    private var lastClose = Date.distantPast
    private static let reopenGap: TimeInterval = 0.5

    init(device: IOBluetoothDevice, serviceUUIDs: [UUID], fallbackChannel: BluetoothRFCOMMChannelID? = nil) {
        self.device = device
        self.serviceUUIDs = serviceUUIDs
        self.fallbackChannel = fallbackChannel
    }

    func open() {
        isActive = true
        let sinceClose = Date().timeIntervalSince(lastClose)
        if sinceClose < Self.reopenGap {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.reopenGap - sinceClose) { [weak self] in
                guard let self, self.isActive, self.channel == nil else { return }
                self.open()
            }
            return
        }
        guard let channelID = findChannelID() ?? (didRetrySDP ? fallbackChannel : nil) else {
            if didRetrySDP {
                onClose?(TransportError.serviceNotFound)
            } else {
                // Cached SDP records can be stale or missing; refresh once.
                didRetrySDP = true
                device.performSDPQuery(self)
            }
            return
        }
        openAttempts += 1
        connectionLog.info("rfcomm open request, channel \(channelID), attempt \(self.openAttempts)")
        var newChannel: IOBluetoothRFCOMMChannel?
        let status = device.openRFCOMMChannelAsync(&newChannel, withChannelID: channelID, delegate: self)
        guard status == kIOReturnSuccess else {
            retryOrFail(TransportError.openFailed(status))
            return
        }
        channel = newChannel
        channelOpen = false
        let timer = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.channel, pending === newChannel, !self.channelOpen else { return }
            connectionLog.info("rfcomm open timed out, attempt \(self.openAttempts)")
            pending.setDelegate(nil)
            pending.close()
            self.retryOrFail(TransportError.busy)
        }
        openTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + openTimeout(attempt: openAttempts), execute: timer)
    }

    private func retryOrFail(_ error: Error) {
        channel = nil
        channelOpen = false
        lastClose = Date()
        guard openAttempts < Self.maxOpenAttempts, device.isConnected() else {
            openAttempts = 0
            onClose?(error)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, self.isActive, self.channel == nil, self.openAttempts > 0 else { return }
            self.open()
        }
    }

    func close() {
        isActive = false
        openTimer?.cancel()
        openAttempts = 0
        didRetrySDP = false
        if channel != nil { lastClose = Date() }
        channel?.setDelegate(nil)
        channel?.close()
        channel = nil
        channelOpen = false
    }

    func send(_ data: Data) throws {
        guard let channel, channel.isOpen() else { throw TransportError.notOpen }
        let mtu = max(Int(channel.getMTU()), 1)
        var bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let length = min(mtu, bytes.count - offset)
            let status = bytes.withUnsafeMutableBytes { buffer in
                channel.writeSync(buffer.baseAddress! + offset, length: UInt16(length))
            }
            guard status == kIOReturnSuccess else { throw TransportError.openFailed(status) }
            offset += length
        }
    }

    private func findChannelID() -> BluetoothRFCOMMChannelID? {
        for uuid in serviceUUIDs {
            var raw = uuid.uuid
            let sdpUUID = withUnsafeBytes(of: &raw) { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: 16) }
            guard let record = device.getServiceRecord(for: sdpUUID) else { continue }
            var channelID: BluetoothRFCOMMChannelID = 0
            if record.getRFCOMMChannelID(&channelID) == kIOReturnSuccess {
                return channelID
            }
        }
        return nil
    }

    // MARK: SDP

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        guard isActive, channel == nil else { return }
        open()
    }

    // MARK: IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        // A late callback from a channel this transport already gave up on.
        guard rfcommChannel === channel else { return }
        openTimer?.cancel()
        if error == kIOReturnSuccess {
            channelOpen = true
            connectionLog.info("rfcomm open after \(self.openAttempts) attempt(s)")
            openAttempts = 0
            onOpen?()
        } else {
            retryOrFail(TransportError.openFailed(error))
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        onData?(Data(bytes: dataPointer, count: dataLength))
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        guard rfcommChannel === channel else { return }
        channel = nil
        channelOpen = false
        lastClose = Date()
        onClose?(nil)
    }
}
