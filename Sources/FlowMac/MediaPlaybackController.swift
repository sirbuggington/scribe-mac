import Foundation
import AppKit
import CoreAudio
import IOKit.pwr_mgt
import Darwin
import FlowCore

/// Event-driven, zero-idle-polling macOS media pauser for active dictation.
/// Runs ONLY on dictation start/stop (zero timers at idle, zero daemons, 0 W idle).
///
/// Strictly fail-closed so already-paused media is NEVER accidentally started on stop:
/// 1. Checks running scriptable players (`Spotify`, `Music`, `TV`, `VLC`) via documented AppleScript
///    `player state is playing` / `playing is true` — pauses and resumes ONLY players confirmed playing.
/// 2. For browsers (Firefox, Chrome, Safari, etc.) and other MediaRemote players:
///    - Inspects documented CoreAudio per-process output (`kAudioHardwarePropertyProcessObjectList` /
///      `kAudioProcessPropertyIsRunningOutput`), excluding Cadence's own chimes and system UI sounds.
///    - Inspects documented IOKit power assertions (`IOPMCopyAssertionsByProcess`) for active browser/media
///      playback wake locks (`audio-playing`, `video-playing`, `Playing audio`, `Playing video`, etc.).
///    - Sends explicit `kMRPause` (command 1, NEVER toggle) and ONLY marks media as paused-by-Cadence
///      if we actually observe either an active media output process stopping OR a media playback power
///      assertion clearing right after `kMRPause`. If nothing changed (e.g. Firefox held an open idle
///      audio stream while paused), `kMRPlay` is NEVER sent on dictation stop.
public actor MediaPlaybackController: MediaPlaybackControlling {
    public struct MediaPowerAssertion: Hashable, Sendable {
        public let pid: pid_t
        public let name: String

        public init(pid: pid_t, name: String) {
            self.pid = pid
            self.name = name
        }
    }

    public struct Probe: Sendable {
        public var runningBundleIDs: @Sendable () async -> Set<String>
        public var runAppleScript: @Sendable (String) -> String?
        public var activeMediaOutputPIDs: @Sendable () -> Set<pid_t>
        public var activeMediaPowerAssertions: @Sendable () -> Set<MediaPowerAssertion>
        public var activeMediaOutputBundleIDs: (@Sendable () -> Set<String>)?
        public var sendMediaRemoteCommand: @Sendable (UInt32) -> Bool
        public var verificationDelaysMs: [UInt64]

        public init(
            runningBundleIDs: @escaping @Sendable () async -> Set<String>,
            runAppleScript: @escaping @Sendable (String) -> String?,
            activeMediaOutputPIDs: @escaping @Sendable () -> Set<pid_t>,
            activeMediaPowerAssertions: @escaping @Sendable () -> Set<MediaPowerAssertion>,
            activeMediaOutputBundleIDs: (@Sendable () -> Set<String>)? = nil,
            sendMediaRemoteCommand: @escaping @Sendable (UInt32) -> Bool,
            verificationDelaysMs: [UInt64] = [120, 260, 500]
        ) {
            self.runningBundleIDs = runningBundleIDs
            self.runAppleScript = runAppleScript
            self.activeMediaOutputPIDs = activeMediaOutputPIDs
            self.activeMediaPowerAssertions = activeMediaPowerAssertions
            self.activeMediaOutputBundleIDs = activeMediaOutputBundleIDs
            self.sendMediaRemoteCommand = sendMediaRemoteCommand
            self.verificationDelaysMs = verificationDelaysMs
        }

        public static let live = Probe(
            runningBundleIDs: {
                await MainActor.run {
                    Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
                }
            },
            runAppleScript: { MediaPlaybackController.runAppleScript($0) },
            activeMediaOutputPIDs: { MediaPlaybackController.activeMediaOutputPIDs() },
            activeMediaPowerAssertions: { MediaPlaybackController.activeMediaPowerAssertions() },
            activeMediaOutputBundleIDs: { MediaPlaybackController.activeMediaOutputBundleIDs() },
            sendMediaRemoteCommand: { MediaPlaybackController.sendMediaRemoteCommand($0) },
            verificationDelaysMs: [120, 260, 500]
        )
    }

    private struct ScriptablePlayer: Sendable {
        let bundleID: String
        let appName: String
        let isPlayingExpr: String
    }

    private struct PendingMRVerification: Sendable {
        let generation: UInt64
        let beforePIDs: Set<pid_t>
        let beforeAssertions: Set<MediaPowerAssertion>
    }

    private static let scriptablePlayers: [ScriptablePlayer] = [
        ScriptablePlayer(bundleID: "com.spotify.client", appName: "Spotify", isPlayingExpr: "player state is playing"),
        ScriptablePlayer(bundleID: "com.apple.Music", appName: "Music", isPlayingExpr: "player state is playing"),
        ScriptablePlayer(bundleID: "com.apple.TV", appName: "TV", isPlayingExpr: "player state is playing"),
        ScriptablePlayer(bundleID: "org.videolan.vlc", appName: "VLC", isPlayingExpr: "playing is true")
    ]

    /// System/UI/chime audio processes that must NEVER be mistaken for background media playback.
    private static let ignoredAudioOutputBundleIDs: Set<String> = [
        "com.parker.cadence",
        "systemsoundserverd",
        "com.apple.powerchime",
        "com.apple.corespeech",
        "com.apple.corespeechd_system",
        "com.apple.accessibility.heard",
        "com.apple.controlcenter",
        "com.apple.loginwindow",
        "com.apple.assistantd",
        "com.apple.mobilesms",
        "com.apple.mediaremoted",
        "com.apple.audiomxd",
        "com.apple.avconferenced",
        "com.apple.telephonyutilities",
        "com.apple.cloudpaird",
        "com.apple.cmio.continuitycaptureagent",
        "com.apple.universalaccessd",
        "com.apple.audio.core-audio-driver-service.helper",
        "com.apple.quicklook.quicklookuiservice",
        "com.apple.notificationcenterui"
    ]

    private let probe: Probe
    private var pausedScriptableApps: [String] = []
    private var pausedViaMediaRemote: Bool = false
    private var pendingVerification: PendingMRVerification?
    private var verificationTask: Task<Void, Never>?
    private var pendingResumeTask: Task<Void, Never>?
    private var inFlightResumedApps: Set<String> = []
    private var pauseGeneration: UInt64 = 0

    public init(probe: Probe = .live) {
        self.probe = probe
    }

    public func pauseIfPlaying() async {
        // Don't double-pause if already holding or confirming a pause for an overlapping session
        guard pausedScriptableApps.isEmpty, !pausedViaMediaRemote, pendingVerification == nil else { return }

        pauseGeneration &+= 1
        let gen = pauseGeneration

        // Serialize behind any in-flight `resumeIfPaused()` so back-to-back dictations never let a
        // previous recording's Play command fire on top of the new recording!
        let justResumedApps = inFlightResumedApps
        if let pendingResume = pendingResumeTask {
            await pendingResume.value
            guard pauseGeneration == gen else { return }
        }

        let runningBundleIDs = await probe.runningBundleIDs()
        let activeAudioBundles = probe.activeMediaOutputBundleIDs?()

        // 1. Check running scriptable players first (100% deterministic pause + resume).
        // When live CoreAudio output bundle IDs are available, skip idle/paused players so pressing the
        // hotkey never incurs 150-450 ms of osascript latency or unnecessary Automation prompts!
        let candidatePlayers = Self.scriptablePlayers.filter { player in
            let lower = player.bundleID.lowercased()
            guard runningBundleIDs.contains(lower) else { return false }
            if justResumedApps.contains(player.appName) { return true }
            if let activeAudioBundles {
                // Match both main app bundle ID and Chromium/CEF helper bundle IDs (e.g. com.spotify.client.helper)
                return activeAudioBundles.contains { $0 == lower || $0.hasPrefix(lower + ".") }
            }
            return true
        }

        var paused: [String] = []
        if !candidatePlayers.isEmpty {
            let scriptRunner = probe.runAppleScript
            paused = await withTaskGroup(of: String?.self) { group in
                for player in candidatePlayers {
                    let script = """
                    tell application "\(player.appName)"
                        if \(player.isPlayingExpr) then
                            pause
                            return "paused"
                        end if
                    end tell
                    return "idle"
                    """
                    group.addTask {
                        let out = await Self.runBlockingOffPool { scriptRunner(script) }
                        return out == "paused" ? player.appName : nil
                    }
                }
                var results: [String] = []
                for await name in group {
                    if let name { results.append(name) }
                }
                return results
            }
        }

        // Guard against resume/clear racing while AppleScript ran
        guard pauseGeneration == gen else { return }

        if !paused.isEmpty {
            pausedScriptableApps = paused
            DiagnosticLogger.shared.info("media", "paused.apps", fields: ["apps": paused.joined(separator: ",")])
            return
        }

        // 2. Browser / Podcasts / System media fallback (STRICTLY FAIL-CLOSED):
        // Snapshot both per-process CoreAudio output (excluding Cadence & system sounds) AND
        // active IOKit media playback power assertions BEFORE sending explicit kMRPause (1).
        let beforePIDs = probe.activeMediaOutputPIDs()
        let beforeAssertions = probe.activeMediaPowerAssertions()
        guard !beforePIDs.isEmpty || !beforeAssertions.isEmpty else {
            return
        }

        // Explicit kMRPause (1, NEVER toggle) is a harmless no-op if the player is already paused.
        guard probe.sendMediaRemoteCommand(1) else {
            return
        }

        let pending = PendingMRVerification(
            generation: gen,
            beforePIDs: beforePIDs,
            beforeAssertions: beforeAssertions
        )
        pendingVerification = pending

        // Confirm asynchronously while the user speaks — zero added dictation start latency and
        // zero idle timers (task runs <= ~880 ms during active capture and is cancelled immediately on stop).
        let delays = probe.verificationDelaysMs
        verificationTask?.cancel()
        verificationTask = Task { [weak self] in
            for delayMs in delays {
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                guard !Task.isCancelled, let self else { return }
                let confirmed = await self.evaluatePendingVerification(expectedGeneration: gen)
                if confirmed {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.finishUnconfirmedVerification(expectedGeneration: gen)
        }
    }

    public func resumeIfPaused() async {
        verificationTask?.cancel()
        verificationTask = nil
        pauseGeneration &+= 1
        let resumeGen = pauseGeneration

        let apps = pausedScriptableApps
        var shouldResumeMR = pausedViaMediaRemote
        let pending = pendingVerification

        pausedScriptableApps = []
        pausedViaMediaRemote = false
        pendingVerification = nil

        // If the user finished speaking before the async check completed, run one immediate
        // fail-closed check now so quick dictations still resume truly-playing media while
        // already-paused media stays untouched.
        if !shouldResumeMR, let pending {
            if let reason = checkPauseConfirmed(beforePIDs: pending.beforePIDs, beforeAssertions: pending.beforeAssertions) {
                shouldResumeMR = true
                DiagnosticLogger.shared.info("media", "paused.mediaremote", fields: ["confirmedBy": reason])
            } else {
                DiagnosticLogger.shared.info("media", "pause.skipped.alreadyPaused")
            }
        }

        if !apps.isEmpty {
            let scriptRunner = probe.runAppleScript
            inFlightResumedApps.formUnion(apps)
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    for appName in apps {
                        group.addTask {
                            _ = await Self.runBlockingOffPool {
                                scriptRunner("tell application \"\(appName)\" to play")
                            }
                        }
                    }
                }
            }
            pendingResumeTask = task
            await task.value
            if pauseGeneration == resumeGen {
                pendingResumeTask = nil
            }
            inFlightResumedApps.subtract(apps)
            DiagnosticLogger.shared.info("media", "resumed.apps", fields: ["apps": apps.joined(separator: ",")])
        }
        if shouldResumeMR && pauseGeneration == resumeGen {
            _ = probe.sendMediaRemoteCommand(0) // kMRPlay = 0
            DiagnosticLogger.shared.info("media", "resumed.mediaremote")
        }
    }

    public func clearPausedState() async {
        verificationTask?.cancel()
        verificationTask = nil
        pauseGeneration &+= 1
        pausedScriptableApps = []
        pausedViaMediaRemote = false
        pendingVerification = nil
    }

    // MARK: - Verification Helpers

    private func evaluatePendingVerification(expectedGeneration: UInt64) -> Bool {
        guard pauseGeneration == expectedGeneration, let pending = pendingVerification else {
            return true
        }
        guard let reason = checkPauseConfirmed(beforePIDs: pending.beforePIDs, beforeAssertions: pending.beforeAssertions) else {
            return false
        }
        pausedViaMediaRemote = true
        pendingVerification = nil
        verificationTask = nil
        DiagnosticLogger.shared.info("media", "paused.mediaremote", fields: ["confirmedBy": reason])
        return true
    }

    private func finishUnconfirmedVerification(expectedGeneration: UInt64) {
        guard pauseGeneration == expectedGeneration, pendingVerification != nil else { return }
        pendingVerification = nil
        verificationTask = nil
        DiagnosticLogger.shared.info("media", "pause.skipped.alreadyPaused")
    }

    /// Returns the confirmation signal name ONLY when concrete playback activity stopped after `kMRPause`.
    private func checkPauseConfirmed(
        beforePIDs: Set<pid_t>,
        beforeAssertions: Set<MediaPowerAssertion>
    ) -> String? {
        if !beforeAssertions.isEmpty {
            let afterAssertions = probe.activeMediaPowerAssertions()
            if !beforeAssertions.subtracting(afterAssertions).isEmpty {
                return "powerAssertion"
            }
        }
        if !beforePIDs.isEmpty {
            let afterPIDs = probe.activeMediaOutputPIDs()
            if !beforePIDs.subtracting(afterPIDs).isEmpty {
                return "audioOutput"
            }
        }
        return nil
    }

    // MARK: - Low-Level Documented System Probes

    /// Queries CoreAudio's public `kAudioHardwarePropertyProcessObjectList` for processes actively
    /// running audio output, excluding Cadence itself, unnamed system daemons, and macOS sound effects.
    static func activeMediaOutputPIDs() -> Set<pid_t> {
        Set(activeMediaOutputProcesses().map(\.pid))
    }

    static func activeMediaOutputBundleIDs() -> Set<String> {
        var bundles = Set(activeMediaOutputProcesses().map(\.bundleID))
        for assertion in activeMediaPowerAssertions() {
            if let bid = NSRunningApplication(processIdentifier: assertion.pid)?.bundleIdentifier?.lowercased(),
               !bid.isEmpty {
                bundles.insert(bid)
            }
        }
        return bundles
    }

    private static func activeMediaOutputProcesses() -> [(pid: pid_t, bundleID: String)] {
        var propSize: UInt32 = 0
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &propSize) == noErr,
              propSize > 0 else {
            return []
        }

        let count = Int(propSize) / MemoryLayout<AudioObjectID>.size
        var procIDs = [AudioObjectID](repeating: 0, count: count)
        let status = procIDs.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &propSize, buf.baseAddress!)
        }
        guard status == noErr else { return [] }

        let selfPID = getpid()
        var active: [(pid: pid_t, bundleID: String)] = []

        for objID in procIDs {
            var isRunningOut: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &runSize, &isRunningOut) == noErr,
                  isRunningOut != 0 else {
                continue
            }

            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid) == noErr,
                  pid > 0, pid != selfPID else {
                continue
            }

            var cfBid: Unmanaged<CFString>?
            var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &bidAddr, 0, nil, &bidSize, &cfBid) == noErr,
                  let bundleID = (cfBid?.takeRetainedValue() as String?)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else {
                continue
            }

            let lower = bundleID.lowercased()
            if ignoredAudioOutputBundleIDs.contains(lower) {
                continue
            }
            active.append((pid: pid, bundleID: lower))
        }
        return active
    }

    /// Queries IOKit's public `IOPMCopyAssertionsByProcess` for active browser/media playback wake locks
    /// (such as Firefox's `"audio-playing"` / `"video-playing"` and Chromium's `"Playing audio"` / `"Playing video"`),
    /// ignoring sticky `coreaudiod` hardware assertions and keep-awake utilities.
    static func activeMediaPowerAssertions() -> Set<MediaPowerAssertion> {
        var unmanagedDict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanagedDict) == kIOReturnSuccess,
              let dict = unmanagedDict?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return []
        }

        let selfPID = getpid()
        var matches: Set<MediaPowerAssertion> = []

        for (pidNum, assertions) in dict {
            let pid = pidNum.int32Value
            guard pid > 0, pid != selfPID else { continue }
            for entry in assertions {
                let type = entry[kIOPMAssertionTypeKey as String] as? String ?? ""
                guard type == (kIOPMAssertionTypePreventUserIdleSystemSleep as String)
                    || type == (kIOPMAssertionTypePreventUserIdleDisplaySleep as String)
                    || type == (kIOPMAssertionTypeNoIdleSleep as String)
                    || type == (kIOPMAssertionTypeNoDisplaySleep as String) else {
                    continue
                }
                let name = (entry[kIOPMAssertionNameKey as String] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard isMediaPlaybackAssertionName(name) else { continue }
                matches.insert(MediaPowerAssertion(pid: pid, name: name))
            }
        }
        return matches
    }

    static func isMediaPlaybackAssertionName(_ rawName: String) -> Bool {
        let lower = rawName.lowercased()
        guard !lower.isEmpty else { return false }
        // Never treat sticky CoreAudio device wake locks or keep-awake tools as active playback
        if lower.contains("com.apple.audio.")
            || lower.contains("preventuseridlesleep")
            || lower.contains("caffeinate")
            || lower.contains("amphetamine")
            || lower.contains("powerd") {
            return false
        }
        let mediaNeedles = [
            "audio-playing",
            "video-playing",
            "playing audio",
            "playing video",
            "video wake lock",
            "media playback",
            "mediaplayback",
            "audio playback",
            "video playback",
            "now playing"
        ]
        return mediaNeedles.contains { lower.contains($0) }
    }

    private static func sendMediaRemoteCommand(_ command: UInt32) -> Bool {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let sym = dlsym(handle, "MRMediaRemoteSendCommand") else {
            return false
        }
        typealias SendCmdFn = @convention(c) (UInt32, CFDictionary?) -> Bool
        let fn = unsafeBitCast(sym, to: SendCmdFn.self)
        return fn(command, nil)
    }

    private static func runBlockingOffPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: work())
            }
        }
    }

    private static func runAppleScript(_ source: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }
        do {
            try proc.run()
            if doneSem.wait(timeout: .now() + 0.45) == .timedOut {
                proc.terminate()
                return nil
            }
            guard proc.terminationStatus == 0 else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
}
