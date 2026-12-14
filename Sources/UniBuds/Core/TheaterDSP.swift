import CoreAudio
import Foundation

/// Headphone surround for Theater Sound. The stereo signal is upmixed to seven virtual
/// speakers around the head (centre, front, side and rear pairs, like a 7.1 cinema)
/// and each speaker is rendered to both ears with a spherical-head model
/// (Brown & Duda 1998): the far ear hears it later and with the highs shadowed,
/// and speakers behind sound slightly duller, the way ears hear sounds from behind.
///
/// Three layouts share that renderer:
/// - Dual Stereo: two full stereo pairs, one in front (±30°) and one wide at the sides
///   (±100°), so music sounds twice as wide without changing what's left and right.
/// - Theater: the full 7.1 ring with a centre for dialogue, delayed surrounds and a
///   bigger room, like a cinema.
/// - 4D: the 7.1 ring slowly turning around the listener.
///
/// Runs on the audio thread, so it never allocates or locks; every buffer is made up front.
final class TheaterDSP: @unchecked Sendable {
    /// Controls written from the main thread and read once per buffer;
    /// Float and UInt64 stores are atomic on Apple CPUs.
    let strength: UnsafeMutablePointer<Float>
    /// The layout, as `Mode.rawValue`.
    let mode: UnsafeMutablePointer<Int32>

    enum Mode: Int32 {
        case dualStereo = 0, theater, fourD
    }

    /// How each layout feeds the speaker ring.
    private struct Layout {
        var centre: Float          // centre speaker level
        var frontCentreCut: Float  // how much shared centre the front pair gives up to it
        var sideCentreCut: Float   // how much shared centre the sides and rears leave out
        var side: (Float, Float)   // side pair level: base + per strength
        var rear: Float            // rear pair level, relative to the sides
        var room: Float            // room reflections and tail, per strength
        var bass: Float            // sub-bass boost, per strength
        var makeup: (Float, Float) // output gain: base - per strength
        var rotates: Bool

        static func of(_ mode: Mode) -> Layout {
            switch mode {
            case .dualStereo:
                return Layout(centre: 0, frontCentreCut: 0, sideCentreCut: 0, side: (0.45, 0.35), rear: 0,
                              room: 0.15, bass: 0.6, makeup: (0.93, 0.15), rotates: false)
            case .theater:
                return Layout(centre: 0.5, frontCentreCut: 0.3, sideCentreCut: 0.6, side: (0.4, 1.2), rear: 0.8,
                              room: 0.45, bass: 1, makeup: (1.2, 0.4), rotates: false)
            case .fourD:
                return Layout(centre: 0.5, frontCentreCut: 0.3, sideCentreCut: 0.6, side: (0.4, 1.2), rear: 0.8,
                              room: 0.3, bass: 1, makeup: (1.1, 0.3), rotates: true)
            }
        }
    }
    /// Counts audio callbacks, so the owner can tell when the device stalls.
    let callbacks: UnsafeMutablePointer<UInt64>

    private let sampleRate: Float

    // Input history: surround delays and room reflections read from here.
    private let historySize = 16_384 // > 150 ms at 96 kHz
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let combL: UnsafeMutablePointer<Float>
    private let combR: UnsafeMutablePointer<Float>
    private var position = 0

    // Virtual speakers, each with a short ring holding its feed for the per-ear delays.
    private static let layout: [Float] = [0, -30, 30, -100, 100, -145, 145] // degrees, + is right
    private let speakerCount = TheaterDSP.layout.count
    private let speakers: UnsafeMutablePointer<Speaker>
    private let ringSize = 256 // > the widest head delay (~0.66 ms) at 192 kHz
    private let rings: UnsafeMutablePointer<Float>
    private var ringPosition = 0
    private var rotation: Float = 0
    private var aimed = false

