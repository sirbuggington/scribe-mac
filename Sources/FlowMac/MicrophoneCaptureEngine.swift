import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import IOKit
import FlowCore

/// Microphone ownership and route changes run on audioQueue. A recording owns its
/// own sample queue so hardware callbacks can drain before the resampler is flushed.
public final class MicrophoneCaptureEngine: AudioInputSource, @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.parker.cadence.mic-engine", qos: .userInteractive)
    private let audioRouter: AirPodsAudioRouter?
    private let lock = NSLock()
    private var lastMicName = "System Default"
    private var captureGeneration: UInt64 = 0

    // Only accessed on audioQueue.
    private var stream: MicrophoneStream?
    private var builtInQueue: AudioQueueRef?
    private var engine: AVAudioEngine?
    private var configChangeObserver: NSObjectProtocol?
    private var recoveryAttemptedForGen: UInt64 = 0

    public init(audioRouter: AirPodsAudioRouter? = nil, keepPrimed: Bool = false) {
        self.audioRouter = audioRouter
    }

    deinit {
        // AudioQueueRef does not participate in ARC.
        if let builtInQueue { AudioQueueDispose(builtInQueue, true) }
        if let configChangeObserver { NotificationCenter.default.removeObserver(configChangeObserver) }
    }

    public var lastResolvedMicrophoneName: String {
        lock.withLock { lastMicName }
    }

    public func setKeepPrimed(_ enabled: Bool) {
        // Never open or retain an input stream while idle, regardless of the setting.
    }

    public func startCapture(
        onSamples: @escaping @Sendable ([Float]) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) async throws -> Double {
        let started = ContinuousClock.now
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // Publish a new generation and enqueue it together. A simultaneous abort
            // can invalidate a slow route lookup without overtaking the start.
            lock.withLock {
                captureGeneration &+= 1
                let generation = captureGeneration
                audioQueue.async { [self] in
                    do {
                        try startOnQueue(generation: generation, onSamples: onSamples, onLevel: onLevel)
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        }
        let d = started.duration(to: .now).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }

    public func stopCapture() async -> [Float] {
        await finishCapture(discard: false)
    }

    public func abortCapture() async {
        _ = await finishCapture(discard: true)
    }

    private func finishCapture(discard: Bool) async -> [Float] {
        await withCheckedContinuation { cont in
            lock.withLock {
                captureGeneration &+= 1
                audioQueue.async { [self] in
                    cont.resume(returning: closeInputOnQueue(discard: discard))
                }
            }
        }
    }

    private func closeInputOnQueue(discard: Bool) -> [Float] {
        guard let stream else { return [] }
        self.stream = nil
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
        if let engine {
            Self.stopAndRemoveTap(engine)
            self.engine = nil
        }
        if let builtInQueue {
            // An immediate stop delivers partially filled buffers synchronously.
            // Never call it from the queue that services the input callbacks.
            AudioQueueStop(builtInQueue, true)
            AudioQueueDispose(builtInQueue, true)
            self.builtInQueue = nil
        }
        let tail = stream.finish(discard: discard)
        audioRouter?.endCaptureSession()
        DiagnosticLogger.shared.info("audio", "mic.capture.closed")
        return tail
    }

    private func startOnQueue(
        generation myGen: UInt64,
        onSamples: @escaping @Sendable ([Float]) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        // Bail out immediately if abortCapture / stopCapture / newer start already invalidated this generation
        guard lock.withLock({ captureGeneration == myGen }) else { return }

        _ = closeInputOnQueue(discard: true)
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            throw NSError(domain: "Cadence.Mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied."])
        }

        // Resolve optimal input device (verified 48 kHz AirPods High Stereo vs. MacBook Pro / wired Mic)
        let resolvedTarget = audioRouter?.prepareForCapture()
        let desiredDeviceID = resolvedTarget?.deviceID
        let desiredName = resolvedTarget?.name ?? "System Default"
        let transport = desiredDeviceID.flatMap(CadenceCoreAudio.transportType)

        // Bail out cleanly if invalidated while preparing capture routing
        guard lock.withLock({ captureGeneration == myGen }) else {
            audioRouter?.endCaptureSession()
            return
        }

        // CoreAudio still advertises a healthy built-in input with the lid shut,
        // even though the MacBook has physically disconnected its microphone.
        if transport == kAudioDeviceTransportTypeBuiltIn, Self.lidClosed {
            audioRouter?.endCaptureSession()
            throw AudioInputError.lidClosed
        }

        // AVAudioEngine taps normally batch 100 ms. Use smaller, explicitly
        // device-pinned buffers on the built-in mic only. Bluetooth and external
        // devices retain the verified routing and format checks below.
        if status == .authorized, let id = desiredDeviceID,
           transport == kAudioDeviceTransportTypeBuiltIn,
           recoveryAttemptedForGen != myGen,
           let uid = CadenceCoreAudio.deviceUID(id) {
            let rate = CadenceCoreAudio.nominalSampleRate(id)
            if rate > 0, rate <= 192_000 {
                let input = MicrophoneStream(rate: rate, onSamples: onSamples, onLevel: onLevel)
                if let queue = Self.openBuiltInQueue(uid: uid, rate: rate, stream: input) {
                    builtInQueue = queue
                    stream = input
                    lock.withLock { lastMicName = desiredName }
                    DiagnosticLogger.shared.info("audio", "mic.capture.open", fields: [
                        "name": desiredName, "deviceID": "\(id)", "pinned": "true",
                        "rate": "\(Int(rate))", "input": "queue"
                    ])
                    // Fall back if CoreAudio accepted the start but delivered no buffers.
                    checkForStall(generation: myGen, count: 0)
                    return
                }
            }
        }

        guard lock.withLock({ captureGeneration == myGen }) else {
            audioRouter?.endCaptureSession()
            return
        }
        let eng = AVAudioEngine()
        var pinned = false
        var actualDeviceID: AudioDeviceID = 0
        var actualDeviceName = desiredName

        if let targetID = desiredDeviceID {
            pinned = Self.pinInputDevice(targetID, on: eng)
            if !pinned {
                DiagnosticLogger.shared.warn("audio", "mic.pin.failed", fields: [
                    "deviceID": "\(targetID)",
                    "name": desiredName
                ])
                // Verify what device AUHAL actually bound to; if we were protecting AirPods 48 kHz with a
                // non-Bluetooth fallback and macOS defaulted to Bluetooth, try one explicit safe fallback pin!
                let currentBound = Self.currentInputDevice(on: eng) ?? 0
                if !CadenceCoreAudio.isBluetoothTransport(transport) && CadenceCoreAudio.isBluetoothTransport(CadenceCoreAudio.transportType(currentBound)) {
                    let safeFallback = CadenceCoreAudio.findBuiltInInputDevice()
                        ?? CadenceCoreAudio.findWiredExternalInputDevice()
                    if let safeFallback, safeFallback.id != targetID, Self.pinInputDevice(safeFallback.id, on: eng) {
                        pinned = true
                        actualDeviceID = safeFallback.id
                        actualDeviceName = safeFallback.name
                    } else {
                        Self.stopAndRemoveTap(eng)
                        audioRouter?.endCaptureSession()
                        throw NSError(
                            domain: "com.parker.cadence.mic",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Could not pin safe non-Bluetooth microphone"]
                        )
                    }
                }
            }
        }

        if actualDeviceID == 0 {
            actualDeviceID = Self.currentInputDevice(on: eng) ?? desiredDeviceID ?? 0
        }
        if actualDeviceID != 0, let realName = CadenceCoreAudio.deviceName(actualDeviceID), !realName.isEmpty {
            actualDeviceName = realName
        }
        lock.withLock { lastMicName = actualDeviceName }

        let inputNode = eng.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            Self.stopAndRemoveTap(eng)
            audioRouter?.endCaptureSession()
            throw NSError(
                domain: "com.parker.cadence.mic",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input device available"]
            )
        }
        let hwRate = hwFormat.sampleRate
        let openedInput = CaptureInput(deviceID: actualDeviceID, rate: hwRate, channels: hwFormat.channelCount)
        guard lock.withLock({ captureGeneration == myGen }) else {
            Self.stopAndRemoveTap(eng)
            audioRouter?.endCaptureSession()
            return
        }

        let input = MicrophoneStream(rate: hwRate, onSamples: onSamples, onLevel: onLevel)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { buffer, _ in
            input.receive(buffer)
        }
        eng.prepare()
        do {
            try eng.start()
        } catch {
            Self.stopAndRemoveTap(eng)
            audioRouter?.endCaptureSession()
            throw error
        }
        engine = eng
        stream = input
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange(forGeneration: myGen, openedInput: openedInput)
        }
        DiagnosticLogger.shared.info("audio", "mic.capture.open", fields: [
            "name": actualDeviceName, "deviceID": "\(actualDeviceID)",
            "pinned": "\(pinned)", "rate": "\(Int(hwRate))"
        ])
    }

    struct CaptureInput: Equatable, Sendable {
        let deviceID: AudioDeviceID
        let rate: Double
        let channels: AVAudioChannelCount

        func canContinue(running: Bool, alive: Bool, current: CaptureInput) -> Bool {
            running && alive && deviceID != 0 && self == current
        }
    }

    private func handleEngineConfigurationChange(forGeneration generation: UInt64, openedInput: CaptureInput) {
        audioQueue.async { [weak self] in
            guard let self, self.lock.withLock({ self.captureGeneration == generation }),
                  self.recoveryAttemptedForGen != generation, let engine = self.engine, let stream = self.stream else { return }
            // Pinning a device can post a notification about the old route during
            // the first word. Keep a healthy tap running through that notification.
            let format = engine.inputNode.inputFormat(forBus: 0)
            let current = CaptureInput(deviceID: Self.currentInputDevice(on: engine) ?? 0,
                                       rate: format.sampleRate, channels: format.channelCount)
            if openedInput.canContinue(running: engine.isRunning, alive: CadenceCoreAudio.isAlive(openedInput.deviceID), current: current) {
                self.checkForStall(generation: generation, count: stream.received)
            } else {
                self.recoverOnQueue(generation: generation)
            }
        }
    }

    private func checkForStall(generation: UInt64, count: Int) {
        // Allow two 100 ms tap buffers without blocking capture or consuming a retry.
        audioQueue.asyncAfter(deadline: .now() + .milliseconds(230)) { [weak self] in
            guard let self, self.stream?.received == count else { return }
            self.recoverOnQueue(generation: generation)
        }
    }

    private func recoverOnQueue(generation: UInt64) {
        guard lock.withLock({ captureGeneration == generation }),
              recoveryAttemptedForGen != generation, let stream else { return }
        recoveryAttemptedForGen = generation
        DiagnosticLogger.shared.warn("audio", "mic.config_change.recovering")
        let tail = closeInputOnQueue(discard: false)
        if !tail.isEmpty { stream.onSamples(tail) }
        do {
            try startOnQueue(generation: generation, onSamples: stream.onSamples, onLevel: stream.onLevel)
        } catch {
            DiagnosticLogger.shared.error("audio", "mic.config_change.failed", fields: ["error": error.localizedDescription])
        }
    }

    private static var lidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool == true
    }

    private static func openBuiltInQueue(uid: String, rate: Double, stream: MicrophoneStream) -> AudioQueueRef? {
        var format = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
            mBitsPerChannel: 32, mReserved: 0
        )
        var queue: AudioQueueRef?
        let status = AudioQueueNewInputWithDispatchQueue(&queue, &format, 0, stream.queue) { q, buffer, _, _, _ in
            let count = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.size
            guard count > 0 else {
                AudioQueueEnqueueBuffer(q, buffer, 0, nil)
                return
            }
            let data = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
            let mono = Array(UnsafeBufferPointer(start: data, count: count))
            AudioQueueEnqueueBuffer(q, buffer, 0, nil)
            stream.process(mono)
        }
        guard status == noErr, let queue else { return nil }
        var started = false
        defer { if !started { AudioQueueDispose(queue, true) } }

        // Never start a default-device queue. Verify the actual pin before opening
        // input, even when the router selected the built-in mic to protect AirPods.
        let name = uid as CFString
        var requested = Unmanaged.passUnretained(name)
        var actual: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: actual))
        let pinned = withExtendedLifetime(name) {
            AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &requested, size)
        }
        guard pinned == noErr,
              AudioQueueGetProperty(queue, kAudioQueueProperty_CurrentDevice, &actual, &size) == noErr,
              let actual, actual.takeRetainedValue() as String == uid else { return nil }

        let bufferBytes = UInt32(rate / 50) * format.mBytesPerFrame // 20 ms of mono PCM
        for _ in 0..<4 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(queue, bufferBytes, &buffer) == noErr, let buffer,
                  AudioQueueEnqueueBuffer(queue, buffer, 0, nil) == noErr else { return nil }
        }
        guard AudioQueueStart(queue, nil) == noErr else { return nil }
        started = true
        return queue
    }

    private static func currentInputDevice(on engine: AVAudioEngine) -> AudioDeviceID? {
        guard let au = engine.inputNode.audioUnit else { return nil }
        var dev: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &dev,
            &size
        )
        return (status == noErr && dev != 0) ? dev : nil
    }

    @discardableResult
    private static func pinInputDevice(_ deviceID: AudioDeviceID, on engine: AVAudioEngine) -> Bool {
        guard deviceID != 0, let au = engine.inputNode.audioUnit else { return false }
        var dev = deviceID
        let status = AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &dev,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr
    }

    private static func stopAndRemoveTap(_ eng: AVAudioEngine) {
        eng.inputNode.removeTap(onBus: 0)
        // Always call stop() + reset() unconditionally so AUHAL immediately tears down the input stream
        // and CoreAudio drops kAudioProcessPropertyIsRunningInput to 0 with zero idle wakeups.
        eng.stop()
        eng.reset()
    }
}

