import Foundation

/// Voice Quick-Edit: detects explicit rewrite commands spoken while text is highlighted
/// (e.g., "make this shorter", "turn into bullets", "fix grammar") while letting ordinary
/// replacement dictation ("Wednesday", new paragraphs) replace the selection normally.
public enum VoiceQuickEdit {
    private static let leadingCommandPrefixes: [String] = [
        "make this ", "make it ", "make that ",
        "turn this into ", "turn it into ", "turn into ",
        "convert this to ", "convert this into ", "convert to ", "convert into ",
        "format this as ", "format as ", "format this ",
        "rewrite this", "rewrite it", "rewrite as ", "rewrite for ", "rewrite in ", "rewrite to ",
        "rephrase this", "rephrase it", "rephrase as ", "rephrase in ",
        "fix grammar", "fix the grammar", "fix spelling", "fix the spelling",
        "fix punctuation", "fix the punctuation", "fix typos", "fix the typos",
        "proofread this", "proofread it",
        "shorten this", "shorten it", "shorten to ",
        "condense this", "condense it", "condense into ", "condense to ",
        "summarize this", "summarize it", "summarize in ", "summarize as ",
        "expand this", "expand on this", "expand it",
        "simplify this", "simplify it",
        "polish this", "polish it",
        "clean this up", "clean it up", "clean up this",
        "tighten this", "tighten this up", "tighten it up",
        "translate this", "translate it", "translate to ", "translate into ",
        "change this to ", "change the tone", "change tone",
        "capitalize this", "uppercase this", "lowercase this",
        "add bullet", "add numbered", "put this in bullet", "put in bullet"
    ]

    private static let standaloneCommands: Set<String> = [
        "make shorter", "more concise",
        "more professional", "more formal",
        "more casual", "friendlier", "more friendly",
        "more direct", "punchier",
        "bullet points", "bullets", "numbered list",
        "fix grammar", "fix spelling", "fix typos", "fix punctuation",
        "fix this", "fix it", "clean up", "proofread", "summarize", "shorten", "condense", "rewrite"
    ]

    /// Returns `true` ONLY when `spoken` is a concise, unambiguous edit instruction rather than
    /// ordinary dictation meant to overwrite the highlighted text.
    public static func isEditCommand(_ spoken: String) -> Bool {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Normalize leading polite fillers ("hey,", "please,", "okay,", "can you", "could you") BEFORE counting words
        var lower = trimmed.lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        let politeFillers = ["please", "can you", "could you", "hey", "okay", "ok", "go ahead and", "just"]
        var stripped = true
        while stripped {
            stripped = false
            for filler in politeFillers {
                guard lower.hasPrefix(filler) else { continue }
                let rest = lower.dropFirst(filler.count)
                if let first = rest.first, first == " " || first == "," || first == ";" || first == ":" {
                    lower = String(rest).trimmingCharacters(in: CharacterSet(charactersIn: ",;: ").union(.whitespaces))
                    stripped = true
                    break
                }
            }
        }
        let words = lower.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty, words.count <= 18 else { return false }

        if standaloneCommands.contains(lower) {
            return true
        }
        if leadingCommandPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        return false
    }

    public static func buildPromptMessages(request: VoiceQuickEditRequest) -> (system: String, user: String) {
        let system = """
        You are an on-device text editor. Apply the user's spoken edit instruction to <selected_text>.
        Rules:
        1. Return ONLY valid JSON matching {"edited": "..."} containing the final rewritten text ready to paste.
        2. NEVER add conversational preamble, explanations, quotes, or markdown code fences unless the instruction asks for code.
        3. Preserve all factual details, names, dates, and numbers unless the instruction explicitly changes or summarizes them.
        4. Match the user's requested format (e.g., bullet points with "- ", numbered list with "1. ", shorter prose, cleaner grammar, different tone).
        """
        let user = """
        <instruction>\(request.instruction)</instruction>
        <selected_text>
        \(request.selectedText)
        </selected_text>
        """
        return (system, user)
    }

    public static func extractEditedText(from rawResponse: String) -> String? {
        let trimmed = rawResponse.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        struct Payload: Decodable { let edited: String }
        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(Payload.self, from: data) {
            let out = parsed.edited.trimmingCharacters(in: .whitespacesAndNewlines)
            return out.isEmpty ? nil : out
        }

        // Fallback if model wrapped JSON in braces with extra whitespace
        if let first = trimmed.firstIndex(of: "{"), let last = trimmed.lastIndex(of: "}") {
            let slice = String(trimmed[first...last])
            if let data = slice.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(Payload.self, from: data) {
                let out = parsed.edited.trimmingCharacters(in: .whitespacesAndNewlines)
                return out.isEmpty ? nil : out
            }
        }
        return nil
    }
}