    // Surround feeds are delayed like a cinema's surround channels (precedence keeps
    // dialogue anchored in front) and decorrelated left/right by different timings.
    private let sideDelayL, sideDelayR, rearDelayL, rearDelayR: Int
    private let reflectionsL: [(delay: Int, gain: Float, cross: Bool)]
    private let reflectionsR: [(delay: Int, gain: Float, cross: Bool)]
    private let combDelayL, combDelayR: Int
    private var dampL: Float = 0, dampR: Float = 0
    private let rearCutoff: Float
    private let surroundCutoff: Float
    private var surroundLPL: Float = 0, surroundLPR: Float = 0

    // Low-shelf biquad (+6 dB, ~100 Hz) for the sub-bass "LFE" sent to both ears.
    private let b0, b1, b2, a1, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    private static let headRadius: Float = 0.0875 // metres
    private static let speedOfSound: Float = 343

    init(sampleRate: Float, strength: Float, mode: Mode) {
        self.sampleRate = sampleRate
        self.strength = .allocate(capacity: 1)
        self.strength.initialize(to: strength)
        self.mode = .allocate(capacity: 1)
        self.mode.initialize(to: mode.rawValue)
        callbacks = .allocate(capacity: 1)
        callbacks.initialize(to: 0)

        left = .allocate(capacity: historySize); left.initialize(repeating: 0, count: historySize)
        right = .allocate(capacity: historySize); right.initialize(repeating: 0, count: historySize)
        combL = .allocate(capacity: historySize); combL.initialize(repeating: 0, count: historySize)
        combR = .allocate(capacity: historySize); combR.initialize(repeating: 0, count: historySize)
        speakers = .allocate(capacity: TheaterDSP.layout.count)
        speakers.initialize(repeating: Speaker(), count: TheaterDSP.layout.count)
        rings = .allocate(capacity: TheaterDSP.layout.count * ringSize)
        rings.initialize(repeating: 0, count: TheaterDSP.layout.count * ringSize)

        func ms(_ value: Float) -> Int { Int(value * sampleRate / 1000) }
        sideDelayL = ms(9); sideDelayR = ms(11.5)
        rearDelayL = ms(17); rearDelayR = ms(21)
        reflectionsL = [(ms(11), 0.32, false), (ms(17.5), 0.26, true), (ms(26), 0.2, false), (ms(37), 0.15, true)]
        reflectionsR = [(ms(13), 0.32, false), (ms(19.5), 0.26, true), (ms(29), 0.2, false), (ms(41), 0.15, true)]
        combDelayL = ms(47); combDelayR = ms(53)
        rearCutoff = 1 - expf(-2 * .pi * 4_500 / sampleRate)
        surroundCutoff = 1 - expf(-2 * .pi * 7_000 / sampleRate)

        let gain: Float = 6, frequency: Float = 100
        let A = powf(10, gain / 40)
        let w0 = 2 * Float.pi * frequency / sampleRate
        let alpha = sinf(w0) / 2 * sqrtf(2)
        let cosw = cosf(w0), sqrtA = sqrtf(A)
        let a0 = (A + 1) + (A - 1) * cosw + 2 * sqrtA * alpha
        b0 = A * ((A + 1) - (A - 1) * cosw + 2 * sqrtA * alpha) / a0
        b1 = 2 * A * ((A - 1) - (A + 1) * cosw) / a0
        b2 = A * ((A + 1) - (A - 1) * cosw - 2 * sqrtA * alpha) / a0
        a1 = -2 * ((A - 1) + (A + 1) * cosw) / a0
        a2 = ((A + 1) + (A - 1) * cosw - 2 * sqrtA * alpha) / a0
    }

    deinit {
        strength.deallocate(); mode.deallocate(); callbacks.deallocate()
        left.deallocate(); right.deallocate(); combL.deallocate(); combR.deallocate()
        speakers.deallocate(); rings.deallocate()
    }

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

        let k = min(max(strength.pointee, 0), 1)
        let layout = Layout.of(Mode(rawValue: mode.pointee) ?? .theater)
        if layout.rotates {
            // One full turn around the head every 12 seconds.
            rotation = remainderf(rotation + 2 * .pi * Float(frames) / (sampleRate * 12), 2 * .pi)
        } else {
            rotation = 0
        }
        for index in 0..<speakerCount {
            aim(index, azimuth: Self.layout[index] * .pi / 180 + rotation, frames: frames)
        }

