import AVFoundation
import CoreAudio

/// The audio engine behind Spatial Sound. The stereo signal is upmixed to nine virtual
/// speakers around (and above) the listener and rendered for headphones with Apple's
/// measured HRTF (`AVAudioEnvironmentNode`, `.HRTFHQ`), the same kind of head and ear
/// filtering that makes sounds seem to come from in front, behind or above.
///
/// - Dual Stereo: two full stereo pairs, one in front (±30°) and one wide (±110°).
/// - Theater: a 7.1.2 cinema layout (centre, front, side, rear and two height speakers)
///   in a hall.
/// - 4D: the theater layout slowly circling the head while it rises and falls.
///
/// Bass below ~120 Hz skips the HRTF and goes to both ears directly so it stays tight
/// (never boosted: the earbuds' own EQ does that), a per-mode voicing EQ evens out the
/// HRTF's coloration so the sound stays clear, and a look-ahead limiter keeps loud
/// masters clean instead of clipping them.
/// `process` runs on the audio thread: it never allocates or locks.
final class SpatialRenderer: @unchecked Sendable {
    enum Mode: Int32 {
        case dualStereo = 0, theater, fourD
    }

    /// Controls written on the main thread and read once per buffer;
    /// Float, Int32 and UInt64 stores are atomic on Apple CPUs.
    let strength: UnsafeMutablePointer<Float>
    let mode: UnsafeMutablePointer<Int32>
    /// Counts audio callbacks, so the owner can tell when the device stalls.
    let callbacks: UnsafeMutablePointer<UInt64>
    /// Health, read by the owner's watchdog. `heardInput`: the tap has delivered any
    /// non-silent audio yet (if not, macOS may not be sharing the Mac's audio).
    /// `renderBroken`: the spatial engine gave silence for real input, so the plain
    /// signal is playing instead. `inputLayout`: buffers × channels of the tap input.
    let heardInput: UnsafeMutablePointer<Bool>
    let renderBroken: UnsafeMutablePointer<Bool>
    let inputLayout: UnsafeMutablePointer<Int32>
    /// Samples that came out NaN or infinite and were replaced; should stay 0.
    let invalidSamples: UnsafeMutablePointer<UInt64>
    private var silentRenderFrames = 0

    static let maxFrames = 4096
    private static let speakerCount = 9
    private enum Speaker {
        static let centre = 0, frontL = 1, frontR = 2, sideL = 3, sideR = 4, rearL = 5, rearR = 6, topL = 7, topR = 8
    }

    private let engine: AVAudioEngine
    private let environment: AVAudioEnvironmentNode
    private let sources: [AVAudioSourceNode]
    private let feeds: FeedStore
    private let renderBlock: AVAudioEngineManualRenderingBlock
    private let rendered: UnsafeMutableAudioBufferListPointer
    private let renderedL: UnsafeMutablePointer<Float>
    private let renderedR: UnsafeMutablePointer<Float>
    private let sub: UnsafeMutablePointer<Float>
    private let sampleRate: Float

    // Crossover: one-pole low-pass at 120 Hz; high = input - low sums back perfectly.
    private let crossover: Float
    private var lowL: Float = 0, lowR: Float = 0

    // Surround feeds are delayed (dialogue stays anchored in front) and decorrelated
    // with all-pass chains, so they add space without the hollow comb-filter sound
    // that plain delayed copies make.
    private let sideL, sideR, rearL, rearR, topL, topR: Decorrelator

    private var limiter: Limiter
    private var appliedMode: Mode?
    /// Voicing per mode (index = Mode.rawValue), two biquads per channel.
    private let voicing: [[Biquad.Coefficients]]
    private var voiceL = [Biquad(), Biquad(), Biquad()]
    private var voiceR = [Biquad(), Biquad(), Biquad()]

