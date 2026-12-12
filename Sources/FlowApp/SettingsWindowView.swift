import SwiftUI
import AppKit
import Charts
import UniformTypeIdentifiers
import FlowCore
import FlowRuntime
import FlowMac

// MARK: - Navigation & Plain-English Labels

enum SettingsTab: String, CaseIterable, Identifiable {
    case history = "History"
    case usage = "Usage"
    case dictionary = "Dictionary"
    case styles = "App styles"
    case localAI = "Speech & AI"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .usage: return "chart.bar.xaxis"
        case .dictionary: return "character.book.closed"
        case .styles: return "square.grid.2x2"
        case .localAI: return "waveform"
        case .settings: return "gearshape"
        }
    }

    /// ⌘1 … ⌘6, in tab order.
    var keyEquivalent: KeyEquivalent {
        let index = (Self.allCases.firstIndex(of: self) ?? 0) + 1
        return KeyEquivalent(Character(String(index)))
    }
}

enum DictionarySegment: String, CaseIterable, Identifiable {
    case words = "Words"
    case snippets = "Snippets"

    var id: String { rawValue }
}

private extension StyleProfileKind {
    var userLabel: String {
        switch self {
        case .casual: return "Casual"
        case .professional: return "Professional"
        case .code: return "Code"
        case .terminal: return "Terminal"
        case .raw: return "Exact words"
        }
    }

    /// One-line summary used for hover help on style menus.
    var userCaption: String {
        switch self {
        case .casual: return "Conversational cleanup. Drops the final period on short messages."
        case .professional: return "Polished cleanup with full punctuation for email and documents."
        case .code: return "Your exact words. Keeps code names intact."
        case .terminal: return "Your exact words. Never presses Return."
        case .raw: return "Word for word. Skips Dictionary, snippets, and cleanup."
        }
    }

    /// Plain-English explanation for the App styles guide. Mirrors `CleanupPipeline` and
    /// `DictationOrchestrator`: Casual drops the trailing period on short single-sentence messages;
    /// Professional keeps full punctuation on every sentence; Code and Terminal are verbatim plus
    /// Dictionary and on-screen name casing; Exact words skips everything.
    func guideCaption(keepsTerminalLineBreaks: Bool) -> String {
        switch self {
        case .casual:
            return "Removes ums and repeats, follows corrections like \u{201C}wait, no,\u{201D} and drops the final period on short single-sentence chats."
        case .professional:
            return "The same cleanup as Casual, with full punctuation kept on every sentence for email and documents."
        case .code:
            return "Your exact words, with no capital letter or period added. Uses your Dictionary and matches the spelling of names on screen."
        case .terminal:
            return keepsTerminalLineBreaks
                ? "Like Code, and keeps line breaks because you turned that on in Settings. Never presses Return, so nothing runs until you do."
                : "Like Code, but always one line. Never presses Return, so nothing runs until you do."
        case .raw:
            return "Word for word, exactly as heard. Skips your Dictionary, snippets, and all cleanup."
        }
    }

    var spokenExample: String {
        switch self {
        case .casual: return "um, I I think we're good to go"
        case .professional: return "send it to Sarah, wait no, to Marcus"
        case .code: return "rename userid to accountid"
        case .terminal: return "npm run build"
        case .raw: return "um, my email"
        }
    }

    var typedExample: String {
        switch self {
        case .casual: return "I think we're good to go"
        case .professional: return "Send it to Marcus."
        case .code: return "rename userId to accountId"
        case .terminal: return "npm run build"
        case .raw: return "um, my email"
        }
    }

    /// Code-oriented styles show their output in a monospaced face, the way it lands in an editor or shell.
    var typesCode: Bool { self == .code || self == .terminal }

    var symbol: String {
        switch self {
        case .casual: return "bubble.left"
        case .professional: return "envelope"
        case .code: return "curlybraces"
        case .terminal: return "apple.terminal"
        case .raw: return "quote.opening"
        }
    }

    /// System colors so every tint adapts to Light and Dark Mode.
    var tint: Color {
        switch self {
        case .casual: return .orange
        case .professional: return .blue
        case .code: return .purple
        case .terminal: return .green
        case .raw: return .gray
        }
    }
}

private extension SpeechEngineMode {
    var userModelLabel: String {
        switch self {
        case .cohere2B: return "Most accurate"
        case .cohereNano: return "Fastest"
        case .whisperFallback: return "Backup"
        }
    }
}

// MARK: - Root Companion Window

struct SettingsWindowView: View {
    @Bindable var controller: AppController
    @State private var selectedTab: SettingsTab
    @State private var dictionarySegment: DictionarySegment = .words
    @State private var searchQuery = ""
    @State private var historyFilter = HistoryFilter.all
    @State private var dictionarySearch = ""
    @State private var editingEntry: UUID?
    @State private var showsStyleGuide = false
    @State private var settingsSection = SettingsSection.dictation
    @State private var showClearHistoryConfirm: Bool = false

    @State private var historyIndex = HistoryIndex()
    @State private var matches: (query: HistoryQuery, results: HistoryResults)?
    @State private var selectedHistoryID: UUID?
    @State private var icons = AppIcons()

    // Dictionary add bar
    @State private var newSpoken: String = ""
    @State private var newReplacement: String = ""
    @State private var newTrigger: String = ""
    @State private var newExpansion: String = ""
    @State private var cloudAPIKeyDraft: String = ""
    @State private var isEditingCloudKey: Bool = false
    @State private var showCloudAdvanced: Bool = false
    @FocusState private var addFieldFocus: AddFieldFocus?

    private enum AddFieldFocus: Hashable {
        case spoken
        case replacement
        case trigger
        case expansion
    }

    init(
        controller: AppController,
        initialTab: SettingsTab = .history,
        initialDictionarySegment: DictionarySegment = .words,
        initialSettingsSection: SettingsSection = .dictation,
        initialStyleGuide: Bool = false
    ) {
        self.controller = controller
        _selectedTab = State(initialValue: initialTab)
        _dictionarySegment = State(initialValue: initialDictionarySegment)
        _settingsSection = State(initialValue: initialSettingsSection)
        _showsStyleGuide = State(initialValue: initialStyleGuide)
    }

