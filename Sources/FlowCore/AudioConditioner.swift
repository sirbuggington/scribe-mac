import Foundation
import AVFoundation
import Accelerate

// MARK: - Self-Contained Linear Resampler Fallback

public struct LinearResampler: Sendable {
    private let inputRate: Double
    private let outputRate: Double
    private var phase: Double = 0
    private var lastSample: Float = 0
    private var hasLast: Bool = false

    public init(inputRate: Double, outputRate: Double) {
        self.inputRate = max(1, inputRate)
        self.outputRate = max(1, outputRate)
    }

    public mutating func process(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        if abs(inputRate - outputRate) < 1.0 {
            lastSample = input[input.count - 1]
            hasLast = true
            return input
        }
        let ratio = inputRate / outputRate
        var out: [Float] = []
        out.reserveCapacity(Int(Double(input.count) / ratio) + 2)

        while phase < Double(input.count) {
            let idx = Int(floor(phase))
            let frac = Float(phase - Double(idx))
            let s0: Float
            let s1: Float
            if idx < 0 {
                s0 = hasLast ? lastSample : input[0]
                s1 = input[0]
            } else if idx + 1 < input.count {
                s0 = input[idx]
                s1 = input[idx + 1]
            } else {
                s0 = input[input.count - 1]
                s1 = s0
            }
            out.append(s0 + (s1 - s0) * frac)
            phase += ratio
        }
        phase -= Double(input.count)
        lastSample = input[input.count - 1]
        hasLast = true
        return out
    }
}

// MARK: - 80 Hz 2nd-Order Butterworth High-Pass Filter

public struct StreamingHighPass80Hz: Sendable {
    private let b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    public init(sampleRate: Double = 16_000, cutoffHz: Double = 80.0) {
        let w0 = 2.0 * Double.pi * cutoffHz / max(1000, sampleRate)
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let q = 0.7071067811865476
        let alpha = sinW0 / (2.0 * q)
        let a0 = 1.0 + alpha
        self.b0 = Float(((1.0 + cosW0) / 2.0) / a0)
        self.b1 = Float((-(1.0 + cosW0)) / a0)
        self.b2 = Float(((1.0 + cosW0) / 2.0) / a0)
        self.a1 = Float((-2.0 * cosW0) / a0)
        self.a2 = Float((1.0 - alpha) / a0)
    }

    public mutating func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let x0 = samples[i]
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            out[i] = y0
            x2 = x1; x1 = x0
            y2 = y1; y1 = y0
        }
        return out
    }
}

// MARK: - Anti-Aliased Mastering Streaming Resampler

public final class StreamingResampler: @unchecked Sendable {
    private let inputRate: Double
    private let outputRate: Double
    private let inFormat: AVAudioFormat?
    private let outFormat: AVAudioFormat?
    private let converter: AVAudioConverter?
    private var fallback: LinearResampler

