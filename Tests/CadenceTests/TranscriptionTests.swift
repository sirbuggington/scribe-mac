import XCTest
import Synchronization
import AVFoundation
@testable import FlowCore
@testable import FlowMac

final class TranscriptionTests: XCTestCase {
    private let frame = 480 // 30 ms at 16 kHz

    func testShortRepliesKeepTheirMainVerbAfterTagging() {
        for (spoken, lost) in [
            ("I mean it", "It"), ("I mean every word", "Every word"),
            ("Do you know", "Do"), ("You know the answer", "The answer")
        ] {
            XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(candidate: lost, source: spoken),
                           .rejected("tagger-short-phrase-lost"))
        }
        for (spoken, cleaned) in [
            ("Um okay sure", "Okay sure."), ("You know, try it", "Try it."),
            ("Call at five thirty", "Call at 5:30."), ("Dial one one eight", "Dial 118."),
            ("Five dollars", "$5"), ("Twenty five percent", "25%"), ("Pay ten euros", "Pay €10")
        ] {
            XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(candidate: cleaned, source: spoken),
                           .accepted(cleaned))
        }
    }

    func testMeaningfulRepeatsSurviveCleanupWhileCommonFalseStartsAreTrimmed() {
        for text in [
            "My code is one one eight", "Turn left left then right",
            "Turn on on-device cleanup", "Will will call", "What it was was unexpected",
            "Visit Bora Bora", "The sequence is tap tap hold", "I am not not going", "Write exactly yes yes",
            "Go go go!", "I am here I am listening"
        ] {
            XCTAssertEqual(CleanupPipeline.applyResidualFillerAndStutterTrim(text), text)
        }
        XCTAssertEqual(
            CleanupPipeline.applyResidualFillerAndStutterTrim("I I think we we need the the blue one"),
            "I think we need the blue one"
        )
        XCTAssertEqual(CleanupPipeline.applyResidualFillerAndStutterTrim("Tell tell her to go"), "Tell her to go")
        XCTAssertEqual(CleanupPipeline.applyResidualFillerAndStutterTrim("I am I am here"), "I am here")
        XCTAssertEqual(CleanupPipeline.applyResidualFillerAndStutterTrim("Go go to settings"), "Go to settings")
        XCTAssertEqual(CleanupPipeline.verifyStageBOutput(
            candidateRaw: #"{"cleaned":"Turn left then right."}"#, preCorrectionText: "Turn left left then right",
            dictionary: [], contextIdentifiers: []
        ), .rejected("disallowed-content-deletion:left"))
        XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(
            candidate: "Turn left then right.", source: "Turn left left then right"
        ), .rejected("tagger-repeat-lost"))
        let restarted = "I was like waiting for delivery, delivery on Friday."
        let cleaned = "I was waiting for delivery on Friday."
        XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(candidate: cleaned, source: restarted), .accepted(cleaned))
    }

    private func vowel(frames: Int, amplitude: Float, frequency: Double = 150) -> [Float] {
        (0..<(frame * frames)).map { i in
            let phase = 2 * Double.pi * frequency * Double(i) / 16_000
            let value = sin(phase) + 0.7 * sin(3 * phase) + 0.35 * sin(6 * phase)
            return amplitude * Float(value)
        }
    }

    func testQuickWordEntirelyInsideStartChimeWindow() {
        let mask = DictationOrchestrator.effectiveStartChimeLeadMaskMs(playSubtleSounds: true, micStartupMs: 45)
        for frequency in [150.0, 230, 250, 260] {
            let word = vowel(frames: 5, amplitude: 0.03, frequency: frequency)
            let input = AudioConditioner.highPassFilter80Hz(word + [Float](repeating: 0, count: 2 * frame))
            XCTAssertEqual(VoiceActivityDetector.trimDictation(input, ignoreLeadingMs: mask), input)
        }
    }

    func testQuickAnswerWithAnUnvoicedConsonant() {
        // The consonant and vowel last 120 ms together. Only the vowel
        // supplies the 90 ms of pitched audio inside the startup window.
        let consonant = (0..<frame).map { Float(0.012 * sin(2 * Double.pi * 5_300 * Double($0) / 16_000)) }
        let pause = [Float](repeating: 0, count: 4 * frame)
        let word = consonant + vowel(frames: 3, amplitude: 0.025) + pause
        XCTAssertEqual(VoiceActivityDetector.trimDictation(word, ignoreLeadingMs: 215), word)
        let tooBrief = consonant + vowel(frames: 2, amplitude: 0.025) + pause
        XCTAssertTrue(VoiceActivityDetector.trimDictation(tooBrief, ignoreLeadingMs: 215).isEmpty)
    }

    func testQuietAnswerWithoutSilenceAtEitherEdge() {
        let soft = vowel(frames: 2, amplitude: 0.0018)
        let word = soft + vowel(frames: 4, amplitude: 0.0035) + soft
        XCTAssertEqual(VoiceActivityDetector.trimDictation(word, ignoreLeadingMs: 180), word)
        let steady = vowel(frames: 8, amplitude: 0.0035)
        XCTAssertTrue(VoiceActivityDetector.trimDictation(steady, ignoreLeadingMs: 180).isEmpty)
    }

    func testLouderNoiseBurstDoesNotVetoASeparateQuietWord() {
        var signal = [Float](repeating: 0, count: 16_384)
        for i in 0..<(6 * frame) {
            let t = Double(i) / 16_000
            signal[15 * frame + i] = Float(0.09 * sin(2 * Double.pi * (500 * t + 9_000 * t * t)))
        }
        func trimmed(_ samples: [Float]) -> [Float] {
            VoiceActivityDetector.trimDictation(AudioConditioner.highPassFilter80Hz(samples), ignoreLeadingMs: 180)
        }
        XCTAssertTrue(trimmed(signal).isEmpty)
        signal.replaceSubrange((6 * frame)..<(11 * frame), with: vowel(frames: 5, amplitude: 0.006))
        XCTAssertFalse(trimmed(signal).isEmpty)
    }

    func testSoftSyllablesSeparatedByBriefGapCountTogether() {
        let syllable = vowel(frames: 2, amplitude: 0.008)
        let gap = [Float](repeating: 0, count: 3 * frame)
        let word = syllable + gap + syllable + gap + gap
        XCTAssertEqual(VoiceActivityDetector.trimSilence(word), word)
        XCTAssertTrue(VoiceActivityDetector.trimSilence(syllable + gap + gap).isEmpty)
    }

    func testQuietFirstAndLastWordsSurviveLouderMiddle() {
        let edge = vowel(frames: 2, amplitude: 0.004)
        let pause = [Float](repeating: 0, count: 10 * frame)
        let clip = edge + pause + vowel(frames: 9, amplitude: 0.08) + pause + edge
        XCTAssertEqual(VoiceActivityDetector.trimSilence(clip, ignoreLeadingMs: 180), clip)
    }

    func testShortDictationKeepsSoftEdgesEvenWithoutRoomSilence() {
        let softWord = vowel(frames: 12, amplitude: 0.0015)
        let clip = softWord + vowel(frames: 20, amplitude: 0.06) + softWord
        XCTAssertEqual(VoiceActivityDetector.trimDictation(clip, ignoreLeadingMs: 180), clip)
    }

    func testDecoderMarginsDoNotChangeSpeakingTime() {
        let quiet = [Float](repeating: 0, count: 20 * frame)
        let speech = vowel(frames: 23, amplitude: 0.09) + [Float](repeating: 0, count: 4 * frame)
            + vowel(frames: 23, amplitude: 0.09)
        for padding in [0, 120, 180, 420] {
            let clip = VoiceActivityDetector.speechClip(quiet + speech + quiet, paddingMs: padding)
            XCTAssertEqual(clip.durationMs, 1_500)
            XCTAssertEqual(clip.samples.count, speech.count + padding * 32)
        }
        XCTAssertEqual(VoiceActivityDetector.speechClip(speech).durationMs, 1_500)
        XCTAssertEqual(VoiceActivityDetector.speechClip(quiet).durationMs, 0)
    }

    func testVeryQuietWordIsDetectedAndBoostedWithoutAmplifyingSilence() {
        let pause = [Float](repeating: 0, count: 8 * frame)
        let word = vowel(frames: 6, amplitude: 0.0015)
        let clip = word + pause
        let trimmed = VoiceActivityDetector.trimDictation(clip, ignoreLeadingMs: 180)
        XCTAssertEqual(trimmed, clip)
        XCTAssertEqual(AudioConditioner.computeSpeechGain(trimmed), 8)
        XCTAssertEqual(AudioConditioner.computeSpeechGain(pause), 1)
        XCTAssertTrue(VoiceActivityDetector.trimDictation(pause, ignoreLeadingMs: 0).isEmpty)
    }

    func testLowLevelSpeechNeedsContrastAndSustainedSound() {
        let quiet = vowel(frames: 5, amplitude: 0.0035)
        let pause = [Float](repeating: 0, count: 4 * frame)
        XCTAssertEqual(VoiceActivityDetector.trimSilence(quiet + pause, ignoreLeadingMs: 260), quiet + pause)

        var clicks = [Float](repeating: 0, count: 16 * frame)
        for i in 2...7 { clicks[i * frame + 100] = 0.65 }
        XCTAssertTrue(VoiceActivityDetector.trimSilence(clicks).isEmpty)
    }

    func testSystemAlertAloneAndUnderAQuietWord() throws {
        let url = URL(fileURLWithPath: "/System/Library/Sounds/Basso.aiff")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path))
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let right = file.processingFormat.channelCount > 1 ? 1 : 0
        let mono = (0..<Int(buffer.frameLength)).map { (channels[0][$0] + channels[right][$0]) * 0.5 }
        let tone = AudioConditioner.resample(mono, from: file.processingFormat.sampleRate, to: 16_000)
        let gain = 0.015 / AudioConditioner.rmsLevel(tone)
        var input = [Float](repeating: 0, count: 320) + tone.map { $0 * gain } + [Float](repeating: 0, count: 7_200)
        let alert = AudioConditioner.highPassFilter80Hz(input)
        XCTAssertFalse(VoiceActivityDetector.trimSilence(alert, ignoreLeadingMs: 180).isEmpty)
        XCTAssertTrue(VoiceActivityDetector.trimDictation(alert, ignoreLeadingMs: 180).isEmpty)

        for (i, x) in vowel(frames: 6, amplitude: 0.003).enumerated() { input[800 + i] += x }
        let mixed = AudioConditioner.highPassFilter80Hz(input)
        XCTAssertFalse(VoiceActivityDetector.trimDictation(mixed, ignoreLeadingMs: 180).isEmpty)
    }

    func testChimeWithClickAndSteadyBackgroundStillRejected() {
        var sound = [Float](repeating: 0, count: 20 * frame)
        for (offset, hz) in [(0, 261.63), (672, 349.23)] {
            for i in 0..<1472 {
                let t = Double(i) / 16_000
                let phase = 2 * Double.pi * hz * t
                let tone = sin(phase) + 0.2 * sin(2 * phase) + 0.04 * sin(3 * phase)
                sound[i + offset] += Float(0.12 * exp(-45 * t) * tone)
            }
        }
        sound[3 * frame] += 0.5
        XCTAssertTrue(VoiceActivityDetector.trimSilence(sound, ignoreLeadingMs: 180).isEmpty)
        XCTAssertTrue(VoiceActivityDetector.trimSilence(vowel(frames: 20, amplitude: 0.007)).isEmpty)
    }

    func testOnlyHealthyUnchangedInputCanKeepRecordingAfterNotification() {
        typealias Input = MicrophoneCaptureEngine.CaptureInput
        let mic = Input(deviceID: 7, rate: 48_000, channels: 1)
        XCTAssertTrue(mic.canContinue(running: true, alive: true, current: mic))
        XCTAssertFalse(mic.canContinue(running: false, alive: true, current: mic))
        XCTAssertFalse(mic.canContinue(running: true, alive: false, current: mic))
        for changed in [Input(deviceID: 8, rate: 48_000, channels: 1),
                        Input(deviceID: 7, rate: 24_000, channels: 1),
                        Input(deviceID: 7, rate: 48_000, channels: 2)] {
            XCTAssertFalse(mic.canContinue(running: true, alive: true, current: changed))
        }
    }

    func testStopDrainsQueuedAudioAndFlushesTheLastPartialBufferOnce() {
        let output = Mutex<[Float]>([])
        let stream = MicrophoneStream(rate: 48_000, onSamples: { samples in
            output.withLock { $0.append(contentsOf: samples) }
        }, onLevel: { _ in })
        let input = (0..<12_345).map { Float(0.12 * sin(Double($0) * 0.04)) }
        for i in stride(from: 0, to: input.count, by: 960) {
            let block = Array(input[i..<min(i + 960, input.count)])
            stream.queue.async { stream.process(block) }
        }
        let tail = stream.finish(discard: false)
        let result = output.withLock { $0 } + tail
        let reference = AudioConditioner.highPassFilter80Hz(AudioConditioner.resample(input, from: 48_000, to: 16_000))
        XCTAssertEqual(result.count, reference.count)
        XCTAssertLessThan(zip(result, reference).map { abs($0 - $1) }.max() ?? 1, 0.0001)

        stream.queue.async { stream.process(input) }
        XCTAssertTrue(stream.finish(discard: false).isEmpty)
        XCTAssertEqual(output.withLock { $0.count } + tail.count, result.count)
    }
}