    var body: some View {
        HStack(spacing: 0) {
            CompanionSidebar(controller: controller, selection: $selectedTab, showShortcut: showShortcut)
            Rectangle().fill(ScribePalette.line).frame(width: 1)

            VStack(spacing: 0) {
                PageHeader(selectedTab.rawValue, count: selectedTab == .history ? controller.history.count : nil) {
                    switch selectedTab {
                    case .history:
                        if !controller.history.isEmpty { historyTools }
                    case .dictionary:
                        Picker("Dictionary view", selection: $dictionarySegment) {
                            ForEach(DictionarySegment.allCases) { segment in
                                Text(segment.rawValue).tag(segment)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 184)
                    case .styles:
                        Picker("App styles view", selection: $showsStyleGuide) {
                            Text("Apps").tag(false)
                            Text("Style guide").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 184)
                    case .settings:
                        Picker("Settings category", selection: $settingsSection) {
                            ForEach(SettingsSection.allCases, id: \.self) { section in
                                Text(section.rawValue).tag(section)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    case .localAI, .usage: EmptyView()
                    }
                }

                if !controller.permissions.allGranted {
                    PermissionsSetupBanner(controller: controller)
                        .padding(.bottom, 18)
                }

                Group {
                    switch selectedTab {
                    case .history: historyView
                    case .usage: UsageAnalyticsView(history: controller.history)
                    case .dictionary: dictionaryView
                    case .styles: stylesView
                    case .localAI: localAIView
                    case .settings: settingsView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: 848)
            .padding(.horizontal, 36)
            .frame(maxWidth: .infinity)
        }
        .environment(icons)
        .frame(minWidth: 900, minHeight: 600)
        .background(ScribePalette.paper)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func showShortcut() {
        settingsSection = .dictation
        selectedTab = .settings
    }

    enum SettingsSection: String, CaseIterable {
        case dictation = "Dictation"
        case indicator = "Recording pill"
        case audio = "Audio"
        case general = "General"
    }

    // MARK: - History

    private enum HistoryFilter: Hashable, Sendable {
        case all
        case notPasted
        case flagged
        case app(String)

        var label: String {
            switch self {
            case .all: "All dictations"
            case .notPasted: "Not pasted"
            case .flagged: "Flagged mistakes"
            case .app(let name): name
            }
        }
    }

    private struct HistoryQuery: Equatable, Sendable {
        let revision: Int
        let filter: HistoryFilter
        let text: String

        var active: Bool { filter != .all || !text.isEmpty }

        // Scan an immutable snapshot off the UI thread. SwiftUI cancels this task
        // when the query, filters or saved entries change.
        func search(_ entries: [HistoryEntry]) async throws -> HistoryResults {
            let matches = try entries.filter { entry in
                try Task.checkCancellation()
                switch filter {
                case .notPasted where entry.insertedDirectly: return false
                case .flagged where !entry.isFlagged: return false
                case .app(let name) where name != entry.appName: return false
                default: break
                }
                return text.isEmpty || entry.finalText.localizedCaseInsensitiveContains(text)
                    || entry.rawText.localizedCaseInsensitiveContains(text)
                    || entry.appName.localizedCaseInsensitiveContains(text)
            }
            return HistoryResults(matches)
        }
    }

    private var historyTools: some View {
        let apps = historyIndex.update(from: controller).apps
        return HStack(spacing: 10) {
            InlineSearchField(text: $searchQuery, prompt: "Search dictations")
                .frame(maxWidth: 240)

            Menu {
                Picker("Show", selection: $historyFilter) {
                    Text("All dictations").tag(HistoryFilter.all)
                    Text("Not pasted").tag(HistoryFilter.notPasted)
                    Text("Flagged mistakes").tag(HistoryFilter.flagged)
                    if !apps.isEmpty {
                        Divider()
                        ForEach(apps, id: \.self) { name in
                            Text(name).tag(HistoryFilter.app(name))
                        }
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: historyFilter == .all
                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(historyFilter == .all ? ScribePalette.muted : ScribePalette.blue)
                    .frame(width: 28, height: 30)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Filter dictations")
            .help("Filter by app, paste status or flagged mistakes")

            Menu {
                Button("Clear all history…", role: .destructive) {
                    showClearHistoryConfirm = true
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ScribePalette.muted)
                    .frame(width: 28, height: 30)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("History options")
            .help("History options")
        }
    }

    private var historyView: some View {
        let query = HistoryQuery(revision: controller.historyRevision, filter: historyFilter,
                                 text: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        let all = historyIndex.update(from: controller).all
        let searching = query.active && query != matches?.query
        // Keep the previous list in place while typing, but never show deleted entries.
        let results: HistoryResults
        if query.active, let matches, matches.query.revision == query.revision {
            results = matches.results
        } else {
            results = all
        }
        let entries = results.entries
        let hold = controller.settings.triggerBehavior == .holdToTalk
        let key = controller.settings.triggerKey.displayName
        return VStack(spacing: 0) {
            if controller.history.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text(controller.permissions.allGranted ? "Your first dictation" : "No dictations yet")
                    } icon: {
                        Image(systemName: "waveform")
                            .foregroundStyle(ScribePalette.blue)
                    }
                } description: {
                    if controller.permissions.allGranted {
                        Text(hold
                             ? "Click a text field in any app. Hold \(key) to speak, then release to paste."
                             : "Click a text field in any app. Press \(key) to speak, then press again to paste.")
                    } else {
                        Text("Finish setup above to start dictating.")
                    }
                } actions: {
                    if controller.permissions.allGranted {
                        Button("Change shortcut", action: showShortcut)
                    }
                }
            } else {
                if historyFilter != .all || !searchQuery.isEmpty {
                    HStack(spacing: 10) {
                        if searching {
                            Text("Searching…")
                        } else {
                            Text("\(entries.count.formatted()) \(entries.count == 1 ? "result" : "results")")
                        }
                        if historyFilter != .all {
                            Button {
                                historyFilter = .all
                            } label: {
                                HStack(spacing: 6) {
                                    Text(historyFilter.label).lineLimit(1)
                                    Image(systemName: "xmark").font(.caption2.bold())
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(ScribePalette.blue.opacity(0.10), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(ScribePalette.blue)
                            .help("Remove filter")
                        }
                        Spacer()
                    }
                    .font(.callout)
                    .foregroundStyle(ScribePalette.muted)
                    .padding(.bottom, 10)
                }
                if entries.isEmpty && !searching {
                    ContentUnavailableView {
                        Label("No matching dictations", systemImage: "magnifyingglass")
                    } actions: {
                        Button("Show all dictations") { resetHistoryFilters() }
                    }
                } else {
                    HistoryList(results: results, controller: controller, selection: $selectedHistoryID)
                        .disabled(searching)
                }
            }
        }
        .task(id: query) {
            guard query.active else {
                matches = nil
                return
            }
            guard query != matches?.query else { return }
            if !query.text.isEmpty { try? await Task.sleep(for: .milliseconds(75)) }
            guard !Task.isCancelled, let filtered = try? await query.search(all.entries),
                  !Task.isCancelled else { return }
            matches = (query, filtered)
        }
        .onChange(of: searchQuery) { selectedHistoryID = nil }
        .onChange(of: historyFilter) { selectedHistoryID = nil }
        .onChange(of: controller.history.isEmpty) { _, empty in
            if empty { resetHistoryFilters() }
        }
        .confirmationDialog(
            "Clear all dictation history?",
            isPresented: $showClearHistoryConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear history", role: .destructive) {
                selectedHistoryID = nil
                controller.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let n = controller.history.count
            Text("This removes all \(n) \(n == 1 ? "dictation" : "dictations") from this Mac. You can't undo this.")
        }
    }

    private func resetHistoryFilters() {
        searchQuery = ""
        historyFilter = .all
    }

    // MARK: - Dictionary (Words | Snippets)

    private var dictionaryView: some View {
        let words = dictionarySegment == .words
        let count = words ? controller.dictionary.count : controller.snippets.count
        return VStack(alignment: .leading, spacing: 0) {
            Text(words ? "Teach Scribe how to spell names and terms you use often."
                 : "Turn a short spoken phrase into a longer block of text.")
                .foregroundStyle(ScribePalette.muted)
                .padding(.bottom, 14)

            Group {
                if words {
                    wordsAddBar
                } else {
                    snippetsAddBar
                }
            }
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .padding(16)
            .background(ScribePalette.wash, in: .rect(cornerRadius: 14))
            .padding(.bottom, 24)

            if count > 0 {
                HStack {
                    Text(words ? "Saved words" : "Saved snippets")
                        .font(.system(size: 16, weight: .semibold))
                    Text(count.formatted())
                        .foregroundStyle(ScribePalette.muted)
                    Spacer()
                    InlineSearchField(text: $dictionarySearch, prompt: words ? "Search words" : "Search snippets")
                        .frame(width: 214)
                }
                .padding(.bottom, 10)
                Divider()
            }
            if words { wordsList } else { snippetsList }
        }
        .onChange(of: dictionarySegment) { dictionarySearch = "" }
        .onChange(of: count) { _, count in
            if count == 0 { dictionarySearch = "" }
        }
    }

    private var matchingWords: [DictionaryEntry] {
        let query = dictionarySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return controller.dictionary }
        return controller.dictionary.filter {
            $0.id == editingEntry || $0.spoken.localizedCaseInsensitiveContains(query)
                || $0.replacement.localizedCaseInsensitiveContains(query)
        }
    }

    private var matchingSnippets: [SnippetEntry] {
        let query = dictionarySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return controller.snippets }
        return controller.snippets.filter {
            $0.id == editingEntry || $0.trigger.localizedCaseInsensitiveContains(query)
                || $0.expansion.localizedCaseInsensitiveContains(query)
        }
    }

    private var canAddWord: Bool {
        !newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !newReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var wordsAddBar: some View {
        HStack(spacing: 8) {
            TextField("When I say…", text: $newSpoken)
                .focused($addFieldFocus, equals: .spoken)
                .onSubmit { addFieldFocus = .replacement }
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
            TextField("Write it as…", text: $newReplacement)
                .focused($addFieldFocus, equals: .replacement)
                .onSubmit {
                    if canAddWord { submitNewWord() }
                }
            Button("Add word") { submitNewWord() }
                .buttonStyle(.borderedProminent)
                .disabled(!canAddWord)
        }
    }

    @ViewBuilder
    private var wordsList: some View {
        if controller.dictionary.isEmpty {
            ContentUnavailableView {
                Label("No words yet", systemImage: "character.book.closed")
            } description: {
                Text("Teach Scribe names and terms it gets wrong. For example, when you say “t three code,” write “T3 Code.”")
            } actions: {
                Button("Try an example") {
                    newSpoken = "t three code"
                    newReplacement = "T3 Code"
                    addFieldFocus = .replacement
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if matchingWords.isEmpty {
            ContentUnavailableView.search(text: dictionarySearch)
        } else {
            List {
                ForEach(matchingWords) { item in
                    let entryID = item.id
                    DictionaryWordRow(
                        entry: dictionaryBinding(for: item),
                        editingEntry: $editingEntry,
                        onSave: { controller.saveDictionary() },
                        onDelete: {
                            controller.dictionary.removeAll { $0.id == entryID }
                            controller.saveDictionary()
                        }
                    )
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }

    private func dictionaryBinding(for fallback: DictionaryEntry) -> Binding<DictionaryEntry> {
        let id = fallback.id
        return Binding(
            get: {
                controller.dictionary.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                guard let idx = controller.dictionary.firstIndex(where: { $0.id == id }) else { return }
                controller.dictionary[idx] = updated
            }
        )
    }

    private func submitNewWord() {
        let spoken = newSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = newReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, !replacement.isEmpty else { return }
        dictionarySearch = ""
        controller.dictionary.append(DictionaryEntry(spoken: spoken, replacement: replacement))
        newSpoken = ""
        newReplacement = ""
        controller.saveDictionary()
        addFieldFocus = .spoken
    }

    private var canAddSnippet: Bool {
        !newTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !newExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var snippetsAddBar: some View {
        HStack(alignment: .top, spacing: 8) {
            TextField("Say…", text: $newTrigger)
                .focused($addFieldFocus, equals: .trigger)
                .frame(width: 150)
                .onSubmit { addFieldFocus = .expansion }
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 11)
            TextField("Insert…", text: $newExpansion, axis: .vertical)
                .focused($addFieldFocus, equals: .expansion)
                .lineLimit(1...4)
            Button("Add snippet") { submitNewSnippet() }
                .buttonStyle(.borderedProminent)
                .disabled(!canAddSnippet)
        }
    }

    @ViewBuilder
    private var snippetsList: some View {
        if controller.snippets.isEmpty {
            ContentUnavailableView {
                Label("No snippets yet", systemImage: "text.insert")
            } description: {
                Text("Say a short phrase to insert longer text, like your email or a meeting link. For example, say “my email” to insert your address.")
            } actions: {
                Button("Try an example") {
                    newTrigger = "my email"
                    newExpansion = "me@example.com"
                    addFieldFocus = .expansion
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if matchingSnippets.isEmpty {
            ContentUnavailableView.search(text: dictionarySearch)
        } else {
            List {
                ForEach(matchingSnippets) { item in
                    let entryID = item.id
                    SnippetRow(
                        entry: snippetBinding(for: item),
                        editingEntry: $editingEntry,
                        onSave: { controller.saveSnippets() },
                        onDelete: {
                            controller.snippets.removeAll { $0.id == entryID }
                            controller.saveSnippets()
                        }
                    )
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }

    private func snippetBinding(for fallback: SnippetEntry) -> Binding<SnippetEntry> {
        let id = fallback.id
        return Binding(
            get: {
                controller.snippets.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                guard let idx = controller.snippets.firstIndex(where: { $0.id == id }) else { return }
                controller.snippets[idx] = updated
            }
        )
    }

    private func submitNewSnippet() {
        let trigger = newTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let expansion = newExpansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !expansion.isEmpty else { return }
        dictionarySearch = ""
        controller.snippets.append(SnippetEntry(trigger: trigger, expansion: expansion))
        newTrigger = ""
        newExpansion = ""
        controller.saveSnippets()
        addFieldFocus = .trigger
    }

    // MARK: - App Styles

    private var stylesView: some View {
        ScrollView {
            Group {
                if showsStyleGuide {
                    StyleGuideView(keepsTerminalLineBreaks: controller.settings.allowMultilineTerminalPaste)
                } else {
                    appRulesColumn
                }
            }
            .padding(.bottom, 32)
        }
        .id(showsStyleGuide)
    }

    private var appRulesColumn: some View {
        let rules = controller.settings.appProfileRules
        let appRules = rules.filter { !TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: $0.bundleIdentifier) }
        let terminalRules = rules.filter { TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: $0.bundleIdentifier) }

        return VStack(alignment: .leading, spacing: 0) {
            StyleRulesPanel {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Default style")
                            .font(.system(size: 13, weight: .semibold))
                        Text("For apps without a custom style.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    StyleMenuPicker(selection: setting(\.defaultProfile))
                }
                .padding(.leading, 14)
                .padding(.trailing, 38)
                .padding(.vertical, 13)
            }

            HStack(alignment: .firstTextBaseline) {
                Text("Custom styles")
                    .font(.system(size: 16, weight: .semibold))
                Spacer(minLength: 12)
                addAppMenu
            }
            .padding(.horizontal, 4)
            .padding(.top, 26)
            .padding(.bottom, 8)

            StyleRulesPanel {
                if appRules.isEmpty {
                    Text("No apps yet. Use Add app to give one its own style.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    appStyleRows(appRules)
                }
            }

            if !terminalRules.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Terminals")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Terminal apps always use Terminal style, so a command never runs before you press Return. Terminals inside editors like VS Code switch to it on their own.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 520, alignment: .leading)
                }
                .padding(.horizontal, 4)
                .padding(.top, 26)
                .padding(.bottom, 8)

                StyleRulesPanel {
                    appStyleRows(terminalRules)
                }
            }
        }
    }

    /// Rows bind through `appStyleRuleBinding(for:)` (safe ID lookup), so removing a rule mid-render can never index out of range.
    @ViewBuilder
    private func appStyleRows(_ rules: [AppProfileRule]) -> some View {
        ForEach(Array(rules.enumerated()), id: \.element.id) { index, item in
            let ruleID = item.id
            if index > 0 {
                Divider()
                    .padding(.leading, 54)
            }
            AppStyleRowView(
                rule: appStyleRuleBinding(for: item),
                onSave: { controller.saveSettings() },
                onRemove: { controller.removeAppStyleRule(id: ruleID) }
            )
        }
    }

    private func appStyleRuleBinding(for fallback: AppProfileRule) -> Binding<AppProfileRule> {
        let id = fallback.id
        return Binding(
            get: {
                controller.settings.appProfileRules.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                guard let idx = controller.settings.appProfileRules.firstIndex(where: { $0.id == id }) else { return }
                controller.settings.appProfileRules[idx] = updated
            }
        )
    }

    private var addAppMenu: some View {
        let existingIDs = Set(controller.settings.appProfileRules.map { $0.bundleIdentifier.lowercased() })
        let selfID = Bundle.main.bundleIdentifier?.lowercased() ?? "com.parker.cadence"
        let runningApps = NSWorkspace.shared.runningApplications
            .filter { app in
                app.activationPolicy == .regular
                    && app.bundleIdentifier != nil
                    && !existingIDs.contains(app.bundleIdentifier!.lowercased())
                    && app.bundleIdentifier!.lowercased() != selfID
            }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }

        return Menu {
            if !runningApps.isEmpty {
                Section("Running apps") {
                    ForEach(runningApps, id: \.processIdentifier) { app in
                        if let bid = app.bundleIdentifier {
                            let name = app.localizedName ?? bid
                            Button {
                                controller.addAppStyleRule(bundleID: bid, appName: name)
                            } label: {
                                Label {
                                    Text(name)
                                } icon: {
                                    if let icon = app.icon {
                                        Image(nsImage: resizedMenuIcon(icon))
                                    }
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            Button("Choose from Applications…") {
                chooseApplicationBundle()
            }
        } label: {
            Label("Add app", systemImage: "plus")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func resizedMenuIcon(_ image: NSImage) -> NSImage {
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    private func chooseApplicationBundle() {
        let panel = NSOpenPanel()
        panel.message = "Choose an app to customize its dictation style"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier else { return }
        let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        controller.addAppStyleRule(bundleID: bid, appName: displayName)
    }

    // MARK: - Settings Binding Helper

    /// Binds directly to a `DictationSettings` field and persists every change (same path as the previous `onChange` saves).
    private func setting<Value>(_ keyPath: WritableKeyPath<DictationSettings, Value>) -> Binding<Value> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { newValue in
                controller.settings[keyPath: keyPath] = newValue
                controller.saveSettings()
            }
        )
    }

    // MARK: - AI

    private var localAIView: some View {
        let isCloud = controller.settings.rewriteBackend == .cloud

        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(title: "Speech recognition", isFirst: true)
                StyleRulesPanel { speechRows }

                PanelHeader(title: "AI rewriting")
                StyleRulesPanel { rewriteRows }

                Text(isCloud
                     ? "Speech stays on this Mac. Only text is sent, never from password fields."
                     : "Speech and rewriting both stay on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 10)
            }
            .padding(.bottom, 32)
        }
    }

    @ViewBuilder
    private var speechRows: some View {
        let usingBackup = controller.settings.speechEngine == .whisperFallback

        PanelRow(
            title: "Recognition",
            detail: usingBackup ? "Using the backup model. Pick one to switch back." : nil,
            detailColor: .orange
        ) {
            Picker("Recognition", selection: Binding(
                get: {
                    controller.settings.speechEngine == .cohereNano ? SpeechEngineMode.cohereNano : .cohere2B
                },
                set: { controller.switchEngine($0) }
            )) {
                Text("Most accurate").tag(SpeechEngineMode.cohere2B)
                Text("Fastest").tag(SpeechEngineMode.cohereNano)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }

        PanelDivider()

        HStack(spacing: 12) {
            StatusBadge(text: speechStatusText, color: speechStatusColor)
                .help(controller.isModelWarm || controller.isWarmingModel ? "" : "Resting to save battery. Wakes when you dictate.")
            Spacer(minLength: 12)
            Text("On this Mac")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                ModelAvailabilityBadge(title: "Most accurate", ready: controller.assets.cohere2BCached)
                ModelAvailabilityBadge(title: "Fastest", ready: controller.assets.cohereNanoCached)
                ModelAvailabilityBadge(title: "Backup", ready: controller.assets.isWhisperFallbackReady)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)

        if controller.lastWarmError != nil {
            PanelDivider()
            PanelRow(
                title: "Couldn't load the speech model",
                titleColor: .red,
                detail: "Check that the download finished, then try again."
            ) {
                Button("Try again") {
                    Task { await controller.warmSelectedEngine() }
                }
            }
        }

        PanelDivider()

        PanelToggleRow(
            title: "Free up memory when idle",
            detail: "Unloads after 5 idle minutes. The next start is a little slower.",
            isOn: setting(\.unloadSTTWhenIdle)
        )
    }

    @ViewBuilder
    private var rewriteRows: some View {
        let isCloud = controller.settings.rewriteBackend == .cloud

        PanelRow(
            title: "Run on",
            detail: isCloud
                ? "Sends text to your provider for rewriting. Speech recognition stays on this Mac."
                : "Keeps speech and text on this Mac."
        ) {
            Picker("Run on", selection: setting(\.rewriteBackend)) {
                ForEach(RewriteBackendKind.allCases) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }

        PanelDivider()

        PanelToggleRow(
            title: "AI rewriting",
            detail: rewriteToggleSubtitle,
            isOn: setting(\.enableStageBLocalPolish)
        )
        .disabled(!controller.isRewriteConfigured)

        PanelDivider()

        PanelToggleRow(
            title: "Quick-edit",
            detail: "Select text and use your dictation shortcut to say “make this shorter.”",
            isOn: setting(\.enableVoiceQuickEdit)
        )

        PanelDivider()

        if isCloud {
            cloudRows
        } else {
            PanelRow(
                title: "Built-in cleaner (Hex V3)",
                detail: "Removes fillers, stutters, and false starts on this Mac."
            ) {
                hexTaggerStatusControl
            }

            PanelDivider()

            PanelRow(
                title: "Local Quick-edit model",
                detail: "Optional .gguf file for offline Quick-edit on highlighted text."
            ) {
                HStack(spacing: 10) {
                    Text(rewriteModelDisplayName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                    Button("Choose…") {
                        chooseRewriteModelFile()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var cloudRows: some View {
        PanelRow(title: "Provider", detail: controller.settings.cloudPreset.caption) {
            Picker("Provider", selection: Binding(
                get: { controller.settings.cloudPreset },
                set: { controller.applyCloudPreset($0) }
            )) {
                ForEach(CloudProviderPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }

        PanelDivider()

        PanelRow(title: "API key") {
            cloudKeyControl
        }
        .help("Saved privately on this Mac (owner-only permissions).")

        PanelDivider()

        PanelRow(title: "Connection") {
            HStack(spacing: 10) {
                if let status = controller.cloudTestStatus, !controller.isTestingCloudConnection {
                    StatusBadge(
                        text: status,
                        color: controller.cloudTestSucceeded ? .green : .orange
                    )
                    .frame(maxWidth: 260, alignment: .trailing)
                    .help(status)
                }
                Button(controller.isTestingCloudConnection ? "Testing…" : "Test connection") {
                    controller.testCloudConnection()
                }
                .disabled(!controller.isRewriteConfigured || controller.isTestingCloudConnection)
            }
        }

        PanelDivider()

        PanelToggleRow(
            title: "Use cloud for Quick-edit",
            detail: "Sends highlighted text to Cloud when you speak an edit command.",
            isOn: setting(\.cloudAllowQuickEdit)
        )

        PanelDivider()

        cloudAdvancedDisclosure

        if showCloudAdvanced {
            VStack(spacing: 0) {
                PanelDivider()

                PanelToggleRow(
                    title: "Send every dictation to Cloud",
                    detail: "When off, simple sentences stay on this Mac.",
                    isOn: setting(\.cloudSendAllProse)
                )

                PanelDivider()

                PanelRow(title: "Model ID") {
                    TextField("", text: setting(\.cloudModelID), prompt: Text(
                        controller.settings.cloudPreset.defaultModelID.isEmpty
                            ? "model-name"
                            : controller.settings.cloudPreset.defaultModelID
                    ))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .frame(width: 280)
                }

                PanelDivider()

                PanelRow(title: "Endpoint URL") {
                    TextField("", text: setting(\.cloudBaseURL), prompt: Text("https://…"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                        .frame(width: 280)
                }

                if controller.settings.cloudPreset.supportsThinkingLevel {
                    PanelDivider()

                    PanelRow(title: "Thinking", detail: thinkingHint) {
                        Picker("Thinking", selection: setting(\.cloudThinkingLevel)) {
                            Text("Off").tag("off")
                            Text("Low").tag("low")
                            Text("Medium").tag("medium")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                PanelDivider()

                PanelToggleRow(
                    title: "Send on-screen spelling hints",
                    detail: "Off sends only your words and Dictionary.",
                    isOn: setting(\.cloudSendContextHints)
                )
            }
            .background(Color.primary.opacity(0.025))
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var cloudKeyControl: some View {
        if controller.hasCloudAPIKey && !isEditingCloudKey {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(controller.maskedCloudAPIKey ?? "Saved")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .textSelection(.disabled)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Saved key \(controller.maskedCloudAPIKey ?? "")")

                Button("Replace") {
                    cloudAPIKeyDraft = ""
                    isEditingCloudKey = true
                }

                Button("Remove") {
                    cloudAPIKeyDraft = ""
                    isEditingCloudKey = false
                    controller.clearCloudAPIKey()
                }
            }
        } else {
            HStack(spacing: 8) {
                SecureField("", text: $cloudAPIKeyDraft, prompt: Text("Paste API key"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit {
                        saveCloudKeyFromDraft()
                    }

                Button("Save") {
                    saveCloudKeyFromDraft()
                }
                .disabled(cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if controller.hasCloudAPIKey {
                    Button("Cancel") {
                        cloudAPIKeyDraft = ""
                        isEditingCloudKey = false
                    }
                }
            }
        }
    }

    private var cloudAdvancedDisclosure: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                showCloudAdvanced.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(showCloudAdvanced ? 90 : 0))
                    .frame(width: 10)
                Text("Advanced")
                    .foregroundStyle(.primary)
                Spacer(minLength: 12)
                cloudAdvancedSummary
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showCloudAdvanced ? "Hide advanced cloud settings" : "Show advanced cloud settings")
    }

    /// One-line "model · thinking" read-out so the active model is verifiable without expanding.
    private var cloudAdvancedSummary: Text {
        let model = controller.settings.cloudModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        var summary = Text(model.isEmpty ? "No model set" : model)
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(model.isEmpty ? .orange : .secondary)
        if controller.settings.cloudPreset.supportsThinkingLevel {
            let level = controller.settings.cloudThinkingLevel
            let thinking = level == "off" ? "Thinking off" : "\(level.capitalized) thinking"
            summary = summary + Text("  ·  \(thinking)")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        return summary
    }

    private var thinkingHint: String {
        switch controller.settings.cloudPreset {
        case .cerebras: return "Low is fastest for GPT-OSS 120B."
        case .geminiHydrogenLow: return "Low is fastest for Gemini 4 Hydrogen."
        default: return "Off is fastest for Flash-Lite."
        }
    }

    private var speechStatusText: String {
        if controller.lastWarmError != nil {
            return "Couldn't load"
        }
        if controller.isWarmingModel {
            return "Loading…"
        }
        if controller.isModelWarm {
            return "Ready"
        }
        return "Resting"
    }

    private var speechStatusColor: Color {
        if controller.lastWarmError != nil { return .red }
        if controller.isWarmingModel { return .orange }
        if controller.isModelWarm { return .green }
        return .secondary
    }

    @ViewBuilder
    private var hexTaggerStatusControl: some View {
        switch controller.hexTaggerStatus {
        case .ready:
            StatusBadge(text: "Ready · 4 ms", color: .green)
        case .loading:
            StatusBadge(text: "Loading…", color: .orange)
        case .downloading:
            StatusBadge(text: "Downloading…", color: .orange)
        case .notInstalled, .failed:
            Button("Download (30 MB)") {
                controller.downloadAndWarmLocalCleanupTagger()
            }
        }
    }

    private var rewriteToggleSubtitle: String {
        if controller.isRewriteConfigured {
            return controller.settings.rewriteBackend == .cloud
                ? "Uses your provider for complex edits and paragraphs."
                : "Cleans up your wording before pasting."
        }
        switch controller.settings.rewriteBackend {
        case .local: return "Download built-in Hex V3 (30 MB) below to turn this on."
        case .cloud: return "Save an API key below to turn this on."
        }
    }

    private func saveCloudKeyFromDraft() {
        let trimmed = cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.saveCloudAPIKey(trimmed)
        cloudAPIKeyDraft = ""
        isEditingCloudKey = false
    }

    private var rewriteModelDisplayName: String {
        guard let path = controller.resolvedRewriteModelPath else {
            return "None chosen"
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func chooseRewriteModelFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a rewrite model file"
        let ggufType = UTType(filenameExtension: "gguf") ?? .data
        panel.allowedContentTypes = [ggufType]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            controller.settings.stageBModelPath = url.path
            controller.saveSettings()
        }
    }

    // MARK: - Settings

    private var settingsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                switch settingsSection {
                case .dictation:
                    PanelHeader(title: "Keyboard shortcuts", isFirst: true)
                    StyleRulesPanel { shortcutRows }
                    PanelHeader(title: "While dictating")
                    StyleRulesPanel { dictationRows }
                case .indicator:
                    PanelHeader(title: "Recording pill", isFirst: true) {
                        Button {
                            controller.previewIndicator()
                        } label: {
                            Label("Preview", systemImage: "play.circle")
                        }
                    }
                    StyleRulesPanel { pillRows }
                case .audio:
                    PanelHeader(title: "Microphone & AirPods", isFirst: true)
                    StyleRulesPanel { audioRows }
                    PanelHeader(title: "Sound")
                    StyleRulesPanel { soundRows }
                case .general:
                    PanelHeader(title: "App behavior", isFirst: true)
                    StyleRulesPanel { generalRows }
                    PanelHeader(title: "System access")
                    StyleRulesPanel {
                        systemStatusStrip.padding(16)
                    }
                }
            }
            .padding(.bottom, 32)
        }
        .id(settingsSection)
    }

    @ViewBuilder
    private var shortcutRows: some View {
        PanelRow(
            title: "Shortcut",
            detail: controller.settings.triggerBehavior == .holdToTalk
                ? "Double-tap for hands-free."
                : "Press again to paste."
        ) {
            HStack(spacing: 8) {
                Picker("Shortcut key", selection: setting(\.triggerKey)) {
                    ForEach(TriggerKey.allCases) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()

                Picker("Activation", selection: setting(\.triggerBehavior)) {
                    Text("Hold").tag(TriggerBehavior.holdToTalk)
                    Text("Press").tag(TriggerBehavior.tapToToggle)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(controller.settings.triggerBehavior.caption)
            }
        }

        if controller.settings.triggerKey == .globeFn {
            PanelDivider()
            PanelRow(title: "Globe key", detail: "Set 🌐 to “Do Nothing” so it won't open emoji.") {
                Button("Keyboard Settings…") {
                    controller.permissionsMonitor.openSystemSettingsKeyboard()
                }
            }
        }

        PanelDivider()

        PanelRow(title: "Re-paste last dictation") {
            Picker("Re-paste last dictation", selection: setting(\.repasteLastShortcut)) {
                ForEach(RepasteShortcut.allCases) { shortcut in
                    Text(shortcut.displayName).tag(shortcut)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .help(controller.settings.repasteLastShortcut.caption)
    }

    @ViewBuilder
    private var dictationRows: some View {
        PanelToggleRow(
            title: "Spoken punctuation",
            detail: "Say “comma,” “period,” or “new line.”",
            isOn: setting(\.allowSpokenPunctuation)
        )

        PanelDivider()

        PanelToggleRow(
            title: "Auto paragraphs",
            detail: "Breaks long dictations into paragraphs at topic shifts.",
            isOn: setting(\.autoParagraphs)
        )
    }

    @ViewBuilder
    private var soundRows: some View {
        PanelToggleRow(title: "Start & stop sounds", isOn: setting(\.playSubtleSounds))

        PanelDivider()

        PanelToggleRow(title: "Pause media while talking", isOn: setting(\.autoPauseMediaWhileDictating))
    }

    @ViewBuilder
    private var pillRows: some View {
        HStack(spacing: 10) {
            IndicatorStyleTile(
                style: .notchPill,
                title: "At the notch",
                isSelected: controller.settings.indicatorStyle == .notchPill
            ) {
                setIndicatorStyle(.notchPill)
            }
            .help("Without a notch, it sits at the top center of the screen.")

            IndicatorStyleTile(
                style: .floatingCapsule,
                title: "Below menu bar",
                isSelected: controller.settings.indicatorStyle == .floatingCapsule
            ) {
                setIndicatorStyle(.floatingCapsule)
            }

            IndicatorStyleTile(
                style: .bottomCapsule,
                title: "At the bottom",
                isSelected: controller.settings.indicatorStyle == .bottomCapsule
            ) {
                setIndicatorStyle(.bottomCapsule)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)

        PanelDivider()

        PanelRow(title: "Size") {
            Picker("Size", selection: setting(\.indicatorSize)) {
                ForEach(IndicatorSize.allCases) { size in
                    Text(size.displayName).tag(size)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }

        PanelDivider()

        PanelToggleRow(
            title: "Live word preview",
            detail: "Click a word in the pill to add it to Dictionary.",
            isOn: setting(\.showLivePreviewInPill)
        )
    }

    private func setIndicatorStyle(_ style: IndicatorStyle) {
        controller.settings.indicatorStyle = style
        controller.saveSettings()
    }

    @ViewBuilder
    private var audioRows: some View {
        let routing = controller.audioRouting
        let micDetail: String = {
            if let ms = controller.lastMicStartupMs {
                return String(format: "%@, starts in %.0f ms", routing.activeInputName, ms)
            }
            return "Using \(routing.activeInputName)"
        }()
        let highStereoDetail: String = {
            if controller.settings.enableAirPodsHighStereo, let headset = routing.connectedHeadsetName {
                return "\(headset): \(routing.highStereoState.label)"
            }
            if routing.isStandaloneAirbandRunning {
                return "Managed by the Airband app."
            }
            return "Crisp 48 kHz instead of muffled call audio."
        }()

        PanelRow(title: "Microphone", detail: micDetail) {
            Picker("Microphone", selection: setting(\.microphoneRouting)) {
                ForEach(MicrophoneRoutingMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .help(controller.settings.microphoneRouting.caption)

        PanelDivider()

        PanelToggleRow(
            title: "AirPods High Stereo",
            detail: highStereoDetail,
            isOn: setting(\.enableAirPodsHighStereo)
        )

        if controller.settings.enableAirPodsHighStereo {
            PanelDivider()
            PanelToggleRow(
                title: "Instant AirPods start",
                detail: "Under 100 ms, with no mic open while idle.",
                isOn: setting(\.airPodsInstantMic)
            )
        }
    }

    @ViewBuilder
    private var generalRows: some View {
        PanelToggleRow(
            title: "Launch at login",
            detail: controller.launchAtLoginError,
            detailColor: .red,
            isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.setLaunchAtLogin($0) }
            )
        )

        PanelDivider()

        PanelToggleRow(title: "Start in the background", isOn: setting(\.openSilentlyInMenuBar))
            .help("Stays out of your Dock when it starts. Open it anytime from Spotlight.")

        PanelDivider()

        PanelToggleRow(title: "Show menu bar icon", isOn: setting(\.showMenuBarIcon))

        PanelDivider()

        PanelToggleRow(
            title: "Line breaks in terminals",
            detail: "Off keeps commands from running early.",
            isOn: setting(\.allowMultilineTerminalPaste)
        )
    }

    /// Quiet one-line permission read-out; only grows an action when something is missing.
    private var systemStatusStrip: some View {
        HStack(spacing: 14) {
            PermissionChip(title: "Microphone", granted: controller.permissions.microphone, actionTitle: "Allow") {
                Task { _ = await controller.permissionsMonitor.requestMicrophoneAccess() }
            }
            PermissionChip(title: "Accessibility", granted: controller.permissions.accessibility, actionTitle: "Open Settings") {
                controller.permissionsMonitor.promptAccessibility()
                controller.permissionsMonitor.openSystemSettingsAccessibility()
            }
            Spacer(minLength: 12)
            Button("Diagnostic logs") {
                let dir = DiagnosticLogger.shared.logsDirectoryURL
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                NSWorkspace.shared.open(dir)
            }
            .buttonStyle(.link)
            .font(.callout)
            .help("Open the logs folder kept on this Mac.")
        }
    }
}

// MARK: - Settings & AI Panel Rows

private struct PanelHeader<Trailing: View>: View {
    let title: String
    var isFirst: Bool = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ScribePalette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            trailing
        }
        .frame(minHeight: 20)
        .padding(.horizontal, 4)
        .padding(.top, isFirst ? 0 : 24)
        .padding(.bottom, 8)
    }
}

private extension PanelHeader where Trailing == EmptyView {
    init(title: String, isFirst: Bool = false) {
        self.init(title: title, isFirst: isFirst) { EmptyView() }
    }
}

/// One panel row: title (plus at most one short detail line) on the left, its control on the right.
private struct PanelRow<Trailing: View>: View {
    let title: String
    var titleColor: Color = .primary
    var detail: String? = nil
    var detailColor: Color = .secondary
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(titleColor)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(detailColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 52)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PanelToggleRow: View {
    let title: String
    var detail: String? = nil
    var detailColor: Color = .secondary
    @Binding var isOn: Bool

    var body: some View {
        PanelRow(title: title, detail: detail, detailColor: detailColor) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

private struct PanelDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 14)
    }
}

/// Small tinted capsule with a status dot, e.g. "● Ready" or "● Connected · 212 ms".
private struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule(style: .continuous))
    }
}

/// Inline permission state: a quiet check when allowed, an orange mark plus one action when missing.
private struct PermissionChip: View {
    let title: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            Text(title)
                .foregroundStyle(granted ? Color.secondary : Color.primary)
            if !granted {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .padding(.leading, 2)
            }
        }
        .font(.callout)
        .help(granted ? "\(title): allowed" : "\(title) is needed for dictation")
    }
}

private struct InlineSearchField: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Button { focused = true } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ScribePalette.muted)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel("Find")
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onExitCommand {
                    if text.isEmpty { focused = false }
                    else { text = "" }
                }
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            } else if !focused {
                Text("⌘F")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ScribePalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 34)
        .background(ScribePalette.wash, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(focused ? ScribePalette.blue : ScribePalette.line, lineWidth: focused ? 1.5 : 0.75)
                .allowsHitTesting(false)
        }
    }
}

private struct ModelAvailabilityBadge: View {
    let title: String
    let ready: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: ready ? "checkmark.circle.fill" : "arrow.down.circle")
                .foregroundStyle(ready ? Color.green : Color.secondary)
            Text(title)
                .foregroundStyle(ready ? Color.primary : Color.secondary)
        }
        .font(.callout)
        .help(ready ? "\(title): downloaded" : "\(title): not downloaded")
    }
}

// MARK: - Usage

private struct UsageAnalyticsView: View {
    let history: [HistoryEntry]

    @Environment(AppIcons.self) private var icons

    private struct DayBucket: Identifiable {
        let date: Date
        let words: Int
        let dictations: Int
        var id: Date { date }
    }

    private struct AppBucket: Identifiable {
        let appName: String
        let bundleIdentifier: String
        let words: Int
        let dictations: Int
        var id: String { bundleIdentifier.isEmpty ? appName : bundleIdentifier }
    }

    private struct StyleBucket: Identifiable {
        let style: StyleProfileKind
        let count: Int
        let fraction: Double
        var id: StyleProfileKind { style }
    }

    private struct ComputedStats {
        let totalWords: Int
        let wordsLast7Days: Int
        let totalDictations: Int
        let dictationsLast7Days: Int
        let averageWordsPerDictation: Int
        let speakingSpeedWPM: Int?
        let peakSpeakingSpeedWPM: Int?
        let totalSpokenMinutes: Double
        let estimatedMinutesSaved: Double
        let currentStreakDays: Int
        let longestStreakDays: Int
        let medianLatencyMs: Double
        let directPasteRate: Double
        let daily14: [DayBucket]
        let wordsLast14Days: Int
        let dictationsLast14Days: Int
        let topApps: [AppBucket]
        let styles: [StyleBucket]
        let peakWindowLabel: String
    }

    private var stats: ComputedStats {
        let cal = Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        let sevenDaysAgo = cal.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart

        var totalWords = 0
        var words7 = 0
        var dictations7 = 0
        var timedWords = 0
        var timedDurationMs = 0.0
        var allTimedWords = 0
        var allTimedDurationMs = 0.0
        var peakWPM = 0
        var minutesSaved = 0.0
        var latencies: [Double] = []
        var directCount = 0
        var byDay: [Date: (words: Int, count: Int)] = [:]
        var byApp: [String: (name: String, bundleID: String, words: Int, count: Int)] = [:]
        var byStyle: [StyleProfileKind: Int] = [:]
        var byPeriod: [String: Int] = [:]

        for entry in history {
            let wc = entry.finalText.split(whereSeparator: { $0.isWhitespace }).count
            totalWords += wc
            if entry.createdAt >= sevenDaysAgo {
                words7 += wc
                dictations7 += 1
            }
            if entry.speechDurationMs > 0 && wc > 0 {
                let spokenMins = entry.speechDurationMs / 60_000.0
                allTimedWords += wc
                allTimedDurationMs += entry.speechDurationMs
                if entry.speechDurationMs >= 500 && wc >= 2 {
                    timedWords += wc
                    timedDurationMs += entry.speechDurationMs
                }
                if entry.speechDurationMs >= 1_500 && wc >= 5 {
                    let clipWPM = Int((Double(wc) / spokenMins).rounded())
                    if clipWPM <= 320 {
                        peakWPM = max(peakWPM, clipWPM)
                    }
                }
                minutesSaved += max(0.0, (Double(wc) / 45.0) - spokenMins)
            } else {
                // Legacy entries recorded before speechDurationMs: estimate vs 45 wpm typing / 145 wpm speaking
                minutesSaved += Double(wc) * ((1.0 / 45.0) - (1.0 / 145.0))
            }
            if entry.totalMs > 0 {
                latencies.append(entry.totalMs)
            }
            if entry.insertedDirectly {
                directCount += 1
            }

            let day = cal.startOfDay(for: entry.createdAt)
            let prevDay = byDay[day] ?? (0, 0)
            byDay[day] = (prevDay.words + wc, prevDay.count + 1)

            let appKey = entry.bundleIdentifier.isEmpty ? entry.appName : entry.bundleIdentifier.lowercased()
            let prevApp = byApp[appKey] ?? (entry.appName, entry.bundleIdentifier, 0, 0)
            byApp[appKey] = (prevApp.name, prevApp.bundleID, prevApp.words + wc, prevApp.count + 1)

            byStyle[entry.profile, default: 0] += 1

            let hr = cal.component(.hour, from: entry.createdAt)
            let period: String
            switch hr {
            case 5..<12: period = "in the morning"
            case 12..<17: period = "in the afternoon"
            case 17..<22: period = "in the evening"
            default: period = "late at night"
            }
            byPeriod[period, default: 0] += 1
        }

        let avgSpeakingWPM: Int?
        if timedDurationMs >= 500 && timedWords > 0 {
            avgSpeakingWPM = Int((Double(timedWords) / (timedDurationMs / 60_000.0)).rounded())
        } else if allTimedDurationMs > 0 && allTimedWords > 0 {
            avgSpeakingWPM = Int((Double(allTimedWords) / (allTimedDurationMs / 60_000.0)).rounded())
        } else {
            avgSpeakingWPM = nil
        }

        // 14-day daily chart series
        var daily14: [DayBucket] = []
        var words14 = 0
        var dictations14 = 0
        for offset in (0..<14).reversed() {
            if let day = cal.date(byAdding: .day, value: -offset, to: todayStart) {
                let d = byDay[day] ?? (0, 0)
                words14 += d.words
                dictations14 += d.count
                daily14.append(DayBucket(date: day, words: d.words, dictations: d.count))
            }
        }

        // Streaks (consecutive active calendar days)
        let activeDays = byDay.keys.sorted()
        var longest = 0
        var run = 0
        var previousDay: Date?
        for d in activeDays {
            if let prev = previousDay, let expected = cal.date(byAdding: .day, value: 1, to: prev), cal.isDate(d, inSameDayAs: expected) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previousDay = d
        }

        var currentStreak = 0
        var cursor = todayStart
        if byDay[cursor] == nil, let yesterday = cal.date(byAdding: .day, value: -1, to: todayStart), byDay[yesterday] != nil {
            cursor = yesterday
        }
        while byDay[cursor] != nil {
            currentStreak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }

        latencies.sort()
        let medianMs = latencies.isEmpty ? 0 : latencies[latencies.count / 2]
        let directRate = history.isEmpty ? 0 : Double(directCount) / Double(history.count)

        let topApps = byApp.values
            .map { AppBucket(appName: $0.name, bundleIdentifier: $0.bundleID, words: $0.words, dictations: $0.count) }
            .sorted { $0.words > $1.words }
            .prefix(6)

        let totalCount = max(1, history.count)
        let styles = byStyle
            .map { StyleBucket(style: $0.key, count: $0.value, fraction: Double($0.value) / Double(totalCount)) }
            .sorted { $0.count > $1.count }

        let peak = byPeriod.max(by: { $0.value < $1.value })?.key ?? ""

        return ComputedStats(
            totalWords: totalWords,
            wordsLast7Days: words7,
            totalDictations: history.count,
            dictationsLast7Days: dictations7,
            averageWordsPerDictation: history.isEmpty ? 0 : Int((Double(totalWords) / Double(history.count)).rounded()),
            speakingSpeedWPM: avgSpeakingWPM,
            peakSpeakingSpeedWPM: peakWPM > 0 ? peakWPM : nil,
            totalSpokenMinutes: allTimedDurationMs / 60_000.0,
            estimatedMinutesSaved: minutesSaved,
            currentStreakDays: currentStreak,
            longestStreakDays: longest,
            medianLatencyMs: medianMs,
            directPasteRate: directRate,
            daily14: daily14,
            wordsLast14Days: words14,
            dictationsLast14Days: dictations14,
            topApps: Array(topApps),
            styles: styles,
            peakWindowLabel: peak
        )
    }

    var body: some View {
        if history.isEmpty {
            ContentUnavailableView(
                "No usage yet",
                systemImage: "chart.bar",
                description: Text("Your speaking speed, word count, and time saved will appear after you dictate.")
            )
        } else {
            let s = stats
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        metricColumn(
                            value: s.totalWords.formatted(),
                            label: "Words dictated",
                            detail: "\(s.wordsLast7Days.formatted()) in 7 days"
                        )
                        metricColumn(
                            value: s.totalDictations.formatted(),
                            label: "Dictations",
                            detail: "\(s.dictationsLast7Days.formatted()) in 7 days"
                        )
                        metricColumn(
                            value: s.speakingSpeedWPM.map { "\($0) wpm" } ?? "—",
                            label: "Speaking speed",
                            detail: s.speakingSpeedWPM.map { String(format: "%.1f× typing speed", Double($0) / 45) }
                                ?? "No timed speech"
                        )
                        metricColumn(
                            value: formatTimeSaved(s.estimatedMinutesSaved),
                            label: "Time saved",
                            detail: "vs. typing at 45 wpm"
                        )
                    }
                    .padding(.vertical, 8)

                    ActivityChart(stats: s)
                        .padding(.vertical, 24)
                    HStack(alignment: .top, spacing: 32) {
                        topApps(s.topApps)
                        habits(s)
                    }
                    Text("Calculated on this Mac from your saved dictations.")
                        .font(.callout)
                        .foregroundStyle(ScribePalette.muted)
                        .padding(.top, 20)
                }
                .padding(.bottom, 28)
            }
        }
    }

    private struct ActivityChart: View {
        let stats: ComputedStats
        @State private var selectedDay: Date?

        var body: some View {
            let selected = stats.daily14.first { $0.date == selectedDay }
            let words = selected?.words ?? stats.wordsLast14Days
            let count = selected?.dictations ?? stats.dictationsLast14Days
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(selected?.date.formatted(.dateTime.weekday(.wide).month().day()) ?? "Last 14 days")
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text("\(words.formatted()) words in \(count.formatted()) \(count == 1 ? "dictation" : "dictations")")
                        .font(.callout)
                        .foregroundStyle(ScribePalette.muted)
                        .monospacedDigit()
                }
                Chart(stats.daily14) { item in
                    BarMark(
                        x: .value("Day", item.date, unit: .day),
                        y: .value("Words", item.words),
                        width: .ratio(0.55)
                    )
                    .foregroundStyle(ScribePalette.blue.gradient)
                    .opacity(selected == nil || item.date == selectedDay ? 1 : 0.4)
                    .cornerRadius(5)
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.75, dash: [4, 3]))
                            .foregroundStyle(ScribePalette.line)
                        AxisValueLabel()
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Rectangle().fill(.clear)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                guard case .active(let point) = phase,
                                      let frame = proxy.plotFrame,
                                      geometry[frame].contains(point),
                                      let date: Date = proxy.value(atX: point.x - geometry[frame].minX) else {
                                    selectedDay = nil
                                    return
                                }
                                selectedDay = Calendar.current.startOfDay(for: date)
                            }
                    }
                }
                .frame(height: 150)
            }
            .padding(20)
            .background(ScribePalette.wash, in: .rect(cornerRadius: 16))
        }
    }

    private func topApps(_ apps: [AppBucket]) -> some View {
        let maxWords = max(1, apps.first?.words ?? 1)
        return VStack(alignment: .leading, spacing: 13) {
            Text("Where you dictate")
                .font(.system(size: 16, weight: .semibold))
                .padding(.bottom, 4)
            ForEach(apps) { app in
                HStack(spacing: 10) {
                    AppIconTile(
                        image: icons.image(for: app.bundleIdentifier),
                        appName: app.appName, bundleIdentifier: app.bundleIdentifier
                    )
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(app.appName).lineLimit(1)
                            Spacer()
                            Text("\(app.words.formatted()) words")
                                .font(.callout)
                                .foregroundStyle(ScribePalette.muted)
                                .monospacedDigit()
                        }
                        GeometryReader { proxy in
                            Capsule().fill(ScribePalette.wash)
                            Capsule().fill(ScribePalette.blue.opacity(0.75))
                                .frame(width: proxy.size.width * CGFloat(app.words) / CGFloat(maxWords))
                        }
                        .frame(height: 5)
                    }
                }
                .help("\(app.dictations.formatted()) \(app.dictations == 1 ? "dictation" : "dictations")")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func habits(_ s: ComputedStats) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("Habits")
                .font(.system(size: 16, weight: .semibold))
                .padding(.bottom, 6)
            LabeledContent("Current streak", value: "\(s.currentStreakDays)d (best \(s.longestStreakDays)d)")
            if let peak = s.peakSpeakingSpeedWPM {
                LabeledContent("Fastest pace", value: "\(peak) wpm")
            }
            if s.totalSpokenMinutes > 0 {
                LabeledContent("Time spoken", value: formatTimeSaved(s.totalSpokenMinutes))
            }
            if s.medianLatencyMs > 0 {
                LabeledContent("Median transcription", value: String(format: "%.0f ms", s.medianLatencyMs))
            }
            LabeledContent("Average length", value: "\(s.averageWordsPerDictation) words")
            if !s.peakWindowLabel.isEmpty {
                LabeledContent("Most active", value: s.peakWindowLabel)
            }
            LabeledContent("Direct paste rate", value: String(format: "%.0f%%", s.directPasteRate * 100))
            if !s.styles.isEmpty {
                LabeledContent("Styles") {
                    Text(s.styles.prefix(3)
                        .map { "\($0.style.userLabel) \(Int(($0.fraction * 100).rounded()))%" }
                        .joined(separator: ", "))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .labeledContentStyle(DetailLineStyle())
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metricColumn(value: String, label: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(detail)
                .font(.callout)
                .foregroundStyle(ScribePalette.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatTimeSaved(_ minutes: Double) -> String {
        if minutes < 1 {
            let secs = Int((minutes * 60).rounded())
            return "\(secs)s"
        }
        if minutes < 60 {
            return "\(Int(minutes.rounded()))m"
        }
        let hours = Int(minutes.rounded()) / 60
        let remMins = Int(minutes.rounded()) % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }
}

private struct DetailLineStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline) {
            configuration.label
            Spacer(minLength: 8)
            configuration.content
                .foregroundStyle(ScribePalette.muted)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Permissions Banner & Rows

private struct PermissionsSetupBanner: View {
    let controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Finish setting up Scribe")
                        .font(.headline)
                    Text("Allow microphone and accessibility access to dictate into other apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 8) {
                PermissionRowView(
                    title: "Microphone",
                    detail: "Hears your voice.",
                    granted: controller.permissions.microphone,
                    actionTitle: "Allow"
                ) {
                    Task { _ = await controller.permissionsMonitor.requestMicrophoneAccess() }
                }

                PermissionRowView(
                    title: "Accessibility",
                    detail: "Listens for your shortcut key and pastes where your cursor is.",
                    granted: controller.permissions.accessibility,
                    actionTitle: "Open Settings"
                ) {
                    controller.permissionsMonitor.promptAccessibility()
                    controller.permissionsMonitor.openSystemSettingsAccessibility()
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5)
        )
    }
}

private struct PermissionRowView: View {
    let title: String
    let detail: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Allowed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - History list and rows

/// A snapshot for one version of the history. Entries are already newest-first
/// on both load and insertion, so adjacent dates share a single day calculation.
private struct HistoryResults: Sendable {
    struct Day: Identifiable, Sendable {
        let id: Date
        let entries: ArraySlice<HistoryEntry>

        var title: String {
            let calendar = Calendar.current
            if calendar.isDateInToday(id) { return "Today" }
            if calendar.isDateInYesterday(id) { return "Yesterday" }
            return id.formatted(.dateTime.weekday(.wide).month(.wide).day())
        }
    }

    let entries: [HistoryEntry]
    let days: [Day]

    init(_ entries: [HistoryEntry], calendar: Calendar = .current) {
        self.entries = entries
        var remaining = entries[...]
        var days = [Day]()
        while let first = remaining.first {
            let day = calendar.startOfDay(for: first.createdAt)
            let end = remaining.firstIndex { $0.createdAt < day } ?? remaining.endIndex
            days.append(Day(id: day, entries: remaining[..<end]))
            remaining = remaining[end...]
        }
        self.days = days
    }
}

/// One index per window, built on demand. Dictation doesn't pay for day
/// grouping or app menus when the companion is closed.
@MainActor
private final class HistoryIndex {
    private var revision: Int?
    private var calendar = Calendar.current
    private(set) var apps: [String] = []
    private(set) var all = HistoryResults([])

    func update(from controller: AppController) -> HistoryIndex {
        let current = Calendar.current
        guard revision != controller.historyRevision || current != calendar else { return self }
        revision = controller.historyRevision
        calendar = current
        let entries = controller.history
        apps = Set(entries.map(\.appName)).filter { !$0.isEmpty }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        all = HistoryResults(entries, calendar: current)
        return self
    }
}

private struct HistoryList: View {
    let results: HistoryResults
    let controller: AppController
    @Binding var selection: UUID?
    @FocusState private var focused: Bool

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(results.days) { day in
                        Section {
                            ForEach(day.entries) { entry in
                                HistoryRowView(
                                    entry: entry,
                                    controller: controller,
                                    onSelect: {
                                        selection = entry.id
                                        focused = true
                                    },
                                    onDelete: { delete(entry) }
                                )
                                .padding(.horizontal, 8)
                                .background {
                                    if selection == entry.id {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(ScribePalette.blue.opacity(focused ? 0.16 : 0.08))
                                    }
                                }
                                .accessibilityAddTraits(selection == entry.id ? .isSelected : [])
                            }
                        } header: {
                            HStack(spacing: 10) {
                                Text(day.title)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(ScribePalette.ink)
                                    .accessibilityAddTraits(.isHeader)
                                Rectangle().fill(ScribePalette.line).frame(height: 1)
                                Text("\(day.entries.count.formatted()) \(day.entries.count == 1 ? "dictation" : "dictations")")
                                    .font(.callout)
                                    .foregroundStyle(ScribePalette.muted)
                            }
                            .padding(8)
                        }
                    }
                }
            }
            .padding(.horizontal, -8)
            .focusable(true, interactions: .edit)
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(.downArrow) { move(1, in: scroll) }
            .onKeyPress(.upArrow) { move(-1, in: scroll) }
            .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { _ in
                guard focused, let entry = results.entries.first(where: { $0.id == selection }) else {
                    return .ignored
                }
                delete(entry)
                return .handled
            }
        }
    }

    private func move(_ amount: Int, in scroll: ScrollViewProxy) -> KeyPress.Result {
        let entries = results.entries
        guard !entries.isEmpty else { return .ignored }
        let index = entries.firstIndex { $0.id == selection }
        let next = index.map { min(entries.count - 1, max(0, $0 + amount)) } ?? 0
        selection = entries[next].id
        scroll.scrollTo(entries[next].id)
        return .handled
    }

    private func delete(_ entry: HistoryEntry) {
        if selection == entry.id { selection = nil }
        controller.deleteHistoryEntry(entry)
    }
}

private struct HistoryRowView: View {
    let entry: HistoryEntry
    let controller: AppController
    @State private var savingFlag = false
    @State private var flagFailed = false
    let onSelect: () -> Void
    let onDelete: () -> Void

    @Environment(\.backgroundProminence) private var prominence
    @Environment(AppIcons.self) private var icons
    @State private var showingAbout = false
    @State private var showingTeachWord = false
    @State private var isCopied = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var expanded = false
    @State private var clipped = false

    private func onCopy() {
        controller.copyHistoryEntry(entry)
        copyFeedbackTask?.cancel()
        isCopied = true
        copyFeedbackTask = Task {
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            isCopied = false
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AppIconTile(
                image: icons.image(for: entry.bundleIdentifier),
                appName: entry.appName,
                bundleIdentifier: entry.bundleIdentifier,
                size: 34
            )
            .onTapGesture(perform: onSelect)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Button(action: onSelect) {
                        HStack(spacing: 10) {
                            Text(entry.appName.isEmpty ? "Dictation" : entry.appName)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            Text(entry.createdAt.formatted(date: .omitted, time: .shortened))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            if entry.speechDurationMs > 0 {
                                Label(duration, systemImage: "waveform")
                                    .labelStyle(.titleAndIcon)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            if entry.isFlagged {
                                Image(systemName: "flag.fill")
                                    .foregroundStyle(prominence == .increased ? Color.white : ScribePalette.amber)
                                    .accessibilityLabel("Flagged mistake")
                                    .help("Flagged mistake")
                            }
                            if !entry.insertedDirectly {
                                Label("Not pasted", systemImage: "exclamationmark.circle")
                                    .foregroundStyle(prominence == .increased ? Color.white : ScribePalette.amber)
                                    .help("Copy this dictation to paste it again.")
                            }
                            Spacer(minLength: 4)
                        }
                        .frame(minHeight: 27)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Select this dictation")
                    actions
                }
                .font(.callout)
                .lineLimit(1)
                transcript
                if expanded || clipped {
                    Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                        .font(.callout.weight(.medium))
                        .buttonStyle(.link)
                        .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy", action: onCopy)
            Button("Teach word…") { showingTeachWord = true }
            options
        }
        .alert("Couldn’t save the flag", isPresented: $flagFailed) {
            Button("OK", role: .cancel) {}
        }
        .popover(isPresented: $showingAbout, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("About this dictation")
                    .font(.headline)
                LabeledContent("App", value: entry.appName)
                LabeledContent("Style", value: entry.profile.userLabel)
                LabeledContent("Model", value: entry.engineUsed.userModelLabel)
                if entry.speechDurationMs >= 400 {
                    let words = entry.finalText.split(whereSeparator: { $0.isWhitespace }).count
                    let wpm = Int((Double(words) / (entry.speechDurationMs / 60_000.0)).rounded())
                    if wpm > 0 {
                        LabeledContent("Speaking speed", value: "\(wpm) wpm")
                            .monospacedDigit()
                    }
                }
                LabeledContent("Transcription", value: String(format: "%.0f ms", entry.totalMs))
                    .monospacedDigit()
                if entry.usedStageB {
                    LabeledContent("Rewrite", value: "AI")
                }
                if entry.rawText != entry.finalText.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Divider()
                    Text("Before cleanup").fontWeight(.semibold)
                    ScrollView {
                        Text(verbatim: entry.rawText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 140)
                }
            }
            .font(.callout)
            .labeledContentStyle(DetailLineStyle())
            .padding(18)
            .frame(width: 320)
        }
    }

    private var flagButton: some View {
        Button {
            savingFlag = true
            Task {
                defer { savingFlag = false }
                do {
                    try await controller.setHistoryFlag(!entry.isFlagged, for: entry.id)
                } catch {
                    flagFailed = true
                }
            }
        } label: {
            Label(entry.isFlagged ? "Remove flag" : "Flag mistake",
                  systemImage: entry.isFlagged ? "flag.slash" : "flag")
        }
        .disabled(savingFlag)
        .help("Saved only on this Mac")
    }

    private var duration: String {
        let seconds = max(1, Int((entry.speechDurationMs / 1000).rounded()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var transcript: some View {
        Text(entry.finalText)
            .font(.system(size: 15))
            .lineLimit(expanded ? nil : 4)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineSpacing(3)
            .onPreferenceChange(Text.LayoutKey.self) { layouts in
                clipped = layouts.first?.layout.isTruncated == true
            }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            Button { showingTeachWord = true } label: {
                Image(systemName: "book.closed")
                    .frame(width: 27, height: 27)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Teach Scribe a word from this dictation")
            .accessibilityLabel("Teach word")
            .popover(isPresented: $showingTeachWord, arrowEdge: .trailing) {
                TeachWordFromHistoryPopover(
                    transcript: entry.rawText,
                    onSave: { spoken, replacement in
                        controller.teachDictionaryWord(spoken: spoken, replacement: replacement)
                        showingTeachWord = false
                    },
                    onCancel: { showingTeachWord = false }
                )
            }

            Button(action: onCopy) {
                HStack(spacing: 5) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    Text(isCopied ? "Copied" : "Copy")
                        .font(.callout.weight(.medium))
                }
                .frame(width: 74, height: 27)
                .background((isCopied ? Color.green : ScribePalette.blue).opacity(0.09),
                            in: .rect(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(prominence == .increased ? Color.white : (isCopied ? Color.green : ScribePalette.blue))
            .help("Copy dictation")

            Menu {
                options
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 25, height: 27)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Dictation options")
            .help("Flag a mistake, view details or delete")
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    @ViewBuilder
    private var options: some View {
        flagButton
        Button("About this dictation") { showingAbout = true }
        Divider()
        Button("Delete", role: .destructive, action: onDelete)
    }
}

private struct TeachWordFromHistoryPopover: View {
    let transcript: String
    let onSave: (String, String) -> Void
    let onCancel: () -> Void

    @State private var spoken: String = ""
    @State private var replacement: String = ""
    @FocusState private var replacementFocused: Bool

    private var candidateWords: [String] {
        let trimChars = CharacterSet(charactersIn: ".,!?;:\"'()[]{}“”‘’—-")
        var seen = Set<String>()
        var out: [String] = []
        for raw in transcript.split(whereSeparator: { $0.isWhitespace }) {
            let clean = String(raw).trimmingCharacters(in: trimChars)
            guard clean.count >= 2 else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                out.append(clean)
            }
            if out.count >= 28 { break }
        }
        return out
    }

    private var canSave: Bool {
        !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Teach Scribe a word")
                .font(.headline)

            Text("Select a word Scribe heard or type a phrase, then enter the spelling you want.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !candidateWords.isEmpty {
                ScrollView {
                    HistoryWordChipFlowLayout(spacing: 6) {
                        ForEach(candidateWords, id: \.self) { word in
                            let selected = spoken.caseInsensitiveCompare(word) == .orderedSame
                            Button {
                                spoken = word
                                replacement = word
                                replacementFocused = true
                            } label: {
                                Text(word)
                                    .font(.callout)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(selected ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.07))
                                    )
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(2)
                }
                .frame(maxHeight: 112)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("When I say")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .trailing)
                    TextField("Misheard word or phrase", text: $spoken)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 8) {
                    Text("Write it as")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .trailing)
                    TextField("Exact spelling", text: $replacement)
                        .textFieldStyle(.roundedBorder)
                        .focused($replacementFocused)
                        .onSubmit {
                            if canSave { onSave(spoken, replacement) }
                        }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
                Button("Save to Dictionary") {
                    onSave(spoken, replacement)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}

private struct HistoryWordChipFlowLayout: SwiftUI.Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 310
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0
        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW {
                x = 0
                y += rowH + spacing
                rowH = 0
            }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0
        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX
                y += rowH + spacing
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

// MARK: - Dictionary & Snippet Rows

private struct DictionaryWordRow: View {
    @Binding var entry: DictionaryEntry
    @Binding var editingEntry: UUID?
    let onSave: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Toggle("Use this word", isOn: $entry.enabled)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help("Use this word")
                .onChange(of: entry.enabled) { _, _ in onSave() }

            TextField("When I say", text: $entry.spoken)
                .textFieldStyle(.plain)
                .foregroundStyle(.secondary)
                .focused($isFocused)
                .onSubmit { onSave() }

            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.tertiary)

            TextField("Write it as", text: $entry.replacement)
                .textFieldStyle(.plain)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .focused($isFocused)
                .onSubmit { onSave() }

            Spacer(minLength: 8)

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .opacity(isHovered ? 1 : 0.65)
            .help("Delete")
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            if focused { editingEntry = entry.id }
            else {
                if editingEntry == entry.id { editingEntry = nil }
                onSave()
            }
        }
        .onDisappear {
            if editingEntry == entry.id {
                editingEntry = nil
                onSave()
            }
        }
        .contextMenu {
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

private struct SnippetRow: View {
    @Binding var entry: SnippetEntry
    @Binding var editingEntry: UUID?
    let onSave: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("Use this snippet", isOn: $entry.enabled)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.top, 2)
                .help("Use this snippet")
                .onChange(of: entry.enabled) { _, _ in onSave() }

            VStack(alignment: .leading, spacing: 2) {
                TextField("Say", text: $entry.trigger)
                    .textFieldStyle(.plain)
                    .fontWeight(.medium)
                    .focused($isFocused)
                    .onSubmit { onSave() }

                TextField("Insert", text: $entry.expansion, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(ScribePalette.muted)
                    .lineLimit(1...4)
                    .focused($isFocused)
                    .onSubmit { onSave() }
            }

            Spacer(minLength: 8)

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .opacity(isHovered ? 1 : 0.65)
            .help("Delete")
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            if focused { editingEntry = entry.id }
            else {
                if editingEntry == entry.id { editingEntry = nil }
                onSave()
            }
        }
        .onDisappear {
            if editingEntry == entry.id {
                editingEntry = nil
                onSave()
            }
        }
        .contextMenu {
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - App Styles: Guide, Panels, Rows

/// Shows how each style changes the same words between speech and insertion.
private struct StyleGuideView: View {
    let keepsTerminalLineBreaks: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(StyleProfileKind.allCases) { kind in
                StyleGuideEntry(kind: kind, keepsTerminalLineBreaks: keepsTerminalLineBreaks)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StyleGuideEntry: View {
    let kind: StyleProfileKind
    let keepsTerminalLineBreaks: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            StyleGlyphTile(kind: kind)

            VStack(alignment: .leading, spacing: 4) {
                Text(kind.userLabel)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(minHeight: 22)
                Text(kind.guideCaption(keepsTerminalLineBreaks: keepsTerminalLineBreaks))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                StyleExamplePair(kind: kind)
                    .padding(.top, 6)
            }
        }
    }
}

/// Small tinted rounded-square symbol that identifies a style.
private struct StyleGlyphTile: View {
    let kind: StyleProfileKind

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(kind.tint.opacity(0.16))
            .overlay(
                Image(systemName: kind.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(kind.tint)
            )
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
    }
}

/// "You say" line above "Cadence types" line; the tinted caret marks where the text lands at your cursor.
private struct StyleExamplePair: View {
    let kind: StyleProfileKind

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ScribePalette.muted)
                    .frame(width: 14)
                Text("\u{201C}\(kind.spokenExample)\u{201D}")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help("What you say")

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "character.cursor.ibeam")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ScribePalette.muted)
                    .frame(width: 14)
                HStack(alignment: .center, spacing: 1) {
                    Text(kind.typedExample)
                        .font(kind.typesCode ? .system(size: 11.5, design: .monospaced) : .callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    RoundedRectangle(cornerRadius: 0.75)
                        .fill(kind.tint)
                        .frame(width: 1.5, height: 14)
                }
            }
            .help("What Scribe types")
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Example. You say: \(kind.spokenExample). Scribe types: \(kind.typedExample)")
    }
}

private struct StyleRulesPanel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ScribePalette.wash, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(ScribePalette.line, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}

/// Native menu picker shared by the default style and every app row, so all controls line up.
private struct StyleMenuPicker: View {
    @Binding var selection: StyleProfileKind

    var body: some View {
        Picker("Style", selection: $selection) {
            ForEach(StyleProfileKind.allCases) { kind in
                Label(kind.userLabel, systemImage: kind.symbol)
                    .tag(kind)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(width: 148)
        .help(selection.userCaption)
    }
}

/// Keep both hits and misses for the lifetime of this window. Looking up the same
/// bundle through Launch Services for every row stalls the main thread on scroll.
@MainActor @Observable
private final class AppIcons {
    private final class Lookup {
        let image: NSImage?

        init(bundleID: String) {
            let workspace = NSWorkspace.shared
            image = workspace.urlForApplication(withBundleIdentifier: bundleID).map {
                workspace.icon(forFile: $0.path)
            }
        }
    }

    private let cache = NSCache<NSString, Lookup>()

    init() { cache.countLimit = 128 }

    func image(for bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        let key = bundleID as NSString
        if let cached = cache.object(forKey: key) { return cached.image }
        let lookup = Lookup(bundleID: bundleID)
        cache.setObject(lookup, forKey: key)
        return lookup.image
    }
}

/// Real app icon when installed; otherwise a crisp tinted monogram tile sized to match macOS icon artwork.
private struct AppIconTile: View {
    let image: NSImage?
    let appName: String
    let bundleIdentifier: String
    var size: CGFloat = 28

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            } else {
                // macOS icon artwork fills about 80% of its canvas, so the tile does too.
                let tile = (size * 0.8).rounded()
                RoundedRectangle(cornerRadius: tile * 0.26, style: .continuous)
                    .fill(tint.opacity(0.15))
                    .overlay(
                        RoundedRectangle(cornerRadius: tile * 0.26, style: .continuous)
                            .strokeBorder(tint.opacity(0.3), lineWidth: 0.5)
                    )
                    .overlay(
                        Text(monogram)
                            .font(.system(size: tile * 0.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(tint)
                    )
                    .frame(width: tile, height: tile)
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    /// "Slack" -> "S"; brand names like "iTerm2" keep their lowercase lead -> "i".
    private var monogram: String {
        let trimmed = appName.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return "?" }
        let second = trimmed.dropFirst().first
        if first.isLowercase, let second, second.isUppercase {
            return String(first)
        }
        return String(first).uppercased()
    }

    /// Brand-adjacent system colors for the presets; a stable pick for everything else.
    private var tint: Color {
        switch bundleIdentifier.lowercased() {
        case "com.tinyspeck.slackmacgap": return .purple
        case "com.hnc.discord": return .indigo
        case "com.todesktop.230313mzl4w4u92": return .gray
        case "dev.zed.zed": return .blue
        case "com.googlecode.iterm2": return .green
        case "dev.warp.warp-stable": return .teal
        case "com.mitchellh.ghostty": return .indigo
        default:
            let palette: [Color] = [.blue, .teal, .indigo, .orange, .pink, .mint, .brown, .cyan]
            let hash = bundleIdentifier.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
            return palette[hash % palette.count]
        }
    }
}

// MARK: - App Style Row

private struct AppStyleRowView: View {
    @Binding var rule: AppProfileRule
    let onSave: () -> Void
    let onRemove: () -> Void

    @State private var isHovered: Bool = false

    @Environment(AppIcons.self) private var icons

    private var isForcedTerminal: Bool {
        TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: rule.bundleIdentifier)
    }

    var body: some View {
        let icon = icons.image(for: rule.bundleIdentifier)

        HStack(spacing: 12) {
            AppIconTile(image: icon, appName: rule.appName, bundleIdentifier: rule.bundleIdentifier)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(rule.appName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if icon == nil {
                    Text("Not installed")
                        .font(.system(size: 11))
                        .foregroundStyle(ScribePalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            Spacer(minLength: 12)

            if isForcedTerminal {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("Terminal")
                }
                .foregroundStyle(.secondary)
                .padding(.leading, 9)
                .frame(width: 148, alignment: .leading)
                .help("Terminals always use Terminal style, so nothing runs before you press Return.")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Style: Terminal. Always on for terminal apps.")
            } else {
                StyleMenuPicker(selection: $rule.profile)
                    .onChange(of: rule.profile) { _, _ in onSave() }
            }

            Button(action: onRemove) {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .opacity(isHovered ? 1 : 0.65)
            .help("Remove \(rule.appName)")
            .accessibilityLabel("Remove \(rule.appName)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Remove", role: .destructive, action: onRemove)
        }
    }
}

// MARK: - Indicator Style Mini Preview Tile (3 positions, static, zero animation)

/// Compact screen thumbnail that stretches to share the row evenly with its siblings.
private struct IndicatorStyleTile: View {
    let style: IndicatorStyle
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ScribePalette.blue.opacity(isSelected ? 0.16 : 0.05))

                    switch style {
                    case .notchPill:
                        VStack(spacing: 0) {
                            NotchShape(topRadius: 3, bottomRadius: 6)
                                .fill(Color.black)
                                .frame(width: 68, height: 15)
                                .overlay {
                                    HStack(spacing: 0) {
                                        miniBars.padding(.leading, 8)
                                        Spacer()
                                        Capsule()
                                            .fill(Color.white.opacity(0.65))
                                            .frame(width: 11, height: 2.5)
                                            .padding(.trailing, 8)
                                    }
                                }
                            Spacer(minLength: 0)
                        }

                    case .floatingCapsule:
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 6)
                            miniCapsule
                                .padding(.top, 5)
                            Spacer(minLength: 0)
                        }

                    case .bottomCapsule:
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            miniCapsule
                                .padding(.bottom, 4)
                            // Tiny static Dock silhouette
                            Capsule()
                                .fill(Color.primary.opacity(0.14))
                                .frame(width: 48, height: 4)
                                .padding(.bottom, 3)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 78)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isSelected ? ScribePalette.blue : Color.primary.opacity(0.12),
                            lineWidth: isSelected ? 2 : 0.75
                        )
                )

                Text(title)
                    .font(.callout)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pill position: \(title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var miniCapsule: some View {
        Capsule(style: .continuous)
            .fill(Color.black.opacity(0.88))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
            )
            .frame(width: 62, height: 14)
            .overlay {
                HStack(spacing: 0) {
                    miniBars.padding(.leading, 7)
                    Spacer()
                    Capsule()
                        .fill(Color.white.opacity(0.65))
                        .frame(width: 12, height: 2.5)
                        .padding(.trailing, 7)
                }
            }
    }

    private var miniBars: some View {
        HStack(spacing: 1.5) {
            Capsule().fill(Color.white.opacity(0.6)).frame(width: 1.5, height: 4)
            Capsule().fill(Color.white.opacity(0.85)).frame(width: 1.5, height: 8)
            Capsule().fill(Color.white).frame(width: 1.5, height: 6)
        }
    }
}