    public init(inputRate: Double, outputRate: Double) {
        self.inputRate = max(1, inputRate)
        self.outputRate = max(1, outputRate)
        self.fallback = LinearResampler(inputRate: inputRate, outputRate: outputRate)
        if abs(inputRate - outputRate) >= 1.0,
           let inf = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1),
           let outf = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 1),
           let conv = AVAudioConverter(from: inf, to: outf) {
            conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            self.inFormat = inf
            self.outFormat = outf
            self.converter = conv
        } else {
            self.inFormat = nil
            self.outFormat = nil
            self.converter = nil
        }
    }

    public func process(_ monoSamples: [Float]) -> [Float] {
        guard !monoSamples.isEmpty else { return [] }
        if abs(inputRate - outputRate) < 1.0 { return monoSamples }
        guard let inFormat, let outFormat, let converter else {
            return fallback.process(monoSamples)
        }

        let inFrameCount = AVAudioFrameCount(monoSamples.count)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inFrameCount) else {
            return fallback.process(monoSamples)
        }
        inBuffer.frameLength = inFrameCount
        monoSamples.withUnsafeBufferPointer { src in
            if let dst = inBuffer.floatChannelData?[0], let base = src.baseAddress {
                dst.update(from: base, count: monoSamples.count)
            }
        }

        let estOut = AVAudioFrameCount(ceil(Double(monoSamples.count) * (outputRate / inputRate))) + 256
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: estOut) else {
            return fallback.process(monoSamples)
        }

        final class FeedState: @unchecked Sendable {
            var fed = false
            let buf: AVAudioPCMBuffer
            init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
        }
        let state = FeedState(inBuffer)
        var err: NSError?
        var collected: [Float] = []
        collected.reserveCapacity(Int(estOut))

        while true {
            outBuffer.frameLength = 0
            let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
                if state.fed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                state.fed = true
                outStatus.pointee = .haveData
                return state.buf
            }
            if outBuffer.frameLength > 0, let ch = outBuffer.floatChannelData?[0] {
                collected.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
            }
            if err != nil || status == .inputRanDry || status == .endOfStream || status == .error {
                break
            }
        }
        return collected
    }

    /// Flushes remaining polyphase filter tail samples at key-release so final consonants are never clipped.
    public func flush() -> [Float] {
        if abs(inputRate - outputRate) < 1.0 { return [] }
        guard let outFormat, let converter else { return [] }
        let cap: AVAudioFrameCount = 4096
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return [] }

        var collected: [Float] = []
        var err: NSError?
        for _ in 0..<16 {
            outBuffer.frameLength = 0
            let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if outBuffer.frameLength > 0, let ch = outBuffer.floatChannelData?[0] {
                collected.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
            }
            if err != nil || status == .endOfStream || status == .error || outBuffer.frameLength == 0 {
                break
            }
        }
        converter.reset()
        return collected
    }
}

// MARK: - Audio Conditioning & In-Memory WAV Encoder

public enum AudioConditioner {
    public static func resample(_ monoSamples: [Float], from inputRate: Double, to outputRate: Double) -> [Float] {
        let stream = StreamingResampler(inputRate: inputRate, outputRate: outputRate)
        var out = stream.process(monoSamples)
        out.append(contentsOf: stream.flush())
        return out
    }

    public static func highPassFilter80Hz(_ samples: [Float], sampleRate: Double = 16_000) -> [Float] {
        var hpf = StreamingHighPass80Hz(sampleRate: sampleRate)
        return hpf.process(samples)
    }

