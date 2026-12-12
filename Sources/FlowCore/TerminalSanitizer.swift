import Foundation

/// Strict 3-step Unicode-scalar terminal sanitizer covering standalone terminals AND embedded IDE terminals.
/// Order:
///   1. Strip full ANSI escape sequences (CSI including `\e[201~`, OSC, multiline DCS/APC/PM/SOS, lone ESC).
///   2. Normalize line breaks (`\r\n`, `\r`, `\n`, `\t`, U+2028, U+2029) to single space (or `\n` in opt-in multiline mode).
///   3. Strip remaining C0 (U+0000...U+001F, excluding preserved `\n` in multiline mode), DEL (U+007F),
///      and Unicode-scalar C1 (U+0080...U+009F) without touching multi-byte UTF-8 characters such as `—`.
public enum TerminalSanitizer {
    public static let standaloneTerminalBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.raphaelamorim.rio"
    ]

    public static let ideBundleIDs: Set<String> = [
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.zed",
        "com.apple.dt.xcode",
        "com.t3.code",
        "com.t3code.app",
        "com.jetbrains.intellij",
        "com.jetbrains.pycharm",
        "com.jetbrains.webstorm"
    ]

    public static func isStandaloneTerminal(bundleIdentifier: String) -> Bool {
        standaloneTerminalBundleIDs.contains(bundleIdentifier.lowercased())
    }

    /// Detects integrated IDE terminals from AX element metadata (role description, description, title, identifier).
    public static func isEmbeddedTerminal(
        bundleIdentifier: String,
        roleDescription: String?,
        description: String?,
        title: String?,
        identifier: String?
    ) -> Bool {
        let lowerBundle = bundleIdentifier.lowercased()
        let isKnownIDEOrElectron = ideBundleIDs.contains(lowerBundle)
            || lowerBundle.contains("vscode")
            || lowerBundle.contains("cursor")
            || lowerBundle.contains("t3")
            || lowerBundle.contains("electron")
        guard isKnownIDEOrElectron else { return false }

        let combined = [roleDescription, description, title, identifier]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }

        let markers = ["terminal", "xterm", "integrated terminal", "shell", "tty", "bash", "zsh"]
        return markers.contains { combined.contains($0) }
    }

    public static func sanitize(_ input: String, allowMultiline: Bool = false) -> String {
        guard !input.isEmpty else { return "" }

        // Step 1: Strip full ANSI escape sequences BEFORE handling newlines or remaining controls.
        var s = input
        // CSI: ESC [ params intermediates final (covers bracketed paste \e[201~, colors, cursor motion)
        s = replacingRegex(s, pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "")
        // OSC: ESC ] ... (BEL or ST ESC \)
        s = replacingRegex(s, pattern: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)", with: "")
        // Multiline DCS / APC / PM / SOS: ESC [P X ^ _] ... ESC \
        s = replacingRegex(s, pattern: "(?s)\u{1B}[PX^_].*?\u{1B}\\\\", with: "")
        // Any remaining 2-byte ESC sequence or lone ESC
        s = replacingRegex(s, pattern: "\u{1B}[@-Z\\\\-_]", with: "")
        s = s.replacingOccurrences(of: "\u{1B}", with: "")

        // Step 2: Normalize line breaks & tabs BEFORE stripping C0 controls.
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        s = s.replacingOccurrences(of: "\u{2028}", with: "\n")
        s = s.replacingOccurrences(of: "\u{2029}", with: "\n")
        s = s.replacingOccurrences(of: "\t", with: " ")

        if !allowMultiline {
            s = s.replacingOccurrences(of: "\n", with: " ")
        }

        // Step 3: Strip remaining C0 (excluding preserved \n in multiline), DEL (0x7F), and Unicode-scalar C1 (U+0080...U+009F).
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(s.unicodeScalars.count)
        for u in s.unicodeScalars {
            let v = u.value
            if allowMultiline && v == 0x0A {
                scalars.append(u)
                continue
            }
            if v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            }
            scalars.append(u)
        }

        let cleaned = String(scalars)
        if allowMultiline {
            return cleaned
        }
        // Collapse repeated spaces introduced by consecutive newlines while preserving a single leading/trailing space if intentional
        return replacingRegex(cleaned, pattern: " {2,}", with: " ")
    }

    private static func replacingRegex(_ text: String, pattern: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }
}
