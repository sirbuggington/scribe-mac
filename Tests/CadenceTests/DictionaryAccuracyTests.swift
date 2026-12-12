import XCTest
import FlowCore

final class DictionaryAccuracyTests: XCTestCase {
    private let names = [
        DictionaryEntry(spoken: "github", replacement: "GitHub"),
        DictionaryEntry(spoken: "swift pm", replacement: "SwiftPM"),
        DictionaryEntry(spoken: "t three code", replacement: "T3 Code"),
        DictionaryEntry(spoken: "whisper flow", replacement: "Wispr Flow")
    ]

    private func normalized(_ text: String, _ entries: [DictionaryEntry]) -> String {
        CleanupPipeline.applyDictionaryAndCaseNormalization(text, dictionary: entries, contextIdentifiers: [])
    }

    func testProseRecognizesOnlyPlausibleWordBreaksInTaughtNames() {
        let input = "Open git hub in T 3 code, T-three Code and Swift P M. Try WisprFlow or Whisper-Flow."
        let expected = "Open GitHub in T3 Code, T3 Code and SwiftPM. Try Wispr Flow or Wispr Flow."
        XCTAssertEqual(normalized(input, names), expected)
        XCTAssertEqual(normalized(expected, names), expected)
        let literal = "mygit hub git hubcap git-hub.org user@git-hub /git-hub git-hub-dev git\nhub"
        XCTAssertEqual(normalized(literal, names), literal)
        for profile in [StyleProfileKind.raw, .code, .terminal] {
            XCTAssertEqual(CleanupPipeline.applyLivePreviewCleanup(
                rawTranscript: input, profile: profile, dictionary: names,
                contextIdentifiers: [], allowSpokenPunctuation: true
            ), input)
        }
    }

    func testAnExpansionCannotConsumeItsOwnOutputOrAnotherExpansion() {
        let entries = names + [
            DictionaryEntry(spoken: "git hub", replacement: "GitHub.com"),
            DictionaryEntry(spoken: "acme", replacement: "Acme Corp"),
            DictionaryEntry(spoken: "corp", replacement: "Corporate"),
            DictionaryEntry(spoken: "invoice", replacement: #"$10\item"#)
        ]
        let text = "📎 git hub, GitHub.com, github. Acme and Acme Corp. Send the invoice."
        let expected = #"📎 GitHub.com, GitHub.com, GitHub. Acme Corp and Acme Corp. Send the $10\item."#
        XCTAssertEqual(normalized(text, entries), expected)
        XCTAssertEqual(normalized(text, entries.reversed()), expected)
        XCTAssertEqual(normalized(expected, entries), expected)
    }

    func testPreviewPreservesLowercaseStartOfATaughtName() {
        XCTAssertEqual(CleanupPipeline.applyLivePreviewCleanup(
            rawTranscript: "eye phone notes", profile: .casual,
            dictionary: [DictionaryEntry(spoken: "eye phone", replacement: "iPhone")],
            contextIdentifiers: [], allowSpokenPunctuation: true
        ), "iPhone notes")
    }

    func testInferredNamesDoNotRewriteSentencesOrPartsOfFilePaths() {
        let entries = [
            DictionaryEntry(spoken: "wework", replacement: "WeWork"),
            DictionaryEntry(spoken: "get hub", replacement: "GitHub")
        ]
        let input = "We work from home. Edit .github/workflows/ci.yml."
        XCTAssertEqual(normalized(input, entries), input)
        XCTAssertEqual(CleanupPipeline.restoreDictionaryAndContextCasingOnly(
            input, dictionary: entries, contextIdentifiers: []
        ), input)
        XCTAssertEqual(normalized("we work", [DictionaryEntry(spoken: "we work", replacement: "WeWork")]), "WeWork")
    }

    func testRewriteRestoresTaughtSpellingWithoutRerunningAliases() async {
        let entries = names + [DictionaryEntry(spoken: "acme", replacement: "Acme Corp")]
        let result = await CleanupPipeline.run(
            rawTranscript: "Ask acme to open T3 code", profile: .professional,
            context: TargetContext(appPID: 0, bundleIdentifier: "test", appName: "Test"),
            dictionary: entries, snippets: [], allowSpokenPunctuation: true,
            enableStageB: true, stageBClient: CaseChangingRewrite()
        )
        XCTAssertTrue(result.usedStageB)
        XCTAssertEqual(result.finalText, "Ask Acme Corp to open T3 Code.")
    }

    func testNeitherCleanerMayLoseTaughtAddresses() {
        let address = "jane.smyth@example.com"
        let entries = [DictionaryEntry(spoken: "work address", replacement: address)]
        let source = "Jane Smith uses \(address)"
        XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(
            candidate: "Jane Smith uses jane.smith@example.com", source: source, dictionary: entries
        ), .rejected("tagger-taught-term-lost"))
        XCTAssertEqual(CleanupPipeline.verifyStageBOutput(
            candidateRaw: #"{"cleaned":"Jane Smith uses jane.smyth example.com."}"#,
            preCorrectionText: source, dictionary: entries, contextIdentifiers: []
        ), .rejected("taught-term-lost"))
        XCTAssertEqual(CleanupPipeline.verifyLocalTaggerOutput(
            candidate: source + ".", source: source, dictionary: entries
        ), .accepted(source + "."))
    }
}

private struct CaseChangingRewrite: CleanupLLMClient {
    var isConfiguredAndAvailable: Bool { true }
    var prefersAlwaysOnProseCleanup: Bool { true }
    func prewarm() async {}
    func shutdown() async {}
    func clean(_ request: StageBCleanupRequest) async throws -> String {
        #"{"cleaned":"Ask acme corp to open T3 code."}"#
    }
}