    init(sampleRate: Double, strength: Float, mode: Mode) throws {
        self.sampleRate = Float(sampleRate)
        self.strength = .allocate(capacity: 1)
        self.strength.initialize(to: strength)
        self.mode = .allocate(capacity: 1)
        self.mode.initialize(to: mode.rawValue)
        callbacks = .allocate(capacity: 1)
        callbacks.initialize(to: 0)
        heardInput = .allocate(capacity: 1); heardInput.initialize(to: false)
        renderBroken = .allocate(capacity: 1); renderBroken.initialize(to: false)
        inputLayout = .allocate(capacity: 2); inputLayout.initialize(repeating: 0, count: 2)
        invalidSamples = .allocate(capacity: 1); invalidSamples.initialize(to: 0)

        let rate = Float(sampleRate)
        crossover = 1 - expf(-2 * .pi * 120 / rate)
        sideL = Decorrelator(sampleRate: rate, predelay: 7, stages: [4.7, 7.3, 11.1])
        sideR = Decorrelator(sampleRate: rate, predelay: 8, stages: [5.3, 8.1, 12.7])
        rearL = Decorrelator(sampleRate: rate, predelay: 14, stages: [6.1, 9.7, 13.9])
        rearR = Decorrelator(sampleRate: rate, predelay: 16, stages: [6.7, 10.3, 15.1])
        topL = Decorrelator(sampleRate: rate, predelay: 10, stages: [3.9, 6.6, 9.4])
        topR = Decorrelator(sampleRate: rate, predelay: 11, stages: [4.3, 7.1, 10.2])
        limiter = Limiter(sampleRate: rate)
        // Measured against the input with music-like noise: the HRTF lifts ~4 kHz (the
        // ear-canal resonance) and the lower mids a little, and dulls the top octave.
        voicing = [
            [.peak(300, -2.4, 0.9, rate), .peak(4000, -3.2, 1.4, rate), .highShelf(10_000, -0.5, rate)],
            [.peak(400, -0.8, 0.9, rate), .peak(4000, -1.8, 1.4, rate), .highShelf(10_000, 0.8, rate)],
            [.peak(400, -1.3, 0.9, rate), .peak(4000, -2.3, 1.4, rate), .highShelf(10_000, 0, rate)],
        ]

        let feeds = FeedStore(speakers: Self.speakerCount, frames: Self.maxFrames)
        self.feeds = feeds
        renderedL = .allocate(capacity: Self.maxFrames); renderedL.initialize(repeating: 0, count: Self.maxFrames)
        renderedR = .allocate(capacity: Self.maxFrames); renderedR.initialize(repeating: 0, count: Self.maxFrames)
        sub = .allocate(capacity: Self.maxFrames); sub.initialize(repeating: 0, count: Self.maxFrames)
        rendered = AudioBufferList.allocate(maximumBuffers: 2)
        rendered[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: renderedL)
        rendered[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: renderedR)

        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw RendererError.format
        }
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.realtime, format: stereo, maximumFrameCount: AVAudioFrameCount(Self.maxFrames))
        let environment = AVAudioEnvironmentNode()
        engine.attach(environment)
        engine.connect(environment, to: engine.mainMixerNode, format: stereo)
        environment.outputType = .headphones
        environment.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        // Speakers sit inside the reference distance, so none is quieter for being further away.
        environment.distanceAttenuationParameters.referenceDistance = 3
        environment.distanceAttenuationParameters.maximumDistance = 100
        environment.reverbParameters.enable = true

        var sources: [AVAudioSourceNode] = []
        for index in 0..<Self.speakerCount {
            let node = AVAudioSourceNode(format: mono) { _, _, frameCount, buffers -> OSStatus in
                feeds.pull(speaker: index, frames: Int(frameCount), into: buffers)
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: environment, format: mono)
            node.renderingAlgorithm = .HRTFHQ
            sources.append(node)
        }
        try engine.start()
        self.engine = engine
        self.environment = environment
        self.sources = sources
        renderBlock = engine.manualRenderingBlock
        place(rotation: 0)
    }

    deinit {
        engine.stop()
        strength.deallocate(); mode.deallocate(); callbacks.deallocate()
        heardInput.deallocate(); renderBroken.deallocate(); inputLayout.deallocate(); invalidSamples.deallocate()
        renderedL.deallocate(); renderedR.deallocate(); sub.deallocate()
        rendered.unsafeMutablePointer.deallocate()
    }

    private enum RendererError: LocalizedError {
        case format
        var errorDescription: String? { "The sound output uses an unsupported format." }
    }

    // MARK: Main thread: speaker placement

    /// Puts the speakers where the current mode wants them. 4D calls this many times
    /// a second with a growing `rotation` (radians) to move the ring around the head.
    func place(rotation: Float) {
        let mode = Mode(rawValue: self.mode.pointee) ?? .theater
        let k = min(max(strength.pointee, 0), 1)
        if mode != appliedMode {
            appliedMode = mode
            // Cinemas are acoustically dry: a room adds size without washing out detail.
            environment.reverbParameters.loadFactoryReverbPreset(mode == .dualStereo ? .smallRoom : .largeRoom)
        }
        // (azimuth, elevation) in degrees; + azimuth is to the right.
        let layout: [(Float, Float)]
        switch mode {
        case .dualStereo:
            layout = [(0, 0), (-30, 0), (30, 0), (-110, 5), (110, 5), (-150, 0), (150, 0), (-45, 45), (45, 45)]
        case .theater, .fourD:
            layout = [(0, 0), (-30, 0), (30, 0), (-95, 0), (95, 0), (-145, 12), (145, 12), (-50, 50), (50, 50)]
        }
        for (index, node) in sources.enumerated() {
            var (azimuth, elevation) = layout[index]
            if mode == .fourD {
                azimuth += rotation * 180 / .pi
                // Each speaker bobs up and down on its own phase, so the sound also moves in height.
                elevation += 20 * sinf(rotation * 1.5 + Float(index) * 0.7)
            }
            let az = azimuth * .pi / 180, el = elevation * .pi / 180
            let distance: Float = 1.5
            node.position = AVAudio3DPoint(x: distance * sinf(az) * cosf(el),
                                           y: distance * sinf(el),
                                           z: -distance * cosf(az) * cosf(el))
            // The centre stays dry so voices are crisp; the rest share the room.
            let room: Float
            switch mode {
            case .dualStereo: room = 0.03 + 0.12 * k
            case .theater: room = 0.06 + 0.22 * k
            case .fourD: room = 0.05 + 0.18 * k
            }
            node.reverbBlend = index == Speaker.centre ? room * 0.3 : room
        }
    }

    // MARK: Audio thread

    func process(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        callbacks.pointee &+= 1
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        guard let firstOut = outputs.first, firstOut.mNumberChannels > 0 else { return }
        let outInterleaved = outputs.count == 1
        let outChannels = outInterleaved ? Int(firstOut.mNumberChannels) : outputs.count
        let frames = Int(firstOut.mDataByteSize) / (MemoryLayout<Float>.size * (outInterleaved ? outChannels : 1))
        guard frames > 0 else { return }

        // The tap's stereo stream comes after any input streams the output device has.
        var inL: UnsafeMutablePointer<Float>?, inR: UnsafeMutablePointer<Float>?
        var inStride = 1, inFrames = 0
        if let last = inputs.last, last.mNumberChannels >= 2, let data = last.mData {
            let base = data.assumingMemoryBound(to: Float.self)
            inStride = Int(last.mNumberChannels)
            inL = base; inR = base + 1
            inFrames = Int(last.mDataByteSize) / (MemoryLayout<Float>.size * inStride)
        } else if inputs.count >= 2,
                  let l = inputs[inputs.count - 2].mData, let r = inputs[inputs.count - 1].mData {
            inL = l.assumingMemoryBound(to: Float.self)
            inR = r.assumingMemoryBound(to: Float.self)
            inFrames = Int(inputs[inputs.count - 1].mDataByteSize) / MemoryLayout<Float>.size
        }
        inputLayout[0] = Int32(inputs.count)
        inputLayout[1] = Int32(inputs.last?.mNumberChannels ?? 0)

        let mode = Mode(rawValue: self.mode.pointee) ?? .theater
        let k = min(max(strength.pointee, 0), 1)
        // Same loudness as the original at normal listening levels (measured).
        let makeup: Float
        switch mode {
        case .dualStereo: makeup = 0.82
        case .theater: makeup = 0.8
        case .fourD: makeup = 0.82
        }

        // Spreading sound around the head thins the deep bass a little as strength goes
        // up; this only brings it back to the original level, it never boosts.
        let bassMatch: Float = mode == .dualStereo ? 1 + 0.15 * k : 1 + 0.4 * k

        var done = 0
        while done < frames {
            let count = min(frames - done, Self.maxFrames)
            var inputPeak: Float = 0
            for frame in 0..<count {
                let source = done + frame
                var l: Float = 0, r: Float = 0
                if source < inFrames, let inL, let inR {
                    l = inL[source * inStride]
                    r = inR[source * inStride]
                    if !l.isFinite { l = 0 }
                    if !r.isFinite { r = 0 }
                }
                inputPeak = max(inputPeak, abs(l), abs(r))
                lowL += (l - lowL) * crossover
                lowR += (r - lowR) * crossover
                sub[frame] = (lowL + lowR) * 0.5 * bassMatch
                let highL = l - lowL, highR = r - lowR
                let mid = (highL + highR) * 0.5
                feed(mode: mode, k: k, frame: frame, left: highL, right: highR, mid: mid)
            }
            feeds.reset(available: count)
            rendered[0].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            rendered[1].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            var status = noErr
            let result = renderBlock(AVAudioFrameCount(count), rendered.unsafeMutablePointer, &status)
            if inputPeak > 0 { heardInput.pointee = true }
            // Guard against an engine that renders silence on some macOS versions:
            // after 1.5 s of silent output for audible input, play the plain signal.
            if result == .success, inputPeak > 1e-4 {
                // NaN or infinity counts as silence: it's just as unplayable.
                var renderedPeak: Float = 0
                for frame in 0..<count where renderedL[frame].isFinite && renderedR[frame].isFinite {
                    renderedPeak = max(renderedPeak, abs(renderedL[frame]), abs(renderedR[frame]))
                }
                silentRenderFrames = renderedPeak < 1e-7 ? silentRenderFrames + count : 0
                if silentRenderFrames > Int(sampleRate * 1.5) { renderBroken.pointee = true }
            }
            let spatial = result == .success && !renderBroken.pointee

            for frame in 0..<count {
                let source = done + frame
                var outL: Float, outR: Float
                if spatial {
                    outL = (renderedL[frame] + sub[frame]) * makeup
                    outR = (renderedR[frame] + sub[frame]) * makeup
                    let curve = voicing[Int(mode.rawValue)]
                    for stage in 0..<curve.count {
                        outL = voiceL[stage].run(outL, curve[stage])
                        outR = voiceR[stage].run(outR, curve[stage])
                    }
                    if !outL.isFinite || !outR.isFinite {
                        // A bad sample would stick in the filters' state and silence
                        // everything after it: reset them and play this frame plain.
                        voiceL = [Biquad(), Biquad(), Biquad()]
                        voiceR = [Biquad(), Biquad(), Biquad()]
                        invalidSamples.pointee &+= 1
                        outL = 0; outR = 0
                        if source < inFrames, let inL, let inR {
                            outL = inL[source * inStride]
                            outR = inR[source * inStride]
                        }
                    }
                } else if source < inFrames, let inL, let inR {
                    // The renderer hiccuped: play the plain signal rather than a gap.
                    outL = inL[source * inStride]
                    outR = inR[source * inStride]
                } else {
                    outL = 0; outR = 0
                }
                limiter.run(&outL, &outR)
                write(outL, outR, frame: source, to: outputs, interleaved: outInterleaved, channels: outChannels)
            }
            done += count
        }
    }

    /// Splits one frame of (bass-free) stereo into the nine speaker feeds.
    @inline(__always)
    private func feed(mode: Mode, k: Float, frame: Int, left: Float, right: Float, mid: Float) {
        let data = feeds.data, stride = Self.maxFrames
        func set(_ speaker: Int, _ value: Float) { data[speaker * stride + frame] = value }
        switch mode {
        case .dualStereo:
            let wide = 0.45 + 0.4 * k
            set(Speaker.centre, 0)
            set(Speaker.frontL, left)
            set(Speaker.frontR, right)
            set(Speaker.sideL, sideL.run(left) * wide)
            set(Speaker.sideR, sideR.run(right) * wide)
            set(Speaker.rearL, 0); set(Speaker.rearR, 0)
            set(Speaker.topL, 0); set(Speaker.topR, 0)
        case .theater, .fourD:
            // Centre carries what both sides share (voices); the rest goes around you.
            let ambienceL = left - mid * 0.7, ambienceR = right - mid * 0.7
            let surround = 0.8 + 0.9 * k
            set(Speaker.centre, mid * 0.6)
            set(Speaker.frontL, left - mid * 0.5)
            set(Speaker.frontR, right - mid * 0.5)
            set(Speaker.sideL, sideL.run(ambienceL) * surround)
            set(Speaker.sideR, sideR.run(ambienceR) * surround)
            set(Speaker.rearL, rearL.run(ambienceL) * surround * 0.9)
            set(Speaker.rearR, rearR.run(ambienceR) * surround * 0.9)
            set(Speaker.topL, topL.run(ambienceL) * (0.25 + 0.4 * k))
            set(Speaker.topR, topR.run(ambienceR) * (0.25 + 0.4 * k))
        }
    }

    @inline(__always)
    private func write(_ left: Float, _ right: Float, frame: Int,
                       to outputs: UnsafeMutableAudioBufferListPointer, interleaved: Bool, channels: Int) {
        if interleaved, let data = outputs[0].mData {
            let samples = data.assumingMemoryBound(to: Float.self)
            if channels == 1 {
                samples[frame] = (left + right) * 0.5
            } else {
                for channel in 0..<channels {
                    samples[frame * channels + channel] = channel % 2 == 0 ? left : right
                }
            }
        } else {
            for (channel, buffer) in outputs.enumerated() {
                buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = channel % 2 == 0 ? left : right
            }
        }
    }
}