    /// Computes a bounded voiced-speech gain factor targeting -18 dBFS (max +18 dB boost for quiet/whispered voices).
    public static func computeSpeechGain(_ samples: [Float], sampleRate: Int = 16_000) -> Float {
        guard !samples.isEmpty else { return 1.0 }
        let frameSize = max(1, (sampleRate * 30) / 1000)
        let numFrames = samples.count / frameSize
        guard numFrames > 0 else { return 1.0 }

        var frameRMS = [Float](repeating: 0, count: numFrames)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<numFrames {
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &rms, vDSP_Length(frameSize))
                frameRMS[f] = rms
            }
        }

        let maxGain: Float = 8
        let active = frameRMS.filter { $0 > 0.005 }.sorted()
        // A soft word can pass speech detection without a single frame above
        // the usual gain-estimation floor. Keep the same boost cap in that case.
        guard !active.isEmpty else {
            return frameRMS.contains { $0 >= 0.001 } ? maxGain : 1
        }
        let startIdx = Int(Double(active.count) * 0.6)
        let topSlice = active[min(startIdx, active.count - 1)...]
        let voicedRMS = topSlice.reduce(0, +) / Float(topSlice.count)
        let targetRMS: Float = 0.125 // ~ -18 dBFS
        return max(0.5, min(maxGain, targetRMS / voicedRMS))
    }

    public static func applyBoundedGain(_ samples: [Float], gain: Float) -> [Float] {
        if abs(gain - 1.0) < 0.08 { return samples }
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let scaled = samples[i] * gain
            if abs(scaled) > 0.85 {
                let sign: Float = scaled >= 0 ? 1.0 : -1.0
                out[i] = sign * (0.85 + 0.14 * tanhf((abs(scaled) - 0.85) / 0.14))
            } else {
                out[i] = scaled
            }
        }
        return out
    }

    public static func normalizeSpeech(_ samples: [Float], sampleRate: Int = 16_000) -> [Float] {
        let gain = computeSpeechGain(samples, sampleRate: sampleRate)
        return applyBoundedGain(samples, gain: gain)
    }

    public static func condition16k(_ samples: [Float], inputSampleRate: Double) -> [Float] {
        let resampled = abs(inputSampleRate - 16_000) < 1.0 ? samples : resample(samples, from: inputSampleRate, to: 16_000)
        let filtered = highPassFilter80Hz(resampled, sampleRate: 16_000)
        return normalizeSpeech(filtered, sampleRate: 16_000)
    }

    public static func rmsLevel(_ samples: [Float]) -> Float {
        rmsLevel(samples, start: 0, count: samples.count)
    }

    public static func rmsLevel(_ samples: [Float], start: Int, count: Int) -> Float {
        guard start >= 0, count > 0, start + count <= samples.count else { return 0 }
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(count))
        }
        return rms
    }

    /// Encodes 16 kHz mono Float32 PCM directly into an in-memory 16-bit PCM RIFF WAV Data buffer (for disk-free whisper-cli stdin).
    public static func encodeWAV16kInt16(_ pcm16k: [Float], sampleRate: UInt32 = 16_000) -> Data {
        let dataByteCount = UInt32(min(Int64(UInt32.max - 44), Int64(pcm16k.count) * 2))
        var data = Data(capacity: 44 + Int(dataByteCount))

        func appendUInt32LE(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt16LE(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(36 + dataByteCount)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(16)             // PCM chunk size
        appendUInt16LE(1)              // Linear PCM
        appendUInt16LE(1)              // Mono
        appendUInt32LE(sampleRate)
        appendUInt32LE(sampleRate * 2) // Byte rate
        appendUInt16LE(2)              // Block align
        appendUInt16LE(16)             // Bits per sample
        data.append(contentsOf: "data".utf8)
        appendUInt32LE(dataByteCount)

        for sample in pcm16k {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Encodes 16 kHz mono Float32 PCM directly into raw little-endian Float32 bytes (zero copy framing for `/transcribe_pcm`).
    public static func encodeRawFloat32(_ pcm16k: [Float]) -> Data {
        pcm16k.withUnsafeBytes { Data($0) }
    }
}

// MARK: - Silence & Pause Segmentation VAD (Zero Meeting Phrase Blacklist)

public struct VoicedInterval: Sendable, Hashable {
    public let startSample: Int
    public let endSample: Int

    public init(startSample: Int, endSample: Int) {
        self.startSample = max(0, startSample)
        self.endSample = max(self.startSample, endSample)
    }
}

public enum VoiceActivityDetector {
    /// During the start chime, energy alone is ambiguous. Check for a smooth waveform with
    /// several frequency components. For a single tone, the average of two samples
    /// equally spaced around the center is just a scaled copy of it.
    private static func hasVoiceStructure(_ samples: [Float], start: Int, count: Int, sampleRate: Int) -> Bool {
        // At 250 Hz a 1 ms offset cancels the fundamental and its odd harmonics
        // together. A second spacing keeps short vowels audible during startup.
        let lag = max(1, sampleRate / 1000)
        return hasMultipleFrequencies(samples, start: start, count: count, lag: lag)
            || hasMultipleFrequencies(samples, start: start, count: count, lag: max(1, lag / 2))
    }

    private static func hasMultipleFrequencies(_ samples: [Float], start: Int, count: Int, lag: Int) -> Bool {
        guard count > 2 * lag else { return false }
        var energy: Float = 0, adjacent: Float = 0, projected: Float = 0, sideEnergy: Float = 0
        for i in (start + lag)..<(start + count - lag) {
            let x = samples[i]
            let side = (samples[i - lag] + samples[i + lag]) * 0.5
            energy += x * x
            adjacent += x * samples[i - 1]
            projected += x * side
            sideEnergy += side * side
        }
        // Reject broadband hiss/clicks, then require energy outside a single tone.
        guard energy > 0, adjacent > 0.65 * energy else { return false }
        return sideEnergy - projected * projected / energy > 0.10 * energy
    }

    // A click can be loud for a few milliseconds. Check that energy persists
    // across the window, including its quietest sixth.
    private static func isSustained(_ samples: [Float], start: Int, count: Int) -> Bool {
        let n = count / 6
        guard n > 0 else { return false }
        var quietest = Float.greatestFiniteMagnitude
        var loudest: Float = 0
        for i in 0..<6 {
            let level = AudioConditioner.rmsLevel(samples, start: start + i * n, count: n)
            quietest = min(quietest, level)
            loudest = max(loudest, level)
        }
        return quietest >= 0.25 * loudest
    }

    /// Periodicity between 80 and 400 Hz in a 16 kHz signal.
    fileprivate static func hasPitch(_ window: ArraySlice<Float>) -> Bool {
        let energy = vDSP.sumOfSquares(window)
        guard energy > Float(window.count) * 0.00025 * 0.00025 else { return false }
        for lag in 40...200 where lag < window.count {
            if vDSP.dot(window.dropLast(lag), window.dropFirst(lag)) > 0.55 * energy { return true }
        }
        return false
    }

    /// Allow speech to overlap the start chime. During that window only frames
    /// with sustained, speech-like structure can confirm a word.
    public static func detectVoicedIntervals(
        samples: [Float],
        sampleRate: Int = 16_000,
        frameMs: Int = 30,
        paddingMs: Int = 180,
        minVoiceMs: Int = 120,
        mergeGapMs: Int = 450,
        ignoreLeadingMs: Int = 0,
        continuesSpeech: Bool = false
    ) -> [VoicedInterval] {
        guard !samples.isEmpty, sampleRate > 0, frameMs > 0 else { return [] }
        let frameSize = max(1, (sampleRate * frameMs) / 1000)
        let minFrames = max(1, minVoiceMs / frameMs)
        // Include a final partial frame so release cannot truncate a voiced tail.
        let numFrames = (samples.count + frameSize - 1) / frameSize
        guard numFrames >= minFrames else { return [] }

        var frameRMS = [Float](repeating: 0, count: numFrames)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<numFrames {
                let offset = f * frameSize
                let len = min(frameSize, samples.count - offset)
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: offset), 1, &rms, vDSP_Length(len))
                frameRMS[f] = rms
            }
        }

        let ignoreFrames = max(0, ignoreLeadingMs / frameMs)
        let sorted = frameRMS.sorted()
        let p10 = sorted[numFrames / 10]

        let padFrames = max(0, paddingMs / frameMs)
        let mergeFrames = max(0, mergeGapMs / frameMs)

        // A fast utterance can fill the whole buffer, making p10 a poor estimate of
        // room noise. Allow a lower threshold only for sustained, varied speech.
        let noiseFloor = min(p10, 0.015)
        let strongThreshold = max(noiseFloor <= 0.0025 ? 0.006 : 0.008, noiseFloor * 2.8 + 0.003)
        let strongPeak: Float = noiseFloor <= 0.0025 ? max(0.009, noiseFloor * 4.5) : 0.012
        // Only the path that verifies sustained speech structure can admit
        // very quiet frames. They still have to stand out from the room.
        let quietFloor: Float = 0.00025
        let voiceThreshold = max(quietFloor, min(0.009, p10 * 2.2))
        // A forced split can leave just a few fast words, with no room tone.
        // In a continuation only, allow less contrast on the structured path.
        // Keep the absolute level, sustained-voice and ordinary noise gates.
        let voicePeak = max(0.0008, min(0.014, p10 * 4), p10 * (continuesSpeech ? 1.5 : 2.4))
        guard let peak = sorted.last else { return [] }
        let briefWord = sampleRate == 16_000 && frameMs == 30 && minVoiceMs == 120
            && samples.count >= minFrames * frameSize && samples.count <= sampleRate
            && peak >= max(0.0008, p10 * 1.5)
        guard briefWord || peak >= min(strongPeak, voicePeak) else { return [] }

        // Count actual vowel frames across brief consonants and gaps. Broadband noise
        // and a ringing chime cannot supply the required speech frames on their own.
        var voiced: [Int] = []
        var lastPeak = -1
        var stableStart = -1
        var intervals: [(Int, Int)] = []
        for f in frameRMS.indices where frameRMS[f] >= voiceThreshold {
            let offset = f * frameSize
            let length = min(frameSize, samples.count - offset)
            guard hasVoiceStructure(samples, start: offset, count: length, sampleRate: sampleRate) else { continue }
            if minFrames == 1 {
                stableStart = f
            } else if voiced.last == f - 1,
                      isSustained(samples, start: offset - frameSize, count: frameSize + length) {
                stableStart = f - 1
            }
            voiced.append(f)
            if frameRMS[f] >= voicePeak { lastPeak = f }
            guard voiced.count >= minFrames else { continue }
            let first = voiced[voiced.count - minFrames]
            // Up to 120 ms of gaps may separate voiced frames. The gaps themselves
            // never count toward the minimum speech duration.
            if f - first < minFrames + 120 / frameMs, lastPeak >= first, stableStart >= first {
                intervals.append((first, f + 1))
            }
        }

        // Keep strong, sustained speech beyond the chime, including unvoiced
        // sounds such as the s in “yes”. Repeated clicks alone are insufficient.
        var start = 0
        for end in 0...numFrames where end == numFrames || frameRMS[end] < strongThreshold {
            let postStart = max(start, ignoreFrames)
            let count = end - postStart
            let crossesChime = start < ignoreFrames && count >= 2 && end - start >= minFrames
            if count >= minFrames || crossesChime {
                let required: Float = count >= minFrames ? strongPeak : max(0.020, strongPeak)
                let steady = (postStart..<end).contains { index in
                    let offset = index * frameSize
                    return isSustained(samples, start: offset, count: min(frameSize, samples.count - offset))
                }
                if steady, frameRMS[postStart..<end].contains(where: { $0 >= required }) {
                    intervals.append((start, end))
                }
            }
            start = end + 1
        }
        // A brief answer can have only three vowel frames, plus an unvoiced
        // consonant. Keep the full 120 ms minimum and require a pitched,
        // sustained pair. A tight recording may have no room tone for p10.
        if intervals.isEmpty, briefWord {
            let threshold = max(quietFloor, peak * 0.1, p10 * 1.25)
            for start in 0...(samples.count / frameSize - minFrames) {
                let range = start..<(start + minFrames)
                guard frameRMS[range].allSatisfy({ $0 >= threshold }) else { continue }
                let vowels = range.filter {
                    hasVoiceStructure(samples, start: $0 * frameSize, count: frameSize, sampleRate: sampleRate)
                }
                guard vowels.count >= 3 else { continue }
                let pitched = zip(vowels, vowels.dropFirst()).contains { i, j in
                    guard j == i + 1 else { return false }
                    let offset = i * frameSize
                    return isSustained(samples, start: offset, count: frameSize * 2)
                        && hasPitch(samples[offset..<(offset + frameSize * 2)])
                }
                if pitched { intervals.append((range.lowerBound, range.upperBound)) }
            }
        }
        guard !intervals.isEmpty else { return [] }

        // Once speech is confirmed, retain a nearby soft first or last syllable
        // even when it is too short to qualify as a word by itself.
        let edge = max(quietFloor, min(0.008, p10 * 2))
        var merged: [(Int, Int)] = []
        for (s, e) in intervals.sorted(by: { $0.0 < $1.0 }) {
            let left = (max(0, s - mergeFrames)..<s).first { frameRMS[$0] >= edge && frameRMS[$0 + 1] >= edge }
            let right = (e..<min(numFrames, e + mergeFrames)).last { frameRMS[$0] >= edge && frameRMS[$0 - 1] >= edge }
            let ps = max(0, (left ?? s) - padFrames)
            let pe = min(numFrames, (right ?? (e - 1)) + 1 + padFrames)
            if let last = merged.last, ps <= last.1 + mergeFrames {
                merged[merged.count - 1] = (last.0, max(last.1, pe))
            } else {
                merged.append((ps, pe))
            }
        }

        return merged.map { (s, e) in
            VoicedInterval(
                startSample: s * frameSize,
                endSample: min(samples.count, e * frameSize)
            )
        }
    }

    static func warmAlertProfiles() {
        _ = SoundProfile.systemAlerts
    }

    struct SpeechClip: Sendable {
        let samples: [Float]
        /// First through last detected speech, including pauses between words.
        let durationMs: Double
    }

    /// Measure the speech span before adding context for the decoder. A short
    /// word can start at sample zero or have the full margin on both sides.
    static func speechClip(
        _ samples16k: [Float], paddingMs: Int? = nil, ignoreLeadingMs: Int = 0, continuesSpeech: Bool = false
    ) -> SpeechClip {
        let intervals = detectVoicedIntervals(
            samples: samples16k, paddingMs: 0, ignoreLeadingMs: ignoreLeadingMs, continuesSpeech: continuesSpeech
        )
        guard let first = intervals.first, let last = intervals.last else {
            return SpeechClip(samples: [], durationMs: 0)
        }
        let margin = max(0, paddingMs ?? (samples16k.count <= 7 * 16_000 ? 420 : 180)) * 16
        let start = max(0, first.startSample - margin)
        let end = min(samples16k.count, last.endSample + margin)
        let samples = Array(samples16k[start..<end])
        let speech = (first.startSample - start)..<(last.endSample - start)
        guard !SoundProfile.isNonSpeech(samples, speech: speech) else { return SpeechClip(samples: [], durationMs: 0) }
        return SpeechClip(samples: samples, durationMs: Double(last.endSample - first.startSample) / 16)
    }

    static func trimDictation(_ samples16k: [Float], ignoreLeadingMs: Int) -> [Float] {
        speechClip(samples16k, ignoreLeadingMs: ignoreLeadingMs).samples
    }

    /// Trims leading and trailing digital/room silence while preserving the requested margin around speech.
    /// Returns empty array if the entire buffer contains no voiced speech.
    public static func trimSilence(
        _ samples: [Float],
        sampleRate: Int = 16_000,
        paddingMs: Int = 180,
        ignoreLeadingMs: Int = 0
    ) -> [Float] {
        let intervals = detectVoicedIntervals(
            samples: samples,
            sampleRate: sampleRate,
            paddingMs: paddingMs,
            ignoreLeadingMs: ignoreLeadingMs
        )
        guard let first = intervals.first, let last = intervals.last else { return [] }
        return Array(samples[first.startSample..<last.endSample])
    }

    /// Finds a clean pause split point (sample index) for long hands-free streaming segments.
    /// Triggers once buffer exceeds `minSplitSeconds` and a ≥`pauseMs` quiet valley appears,
    /// or hard-splits at `maxSegmentSeconds` at the lowest-energy window in the last 3 s.
    public static func findHandsFreeSplitPoint(
        samples: [Float],
        sampleRate: Int = 16_000,
        minSplitSeconds: Double = 20.0,
        maxSegmentSeconds: Double = 32.0,
        pauseMs: Int = 550
    ) -> Int? {
        let minSamples = Int(minSplitSeconds * Double(sampleRate))
        let maxSamples = Int(maxSegmentSeconds * Double(sampleRate))
        guard samples.count >= minSamples else { return nil }

        let frameMs = 30
        let frameSize = (sampleRate * frameMs) / 1000
        let pauseFrames = max(1, pauseMs / frameMs)
        let numFrames = samples.count / frameSize
        guard numFrames > pauseFrames else { return nil }

        var rms = [Float](repeating: 0, count: numFrames)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<numFrames {
                var r: Float = 0
                vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &r, vDSP_Length(frameSize))
                rms[f] = r
            }
        }

        let sorted = rms.sorted()
        let p15 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.15))]
        let quietThresh = max(0.0025, min(0.02, p15 * 2.2))

        // Search backward from end for a pause run ending past minSplitSeconds
        let minFrame = minSamples / frameSize
        var run = 0
        for f in (minFrame..<numFrames).reversed() {
            if rms[f] <= quietThresh {
                run += 1
                if run >= pauseFrames {
                    let splitFrame = f + run / 2
                    return min(samples.count, splitFrame * frameSize)
                }
            } else {
                run = 0
            }
        }

        if samples.count >= maxSamples {
            let searchStart = max(minFrame, (maxSamples - 3 * sampleRate) / frameSize)
            let searchEnd = min(numFrames, maxSamples / frameSize)
            var bestF = searchEnd
            var bestE: Float = .greatestFiniteMagnitude
            for f in searchStart..<searchEnd {
                if rms[f] < bestE {
                    bestE = rms[f]
                    bestF = f
                }
            }
            return min(samples.count, bestF * frameSize)
        }
        return nil
    }

    /// Rejects ONLY explicit bracketed/parenthesized non-speech markers (never literal phrases like "thank you" or "please subscribe").
    public static func isNonSpeechMarkerOnly(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        let markers: Set<String> = [
            "[blank_audio]", "[silence]", "(silence)", "[music]", "(music)",
            "[applause]", "(applause)", "[inaudible]", "(inaudible)", "[no audio]",
            "(sighs)", "(laughs)", "[laughter]", "[noise]", "(noise)"
        ]
        return markers.contains(lower)
    }
}

