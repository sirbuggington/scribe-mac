import Foundation
import Darwin
import AppKit
import AVFoundation
import ApplicationServices
import FlowCore
import FlowRuntime
import FlowMac

@main
struct CadenceCLI {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            exit(0)
        }

        switch cmd {
        case "status":
            runStatus()
        case "setup-stt":
            let ok = runSetupSTT()
            exit(ok ? 0 : 1)
        case "transcribe":
            let ok = await runTranscribe(args: Array(args.dropFirst()))
            exit(ok ? 0 : 1)
        case "benchmark":
            let ok = await runBenchmark(args: Array(args.dropFirst()))
            exit(ok ? 0 : 1)
        case "smoke-insert":
            let ok = await runSmokeInsert(args: Array(args.dropFirst()))
            exit(ok ? 0 : 1)
        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            printUsage()
            exit(2)
        }
    }

    static func printUsage() {
        print("""
        cadencectl — Cadence local dictation CLI

        Commands:
          status                                    Inspect local STT assets, runtimes & permissions
          setup-stt                                 Bootstrap standalone Cadence Python MLX venv
          transcribe --wav <path> [--mode 2b|nano|whisper]
          benchmark [--runs 5]                      Offline 3-engine accuracy + warm latency + RSS check
          smoke-insert --target textedit|terminal [--runs 10]
        """)
    }

    static func runStatus() {
        let paths = CadencePaths()
        let assets = RuntimeAssets.inspect(paths: paths)
        let ax = AXIsProcessTrusted()
        let payload: [String: Any] = [
            "python_path": assets.pythonPath ?? "",
            "stt_script": assets.sttScriptPath ?? "",
            "llama_supervisor": assets.llamaSupervisorPath ?? "",
            "hf_home": assets.hfHomePath ?? "",
            "cohere_2b_ready": assets.isCohere2BReady,
            "cohere_nano_ready": assets.isCohereNanoReady,
            "whisper_fallback_ready": assets.isWhisperFallbackReady,
            "llama_server_path": assets.llamaServerPath ?? "",
            "ax_trusted": ax
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    static func runSetupSTT() -> Bool {
        let paths = CadencePaths()
        guard let reqPath = RuntimeAssets.discoverScript(named: "requirements-stt.txt") else {
            fputs("Error: requirements-stt.txt not found.\n", stderr)
            return false
        }
        try? paths.ensureDirectories()
        let venvPath = paths.sttVenvURL.path
        let py3 = "/opt/homebrew/bin/python3"
        let basePy = FileManager.default.isExecutableFile(atPath: py3) ? py3 : "/usr/bin/python3"

        print("Creating Cadence STT venv at \(venvPath)...")
        guard runSync(basePy, ["-m", "venv", venvPath]) == 0 else { return false }
        let pip = paths.sttVenvURL.appendingPathComponent("bin/pip").path
        print("Installing pinned MLX STT packages from \(reqPath)...")
        return runSync(pip, ["install", "--upgrade", "pip"]) == 0
            && runSync(pip, ["install", "-r", reqPath]) == 0
    }

    static func runTranscribe(args: [String]) async -> Bool {
        guard let wavPath = value(after: "--wav", in: args) else {
            fputs("Missing --wav <path>\n", stderr)
            return false
        }
        let modeStr = value(after: "--mode", in: args) ?? "2b"
        let mode = SpeechEngineMode(rawValue: modeStr) ?? .cohere2B
        guard let pcm = loadWAVAs16kFloat(path: wavPath) else {
            fputs("Could not read WAV at \(wavPath)\n", stderr)
            return false
        }

        let server = ManagedCohereServer(allowFallback: false, cleanStaleOnInit: false, ownsPIDFile: false)
        defer { server.terminateSynchronously() }
        do {
            if mode != .whisperFallback {
                try await server.warm(mode: mode, language: "en")
            }
            let res = try await server.transcribe(
                pcm16k: pcm,
                mode: mode,
                language: "en",
                transcriptMode: .clean,
                vocabularyHints: [],
                requestId: UUID().uuidString
            )
            print("{\"engine\":\"\(res.engineUsed.rawValue)\",\"elapsed_ms\":\(String(format: "%.1f", res.elapsedMs)),\"text\":\(jsonString(res.text))}")
            return true
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    static func runBenchmark(args: [String]) async -> Bool {
        let runs = Int(value(after: "--runs", in: args) ?? "5") ?? 5
        let phrase = "Cadence local dictation finished the quarterly budget review on Tuesday."
        let expectedKeywords = ["cadence", "dictation", "quarterly", "budget", "tuesday"]

        guard let pcm = synthesizeSpeechPCM16k(phrase: phrase) else {
            fputs("Failed to synthesize offline speech fixture via `say`.\n", stderr)
            return false
        }

        let server = ManagedCohereServer(allowFallback: false, cleanStaleOnInit: false, ownsPIDFile: false)
        defer { server.terminateSynchronously() }

        do {
            // 1. Cohere 2B warm + end-to-end client-side HTTP/PCM round-trip benchmark
            try await server.warm(mode: .cohere2B, language: "en")
            var times2B: [Double] = []
            var text2B = ""
            for i in 0..<max(1, runs) {
                let t0 = ContinuousClock.now
                let res = try await server.transcribe(pcm16k: pcm, mode: .cohere2B, language: "en", transcriptMode: .clean, vocabularyHints: [], requestId: "bench-2b-\(i)")
                let d = t0.duration(to: ContinuousClock.now)
                times2B.append(Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15)
                text2B = res.text
            }
            let rss2BMB = rssMB(pid: await server.runningPID)

            // 2. Swap to Nano (unloads 2B first!) + end-to-end client-side round-trip benchmark
            try await server.warm(mode: .cohereNano, language: "en")
            var timesNano: [Double] = []
            var textNano = ""
            for i in 0..<max(1, runs) {
                let t0 = ContinuousClock.now
                let res = try await server.transcribe(pcm16k: pcm, mode: .cohereNano, language: "en", transcriptMode: .clean, vocabularyHints: [], requestId: "bench-nano-\(i)")
                let d = t0.duration(to: ContinuousClock.now)
                timesNano.append(Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15)
                textNano = res.text
            }
            let rssNanoMB = rssMB(pid: await server.runningPID)
            await server.stop()

            // 3. Whisper stdin fallback
            let whisper = WhisperCLIFallback()
            let resWhisper = try await whisper.transcribe(pcm16k: pcm, language: "en", vocabularyHints: ["Cadence"])

            let pass2B = containsAllKeywords(text2B, keywords: expectedKeywords)
            let passNano = containsAllKeywords(textNano, keywords: expectedKeywords)
            let passWhisper = containsAllKeywords(resWhisper.text, keywords: expectedKeywords)

            let med2B = median(times2B)
            let medNano = median(timesNano)

            print("""
            {
              "cohere_2b": {"text": \(jsonString(text2B)), "median_ms": \(String(format: "%.1f", med2B)), "rss_mb": \(String(format: "%.1f", rss2BMB)), "keywords_ok": \(pass2B)},
              "cohere_nano": {"text": \(jsonString(textNano)), "median_ms": \(String(format: "%.1f", medNano)), "rss_mb": \(String(format: "%.1f", rssNanoMB)), "keywords_ok": \(passNano)},
              "whisper_fallback": {"text": \(jsonString(resWhisper.text)), "elapsed_ms": \(String(format: "%.1f", resWhisper.elapsedMs)), "keywords_ok": \(passWhisper)}
            }
            """)
            return pass2B && passNano && passWhisper && med2B < 250.0 && medNano < 100.0 && resWhisper.elapsedMs < 2500.0
        } catch {
            fputs("Benchmark error: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    static func runSmokeInsert(args: [String]) async -> Bool {
        guard AXIsProcessTrusted() else {
            fputs("Error: Accessibility permission (AXIsProcessTrusted) is not granted for this terminal.\n", stderr)
            return false
        }

        await MainActor.run {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
        }

        let targetName = (value(after: "--target", in: args) ?? "textedit").lowercased()
        let runs = Int(value(after: "--runs", in: args) ?? "3") ?? 3
        let phrase = "Cadence local dictation verified end to end."
        let expectedKeywords = ["cadence", "dictation", "verified"]
        guard let pcm = synthesizeSpeechPCM16k(phrase: phrase) else {
            fputs("Failed to synthesize speech fixture.\n", stderr)
            return false
        }

        let backupSnap = await MainActor.run { snapshotGeneralPasteboard() }
        let useTextEdit = (targetName == "textedit")
        var ownedDocName: String?
        if useTextEdit {
            let openScript = """
            tell application "TextEdit"
                activate
                set newDoc to make new document
                return name of newDoc
            end tell
            """
            guard let docName = runAppleScript(openScript)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !docName.isEmpty else {
                await MainActor.run { restoreGeneralPasteboard(backupSnap) }
                fputs("Failed to open TextEdit document via AppleScript.\n", stderr)
                return false
            }
            ownedDocName = docName
            try? await Task.sleep(for: .milliseconds(350))
        }

        let sentinelText = "CADENCE_CLI_SENTINEL_\(UUID().uuidString)"
        let sentinelPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let realAX = AXContextReader()
        let inserter = ClipboardTextInserter(
            pasteboard: .general,
            timing: ClipboardTextInserter.TimingConfig(postReadRestoreFloorMs: 120, earlyReadRestoreFloorMs: 250, vmRestoreFloorMs: 400, unreadTimeoutMs: 1500)
        )

        let server = ManagedCohereServer(allowFallback: false, cleanStaleOnInit: false, ownsPIDFile: false)
        var passed = false
        do {
            try await server.warm(mode: .cohere2B, language: "en")
            var latencies: [Double] = []
            var allInsertedOK = true
            var allClipboardOK = true
            var lastDelivered = ""

            for i in 0..<max(1, runs) {
                if let docName = ownedDocName {
                    let esc = escapeAppleScriptString(docName)
                    let prepScript = """
                    tell application "TextEdit"
                        if not (exists document "\(esc)") then error "Owned smoke document closed"
                        set text of document "\(esc)" to ""
                        if exists window "\(esc)" then set index of window "\(esc)" to 1
                        activate
                    end tell
                    """
                    guard runAppleScript(prepScript) != nil else {
                        allInsertedOK = false
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                await MainActor.run {
                    let seed = NSPasteboardItem()
                    seed.setString(sentinelText, forType: .string)
                    seed.setData(sentinelPNG, forType: .png)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([seed])
                }

                let ctx = await realAX.captureKeyDownContext()
                let start = ContinuousClock.now
                let res = try await server.transcribe(pcm16k: pcm, mode: .cohere2B, language: "en", transcriptMode: .clean, vocabularyHints: ["Cadence"], requestId: "smoke-\(i)")
                let cleaned = await CleanupPipeline.run(
                    rawTranscript: res.text,
                    profile: targetName == "terminal" ? .terminal : .casual,
                    context: ctx,
                    dictionary: [DictionaryEntry(spoken: "cadence", replacement: "Cadence")],
                    snippets: [],
                    allowSpokenPunctuation: true,
                    enableStageB: false,
                    stageBClient: nil
                )
                let finalOut = targetName == "terminal" ? TerminalSanitizer.sanitize(cleaned.finalText) : cleaned.finalText
                let verify = await realAX.verifyPreInsertTarget(initial: ctx, focusInteractionDelta: 0)
                await realAX.releaseToken(ctx.focusToken)

                guard case .verified = verify else {
                    allInsertedOK = false
                    break
                }

                let pumpTask = Task { @MainActor in
                    let end = Date().addingTimeInterval(0.45)
                    while Date() < end && !Task.isCancelled {
                        pumpMainRunLoopOnce()
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                }
                let outcome = await inserter.insert(text: finalOut, target: ctx)
                try? await Task.sleep(for: .milliseconds(50))
                pumpTask.cancel()

                let d = start.duration(to: ContinuousClock.now)
                latencies.append(Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15)

                if let docName = ownedDocName {
                    let esc = escapeAppleScriptString(docName)
                    let delivered = (runAppleScript("tell application \"TextEdit\" to get text of document \"\(esc)\"") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    lastDelivered = delivered
                    let lower = delivered.lowercased()
                    if outcome != .inserted || !expectedKeywords.allSatisfy({ lower.contains($0) }) {
                        allInsertedOK = false
                    }
                } else {
                    lastDelivered = finalOut
                    if outcome != .inserted {
                        allInsertedOK = false
                    }
                }

                await inserter.waitForPendingRestoreToFinish()
                let pbOK = await MainActor.run {
                    NSPasteboard.general.string(forType: .string) == sentinelText
                        && NSPasteboard.general.data(forType: .png) == sentinelPNG
                }
                if !pbOK { allClipboardOK = false }
            }
            let p50 = median(latencies)
            passed = allInsertedOK && allClipboardOK && p50 < 400.0
            print("{\"target\":\"\(targetName)\",\"runs\":\(runs),\"p50_ms\":\(String(format: "%.1f", p50)),\"delivered_text\":\(jsonString(lastDelivered)),\"insertion_verified\":\(allInsertedOK),\"clipboard_restored\":\(allClipboardOK),\"passed\":\(passed)}")
        } catch {
            fputs("smoke-insert error: \(error.localizedDescription)\n", stderr)
            passed = false
        }

        server.terminateSynchronously()
        if let docName = ownedDocName {
            let esc = escapeAppleScriptString(docName)
            _ = runAppleScript("tell application \"TextEdit\" to if exists document \"\(esc)\" then close document \"\(esc)\" saving no")
        }
        await MainActor.run { restoreGeneralPasteboard(backupSnap) }
        return passed
    }

    @MainActor
    static func pumpMainRunLoopOnce() {
        CFRunLoopRunInMode(.defaultMode, 0.01, false)
    }

    @MainActor
    static func snapshotGeneralPasteboard() -> [[(NSPasteboard.PasteboardType, Data)]] {
        guard let items = NSPasteboard.general.pasteboardItems else { return [] }
        return items.map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
    }

    @MainActor
    static func restoreGeneralPasteboard(_ snap: [[(NSPasteboard.PasteboardType, Data)]]) {
        NSPasteboard.general.clearContents()
        guard !snap.isEmpty else { return }
        let objs: [NSPasteboardItem] = snap.map { pairs in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        _ = NSPasteboard.general.writeObjects(objs)
    }

    static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func runAppleScript(_ source: String) -> String? {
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

    // MARK: Helpers

    static func synthesizeSpeechPCM16k(phrase: String) -> [Float]? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cadence_say_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let code = runSync("/usr/bin/say", ["-o", tmp.path, "--data-format=LEI16@16000", phrase])
        guard code == 0 else { return nil }
        return loadWAVAs16kFloat(path: tmp.path)
    }

    static func loadWAVAs16kFloat(path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let frameCount = AVAudioFrameCount(file.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else { return nil }
        try? file.read(into: buf)
        guard let ch = buf.floatChannelData?[0] else { return nil }
        let raw = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
        return AudioConditioner.condition16k(raw, inputSampleRate: file.processingFormat.sampleRate)
    }

    static func containsAllKeywords(_ text: String, keywords: [String]) -> Bool {
        let lower = text.lowercased()
        return keywords.allSatisfy { lower.contains($0.lowercased()) }
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s[s.count / 2]
    }

    static func rssMB(pid: Int32?) -> Double {
        guard let pid, pid > 0 else { return 0 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "rss=", "-p", "\(pid)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (Double(out) ?? 0) / 1024.0
    }

    @discardableResult
    static func runSync(_ exe: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    static func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func jsonString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [])
        let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }
}