/// The per-speaker feeds for one render; each source node copies its slice out.
private final class FeedStore: @unchecked Sendable {
    let data: UnsafeMutablePointer<Float>
    private let cursors: UnsafeMutablePointer<Int>
    private let speakers: Int
    private let frames: Int
    private var available = 0

    init(speakers: Int, frames: Int) {
        self.speakers = speakers
        self.frames = frames
        data = .allocate(capacity: speakers * frames)
        data.initialize(repeating: 0, count: speakers * frames)
        cursors = .allocate(capacity: speakers)
        cursors.initialize(repeating: 0, count: speakers)
    }

    deinit {
        data.deallocate()
        cursors.deallocate()
    }

    func reset(available: Int) {
        self.available = available
        for index in 0..<speakers { cursors[index] = 0 }
    }

    func pull(speaker: Int, frames count: Int, into buffers: UnsafeMutablePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        let start = cursors[speaker]
        let ready = max(0, min(count, available - start))
        for buffer in list {
            guard let target = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            target.update(from: data + speaker * frames + start, count: ready)
            if ready < count { (target + ready).update(repeating: 0, count: count - ready) }
        }
        cursors[speaker] = start + count
    }
}

/// A short pre-delay followed by Schroeder all-pass stages: flat frequency response,
/// scrambled phase, so the copy sounds like room spread rather than an echo.
private final class Decorrelator: @unchecked Sendable {
    private let size = 2048 // > 40 ms at 48 kHz, enough for every stage
    private var mask: Int { size - 1 }
    private let predelay: UnsafeMutablePointer<Float>
    private let predelayLength: Int
    private var predelayPosition = 0
    private let buffers: UnsafeMutablePointer<Float>
    private let lengths: UnsafeMutablePointer<Int>
    private let positions: UnsafeMutablePointer<Int>
    private let stageCount: Int
    private let gain: Float = 0.5