/// Compare short noises with this Mac's built-in alerts. An alert under
/// speech must not veto a word, even when the alert is much louder.
private struct SoundProfile: Sendable {
    private let frames: [[Float]]
    private let envelope: [Float]
    private let spectrum: [Float]

    /// 32 ms Hann windows, spaced 8 ms apart at 16 kHz. Normalize by the
    /// energy of the entire event, preserving the timing of quiet sounds.
    private init?(_ samples: [Float]) {
        let n = 512
        guard let dft = try? vDSP.DiscreteFourierTransform(
            count: n, direction: .forward, transformType: .complexComplex, ofType: Float.self
        ) else { return nil }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        let silence = [Float](repeating: 0, count: n / 2)
        let padded = silence + samples + silence
        let zeros = [Float](repeating: 0, count: n)
        var input = zeros, real = zeros, imaginary = zeros
        var powers: [[Float]] = []
        var levels: [Float] = []
        var summedPower = silence
        for start in stride(from: 0, through: samples.count, by: n / 4) {
            vDSP.multiply(window, padded[start..<(start + n)], result: &input)
            dft.transform(inputReal: input, inputImaginary: zeros, outputReal: &real, outputImaginary: &imaginary)
            let frame = (0..<(n / 2)).map { real[$0] * real[$0] + imaginary[$0] * imaginary[$0] }
            vDSP.add(summedPower, frame, result: &summedPower)
            powers.append(frame)
            levels.append(vDSP.sum(frame))
        }
        let total = vDSP.sum(levels)
        guard total > 0 else { return nil }
        frames = powers.map { vDSP.divide($0, total) }
        envelope = levels.map { sqrt($0 / total) }
        spectrum = summedPower.map { sqrt($0 / total) }
    }

