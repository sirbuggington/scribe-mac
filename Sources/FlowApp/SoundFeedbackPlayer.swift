import AppKit
import Foundation

/// Lightweight, zero-idle-overhead tactile chime player for dictation start and stop.
/// Synthesizes tiny in-memory PCM WAV buffers once (~16 KB total) and plays via transient `NSSound`
/// instances that are released immediately upon completion so CoreAudio stays idle at 0 W.
@MainActor
final class SoundFeedbackPlayer: NSObject, NSSoundDelegate {
    private let startWAV: Data
    private let stopWAV: Data
    private var activeSounds: [NSSound] = []

    override init() {
        // Rising Chime pitched one octave down (warm C4 -> F4 start, D#4 -> A#3 stop)
        self.startWAV = Self.makeTwoNoteChimeWAV(
            frequencies: [261.63, 349.23],
            noteOffsetSec: 0.042,
            noteDurationSec: 0.092,
            h2: 0.20,
            h3: 0.04,
            gain: 0.24
        )
        self.stopWAV = Self.makeTwoNoteChimeWAV(
            frequencies: [311.13, 233.08],
            noteOffsetSec: 0.040,
            noteDurationSec: 0.088,
            h2: 0.20,
            h3: 0.04,
            gain: 0.22
        )
        super.init()
    }

    func playStart() {
        play(data: startWAV)
    }

    func playStop() {
        play(data: stopWAV)
    }

    private func play(data: Data) {
        guard let sound = NSSound(data: data) else { return }
        sound.delegate = self
        activeSounds.append(sound)
        if !sound.play() {
            activeSounds.removeAll { $0 === sound }
        }
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        let finishedID = ObjectIdentifier(sound)
        Task { @MainActor [weak self] in
            self?.activeSounds.removeAll { ObjectIdentifier($0) == finishedID }
        }
    }

    // MARK: - In-Memory Soft Harmonic Chime Synthesis (44.1 kHz, 16-bit mono WAV)

    private static func makeTwoNoteChimeWAV(
        frequencies: [Double],
        noteOffsetSec: Double,
        noteDurationSec: Double,
        h2: Double = 0.20,
        h3: Double = 0.04,
        gain: Double
    ) -> Data {
        let sampleRate = 44_100
        let totalSec = Double(max(0, frequencies.count - 1)) * noteOffsetSec + noteDurationSec + 0.015
        let totalSamples = Int(totalSec * Double(sampleRate))
        var samples = [Double](repeating: 0.0, count: totalSamples)

        let attackSec = 0.008
        for (idx, freq) in frequencies.enumerated() {
            let startIdx = Int(Double(idx) * noteOffsetSec * Double(sampleRate))
            let noteLen = Int(noteDurationSec * Double(sampleRate))
            let endIdx = min(totalSamples, startIdx + noteLen)
            for i in startIdx..<endIdx {
                let t = Double(i - startIdx) / Double(sampleRate)
                let env: Double
                if t < attackSec {
                    env = 0.5 - 0.5 * cos(Double.pi * t / attackSec)
                } else {
                    let decayT = (t - attackSec) / max(0.001, noteDurationSec - attackSec)
                    env = exp(-4.8 * decayT) * (1.0 - pow(min(1.0, decayT), 6.0))
                }
                let fundamental = sin(2.0 * Double.pi * freq * t)
                let overtone2 = h2 * sin(2.0 * Double.pi * (freq * 2.0) * t) * exp(-6.6 * t / noteDurationSec)
                let overtone3 = h3 * sin(2.0 * Double.pi * (freq * 3.0) * t) * exp(-9.2 * t / noteDurationSec)
                samples[i] += (fundamental + overtone2 + overtone3) * env * gain
            }
        }

        let dataBytes = UInt32(totalSamples * 2)
        var out = Data(capacity: 44 + Int(dataBytes))
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out.append(contentsOf: $0) } }

        out.append(contentsOf: "RIFF".utf8)
        u32(36 + dataBytes)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        u32(16)
        u16(1) // PCM
        u16(1) // Mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))
        u16(2)
        u16(16)
        out.append(contentsOf: "data".utf8)
        u32(dataBytes)

        for s in samples {
            let clamped = max(-0.98, min(0.98, s))
            var pcm = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &pcm) { out.append(contentsOf: $0) }
        }
        return out
    }
}