    init(sampleRate: Float, predelay ms: Float, stages: [Float]) {
        let maxLength = 2047
        predelayLength = min(maxLength, Int(ms * sampleRate / 1000))
        predelay = .allocate(capacity: 2048); predelay.initialize(repeating: 0, count: 2048)
        stageCount = stages.count
        buffers = .allocate(capacity: 2048 * stages.count); buffers.initialize(repeating: 0, count: 2048 * stages.count)
        lengths = .allocate(capacity: stages.count)
        positions = .allocate(capacity: stages.count); positions.initialize(repeating: 0, count: stages.count)
        for (index, stage) in stages.enumerated() {
            (lengths + index).initialize(to: max(1, min(maxLength, Int(stage * sampleRate / 1000))))
        }
    }

    deinit {
        predelay.deallocate(); buffers.deallocate(); lengths.deallocate(); positions.deallocate()
    }

    @inline(__always)
    func run(_ input: Float) -> Float {
        predelay[predelayPosition] = input
        var x = predelay[(predelayPosition - predelayLength) & mask]
        predelayPosition = (predelayPosition + 1) & mask
        for stage in 0..<stageCount {
            let buffer = buffers + stage * size
            let position = positions[stage]
            let delayed = buffer[(position - lengths[stage]) & mask]
            let y = -gain * x + delayed
            buffer[position] = x + gain * y
            positions[stage] = (position + 1) & mask
            x = y
        }
        return x
    }
}