    private func matches(_ reference: SoundProfile) -> Bool {
        guard vDSP.dot(spectrum, reference.spectrum) > 0.94 else { return false }
        let padding = [Float](repeating: 0, count: reference.frames.count - 1)
        let correlation = vDSP.correlate(padding + envelope + padding, withKernel: reference.envelope)
        let (peak, similarity) = vDSP.indexOfMaximum(correlation)
        guard similarity > 0.94 else { return false }
        let offset = Int(peak) - padding.count

        // Only discard a close match when the alert accounts for the sound.
        // Allow slight timing differences and changes to the speaker's tone.
        // Estimate the background in each bin. Give a quiet word priority
        // if even one window's worth of hops (4 × 8 ms) has extra power
        // above about -55 dB relative to the whole clip.
        let floor = spectrum.indices.map { bin in
            20 * frames.map { $0[bin] }.sorted()[frames.count / 4]
        }
        var extraFrames = 0
        for (t, frame) in frames.enumerated() {
            let index = t - offset
            var extra: Float = 0
            for bin in frame.indices where frame[bin] > floor[bin] {
                var expected: Float = 0
                if reference.frames.indices.contains(index) {
                    for j in max(0, index - 2)...min(reference.frames.count - 1, index + 2) {
                        expected = max(expected, reference.frames[j][bin])
                    }
                }
                extra += max(0, frame[bin] - 4 * expected - floor[bin])
            }
            if extra > 0.000003 {
                extraFrames += 1
                if extraFrames >= 4 { return false }
            }
        }
        return true
    }

