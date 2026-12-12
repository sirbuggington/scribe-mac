import Foundation
import AppKit
import SwiftUI
import Observation
import AVFoundation
import ApplicationServices
import ServiceManagement
import FlowCore
import FlowRuntime
import FlowMac

private enum HotkeyDispatchEvent: Sendable {
    case start(handsFree: Bool, focusCounter: Int)
    case promoteHandsFree
    case finish(focusCounter: Int)
    case abort(reason: String)
    case repasteLast
}

@MainActor
@Observable
final class AppController: NSObject, NSWindowDelegate, NSMenuDelegate {
    // Persisted state
    var settings: DictationSettings = DictationSettings()
    var dictionary: [DictionaryEntry] = []
    var snippets: [SnippetEntry] = []
    var history: [HistoryEntry] = [] {
        didSet { historyRevision &+= 1 }
    }
    private(set) var historyRevision = 0

    // Live state
    var phase: DictationPhase = .idle
    var levelHistory: [Float] = Array(repeating: 0, count: 20)
    var livePreviewText: String = ""
    var livePreviewBatchStartIndex: Int = 0
    private var lastLivePreviewNormalizedWords: [String] = []
    var listeningElapsedSeconds: Int = 0
    var cancelRecoverySecondsLeft: Int = 0
    var noticeCountdownSecondsLeft: Int = 0
    var noticeCountdownStart: Date? = nil
    var noticeCountdownDuration: Double = 0
    var micBadgeDeviceName: String? = nil
    var micBadgeSymbolName: String = "mic.fill"
    var audioRouting: AudioRoutingSnapshot = .initial
    var permissions: PermissionsSnapshot = PermissionsMonitor.currentSnapshot()
    var assets: RuntimeAssetStatus = RuntimeAssets.inspect()
    var isModelWarm: Bool = false
    var isWarmingModel: Bool = false
    var lastMicStartupMs: Double?
    var lastWarmError: String?
    var hotkeyActive: Bool = false
    var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    var launchAtLoginError: String?
    var hasCloudAPIKey: Bool = false
    var maskedCloudAPIKey: String? = nil
    var isTestingCloudConnection: Bool = false
    var cloudTestStatus: String?
    var cloudTestSucceeded: Bool = false
    var hexTaggerStatus: HexCleanupTaggerClient.Status = .notInstalled

    // Services
    let paths: CadencePaths
    let configStore: ConfigStore
    let historyStore: HistoryStore?
    let cohereServer: ManagedCohereServer
    let hexTagger: HexCleanupTaggerClient
    let llamaServer: ManagedLlamaCleanupServer
    let cloudCleanupClient: CloudCleanupClient
    let routedCleanupClient: RoutedCleanupClient
    let audioRouter: AirPodsAudioRouter
    let micEngine: MicrophoneCaptureEngine
    let axReader: AXContextReader
    let inserter: ClipboardTextInserter
    let mediaController: MediaPlaybackController
    let permissionsMonitor: PermissionsMonitor
    let hotkeyMonitor: CGEventTapHotkeyMonitor
    private(set) var orchestrator: DictationOrchestrator!

    private var statusItem: NSStatusItem?
    private var notchController: NotchPillController?
    private let teachWordPanel = TeachWordFloatingPanelController()
    private var settingsWindow: NSWindow?
    private var isOpeningSettingsWindow: Bool = false
    private let soundPlayer = SoundFeedbackPlayer()
    private var noticeDismissTask: Task<Void, Never>?
    private var listeningTimerTask: Task<Void, Never>?
    private var cancelCountdownTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var micBadgeTask: Task<Void, Never>?
    var onRequestExplicitQuit: (() -> Void)?
    private var lastAudioLevelPushInstant: ContinuousClock.Instant?
    private var hotkeyEventContinuation: AsyncStream<HotkeyDispatchEvent>.Continuation?
    private var hotkeyDispatchTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?