/// Transposed direct form II biquad; coefficients from the RBJ audio EQ cookbook.
private struct Biquad {
    struct Coefficients {
        var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float

        /// Passes the signal unchanged; used when a band sits too close to Nyquist.
        static let identity = Coefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

        /// A band at or above ~0.45 × the sample rate can't be built (a 10 kHz shelf at a
        /// 16 kHz headset rate blew up into NaN and silenced the output), so skip it.
        private static func fits(_ frequency: Float, _ rate: Float) -> Bool { frequency < rate * 0.45 }

        static func peak(_ frequency: Float, _ gain: Float, _ q: Float, _ rate: Float) -> Coefficients {
            guard fits(frequency, rate) else { return identity }
            let a = powf(10, gain / 40), w = 2 * Float.pi * frequency / rate
            let alpha = sinf(w) / (2 * q), c = cosf(w), a0 = 1 + alpha / a
            return Coefficients(b0: (1 + alpha * a) / a0, b1: -2 * c / a0, b2: (1 - alpha * a) / a0,
                                a1: -2 * c / a0, a2: (1 - alpha / a) / a0)
        }

        static func highShelf(_ frequency: Float, _ gain: Float, _ rate: Float) -> Coefficients {
            guard fits(frequency, rate) else { return identity }
            let a = powf(10, gain / 40), w = 2 * Float.pi * frequency / rate
            let alpha = sinf(w) / 2 * sqrtf(2), c = cosf(w), s = 2 * sqrtf(a) * alpha
            let a0 = (a + 1) - (a - 1) * c + s
            return Coefficients(b0: a * ((a + 1) + (a - 1) * c + s) / a0, b1: -2 * a * ((a - 1) + (a + 1) * c) / a0,
                                b2: a * ((a + 1) + (a - 1) * c - s) / a0, a1: 2 * ((a - 1) - (a + 1) * c) / a0,
                                a2: ((a + 1) - (a - 1) * c - s) / a0)
        }
    }