        let surround = layout.side.0 + layout.side.1 * k
        let room = layout.room * k
        // Keeps loudness about the same as with Spatial Sound off, whatever the strength.
        let makeup = layout.makeup.0 - layout.makeup.1 * k
        let historyMask = historySize - 1
        let ringMask = ringSize - 1

        for frame in 0..<frames {
            var l: Float = 0, r: Float = 0
            if frame < inFrames, let inL, let inR {
                l = inL[frame * inStride]
                r = inR[frame * inStride]
            }
            let mid = (l + r) * 0.5

            let shelved = b0 * mid + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = mid; y2 = y1; y1 = shelved
            let lfe = (shelved - mid) * k * layout.bass

            left[position] = l
            right[position] = r
            // Each surround side gets its own channel minus most of the shared centre, so a
            // sound panned left stays on the left all the way round instead of leaking
            // out of phase to the right (the old Pro Logic matrix problem).
            func ambience(_ delay: Int, leftSide: Bool) -> Float {
                let i = (position - delay) & historyMask
                let centre = (left[i] + right[i]) * 0.5
                return (leftSide ? left[i] : right[i]) - centre * layout.sideCentreCut
            }

            // Room tail: damped feedback combs, fed to the rear speakers and both ears.
            let tailL = combL[(position - combDelayL) & historyMask]
            let tailR = combR[(position - combDelayR) & historyMask]
            dampL += (tailL - dampL) * 0.35
            dampR += (tailR - dampR) * 0.35
            combL[position] = mid * 0.5 + dampR * 0.5
            combR[position] = mid * 0.5 + dampL * 0.5

            var reflL: Float = 0, reflR: Float = 0
            for (delay, gain, cross) in reflectionsL {
                let i = (position - delay) & historyMask
                reflL += (cross ? right[i] : left[i]) * gain
            }
            for (delay, gain, cross) in reflectionsR {
                let i = (position - delay) & historyMask
                reflR += (cross ? left[i] : right[i]) * gain
            }
            position = (position + 1) & historyMask

            // Surround channels are band-limited like a cinema's, which also keeps
            // sibilance from smearing to the sides.
            surroundLPL += (ambience(sideDelayL, leftSide: true) - surroundLPL) * surroundCutoff
            surroundLPR += (ambience(sideDelayR, leftSide: false) - surroundLPR) * surroundCutoff

            var earL: Float = 0, earR: Float = 0
            for index in 0..<speakerCount {
                let feed: Float
                switch index {
                case 0: feed = mid * layout.centre                         // centre: dialogue
                case 1: feed = (l - mid * layout.frontCentreCut) * 0.8     // front left
                case 2: feed = (r - mid * layout.frontCentreCut) * 0.8     // front right
                case 3: feed = surroundLPL * surround                      // side left
                case 4: feed = surroundLPR * surround                      // side right
                case 5: feed = (ambience(rearDelayL, leftSide: true) + tailL * 0.4) * surround * layout.rear // rear left
                default: feed = (ambience(rearDelayR, leftSide: false) + tailR * 0.4) * surround * layout.rear // rear right
                }
                let ring = rings + index * ringSize
                ring[ringPosition] = feed

                var speaker = speakers[index]
                func read(_ delay: Float) -> Float {
                    let whole = Int(delay), fraction = delay - Float(whole)
                    let a = ring[(ringPosition - whole) & ringMask]
                    let b = ring[(ringPosition - whole - 1) & ringMask]
                    return a + (b - a) * fraction
                }
                var heardL = speaker.shadowL.run(read(speaker.delayL))
                var heardR = speaker.shadowR.run(read(speaker.delayR))
                speaker.rearL += (heardL - speaker.rearL) * rearCutoff
                speaker.rearR += (heardR - speaker.rearR) * rearCutoff
                heardL -= (heardL - speaker.rearL) * speaker.rearDulling
                heardR -= (heardR - speaker.rearR) * speaker.rearDulling
                speaker.delayL += speaker.stepL
                speaker.delayR += speaker.stepR
                speakers[index] = speaker
                earL += heardL
                earR += heardR
            }
            ringPosition = (ringPosition + 1) & ringMask

            let outL = softClip((earL + reflL * room + tailL * room * 0.5 + lfe) * makeup)
            let outR = softClip((earR + reflR * room + tailR * room * 0.5 + lfe) * makeup)

            if outInterleaved, let data = firstOut.mData {
                let samples = data.assumingMemoryBound(to: Float.self)
                if outChannels == 1 {
                    samples[frame] = (outL + outR) * 0.5
                } else {
                    for channel in 0..<outChannels {
                        samples[frame * outChannels + channel] = channel % 2 == 0 ? outL : outR
                    }
                }
            } else {
                for (channel, buffer) in outputs.enumerated() {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = channel % 2 == 0 ? outL : outR
                }
            }
        }
    }

    /// Points a virtual speaker at `azimuth` (radians, 0 ahead, + right). Delays glide
    /// to the new value across the buffer so a moving speaker doesn't click.
    private func aim(_ index: Int, azimuth: Float, frames: Int) {
        var speaker = speakers[index]
        let (delayL, shadowL) = ear(azimuth: azimuth, earAngle: -.pi / 2)
        let (delayR, shadowR) = ear(azimuth: azimuth, earAngle: .pi / 2)
        if aimed {
            speaker.stepL = (delayL - speaker.delayL) / Float(frames)
            speaker.stepR = (delayR - speaker.delayR) / Float(frames)
        } else {
            speaker.delayL = delayL; speaker.delayR = delayR
        }
        speaker.shadowL.set(alpha: shadowL, sampleRate: sampleRate)
        speaker.shadowR.set(alpha: shadowR, sampleRate: sampleRate)
        speaker.rearDulling = max(0, -cosf(azimuth)) * 0.6
        speakers[index] = speaker
        if index == speakerCount - 1 { aimed = true }
    }

    /// Arrival delay (samples) and head-shadow amount for one ear.
    private func ear(azimuth: Float, earAngle: Float) -> (Float, Float) {
        let incidence = abs(remainderf(azimuth - earAngle, 2 * .pi)) // 0 = straight at the ear
        let alphaMin: Float = 0.1, thetaMin: Float = 150 * .pi / 180
        let alpha = (1 + alphaMin / 2) + (1 - alphaMin / 2) * cosf(incidence / thetaMin * .pi)
        let path = incidence < .pi / 2 ? -cosf(incidence) : incidence - .pi / 2
        let delay = Self.headRadius / Self.speedOfSound * (1 + path) * sampleRate
        return (delay, alpha)
    }

    /// Transparent below 0.8, rounds peaks off above it instead of hard clipping.
    private func softClip(_ x: Float) -> Float {
        let magnitude = abs(x)
        guard magnitude > 0.8 else { return x }
        let shaped = 0.8 + 0.2 * tanhf((magnitude - 0.8) / 0.2)
        return x < 0 ? -shaped : shaped
    }
}

private struct Speaker {
    var delayL: Float = 0, delayR: Float = 0
    var stepL: Float = 0, stepR: Float = 0
    var shadowL = HeadShadow(), shadowR = HeadShadow()
    var rearL: Float = 0, rearR: Float = 0
    var rearDulling: Float = 0
}

/// Brown–Duda head-shadow filter: a one-pole, one-zero shelf that lifts the highs at
/// the near ear (alpha up to 2) and cuts them at the far ear (alpha down to 0.1).
private struct HeadShadow {
    var b0: Float = 1, b1: Float = 0, a1: Float = 0
    var x1: Float = 0, y1: Float = 0

    mutating func set(alpha: Float, sampleRate: Float) {
        let beta = 2 * TheaterDSPConstants.headFrequency
        let k = 2 * sampleRate
        b0 = (beta + alpha * k) / (beta + k)
        b1 = (beta - alpha * k) / (beta + k)
        a1 = (beta - k) / (beta + k)
    }

    mutating func run(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 - a1 * y1
        x1 = x; y1 = y
        return y
    }
}

private enum TheaterDSPConstants {
    /// c / a for an average head, in rad/s.
    static let headFrequency: Float = 343 / 0.0875
}