/// All mutable signal processing state is confined to one serial callback queue.
/// Late callbacks from an old route cannot reach the next recording.
final class MicrophoneStream: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.parker.cadence.mic-samples", qos: .userInteractive)
    let onSamples: @Sendable ([Float]) -> Void
    let onLevel: @Sendable (Float) -> Void
    private let resampler: StreamingResampler
    private var highPass = StreamingHighPass80Hz()
    private var count = 0
    private var finished = false

    init(rate: Double, onSamples: @escaping @Sendable ([Float]) -> Void, onLevel: @escaping @Sendable (Float) -> Void) {
        self.resampler = StreamingResampler(inputRate: rate, outputRate: 16_000)
        self.onSamples = onSamples
        self.onLevel = onLevel
    }

    var received: Int { queue.sync { count } }

    func receive(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let floatData = buffer.floatChannelData else { return }

        var mono = [Float](repeating: 0, count: frameCount)
        if channelCount == 1 {
            mono.withUnsafeMutableBufferPointer { dst in
                if let base = dst.baseAddress {
                    base.update(from: floatData[0], count: frameCount)
                }
            }
        } else {
            let scale = 1.0 / Float(channelCount)
            for c in 0..<channelCount {
                let ch = floatData[c]
                for i in 0..<frameCount {
                    mono[i] += ch[i] * scale
                }
            }
        }

        queue.async { [mono] in self.process(mono) }
    }

    func process(_ mono: [Float]) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finished, !mono.isEmpty else { return }
        count += 1
        let samples = highPass.process(resampler.process(mono))
        guard !samples.isEmpty else { return }
        onSamples(samples)

        // Preserve 20 ms level updates even with 100 ms AVAudioEngine buffers.
        for i in stride(from: 0, to: samples.count, by: 320) {
            let rms = AudioConditioner.rmsLevel(samples, start: i, count: min(320, samples.count - i))
            let gated = max(0, rms - 0.003)
            onLevel(min(1.0, Float(pow(Double(gated * 16.0), 0.72))))
        }
    }

    func finish(discard: Bool) -> [Float] {
        queue.sync {
            guard !finished else { return [] }
            finished = true
            return discard ? [] : highPass.process(resampler.flush())
        }
    }
}