    private var z1: Float = 0, z2: Float = 0

    @inline(__always)
    mutating func run(_ x: Float, _ k: Coefficients) -> Float {
        let y = k.b0 * x + z1
        z1 = k.b1 * x - k.a1 * y + z2
        z2 = k.b2 * x - k.a2 * y
        return y
    }
}

/// Stereo-linked look-ahead peak limiter at -1 dBFS. The signal is delayed 2 ms so the
/// gain is already down when a peak arrives: loud songs get quieter, never distorted.
private struct Limiter {
    private let threshold: Float = 0.89
    private let lookahead: Int
    private let attack: Float
    private let release: Float
    private var bufferL = [Float](repeating: 0, count: 1024)
    private var bufferR = [Float](repeating: 0, count: 1024)
    private var position = 0
    private var envelope: Float = 0
    private var hold = 0
    private var gain: Float = 1

    init(sampleRate: Float) {
        lookahead = min(1000, Int(0.002 * sampleRate))
        attack = 1 - expf(-1 / (0.0005 * sampleRate))
        release = expf(-1 / (0.15 * sampleRate))
    }

    @inline(__always)
    mutating func run(_ left: inout Float, _ right: inout Float) {
        if !left.isFinite { left = 0 }
        if !right.isFinite { right = 0 }
        let peak = max(abs(left), abs(right))
        if peak >= envelope {
            envelope = peak
            hold = lookahead
        } else if hold > 0 {
            hold -= 1
        } else {
            envelope = peak + (envelope - peak) * release
        }
        let target = envelope > threshold ? threshold / envelope : 1
        gain += (target - gain) * (target < gain ? attack : 1 - release)

        bufferL[position] = left
        bufferR[position] = right
        let read = (position - lookahead + 1024) & 1023
        position = (position + 1) & 1023
        // A last guard for anything the look-ahead missed; normally never reached.
        left = min(max(bufferL[read] * gain, -0.99), 0.99)
        right = min(max(bufferR[read] * gain, -0.99), 0.99)
    }
}