    init(ownsPIDFile: Bool = true) {
        let p = CadencePaths()
        try? p.ensureDirectories()
        self.paths = p
        self.configStore = ConfigStore(paths: p)
        self.historyStore = try? HistoryStore(dbURL: p.historyDBURL)
        // Defer stale-PID crash cleanup off MainActor into startNormalSession() so launch never stalls the UI thread
        self.cohereServer = ManagedCohereServer(paths: p, allowFallback: true, cleanStaleOnInit: false, ownsPIDFile: ownsPIDFile)
        let tagger = HexCleanupTaggerClient(paths: p)
        self.hexTagger = tagger
        let localLlama = ManagedLlamaCleanupServer(paths: p, cleanStaleOnInit: false, ownsPIDFile: ownsPIDFile)
        let cloudClient = CloudCleanupClient()
        self.llamaServer = localLlama
        self.cloudCleanupClient = cloudClient
        self.routedCleanupClient = RoutedCleanupClient(localClient: localLlama, cloudClient: cloudClient)
        let router = AirPodsAudioRouter()
        self.audioRouter = router
        self.micEngine = MicrophoneCaptureEngine(audioRouter: router, keepPrimed: false)
        self.axReader = AXContextReader()
        self.inserter = ClipboardTextInserter(pasteboard: .general)
        self.mediaController = MediaPlaybackController()
        self.permissionsMonitor = PermissionsMonitor()
        let hkMonitor = CGEventTapHotkeyMonitor(triggerKey: .rightOption)
        self.hotkeyMonitor = hkMonitor
        let initialKey = KeychainAPIKeyStore.shared.loadKey()
        self.hasCloudAPIKey = (initialKey != nil)
        self.maskedCloudAPIKey = Self.maskAPIKey(initialKey)
        super.init()

        let callbacks = OrchestratorEventCallbacks(
            onPhaseChanged: { [weak self] next in
                Task { @MainActor [weak self] in
                    self?.handlePhaseChange(next)
                }
            },
            onAudioLevel: { [weak self] lvl in
                Task { @MainActor [weak self] in
                    self?.pushAudioLevel(lvl)
                }
            },
            onHistoryEntryAdded: { [weak self] entry in
                Task { @MainActor [weak self] in
                    self?.history.insert(entry, at: 0)
                    if (self?.history.count ?? 0) > 5000 {
                        self?.history.removeLast()
                    }
                    self?.rebuildMenu()
                }
            },
            onMicStartupMeasured: { [weak self] ms in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastMicStartupMs = ms
                    let resolved = self.micEngine.lastResolvedMicrophoneName
                    self.updateMicDeviceBadgeIfVisible(deviceName: resolved)
                }
            },
            onHotkeyShouldReset: {
                hkMonitor.resetState()
            },
            onCaptureStopped: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.settings.playSubtleSounds else { return }
                    self.soundPlayer.playStop()
                }
            },
            onLivePreviewUpdated: { [weak self] preview in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.updateLivePreview(preview)
                    self.notchController?.updateLivePreviewPresence()
                }
            }
        )

        self.orchestrator = DictationOrchestrator(
            speechEngine: cohereServer,
            cleanupClient: routedCleanupClient,
            localTagger: tagger,
            audioSource: micEngine,
            contextReader: axReader,
            textInserter: inserter,
            mediaController: mediaController,
            historyStore: historyStore,
            callbacks: callbacks,
            focusCounterProvider: { hkMonitor.currentFocusInteractionCounter }
        )
    }

    // MARK: Startup & Shutdown

    func startNormalSession() {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        DiagnosticLogger.shared.info("app", "launch", fields: [
            "version": ver,
            "pid": "\(ProcessInfo.processInfo.processIdentifier)"
        ])
        let pill = NotchPillController(controller: self)
        self.notchController = pill
        hotkeyMonitor.setPillQuartzRectProvider { [weak pill] in
            pill?.currentPillQuartzRect()
        }

        // Load settings first, then open the companion window ONLY if setup permissions are missing
        // OR the user turned off "Start quietly in menu bar" — otherwise stay purely in the menu bar
        // with zero Dock ("task bar") icon until the user opens Settings from the menu bar!
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.cohereServer.cleanupStalePIDIfNeeded()
            await self.llamaServer.cleanupStalePIDIfNeeded()
            await self.loadAllData()
            self.refreshLaunchAtLoginStatus()
            if !self.permissions.allGranted || !self.settings.openSilentlyInMenuBar {
                self.showSettingsWindow()
            }
            await self.cohereServer.installMemoryPressureMonitor()
            await self.hexTagger.installMemoryPressureMonitor()
            self.configureHotkeyCallbacks()
            self.startHotkeyIfPermitted()
            self.permissionsMonitor.onChange = { [weak self] snap in
                self?.permissions = snap
                if snap.accessibility || snap.inputMonitoring {
                    self?.startHotkeyIfPermitted()
                }
                self?.rebuildMenu()
            }
            // Zero background polling when idle: refresh permissions on app focus & menu open (and only poll while Settings is open)
            self.installLifecycleObservers()
            self.audioRouter.onStatusChanged = { [weak self] snap in
                Task { @MainActor [weak self] in
                    DiagnosticLogger.shared.info("audio", "routing.changed", fields: [
                        "input": snap.activeInputName,
                        "headset": snap.connectedHeadsetName ?? "none",
                        "highStereo": snap.highStereoState.label
                    ])
                    self?.audioRouting = snap
                    if let self, case .listening = self.phase {
                        self.updateMicDeviceBadgeIfVisible(deviceName: snap.activeInputName)
                    }
                    self?.rebuildMenu()
                }
            }
            self.audioRouter.start()
            self.audioRouting = self.audioRouter.currentSnapshot()

            // Warm selected Cohere model and built-in 30 MB Hex V3 cleanup tagger asynchronously at launch
            Task { @MainActor [weak self] in
                await self?.warmLocalCleanupTagger()
            }
            await self.warmSelectedEngine()
        }
    }

    private func installLifecycleObservers() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemWillSleep()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemDidWake()
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.permissionsMonitor.refresh()
            }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.settingsWindow != nil else { return }
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
                DiagnosticLogger.shared.info("window", "app.resignActive", fields: ["frontmost": front])
            }
        }
    }

    private func handleSystemWillSleep() {
        DiagnosticLogger.shared.info("app", "system.sleep")
        hotkeyMonitor.resetState()
        isModelWarm = false
        audioRouter.handleSystemWillSleep()
        Task {
            await orchestrator.abortCapture(reason: "system-sleep")
            await cohereServer.stop()
            await hexTagger.unload()
            await llamaServer.shutdown()
        }
    }

    private func handleSystemDidWake() {
        DiagnosticLogger.shared.info("app", "system.wake")
        audioRouter.handleSystemDidWake()
        permissions = permissionsMonitor.refresh()
        if permissions.accessibility || permissions.inputMonitoring {
            hotkeyActive = hotkeyMonitor.ensureTapEnabled()
        }
        rebuildMenu()
        // Re-warm tiny 30 MB CPU-only cleanup tagger silently so the first post-wake dictation is instant.
        Task { @MainActor [weak self] in
            await self?.warmLocalCleanupTagger()
        }
    }

    func shutdownSynchronously() {
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let obs = activeObserver {
            NotificationCenter.default.removeObserver(obs)
            activeObserver = nil
        }
        if let obs = resignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            resignActiveObserver = nil
        }
        noticeDismissTask?.cancel()
        listeningTimerTask?.cancel()
        listeningTimerTask = nil
        cancelCountdownTask?.cancel()
        cancelCountdownTask = nil
        previewTask?.cancel()
        previewTask = nil
        micBadgeTask?.cancel()
        micBadgeTask = nil
        micBadgeDeviceName = nil
        hotkeyEventContinuation?.finish()
        hotkeyEventContinuation = nil
        hotkeyDispatchTask?.cancel()
        hotkeyDispatchTask = nil
        permissionsMonitor.stopPolling()
        hotkeyMonitor.stop()
        notchController?.invalidate()
        teachWordPanel.dismiss(restorePriorApp: false)
        audioRouter.shutdownSynchronously()
        // Restore user's original clipboard synchronously if Cadence quits mid-restore-floor!
        inserter.flushPendingRestoreSynchronously()
        cohereServer.terminateSynchronously()
        llamaServer.terminateSynchronously()
    }

    // MARK: Data Loading & Saving

    func loadAllData() async {
        settings = await configStore.loadSettings()
        dictionary = await configStore.loadDictionary()
        snippets = await configStore.loadSnippets()
        if let hs = historyStore, let rows = try? await hs.fetchRecent(limit: 5000) {
            history = rows
        }
        assets = RuntimeAssets.inspect(paths: paths)
        permissions = permissionsMonitor.refresh()

        hotkeyMonitor.setTriggerKey(settings.triggerKey)
        hotkeyMonitor.setTriggerBehavior(settings.triggerBehavior)
        hotkeyMonitor.setRepasteShortcut(settings.repasteLastShortcut)
        micEngine.setKeepPrimed(settings.keepMicPrimedForBluetooth)
        audioRouter.updateConfiguration(
            routingMode: settings.microphoneRouting,
            enableHighStereo: settings.enableAirPodsHighStereo,
            instantMic: settings.airPodsInstantMic
        )
        notchController?.updateAppearance(style: settings.indicatorStyle, size: settings.indicatorSize)
        await cohereServer.configureIdleUnload(enabled: settings.unloadSTTWhenIdle, unloadAfterSeconds: 300, exitAfterSeconds: 900)
        await llamaServer.setModelPath(settings.stageBModelPath)
        await routedCleanupClient.updateSettings(settings)
        let loadedKey = KeychainAPIKeyStore.shared.loadKey()
        hasCloudAPIKey = (loadedKey != nil)
        maskedCloudAPIKey = Self.maskAPIKey(loadedKey)
        await orchestrator.updateConfiguration(settings: settings, dictionary: dictionary, snippets: snippets)
        applyMenuBarIconVisibility()
    }

    var resolvedRewriteModelPath: String? {
        if let explicit = settings.stageBModelPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           FileManager.default.fileExists(atPath: explicit) {
            return explicit
        }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: paths.modelsURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for url in items.filter({ $0.pathExtension.lowercased() == "gguf" }).sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
               size > 0, size <= ManagedLlamaCleanupServer.maxAllowedModelBytes {
                return url.path
            }
        }
        return nil
    }

    private func applyMenuBarIconVisibility() {
        if settings.showMenuBarIcon {
            if statusItem == nil {
                setupStatusItem()
            } else {
                rebuildMenu()
            }
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            refreshLaunchAtLoginStatus()
            DiagnosticLogger.shared.info("app", "launchAtLogin.updated", fields: ["enabled": "\(launchAtLogin)"])
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginError = error.localizedDescription
            DiagnosticLogger.shared.error("app", "launchAtLogin.failed", fields: ["error": error.localizedDescription])
        }
    }

    func saveSettings() {
        let s = settings
        hotkeyMonitor.setTriggerKey(s.triggerKey)
        hotkeyMonitor.setTriggerBehavior(s.triggerBehavior)
        hotkeyMonitor.setRepasteShortcut(s.repasteLastShortcut)
        micEngine.setKeepPrimed(s.keepMicPrimedForBluetooth)
        audioRouter.updateConfiguration(
            routingMode: s.microphoneRouting,
            enableHighStereo: s.enableAirPodsHighStereo,
            instantMic: s.airPodsInstantMic
        )
        notchController?.updateAppearance(style: s.indicatorStyle, size: s.indicatorSize)
        Task {
            try? await configStore.saveSettings(s)
            await cohereServer.configureIdleUnload(enabled: s.unloadSTTWhenIdle, unloadAfterSeconds: 300, exitAfterSeconds: 900)
            await llamaServer.setModelPath(s.stageBModelPath)
            await routedCleanupClient.updateSettings(s)
            await orchestrator.updateConfiguration(settings: s, dictionary: dictionary, snippets: snippets)
        }
        applyMenuBarIconVisibility()
    }

    var isRewriteConfigured: Bool {
        switch settings.rewriteBackend {
        case .local:
            // Built-in 30 MB Hex V3 CoreML tagger works out of the box (auto-downloads if missing)
            return true
        case .cloud:
            return hasCloudAPIKey
                && !settings.cloudModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && CloudCleanupClient.validatedBaseURL(settings.cloudBaseURL) != nil
        }
    }

    func warmLocalCleanupTagger() async {
        hexTaggerStatus = await hexTagger.status
        await hexTagger.prewarm()
        hexTaggerStatus = await hexTagger.status
    }

    func downloadAndWarmLocalCleanupTagger() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.hexTaggerStatus = .downloading
            _ = await self.hexTagger.ensureDownloadedAndWarm()
            self.hexTaggerStatus = await self.hexTagger.status
        }
    }

    func applyCloudPreset(_ preset: CloudProviderPreset) {
        settings.cloudPreset = preset
        settings.cloudBaseURL = preset.defaultBaseURL
        if !preset.defaultModelID.isEmpty {
            settings.cloudModelID = preset.defaultModelID
        }
        settings.cloudThinkingLevel = preset.defaultThinkingLevel
        cloudTestStatus = nil
        saveSettings()
    }

    func saveCloudAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearCloudAPIKey()
            return
        }
        let ok = KeychainAPIKeyStore.shared.saveKey(trimmed)
        let saved = ok ? KeychainAPIKeyStore.shared.loadKey() : nil
        hasCloudAPIKey = (saved != nil)
        maskedCloudAPIKey = Self.maskAPIKey(saved)
        cloudTestStatus = hasCloudAPIKey ? "Key saved" : "Couldn't save key"
        cloudTestSucceeded = hasCloudAPIKey
        if hasCloudAPIKey && settings.rewriteBackend == .cloud {
            settings.enableStageBLocalPolish = true
            saveSettings()
        }
    }

    func clearCloudAPIKey() {
        _ = KeychainAPIKeyStore.shared.deleteKey()
        hasCloudAPIKey = false
        maskedCloudAPIKey = nil
        cloudTestStatus = "Key removed"
        cloudTestSucceeded = false
        saveSettings()
    }

    static func maskAPIKey(_ key: String?) -> String? {
        guard let raw = key?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.count <= 8 {
            return "\(raw.prefix(2))••••"
        }
        // Preserve recognizable prefix + first 3 unique characters + last 3 characters (e.g. `csk-9a2••••f8k`)
        let knownPrefixes = ["sk-or-v1-", "sk-proj-", "sk-ant-", "csk-", "gsk_", "sk-"]
        if let pfx = knownPrefixes.first(where: { raw.hasPrefix($0) }),
           raw.count > pfx.count + 6 {
            let lead = raw.prefix(pfx.count + 3)
            let tail = raw.suffix(3)
            return "\(lead)••••\(tail)"
        }
        return "\(raw.prefix(5))••••\(raw.suffix(3))"
    }

    func testCloudConnection() {
        guard !isTestingCloudConnection else { return }
        isTestingCloudConnection = true
        cloudTestStatus = "Testing…"
        cloudTestSucceeded = false
        let snapSettings = settings
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.routedCleanupClient.updateSettings(snapSettings)
            do {
                let res = try await self.cloudCleanupClient.testConnection()
                self.cloudTestSucceeded = true
                self.cloudTestStatus = String(format: "Connected · %.0f ms", res.latencyMs)
            } catch {
                self.cloudTestSucceeded = false
                self.cloudTestStatus = error.localizedDescription
            }
            self.isTestingCloudConnection = false
        }
    }

    func saveDictionary() {
        let d = dictionary
        Task {
            try? await configStore.saveDictionary(d)
            await orchestrator.updateConfiguration(settings: settings, dictionary: d, snippets: snippets)
        }
    }

    func teachDictionaryWord(spoken: String, replacement: String) {
        let cleanSpoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSpoken.isEmpty, !cleanReplacement.isEmpty else { return }
        if let idx = dictionary.firstIndex(where: { $0.spoken.caseInsensitiveCompare(cleanSpoken) == .orderedSame }) {
            dictionary[idx].replacement = cleanReplacement
            dictionary[idx].enabled = true
        } else {
            dictionary.append(DictionaryEntry(spoken: cleanSpoken, replacement: cleanReplacement))
        }
        saveDictionary()
        DiagnosticLogger.shared.info("dictionary", "word.taught", fields: ["spokenChars": "\(cleanSpoken.count)"])
    }

    func openTeachWordFromLivePreview(word: String) {
        let clean = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let existing = dictionary.first(where: { $0.spoken.caseInsensitiveCompare(clean) == .orderedSame })?.replacement
        let anchor = notchController?.currentPillCocoaRect()
        teachWordPanel.present(
            spokenWord: clean,
            existingReplacement: existing,
            anchorCocoaRect: anchor
        ) { [weak self] spoken, replacement in
            self?.teachDictionaryWord(spoken: spoken, replacement: replacement)
        }
    }

    func repasteLastDictation() {
        let fallback = history.first?.finalText
        Task {
            // Brief settle so physical modifier keys from ⌘⇧V / ⌥⇧V finish releasing cleanly before synthetic ⌘V
            try? await Task.sleep(for: .milliseconds(70))
            _ = await orchestrator.repasteLastDictation(fallbackText: fallback)
        }
    }

    func saveSnippets() {
        let sn = snippets
        Task {
            try? await configStore.saveSnippets(sn)
            await orchestrator.updateConfiguration(settings: settings, dictionary: dictionary, snippets: sn)
        }
    }

    func switchEngine(_ mode: SpeechEngineMode) {
        guard settings.speechEngine != mode else { return }
        settings.speechEngine = mode
        isModelWarm = false
        saveSettings()
        Task { await warmSelectedEngine() }
    }

    func warmSelectedEngine() async {
        guard settings.speechEngine != .whisperFallback else {
            isModelWarm = assets.isWhisperFallbackReady
            isWarmingModel = false
            return
        }
        isWarmingModel = true
        lastWarmError = nil
        do {
            try await cohereServer.warm(mode: settings.speechEngine, language: settings.language)
            isModelWarm = true
            DiagnosticLogger.shared.info("stt", "engine.warm.ready", fields: ["engine": settings.speechEngine.rawValue])
        } catch {
            isModelWarm = false
            lastWarmError = error.localizedDescription
            DiagnosticLogger.shared.error("stt", "engine.warm.failed", fields: [
                "engine": settings.speechEngine.rawValue,
                "error": error.localizedDescription
            ])
        }
        isWarmingModel = false
        rebuildMenu()
    }

    func unloadSpeechModel() async {
        await cohereServer.unload()
        isModelWarm = false
        rebuildMenu()
    }

    func copyHistoryEntry(_ entry: HistoryEntry) {
        Task {
            await inserter.copyToClipboard(entry.finalText)
        }
    }

    func copyLastDictation() {
        let fallback = history.first?.finalText
        Task { @MainActor [weak self] in
            guard let self else { return }
            var copied = false
            if let latest = await self.orchestrator.lastDictatedText(), !latest.isEmpty {
                await self.inserter.copyToClipboard(latest)
                copied = true
            } else if let fallback, !fallback.isEmpty {
                await self.inserter.copyToClipboard(fallback)
                copied = true
            }
            if copied {
                self.handlePhaseChange(.notice(message: "Copied", canCopy: false, isWarning: false))
            } else {
                self.handlePhaseChange(.idle)
            }
        }
    }

    func setHistoryFlag(_ flagged: Bool, for id: UUID) async throws {
        guard let historyStore, try await historyStore.setFlagged(flagged, for: id) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let index = history.firstIndex(where: { $0.id == id }) {
            history[index].isFlagged = flagged
        }
    }

    func deleteHistoryEntry(_ entry: HistoryEntry) {
        history.removeAll { $0.id == entry.id }
        let nextLatest = history.first?.finalText
        Task {
            try? await historyStore?.delete(id: entry.id)
            await orchestrator.syncLastSavedText(deletedText: entry.finalText, nextMostRecentText: nextLatest)
        }
        rebuildMenu()
    }

    func addAppStyleRule(bundleID: String, appName: String) {
        let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        if settings.appProfileRules.contains(where: { $0.bundleIdentifier.caseInsensitiveCompare(trimmedID) == .orderedSame }) {
            return
        }
        let profile: StyleProfileKind = TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: trimmedID)
            ? .terminal
            : settings.defaultProfile
        let cleanName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trimmedID : appName
        settings.appProfileRules.append(AppProfileRule(bundleIdentifier: trimmedID, appName: cleanName, profile: profile))
        saveSettings()
    }

    func removeAppStyleRule(id: UUID) {
        settings.appProfileRules.removeAll { $0.id == id }
        saveSettings()
    }

    func previewIndicator() {
        guard case .idle = phase else { return }
        previewTask?.cancel()
        if notchController == nil {
            notchController = NotchPillController(controller: self)
        }
        notchController?.updateAppearance(style: settings.indicatorStyle, size: settings.indicatorSize)
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.listeningElapsedSeconds = 4
            self.phase = .listening(handsFree: false)
            if self.settings.showLivePreviewInPill {
                self.updateLivePreview("Let's move the sync to Thursday")
                self.updateLivePreview("Let's move the sync to Thursday and send Scribe notes")
            } else {
                self.clearLivePreview()
            }
            self.levelHistory = [0.10, 0.18, 0.28, 0.44, 0.62, 0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48]
            self.showMicDeviceBadge(durationSeconds: 1.4)
            self.notchController?.present()

            let frames: [[Float]] = [
                [0.18, 0.28, 0.44, 0.62, 0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66],
                [0.28, 0.44, 0.62, 0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66, 0.88],
                [0.44, 0.62, 0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66, 0.88, 0.72],
                [0.62, 0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66, 0.88, 0.72, 0.40],
                [0.50, 0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66, 0.88, 0.72, 0.40, 0.24],
                [0.32, 0.58, 0.78, 0.64, 0.42, 0.26, 0.52, 0.84, 0.68, 0.46, 0.72, 0.56, 0.34, 0.48, 0.66, 0.88, 0.72, 0.40, 0.24, 0.16]
            ]
            for (idx, frame) in frames.enumerated() {
                try? await Task.sleep(for: .milliseconds(280))
                guard !Task.isCancelled else { return }
                if idx == 2 { self.listeningElapsedSeconds = 5 }
                if idx == 5 { self.listeningElapsedSeconds = 6 }
                self.levelHistory = frame
            }
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            self.phase = .idle
            self.hideMicDeviceBadge()
            self.clearLivePreview()
            self.listeningElapsedSeconds = 0
            self.levelHistory = Array(repeating: 0, count: 20)
            self.notchController?.dismiss()
            self.previewTask = nil
        }
    }

    func undoCanceledDictation() {
        cancelCountdownTask?.cancel()
        cancelCountdownTask = nil
        cancelRecoverySecondsLeft = 0
        Task {
            _ = await orchestrator.recoverCanceledDictation(pasteIfPossible: true)
        }
    }

    func copyCanceledDictation() {
        cancelCountdownTask?.cancel()
        cancelCountdownTask = nil
        cancelRecoverySecondsLeft = 0
        Task {
            _ = await orchestrator.recoverCanceledDictation(pasteIfPossible: false)
        }
    }

    func clearHistory() {
        history.removeAll()
        Task {
            try? await historyStore?.clearAll()
            await orchestrator.clearLastSavedText()
        }
        rebuildMenu()
    }

    func stopHandsFreeFromPill() {
        hotkeyMonitor.notifyPillStopClicked()
    }

    func cancelActiveDictation() {
        hotkeyMonitor.resetState()
        if let cont = hotkeyEventContinuation {
            cont.yield(.abort(reason: "pill-cancel"))
        } else {
            Task { await orchestrator.abortCapture(reason: "pill-cancel") }
        }
    }

    // MARK: FIFO Serialized Hotkey Wiring

    private func configureHotkeyCallbacks() {
        let orch = self.orchestrator!
        let pill = self.notchController

        hotkeyEventContinuation?.finish()
        hotkeyDispatchTask?.cancel()

        let (stream, continuation) = AsyncStream.makeStream(of: HotkeyDispatchEvent.self)
        self.hotkeyEventContinuation = continuation
        self.hotkeyDispatchTask = Task {
            for await event in stream {
                switch event {
                case .start(let handsFree, let focusCounter):
                    await orch.beginCapture(handsFree: handsFree, currentFocusCounter: focusCounter)
                case .promoteHandsFree:
                    await orch.promoteToHandsFree()
                case .finish(let focusCounter):
                    // Stops mic & drains ordered samples in FIFO order, then finalizes asynchronously
                    // so Esc abort or back-to-back dictations are never blocked behind a 1.5 s paste wait!
                    _ = await orch.beginFinishCapture(currentFocusCounter: focusCounter)
                case .abort(let reason):
                    await orch.abortCapture(reason: reason)
                case .repasteLast:
                    await MainActor.run { [weak self] in
                        self?.repasteLastDictation()
                    }
                }
            }
        }

        hotkeyMonitor.setPillQuartzRectProvider { [weak pill] in
            pill?.currentPillQuartzRect()
        }
        hotkeyMonitor.setCallbacks(CGEventTapHotkeyMonitor.Callbacks(
            onStartCapture: { handsFree, focusCounter in
                continuation.yield(.start(handsFree: handsFree, focusCounter: focusCounter))
            },
            onPromoteHandsFree: {
                continuation.yield(.promoteHandsFree)
            },
            onFinishCapture: { focusCounter in
                continuation.yield(.finish(focusCounter: focusCounter))
            },
            onAbortCapture: { reason in
                continuation.yield(.abort(reason: reason))
            },
            onRepasteLast: {
                continuation.yield(.repasteLast)
            }
        ))
    }

    func startHotkeyIfPermitted() {
        hotkeyMonitor.setTriggerKey(settings.triggerKey)
        hotkeyMonitor.setTriggerBehavior(settings.triggerBehavior)
        hotkeyMonitor.setRepasteShortcut(settings.repasteLastShortcut)
        if !hotkeyMonitor.isRunning {
            hotkeyActive = hotkeyMonitor.start()
        }
    }

    // MARK: UI State & Menu Bar

    private func handlePhaseChange(_ next: DictationPhase) {
        let wasListening: Bool = {
            if case .listening = self.phase { return true }
            return false
        }()
        previewTask?.cancel()
        previewTask = nil
        noticeDismissTask?.cancel()
        cancelCountdownTask?.cancel()
        cancelCountdownTask = nil
        self.phase = next

        switch next {
        case .listening:
            cancelRecoverySecondsLeft = 0
            noticeCountdownSecondsLeft = 0
            noticeCountdownStart = nil
            noticeCountdownDuration = 0
            lastAudioLevelPushInstant = nil
            if !wasListening {
                startListeningTimer()
                showMicDeviceBadge()
                if settings.playSubtleSounds {
                    soundPlayer.playStart()
                }
            }
            notchController?.present()

        case .transcribing, .polishing:
            stopListeningTimer()
            hideMicDeviceBadge()
            clearLivePreview()
            cancelRecoverySecondsLeft = 0
            noticeCountdownSecondsLeft = 0
            noticeCountdownStart = nil
            noticeCountdownDuration = 0
            notchController?.present()

        case .cancelRecovery(let timeoutSeconds):
            stopListeningTimer()
            hideMicDeviceBadge()
            clearLivePreview()
            let totalSecs = max(1, Int(timeoutSeconds.rounded()))
            cancelRecoverySecondsLeft = totalSecs
            noticeCountdownSecondsLeft = 0
            noticeCountdownStart = Date()
            noticeCountdownDuration = timeoutSeconds
            notchController?.present()
            cancelCountdownTask = Task { @MainActor [weak self] in
                for remaining in stride(from: totalSecs - 1, through: 1, by: -1) {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    if case .cancelRecovery = self.phase {
                        self.cancelRecoverySecondsLeft = remaining
                    } else {
                        return
                    }
                }
            }

        case .notice(let message, let canCopy, let isWarning):
            stopListeningTimer()
            hideMicDeviceBadge()
            cancelRecoverySecondsLeft = 0
            let holdSec: Double
            if message == "Copied" && !canCopy && !isWarning {
                holdSec = 1.2
            } else {
                holdSec = canCopy ? 7.0 : 2.6
            }
            if canCopy {
                let totalSecs = max(1, Int(holdSec.rounded()))
                noticeCountdownSecondsLeft = totalSecs
                noticeCountdownStart = Date()
                noticeCountdownDuration = holdSec
                cancelCountdownTask = Task { @MainActor [weak self] in
                    for remaining in stride(from: totalSecs - 1, through: 1, by: -1) {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self else { return }
                        if case .notice(_, true, _) = self.phase {
                            self.noticeCountdownSecondsLeft = remaining
                        } else {
                            return
                        }
                    }
                }
            } else {
                noticeCountdownSecondsLeft = 0
                noticeCountdownStart = nil
                noticeCountdownDuration = 0
            }
            notchController?.present()
            noticeDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(holdSec))
                guard !Task.isCancelled, let self else { return }
                self.phase = .idle
                self.noticeCountdownSecondsLeft = 0
                self.noticeCountdownStart = nil
                self.noticeCountdownDuration = 0
                self.notchController?.dismiss()
            }

        case .idle:
            stopListeningTimer()
            hideMicDeviceBadge()
            clearLivePreview()
            cancelRecoverySecondsLeft = 0
            noticeCountdownSecondsLeft = 0
            noticeCountdownStart = nil
            noticeCountdownDuration = 0
            lastAudioLevelPushInstant = nil
            levelHistory = Array(repeating: 0, count: 20)
            notchController?.dismiss()
        }
    }

    func updateLivePreview(_ nextText: String) {
        let trimmed = nextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearLivePreview()
            return
        }
        let trimChars = CharacterSet(charactersIn: ".,!?;:\"'()[]{}“”‘’—-")
        let currNorm: [String] = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map { tok in
                let cleaned = String(tok).trimmingCharacters(in: trimChars).lowercased()
                return cleaned.isEmpty ? String(tok).lowercased() : cleaned
            }
        let prevNorm = lastLivePreviewNormalizedWords

        if currNorm == prevNorm {
            livePreviewText = trimmed
            return
        }

        if prevNorm.isEmpty {
            livePreviewBatchStartIndex = 0
        } else {
            // 1. Common prefix match (standard growing transcript)
            var prefixLen = 0
            let limit = min(prevNorm.count, currNorm.count)
            while prefixLen < limit && prevNorm[prefixLen] == currNorm[prefixLen] {
                prefixLen += 1
            }

            if prefixLen > 0 && prefixLen < currNorm.count {
                livePreviewBatchStartIndex = prefixLen
            } else if prefixLen == 0 {
                // 2. Sliding-window overlap match (e.g. rolling tail window during long hands-free dictation)
                var overlap = 0
                let maxK = min(prevNorm.count, currNorm.count)
                if maxK >= 2 {
                    for k in stride(from: maxK, through: 2, by: -1) {
                        if Array(prevNorm.suffix(k)) == Array(currNorm.prefix(k)) {
                            overlap = k
                            break
                        }
                    }
                }
                livePreviewBatchStartIndex = overlap < currNorm.count ? overlap : max(0, currNorm.count - 1)
            } else {
                // Transcript shrank slightly after ASR revision -> keep highlight on final word
                livePreviewBatchStartIndex = max(0, currNorm.count - 1)
            }
        }

        lastLivePreviewNormalizedWords = currNorm
        livePreviewText = trimmed
    }

    func clearLivePreview() {
        livePreviewText = ""
        livePreviewBatchStartIndex = 0
        lastLivePreviewNormalizedWords = []
    }

    private func startListeningTimer() {
        listeningTimerTask?.cancel()
        listeningElapsedSeconds = 0
        let startedAt = ContinuousClock.now
        listeningTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if case .listening = self.phase {
                    let elapsed = startedAt.duration(to: ContinuousClock.now)
                    self.listeningElapsedSeconds = max(0, Int(elapsed.components.seconds))
                } else {
                    return
                }
            }
        }
    }

    private func stopListeningTimer() {
        listeningTimerTask?.cancel()
        listeningTimerTask = nil
        listeningElapsedSeconds = 0
    }

    private func showMicDeviceBadge(deviceName: String? = nil, durationSeconds: Double = 1.8) {
        let resolved = Self.resolveDisplayMicName(
            explicit: deviceName,
            routing: audioRouting,
            fallbackSnapshot: audioRouter.currentSnapshot()
        )
        guard !resolved.isEmpty else { return }
        let label = Self.shortMicBadgeLabel(from: resolved)
        micBadgeTask?.cancel()
        let symbol = Self.micBadgeSymbol(for: resolved, connectedHeadsetName: audioRouting.connectedHeadsetName)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            micBadgeDeviceName = label
            micBadgeSymbolName = symbol
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                micBadgeDeviceName = label
                micBadgeSymbolName = symbol
            }
        }
        micBadgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(durationSeconds))
            guard !Task.isCancelled, let self else { return }
            self.hideMicDeviceBadge()
        }
    }

    private func updateMicDeviceBadgeIfVisible(deviceName: String) {
        guard micBadgeDeviceName != nil else { return }
        let clean = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != "System Default" else { return }
        let label = Self.shortMicBadgeLabel(from: clean)
        guard label != micBadgeDeviceName else { return }
        micBadgeDeviceName = label
        micBadgeSymbolName = Self.micBadgeSymbol(for: clean, connectedHeadsetName: audioRouting.connectedHeadsetName)
    }

    private func hideMicDeviceBadge() {
        micBadgeTask?.cancel()
        micBadgeTask = nil
        guard micBadgeDeviceName != nil else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            micBadgeDeviceName = nil
        } else {
            withAnimation(.easeOut(duration: 0.22)) {
                micBadgeDeviceName = nil
            }
        }
    }

    private static func resolveDisplayMicName(
        explicit: String?,
        routing: AudioRoutingSnapshot,
        fallbackSnapshot: AudioRoutingSnapshot
    ) -> String {
        for candidate in [explicit, routing.activeInputName, fallbackSnapshot.activeInputName] {
            let trimmed = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "System Default" {
                return trimmed
            }
        }
        return "Microphone"
    }

    static func shortMicBadgeLabel(from raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Microphone" }
        if let range = name.range(of: #"^[^'’]{1,24}['’]s\s+"#, options: .regularExpression) {
            let stripped = String(name[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                name = stripped
            }
        }
        if name.hasSuffix(" Microphone") && name.count > 16 {
            name = String(name.dropLast(" Microphone".count)) + " Mic"
        }
        return name
    }

    static func micBadgeSymbol(for deviceName: String, connectedHeadsetName: String?) -> String {
        let lower = deviceName.lowercased()
        if lower.contains("airpods") {
            if lower.contains("max") { return "airpodsmax" }
            if lower.contains("pro") { return "airpodspro" }
            return "airpods.gen3"
        }
        if lower.contains("beats") || lower.contains("headphone") || lower.contains("buds") {
            return "headphones"
        }
        if let headset = connectedHeadsetName, !headset.isEmpty, deviceName == headset {
            return "headphones"
        }
        return "mic.fill"
    }

    private func pushAudioLevel(_ level: Float) {
        // Cap SwiftUI redraws to ~30 Hz during recording for battery efficiency.
        let now = ContinuousClock.now
        if let last = lastAudioLevelPushInstant, last.duration(to: now) < .milliseconds(33) {
            return
        }
        lastAudioLevelPushInstant = now
        if levelHistory.count >= 20 {
            levelHistory.removeFirst()
        }
        levelHistory.append(max(0, min(1, level)))
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Scribe")
            img?.isTemplate = true
            button.image = img
        }
        self.statusItem = item
        rebuildMenu()
    }

    func rebuildMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        menu.delegate = self

        if !permissions.allGranted {
            let permItem = NSMenuItem(title: "Finish setup…", action: #selector(openSettingsFromMenu), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        let statusTitle: String
        if !permissions.allGranted {
            statusTitle = "Needs permissions"
        } else if !hotkeyActive {
            statusTitle = "Hotkey inactive"
        } else if isWarmingModel {
            statusTitle = "Getting ready…"
        } else {
            statusTitle = "Ready to dictate"
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        if permissions.allGranted && !hotkeyActive {
            let restartItem = NSMenuItem(title: "Restart hotkey listener", action: #selector(restartHotkey), keyEquivalent: "")
            restartItem.target = self
            menu.addItem(restartItem)
        }

        let triggerHint = settings.triggerBehavior == .tapToToggle
            ? "Press \(settings.triggerKey.displayName) to start / stop"
            : "Hold \(settings.triggerKey.displayName) to talk"
        let triggerEntry = NSMenuItem(title: triggerHint, action: nil, keyEquivalent: "")
        triggerEntry.isEnabled = false
        menu.addItem(triggerEntry)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: "Copy last dictation", action: #selector(copyLastFromMenu), keyEquivalent: "")
        copyItem.target = self
        if let latest = history.first {
            let trimmed = latest.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : trimmed
            copyItem.subtitle = "“\(preview)”"
            copyItem.isEnabled = true
        } else {
            copyItem.isEnabled = false
        }
        menu.addItem(copyItem)

        if settings.speechEngine == .whisperFallback {
            let backupItem = NSMenuItem(title: "Using backup model", action: nil, keyEquivalent: "")
            backupItem.isEnabled = false
            menu.addItem(backupItem)
        }

        let modelMenu = NSMenu()
        let modelChoices: [(SpeechEngineMode, String)] = [
            (.cohere2B, "Most accurate"),
            (.cohereNano, "Fastest")
        ]
        for (mode, title) in modelChoices {
            let mi = NSMenuItem(title: title, action: #selector(selectEngineFromMenu(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mode.rawValue
            mi.state = (settings.speechEngine == mode) ? .on : .off
            modelMenu.addItem(mi)
        }
        let modelParent = NSMenuItem(title: "Speech model", action: nil, keyEquivalent: "")
        modelParent.submenu = modelMenu
        menu.addItem(modelParent)

        let micMenu = NSMenu()
        let activeMicHeader = NSMenuItem(title: "Active: \(audioRouting.activeInputName)", action: nil, keyEquivalent: "")
        activeMicHeader.isEnabled = false
        micMenu.addItem(activeMicHeader)
        micMenu.addItem(.separator())
        for mode in MicrophoneRoutingMode.allCases {
            let mi = NSMenuItem(title: mode.displayName, action: #selector(selectMicRoutingFromMenu(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mode.rawValue
            mi.state = (settings.microphoneRouting == mode) ? .on : .off
            micMenu.addItem(mi)
        }
        let micParent = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        micParent.submenu = micMenu
        menu.addItem(micParent)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Open Scribe…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit Scribe", action: #selector(quitFromMenu), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        _ = permissionsMonitor.refresh()
    }

    @objc private func selectEngineFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = SpeechEngineMode(rawValue: raw) else { return }
        switchEngine(mode)
    }

    @objc private func selectMicRoutingFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = MicrophoneRoutingMode(rawValue: raw) else { return }
        settings.microphoneRouting = mode
        saveSettings()
    }

    @objc private func copyLastFromMenu() {
        copyLastDictation()
    }

    @objc private func openSettingsFromMenu() {
        showSettingsWindow()
    }

    @objc func restartHotkey() {
        hotkeyActive = hotkeyMonitor.ensureTapEnabled()
        rebuildMenu()
    }

    @objc private func quitFromMenu() {
        if let onRequestExplicitQuit {
            onRequestExplicitQuit()
        } else {
            shutdownSynchronously()
            NSApp.terminate(nil)
        }
    }

    func closeSettingsWindowKeepRunning() {
        if let win = settingsWindow {
            win.close()
        } else if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func showSettingsWindow() {
        _ = permissionsMonitor.refresh()
        permissionsMonitor.startPollingWhileVisible()

        if let win = settingsWindow {
            let needsPolicySwitch = NSApp.activationPolicy() != .regular
            if needsPolicySwitch {
                NSApp.setActivationPolicy(.regular)
            }
            win.level = .normal
            win.collectionBehavior = []
            win.tabbingMode = .disallowed
            win.hidesOnDeactivate = false
            if needsPolicySwitch {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let current = self?.settingsWindow else { return }
                    current.deminiaturize(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    current.makeKeyAndOrderFront(nil)
                }
            } else {
                win.deminiaturize(nil)
                NSApp.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
            }
            return
        }

        guard !isOpeningSettingsWindow else { return }
        isOpeningSettingsWindow = true

        // Switch activation policy to `.regular` BEFORE constructing and ordering the NSWindow so
        // macOS WindowServer & Stage Manager treat it as an ordinary desktop window.
        // Leave `collectionBehavior` at the standard AppKit default (`[]`)—never set `.moveToActiveSpace`
        // or manual `.primary` flags, which fight Stage Manager's workspace grouping and cause random swaps.
        let needsPolicySwitch = NSApp.activationPolicy() != .regular
        if needsPolicySwitch {
            NSApp.setActivationPolicy(.regular)
        }

        let createAndShow: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.isOpeningSettingsWindow = false
            if let existing = self.settingsWindow {
                existing.deminiaturize(nil)
                NSApp.activate(ignoringOtherApps: true)
                existing.makeKeyAndOrderFront(nil)
                return
            }
            let view = SettingsWindowView(controller: self)
            let host = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: host)
            Self.applyCompanionWindowChrome(win)
            win.setContentSize(NSSize(width: 1040, height: 720))
            win.level = .normal
            win.collectionBehavior = []
            win.tabbingMode = .disallowed
            win.hidesOnDeactivate = false
            win.center()
            win.isReleasedWhenClosed = false
            win.delegate = self
            self.settingsWindow = win

            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            DiagnosticLogger.shared.info("window", "settings.opened")
        }

        if needsPolicySwitch {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                createAndShow()
            }
        } else {
            createAndShow()
        }
    }

    /// The sidebar fills the titlebar. Both columns reserve space above their first controls.
    static func applyCompanionWindowChrome(_ win: NSWindow) {
        win.title = "Scribe"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.toolbar = nil
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.backgroundColor = .windowBackgroundColor
        win.minSize = NSSize(width: 900, height: 600)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            DiagnosticLogger.shared.info("window", "settings.miniaturized")
        }
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            permissionsMonitor.stopPolling()
            DiagnosticLogger.shared.info("window", "settings.closed")
            // Release the window cleanly on close so reopening always creates a fresh .regular-policy
            // window cleanly registered with Stage Manager, and zero SwiftUI memory stays alive at idle.
            settingsWindow?.delegate = nil
            settingsWindow = nil
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: Programmatic Smoke Hooks (Tier 3 Verification)

    /// Renders offscreen Retina PNG screenshots of the companion window tabs and pill states for visual QA.
    /// Uses strictly in-memory sample state and never mutates the user's on-disk config or history.
    func runSmokeScreenshotRender(outputDir: String) async -> Bool {
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        // Populate realistic in-memory sample data (never saved to disk)
        let now = Date()
        self.permissions = PermissionsSnapshot(microphone: true, accessibility: true, inputMonitoring: true)
        self.isModelWarm = true
        self.hotkeyActive = true
        self.isWarmingModel = false
        self.lastMicStartupMs = 34.0
        self.audioRouting = AudioRoutingSnapshot(
            activeInputName: "AirPods Pro",
            activeInputDeviceID: 1,
            connectedHeadsetName: "AirPods Pro",
            headsetSampleRateHz: 48_000,
            highStereoState: .active48kHz(instantMic: true),
            isStandaloneAirbandRunning: false,
            usingBuiltInFallbackForAirPods: false
        )
        self.history = [
            HistoryEntry(
                createdAt: now.addingTimeInterval(-180),
                appName: "Slack",
                bundleIdentifier: "com.tinyspeck.slackmacgap",
                profile: .casual,
                rawText: "let's move the sync to thursday at three and send the deck before then",
                finalText: "Let's move the sync to Thursday at 3 and send the deck before then.",
                engineUsed: .cohere2B,
                sttMs: 74,
                cleanupMs: 2,
                totalMs: 142,
                speechDurationMs: 5_200,
                insertedDirectly: true
            ),
            HistoryEntry(
                createdAt: now.addingTimeInterval(-1200),
                appName: "Mail",
                bundleIdentifier: "com.apple.mail",
                profile: .professional,
                rawText: "thanks for sending the numbers over I'll review them this afternoon and follow up with everyone before five",
                finalText: "Thanks for sending the numbers over. I'll review them this afternoon and follow up with everyone before 5.",
                engineUsed: .cohere2B,
                sttMs: 81,
                cleanupMs: 3,
                totalMs: 165,
                speechDurationMs: 7_400,
                insertedDirectly: false
            ),
            HistoryEntry(
                createdAt: now.addingTimeInterval(-3600),
                appName: "VS Code",
                bundleIdentifier: "com.microsoft.VSCode",
                profile: .code,
                rawText: "refactor the CoreAudio listener token so disconnect events release cleanly",
                finalText: "Refactor the CoreAudio listener token so disconnect events release cleanly.",
                engineUsed: .cohere2B,
                sttMs: 68,
                cleanupMs: 2,
                totalMs: 128,
                speechDurationMs: 4_300,
                insertedDirectly: true
            ),
            HistoryEntry(
                createdAt: now.addingTimeInterval(-86_400 - 1400),
                appName: "Notes",
                bundleIdentifier: "com.apple.Notes",
                profile: .professional,
                rawText: "remember to pick up coffee beans on the way back and prep the quarterly slides for tomorrow morning",
                finalText: "Remember to pick up coffee beans on the way back and prep the quarterly slides for tomorrow morning.",
                engineUsed: .cohereNano,
                sttMs: 41,
                cleanupMs: 1,
                totalMs: 96,
                speechDurationMs: 6_800,
                insertedDirectly: true
            ),
            HistoryEntry(
                createdAt: now.addingTimeInterval(-86_400 * 2 - 2200),
                appName: "Messages",
                bundleIdentifier: "com.apple.MobileSMS",
                profile: .casual,
                rawText: "heading over in ten minutes see you at the front entrance",
                finalText: "Heading over in 10 minutes, see you at the front entrance.",
                engineUsed: .cohere2B,
                sttMs: 72,
                cleanupMs: 2,
                totalMs: 134,
                speechDurationMs: 4_100,
                insertedDirectly: true
            ),
            HistoryEntry(
                createdAt: now.addingTimeInterval(-86_400 * 3 - 5400),
                appName: "Mail",
                bundleIdentifier: "com.apple.mail",
                profile: .professional,
                rawText: "let's lock in Tuesday morning at ten for the design walkthrough and share the updated prototype link ahead of time",
                finalText: "Let's lock in Tuesday morning at 10 for the design walkthrough and share the updated prototype link ahead of time.",
                engineUsed: .cohere2B,
                sttMs: 79,
                cleanupMs: 3,
                totalMs: 151,
                speechDurationMs: 8_100,
                insertedDirectly: true
            )
        ]
        self.dictionary = [
            DictionaryEntry(spoken: "t three code", replacement: "T3 Code"),
            DictionaryEntry(spoken: "whisper flow", replacement: "Wispr Flow"),
            DictionaryEntry(spoken: "minute desk", replacement: "Minute Desk")
        ]
        self.snippets = [
            SnippetEntry(trigger: "my email", expansion: "me@example.com"),
            SnippetEntry(trigger: "calendar link", expansion: "https://example.com/calendar")
        ]

        func renderWindow(
            tab: SettingsTab,
            dictSegment: DictionarySegment = .words,
            section: SettingsWindowView.SettingsSection = .dictation,
            guide: Bool = false,
            dark: Bool = false,
            missingPerms: Bool = false,
            width: CGFloat = 1040,
            height: CGFloat = 720,
            filename: String
        ) async {
            self.permissions = missingPerms
                ? PermissionsSnapshot(microphone: true, accessibility: false, inputMonitoring: false)
                : PermissionsSnapshot(microphone: true, accessibility: true, inputMonitoring: true)
            let root = SettingsWindowView(
                controller: self,
                initialTab: tab,
                initialDictionarySegment: dictSegment,
                initialSettingsSection: section,
                initialStyleGuide: guide
            )
            let host = NSHostingController(rootView: root)
            let win = UnconstrainedSnapshotWindow(contentViewController: host)
            Self.applyCompanionWindowChrome(win)
            win.setContentSize(NSSize(width: width, height: height))
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            win.orderFrontRegardless()
            win.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(160))
            win.displayIfNeeded()

            if let targetView = win.contentView?.superview ?? win.contentView,
               let rep = targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds) {
                targetView.cacheDisplay(in: targetView.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: dirURL.appendingPathComponent(filename))
                }
            }
            win.orderOut(nil)
            win.close()
        }

        // Default 1040 x 720 companion window, light + dark
        for tab in [SettingsTab.history, .usage, .localAI, .settings] {
            let slug = tab == .localAI ? "local_ai" : tab.rawValue.lowercased()
            await renderWindow(tab: tab, filename: "window_\(slug)_light.png")
            await renderWindow(tab: tab, dark: true, filename: "window_\(slug)_dark.png")
        }
        await renderWindow(tab: .dictionary, filename: "window_dictionary_light.png")
        await renderWindow(tab: .styles, filename: "window_app_styles_light.png")
        await renderWindow(tab: .styles, dark: true, filename: "window_app_styles_dark.png")
        await renderWindow(tab: .styles, guide: true, filename: "window_style_guide_light.png")
        await renderWindow(tab: .dictionary, dictSegment: .snippets, dark: true, filename: "window_snippets_dark.png")
        await renderWindow(tab: .settings, section: .indicator, filename: "window_indicator_light.png")
        await renderWindow(tab: .settings, section: .audio, dark: true, filename: "window_audio_dark.png")
        await renderWindow(tab: .settings, section: .general, filename: "window_general_light.png")
        await renderWindow(tab: .settings, missingPerms: true, width: 900, height: 600, filename: "window_settings_missing_perms_light.png")
        await renderWindow(tab: .history, width: 900, height: 600, filename: "window_history_small_light.png")

        // Render Pill gallery showcasing Standard & Compact + Timer + Bottom Capsule + 7s Cancel Undo/Copy
        let pillGallery = VStack(alignment: .leading, spacing: 20) {
            pillPreviewBlock(
                label: "Notch (Standard) — Listening + timer",
                geometry: NotchGeometry(hasNotch: true, isFloatingCapsule: false, isCompact: false, notchWidth: 184, notchHeight: 34, topMargin: 0),
                phase: .compact,
                hasDrawer: false,
                dictPhase: .listening(handsFree: false),
                levels: [0.18, 0.35, 0.62, 0.88, 0.54, 0.28, 0.72, 0.92, 0.46],
                elapsed: 14
            )
            pillPreviewBlock(
                label: "Bottom Capsule (Standard, 228 px) — Wide 18-bar wave + long timer",
                geometry: NotchGeometry(hasNotch: false, isFloatingCapsule: true, isBottomAnchored: false, isCompact: false, notchWidth: 0, notchHeight: 36, topMargin: 0),
                phase: .compact,
                hasDrawer: false,
                dictPhase: .listening(handsFree: false),
                levels: [0.14, 0.28, 0.52, 0.84, 0.62, 0.34, 0.72, 0.94, 0.68, 0.42, 0.24, 0.56, 0.88, 0.74, 0.46, 0.82, 0.64, 0.38],
                elapsed: 2712
            )
            pillPreviewBlock(
                label: "Bottom Capsule (Standard, 228 px) — Wide 13-bar Transcribing wave",
                geometry: NotchGeometry(hasNotch: false, isFloatingCapsule: true, isBottomAnchored: false, isCompact: false, notchWidth: 0, notchHeight: 36, topMargin: 0),
                phase: .compact,
                hasDrawer: false,
                dictPhase: .transcribing,
                levels: Array(repeating: 0, count: 18),
                elapsed: 0
            )
            pillPreviewBlock(
                label: "Bottom Capsule (Compact, 174 px) — Wide 14-bar wave + timer",
                geometry: NotchGeometry(hasNotch: false, isFloatingCapsule: true, isBottomAnchored: false, isCompact: true, notchWidth: 0, notchHeight: 30, topMargin: 0),
                phase: .compact,
                hasDrawer: false,
                dictPhase: .listening(handsFree: false),
                levels: [0.20, 0.44, 0.76, 0.58, 0.32, 0.82, 0.64, 0.48, 0.90, 0.62, 0.36, 0.72, 0.86, 0.52],
                elapsed: 83
            )
            pillPreviewBlock(
                label: "Bottom Capsule (Compact) — Live clickable word preview",
                geometry: NotchGeometry(hasNotch: false, isFloatingCapsule: true, isBottomAnchored: true, isCompact: true, notchWidth: 0, notchHeight: 30, topMargin: 0),
                phase: .compact,
                hasDrawer: false,
                hasLivePreview: true,
                livePreviewText: "Let's move the sync to Thursday and send Scribe notes",
                dictPhase: .listening(handsFree: false),
                levels: [0.20, 0.44, 0.76, 0.58, 0.32, 0.82, 0.64, 0.48, 0.90, 0.62, 0.36, 0.72, 0.86, 0.52],
                elapsed: 12
            )
            pillPreviewBlock(
                label: "7-Second Cancel Recovery — Undo & Copy",
                geometry: NotchGeometry(hasNotch: false, isFloatingCapsule: true, isBottomAnchored: false, isCompact: false, notchWidth: 0, notchHeight: 36, topMargin: 0),
                phase: .expanded,
                hasDrawer: true,
                dictPhase: .cancelRecovery(timeoutSeconds: 7),
                levels: Array(repeating: 0, count: 9),
                elapsed: 0,
                cancelCountdown: 6
            )
        }
        .padding(28)
        .frame(width: 520)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.88, alpha: 1.0)))

        let renderer = ImageRenderer(content: pillGallery)
        renderer.scale = 2.0
        if let cgImage = renderer.cgImage {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dirURL.appendingPathComponent("pill_gallery_v2.png"))
            }
        }

        print("{\"screenshots_dir\":\"\(outputDir)\",\"passed\":true}")
        fflush(stdout)
        return true
    }

    @ViewBuilder
    private func pillPreviewBlock(
        label: String,
        geometry: NotchGeometry,
        phase: NotchPillModel.Phase,
        hasDrawer: Bool,
        hasLivePreview: Bool = false,
        livePreviewText: String = "",
        dictPhase: DictationPhase,
        levels: [Float],
        elapsed: Int = 0,
        cancelCountdown: Int = 0
    ) -> some View {
        let previewModel = NotchPillModel()
        let _ = {
            previewModel.geometry = geometry
            previewModel.phase = phase
            previewModel.hasNoticeDrawer = hasDrawer
            previewModel.hasLivePreview = hasLivePreview
            previewModel.contentOpacity = 1.0
        }()
        let previewController = AppController(ownsPIDFile: false)
        let _ = {
            previewController.phase = dictPhase
            previewController.livePreviewText = livePreviewText
            previewController.levelHistory = levels
            previewController.listeningElapsedSeconds = elapsed
            previewController.cancelRecoverySecondsLeft = cancelCountdown
        }()

        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Color.black.opacity(0.65))
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.55))
                CadencePillView(controller: previewController, model: previewModel, onHover: { _ in }, enablePointerSensor: false)
                    .padding(.top, geometry.isFloatingCapsule ? 10 : 0)
            }
            .frame(width: 464, height: (phase == .expanded || hasDrawer || hasLivePreview) ? 114 : 58)
            .clipped()
        }
    }

    func runSmokePillMode() {
        let pill = NotchPillController(controller: self)
        self.notchController = pill
        let beforePID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        self.phase = .listening(handsFree: false)
        pill.present()

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            let afterPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            // A hidden launch can preserve keyboard focus while suppressing the entire pill.
            guard pill.isOnScreen, pill.currentPillCocoaRect() != nil else {
                print("{\"pill_visible\":false,\"focus_preserved\":\(beforePID == afterPID)}")
                fflush(stdout)
                exit(1)
            }
            // Start helper so SIGTERM / SIGKILL teardown checks verify stt.pid removal & 0 orphan PIDs
            _ = try? await cohereServer.ensureRunning()
            let helperPID = await cohereServer.runningPID ?? 0
            let json = "{\"before_pid\":\(beforePID),\"after_pid\":\(afterPID),\"focus_preserved\":\(beforePID == afterPID),\"pill_visible\":true,\"helper_pid\":\(helperPID)}"
            print(json)
            fflush(stdout)
        }
    }

    /// Real end-to-end secure-field check: opens an in-process NSWindow hosting a REAL `NSSecureTextField`,
    /// focuses it, runs the REAL `AXContextReader` + `DictationOrchestrator` + isolated `ClipboardTextInserter`,
    /// and asserts real AX `AXSecureTextField` detection with 0 paste, 0 clipboard writes, and 0 History rows.
    func runSmokeSecureFieldCheck() async -> Bool {
        guard AXIsProcessTrusted() else {
            print("{\"error\":\"AXIsProcessTrusted is false; cannot verify real AXSecureTextField detection\",\"passed\":false}")
            fflush(stdout)
            return false
        }

        // Open and focus a real NSSecureTextField window
        let win = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 340, height: 96),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Cadence Secure Field Smoke Test"
        let secureField = NSSecureTextField(frame: NSRect(x: 20, y: 32, width: 300, height: 28))
        secureField.placeholderString = "Password"
        win.contentView?.addSubview(secureField)

        NSApp.setActivationPolicy(.regular)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.makeFirstResponder(secureField)
        defer {
            win.orderOut(nil)
            win.close()
        }

        try? await Task.sleep(for: .milliseconds(220))

        // First verify BOTH:
        // (a) Real AXContextReader detects secure state (via IsSecureEventInputEnabled on real focused NSSecureTextField), AND
        // (b) Direct AX element inspection confirms AXSubrole == AXSecureTextField classified by AXContextReader.isSecureAXElement!
        let realAX = AXContextReader()
        let directCtx = await realAX.captureKeyDownContext()
        await realAX.releaseToken(directCtx.focusToken)

        var directAXRole = ""
        var directAXSubrole = ""
        var axElement = AXUIElementCreateApplication(getpid())
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedObj = focusedRef,
           CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            axElement = (focusedObj as! AXUIElement)
            var roleVal: CFTypeRef?
            var subVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &roleVal) == .success {
                directAXRole = (roleVal as? String) ?? ""
            }
            if AXUIElementCopyAttributeValue(axElement, kAXSubroleAttribute as CFString, &subVal) == .success {
                directAXSubrole = (subVal as? String) ?? ""
            }
        }
        let axRoleClassifiedSecure = AXContextReader.isSecureAXElement(
            role: directAXRole.isEmpty ? nil : directAXRole,
            subrole: directAXSubrole.isEmpty ? nil : directAXSubrole,
            roleDescription: nil
        )
        let secureReasonMsg = directCtx.secureReason?.userMessage ?? ""
        let globalOrAXDetected = (directCtx.secureReason != nil)

        // Now run the full DictationOrchestrator against the real AXContextReader & isolated pasteboard
        let testPB = NSPasteboard.withUniqueName()
        defer { testPB.releaseGlobally() }
        testPB.clearContents()
        testPB.setString("ORIGINAL_CLIPBOARD_SECRET", forType: .string)

        let isolatedInserter = ClipboardTextInserter(pasteboard: testPB, postPasteAction: {})
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("cadence_secure_smoke_\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let tempHistory = try? HistoryStore(dbURL: tempDB)

        let stubAudio = StaticFixtureAudioSource(samples: Self.makeSyntheticTone(seconds: 0.4))
        let stubSTT = StaticSpeechEngine(output: "my secret password")

        let orch = DictationOrchestrator(
            speechEngine: stubSTT,
            audioSource: stubAudio,
            contextReader: realAX,
            textInserter: isolatedInserter,
            historyStore: tempHistory
        )

        await orch.beginCapture(handsFree: false, currentFocusCounter: 0)
        let entry = await orch.finishCapture(currentFocusCounter: 0)
        let histCount = (try? await tempHistory?.count()) ?? -1
        let pbStillIntact = testPB.string(forType: .string) == "ORIGINAL_CLIPBOARD_SECRET"
        let passed = (globalOrAXDetected && axRoleClassifiedSecure && entry == nil && histCount == 0 && pbStillIntact)

        print("{\"detected_role\":\"\(directAXRole)\",\"detected_subrole\":\"\(directAXSubrole)\",\"ax_role_classified_secure\":\(axRoleClassifiedSecure),\"secure_reason\":\"\(secureReasonMsg)\",\"secure_blocked\":\(entry == nil),\"history_rows\":\(histCount),\"clipboard_intact\":\(pbStillIntact),\"passed\":\(passed)}")
        fflush(stdout)
        return passed
    }

    /// Real end-to-end signed-app insertion smoke test: transcribes real speech with Cohere 2B -> CleanupPipeline ->
    /// real `AXContextReader` -> real `ClipboardTextInserter` (`Cmd+V` into a real focused editable view) ->
    /// verifies delivered text AND exact multi-UTI clipboard restoration AND release-to-visible-insertion latency!
    func runSmokeInsertCheck(target: String, fixturePath: String?, runs: Int) async -> Bool {
        guard AXIsProcessTrusted() else {
            print("{\"error\":\"Accessibility permission (AXIsProcessTrusted) not granted for smoke-insert\",\"passed\":false}")
            fflush(stdout)
            return false
        }

        let phrase = "Cadence local dictation verified end to end."
        let expectedKeywords = ["cadence", "dictation", "verified"]
        let samples: [Float]
        if let fixturePath, let loaded = Self.loadWAV16k(path: fixturePath) {
            samples = loaded
        } else if let synthesized = Self.synthesizeSpeechPCM16k(phrase: phrase) {
            samples = synthesized
        } else {
            print("{\"error\":\"Failed to synthesize speech fixture\",\"passed\":false}")
            fflush(stdout)
            return false
        }

        // Back up user's actual NSPasteboard.general items and ALWAYS restore them when finished
        let userBackup = Self.snapshotGeneralPasteboard()
        defer { Self.restoreGeneralPasteboard(userBackup) }

        let sentinelText = "CADENCE_SMOKE_SENTINEL_\(UUID().uuidString)"
        let sentinelPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xCA, 0xDE])

        // Open a real focused editable NSTextView window inside the signed app (or a dedicated owned TextEdit doc for --target textedit)
        var testWin: NSWindow?
        var textView: NSTextView?
        var ownedTextEditDocName: String?
        let useTextEdit = (target.lowercased() == "textedit")

        if useTextEdit {
            let openScript = """
            tell application "TextEdit"
                activate
                set newDoc to make new document
                return name of newDoc
            end tell
            """
            guard let docName = Self.runAppleScript(openScript)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !docName.isEmpty else {
                print("{\"error\":\"Failed to open TextEdit document via AppleScript\",\"passed\":false}")
                fflush(stdout)
                return false
            }
            ownedTextEditDocName = docName
            try? await Task.sleep(for: .milliseconds(400))
        } else {
            let win = NSWindow(
                contentRect: NSRect(x: 220, y: 220, width: 480, height: 180),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.title = "Cadence Insertion Smoke Target"
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 180))
            tv.isEditable = true
            tv.isRichText = false
            win.contentView = tv
            NSApp.setActivationPolicy(.regular)
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            win.makeFirstResponder(tv)
            testWin = win
            textView = tv
            try? await Task.sleep(for: .milliseconds(250))
        }

        defer {
            if let docName = ownedTextEditDocName {
                let esc = Self.escapeAppleScriptString(docName)
                _ = Self.runAppleScript("tell application \"TextEdit\" to if exists document \"\(esc)\" then close document \"\(esc)\" saving no")
            } else {
                testWin?.orderOut(nil)
                testWin?.close()
            }
        }

        let realAX = AXContextReader()
        let realInserter = ClipboardTextInserter(
            pasteboard: .general,
            timing: ClipboardTextInserter.TimingConfig(
                postReadRestoreFloorMs: 120,
                earlyReadRestoreFloorMs: 250,
                vmRestoreFloorMs: 400,
                unreadTimeoutMs: 1500
            )
        )

        do {
            try await cohereServer.warm(mode: .cohere2B, language: "en")
            var timings: [Double] = []
            var allInsertedOK = true
            var allClipboardOK = true
            var lastDeliveredText = ""

            for i in 0..<max(1, runs) {
                // Reset ONLY our owned document & seed sentinel multi-UTI clipboard
                if let docName = ownedTextEditDocName {
                    let esc = Self.escapeAppleScriptString(docName)
                    let prepScript = """
                    tell application "TextEdit"
                        if not (exists document "\(esc)") then error "Owned smoke document closed"
                        set text of document "\(esc)" to ""
                        if exists window "\(esc)" then set index of window "\(esc)" to 1
                        activate
                    end tell
                    """
                    guard Self.runAppleScript(prepScript) != nil else {
                        allInsertedOK = false
                        break
                    }
                } else {
                    textView?.string = ""
                    if let testWin, let textView {
                        testWin.makeKeyAndOrderFront(nil)
                        NSApp.activate(ignoringOtherApps: true)
                        testWin.makeFirstResponder(textView)
                    }
                }
                try? await Task.sleep(for: .milliseconds(80))

                let seedItem = NSPasteboardItem()
                seedItem.setString(sentinelText, forType: .string)
                seedItem.setData(sentinelPNG, forType: .png)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([seedItem])

                let ctx = await realAX.captureKeyDownContext()
                let t0 = ContinuousClock.now
                let res = try await cohereServer.transcribe(
                    pcm16k: samples,
                    mode: .cohere2B,
                    language: "en",
                    transcriptMode: .clean,
                    vocabularyHints: ["Cadence"],
                    requestId: "smoke-insert-\(i)"
                )
                let cleaned = await CleanupPipeline.run(
                    rawTranscript: res.text,
                    profile: .casual,
                    context: ctx,
                    dictionary: [DictionaryEntry(spoken: "cadence", replacement: "Cadence")],
                    snippets: [],
                    allowSpokenPunctuation: true,
                    enableStageB: false,
                    stageBClient: nil
                )
                let verify = await realAX.verifyPreInsertTarget(initial: ctx, focusInteractionDelta: 0)
                await realAX.releaseToken(ctx.focusToken)
                guard case .verified = verify else {
                    allInsertedOK = false
                    break
                }

                let outcome = await realInserter.insert(text: cleaned.finalText, target: ctx)
                // Pump run loop briefly so NSTextView / TextEdit finishes processing Cmd+V
                try? await Task.sleep(for: .milliseconds(40))
                let d = t0.duration(to: ContinuousClock.now)
                let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
                timings.append(ms)

                // Read back the actual text delivered into ONLY our owned target control
                let delivered: String
                if let docName = ownedTextEditDocName {
                    let esc = Self.escapeAppleScriptString(docName)
                    delivered = (Self.runAppleScript("tell application \"TextEdit\" to get text of document \"\(esc)\"") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    delivered = (textView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                lastDeliveredText = delivered
                let lowerDelivered = delivered.lowercased()
                let keywordsPresent = expectedKeywords.allSatisfy { lowerDelivered.contains($0) }
                if outcome != .inserted || !keywordsPresent {
                    allInsertedOK = false
                }

                // Wait for clipboard restore and assert exact multi-UTI preservation
                await realInserter.waitForPendingRestoreToFinish()
                let pbText = NSPasteboard.general.string(forType: .string)
                let pbPNG = NSPasteboard.general.data(forType: .png)
                if pbText != sentinelText || pbPNG != sentinelPNG {
                    allClipboardOK = false
                }
            }

            let sorted = timings.sorted()
            let p50 = sorted.isEmpty ? 9999.0 : sorted[sorted.count / 2]
            let passed = allInsertedOK && allClipboardOK && p50 < 400.0
            let escapedText = lastDeliveredText.replacingOccurrences(of: "\"", with: "\\\"")
            print("{\"target\":\"\(target)\",\"runs\":\(runs),\"p50_ms\":\(String(format: "%.1f", p50)),\"delivered_text\":\"\(escapedText)\",\"insertion_verified\":\(allInsertedOK),\"clipboard_restored\":\(allClipboardOK),\"passed\":\(passed)}")
            fflush(stdout)
            return passed
        } catch {
            print("{\"error\":\"\(error.localizedDescription)\",\"passed\":false}")
            fflush(stdout)
            return false
        }
    }

    private static func snapshotGeneralPasteboard() -> [[(NSPasteboard.PasteboardType, Data)]] {
        guard let items = NSPasteboard.general.pasteboardItems else { return [] }
        return items.map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
    }

    private static func restoreGeneralPasteboard(_ snap: [[(NSPasteboard.PasteboardType, Data)]]) {
        NSPasteboard.general.clearContents()
        guard !snap.isEmpty else { return }
        let objs: [NSPasteboardItem] = snap.map { pairs in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        _ = NSPasteboard.general.writeObjects(objs)
    }

    private static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func runAppleScript(_ source: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        } catch {
            return nil
        }
    }

    private static func synthesizeSpeechPCM16k(phrase: String) -> [Float]? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cadence_say_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", tmp.path, "--data-format=LEI16@16000", phrase]
        try? p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return loadWAV16k(path: tmp.path)
    }

    private static func makeSyntheticTone(seconds: Double) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { i in
            let t = Double(i) / 16_000.0
            return Float(0.2 * sin(2.0 * Double.pi * 440.0 * t))
        }
    }

    private static func loadWAV16k(path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let frameCount = AVAudioFrameCount(file.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else { return nil }
        try? file.read(into: buf)
        guard let ch = buf.floatChannelData?[0] else { return nil }
        let raw = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
        return AudioConditioner.condition16k(raw, inputSampleRate: file.processingFormat.sampleRate)
    }
}

private struct StaticFixtureAudioSource: AudioInputSource {
    let samples: [Float]
    func startCapture(onSamples: @escaping @Sendable ([Float]) -> Void, onLevel: @escaping @Sendable (Float) -> Void) async throws -> Double {
        onSamples(samples)
        return 1.0
    }
    func stopCapture() async -> [Float] { [] }
    func abortCapture() async {}
}

private struct StaticSpeechEngine: SpeechEngine {
    let output: String
    func warm(mode: SpeechEngineMode, language: String) async throws {}
    func transcribe(pcm16k: [Float], mode: SpeechEngineMode, language: String, transcriptMode: TranscriptMode, vocabularyHints: [String], requestId: String) async throws -> TranscriptionResult {
        TranscriptionResult(text: output, engineUsed: mode, elapsedMs: 10)
    }
    func cancel(requestId: String) async {}
    func unload() async {}
}

/// Offscreen snapshot window that skips screen-height clamping so full-length tabs render for visual QA.
private final class UnconstrainedSnapshotWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