    /// A short burst of air can pass the energy gate and decode as a word.
    /// Preserve brief peaks over quieter speech, longer utterances and hiss
    /// from whispered consonants. Check pitch only for a flat 120–250 ms burst.
    private func isNoiseBurst(_ samples: [Float], speech: Range<Int>) -> Bool {
        let threshold = 0.3 * vDSP.maximum(envelope)
        guard let first = envelope.firstIndex(where: { $0 > threshold }),
              let last = envelope.lastIndex(where: { $0 > threshold }),
              (120...250).contains((last - first + 1) * 8) else { return false }
        let levels = envelope[first...last].sorted()
        guard levels[0] > threshold, levels[levels.count * 15 / 100] > 0.60 * levels[levels.count * 85 / 100] else {
            return false
        }
        let above5kHz = frames[first...last].reduce(Float.zero) { $0 + vDSP.sum($1.dropFirst(160)) }
        guard above5kHz < 0.01 * vDSP.sumOfSquares(levels) else { return false }
        // Check for a pitched word outside the loud burst too. Extra 64 ms
        // windows must be clear of the burst so its edges cannot count as voice.
        let start = min(first, speech.lowerBound / 128)
        let end = max(last, speech.upperBound / 128)
        for t in start...end {
            if !(first...last).contains(t), (first - 4...last + 4).contains(t) { continue }
            let window = samples[max(0, t * 128 - 512)..<min(samples.count, t * 128 + 512)]
            if VoiceActivityDetector.hasPitch(window) { return false }
        }
        return true
    }

    static let systemAlerts: [SoundProfile] = {
        let directory = URL(fileURLWithPath: "/System/Library/Sounds")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "aiff",
                  let file = try? AVAudioFile(forReading: url), file.length > 0,
                  Double(file.length) <= 3 * file.processingFormat.sampleRate,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
                  (try? file.read(into: buffer)) != nil, let channels = buffer.floatChannelData else { return nil }
            var mono = Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
            if file.processingFormat.channelCount == 2 {
                for i in mono.indices { mono[i] = (mono[i] + channels[1][i]) * 0.5 }
            }
            let resampled = AudioConditioner.resample(mono, from: file.processingFormat.sampleRate, to: 16_000)
            return SoundProfile(AudioConditioner.highPassFilter80Hz(resampled))
        }
    }()

    static func isNonSpeech(_ samples: [Float], speech: Range<Int>) -> Bool {
        guard samples.count <= 3 * 16_000, let signal = SoundProfile(samples) else { return false }
        return signal.isNoiseBurst(samples, speech: speech) || systemAlerts.contains { signal.matches($0) }
    }
}
