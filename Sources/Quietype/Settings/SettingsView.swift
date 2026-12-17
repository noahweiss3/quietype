import AppKit
import Charts
import QuietypeCore
import QuietypeKit
import ServiceManagement
import SwiftUI

enum SettingsTab: Hashable {
    case general
    case dictionary
    case snippets
    case history
    case insights
}

/// Which Settings tab shows, so other windows can open Settings on a given tab.
@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var tab = SettingsTab.general
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: AppController
    @ObservedObject var suggestions: DictionarySuggestionsModel
    @ObservedObject var navigation: SettingsNavigation

    /// The tab view doesn't draw `.badge` on macOS, so the count goes in the title.
    private var dictionaryTitle: String {
        suggestions.pending.isEmpty ? "Dictionary" : "Dictionary (\(suggestions.pending.count))"
    }

    var body: some View {
        TabView(selection: $navigation.tab) {
            GeneralTab(settings: settings, controller: controller, cleanup: controller.cleanup)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            DictionaryTab(settings: settings, suggestions: suggestions)
                .tabItem { Label(dictionaryTitle, systemImage: "character.book.closed") }
                .tag(SettingsTab.dictionary)
            SnippetsTab(settings: settings)
                .tabItem { Label("Snippets", systemImage: "text.badge.plus") }
                .tag(SettingsTab.snippets)
            HistoryTab(settings: settings, controller: controller)
                .tabItem { Label("History", systemImage: "clock") }
                .tag(SettingsTab.history)
            InsightsTab(settings: settings, controller: controller)
                .tabItem { Label("Insights", systemImage: "chart.bar.xaxis") }
                .tag(SettingsTab.insights)
        }
        .padding(16)
        .frame(width: 580, height: 560)
    }
}

private struct GeneralTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: AppController
    @ObservedObject var cleanup: CleanupModelLoader
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchAtLoginError: String?
    /// Set while the toggle is put back after a failure, so that change isn't applied again.
    @State private var revertingLaunchAtLogin = false

    var body: some View {
        Form {
            Section("Permissions") {
                PermissionRow(
                    title: "Microphone",
                    granted: controller.microphoneGranted,
                    action: { Task { await controller.requestMicrophone() } }
                )
                PermissionRow(
                    title: "Accessibility (hotkey and pasting)",
                    granted: controller.accessibilityGranted,
                    action: {
                        Permissions.promptForAccessibility()
                        Permissions.openAccessibilitySettings()
                    }
                )
            }

            Section("Dictation") {
                Picker("Dictation key", selection: $settings.dictationKey) {
                    ForEach(DictationKey.allCases) { Text($0.displayName).tag($0) }
                }
                Toggle("Hold to talk", isOn: $settings.holdToTalkEnabled)
                    .toggleStyle(.switch)
                Toggle("Double-tap for hands-free", isOn: $settings.doubleTapEnabled)
                    .toggleStyle(.switch)
                Text(settings.dictationHint).font(.caption).foregroundStyle(.secondary)
                if settings.dictationKey == .fn {
                    Text("Set System Settings › Keyboard › “Press 🌐 key to” to “Do Nothing”.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Toggle("Add a space after each dictation", isOn: $settings.appendTrailingSpace)
                Toggle("Play sounds", isOn: $settings.playSounds)
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        if revertingLaunchAtLogin {
                            revertingLaunchAtLogin = false
                            return
                        }
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                            launchAtLoginError = nil
                        } catch {
                            launchAtLoginError = """
                                Couldn't \(enabled ? "turn on" : "turn off") launch at login: \
                                \(error.localizedDescription) You can change it in System Settings › General › \
                                Login Items.
                                """
                            let actual = SMAppService.mainApp.status == .enabled
                            if actual != enabled {
                                revertingLaunchAtLogin = true
                                launchAtLogin = actual
                            }
                        }
                    }
                if let launchAtLoginError {
                    Text(launchAtLoginError).font(.caption).foregroundStyle(.orange).fixedSize(
                        horizontal: false, vertical: true)
                }
            }

            Section("Speech recognition") {
                Picker("Model", selection: $settings.speechModel) {
                    ForEach(ParakeetTranscriber.Variant.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                StatusRow(state: controller.speechState)
                if controller.speechState.isFailed {
                    HStack {
                        Spacer()
                        Button("Retry") { Task { await controller.loadSpeechModel() } }
                    }
                }
            }

            Section("Cleanup") {
                Picker("Mode", selection: $settings.cleanupMode) {
                    ForEach(CleanupMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                Toggle("Remove filler words", isOn: $settings.removeFillerWords)
                Text(
                    settings.removeFillerWords
                        ? "Strips “um”, “uh”, filler “like”, “you know”, and “sort of” while keeping meaning intact."
                        : "Keeps filler words as spoken. Stutters and spoken corrections still apply."
                )
                .font(.caption).foregroundStyle(.secondary)
                // Shown in rules-only mode too, since meeting notes still need the model.
                Picker("Model", selection: $settings.cleanupModelID) {
                    ForEach(CleanupModel.all) { Text($0.name).tag($0.id) }
                }
                Text(
                    settings.cleanupMode == .rulesOnly
                        ? "Used only for meeting notes in this mode. \(settings.cleanupModel.detail)"
                        : settings.cleanupModel.detail
                )
                .font(.caption).foregroundStyle(.secondary)
                if cleanup.isDownloaded || cleanup.state.isDownloading {
                    StatusRow(state: cleanup.state)
                    if cleanup.state.isFailed {
                        HStack {
                            Spacer()
                            Button("Retry Loading") { cleanup.retryLoad() }
                            Button("Download Again") { cleanup.download(replacing: true) }
                        }
                        Text("A new download replaces the model only once its checksum matches.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if case let .downloadFailed(message) = cleanup.state {
                    HStack {
                        Text("Download failed: \(message)")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Retry") { cleanup.download() }
                    }
                } else {
                    Button("Download \(settings.cleanupModel.name)") { cleanup.download() }
                }
                if settings.cleanupMode != .rulesOnly {
                    Toggle("Speculative decoding (faster, same output)", isOn: $settings.speculativeDecoding)
                    if settings.speculativeDecoding, cleanup.speculationPaysOff == false {
                        Text("Inactive on this Mac: checking draft tokens in a batch costs more here than it saves.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            controller.refreshPermissions()
            settings.hasCompletedSetup = true
        }
    }
}

private struct PermissionRow: View {
    var title: String
    var granted: Bool
    var action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
            Spacer()
            if !granted { Button("Grant…", action: action) }
        }
    }
}

private struct StatusRow: View {
    var state: ModelState

    var body: some View {
        HStack {
            Text("Status")
            Spacer()
            if case let .downloading(fraction) = state {
                ProgressView(value: fraction).frame(width: 140)
            }
            Text(state.summary)
                .foregroundStyle(state == .ready ? .green : .secondary)
                .lineLimit(2)
        }
    }
}

private struct DictionaryTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var suggestions: DictionarySuggestionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Pinned above the editor so it's the first thing on the tab; gone when nothing is pending.
            DictionarySuggestionsSection(model: suggestions)
            VStack(alignment: .leading, spacing: 2) {
                Text("Names and terms Quietype should spell your way. One per line.")
                    .padding(.bottom, 2)
                Text(
                    """
                    “Kubernetes” fixes spelling and casing. “cooper netties -> Kubernetes” replaces what the \
                    transcriber heard.
                    """
                )
                .font(.caption).foregroundStyle(.secondary)
                Text(
                    "A term on its own line also fixes misspellings that sound like it, such as “Versel” for “Vercel”."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $settings.dictionaryText)
                .font(.system(.body, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
                .frame(minHeight: 90)
        }
    }
}

private struct SnippetsTab: View {
    private enum FocusField: Hashable {
        case draftTrigger
        case draftText
        case editTrigger(UUID)
    }

    @ObservedObject var settings: AppSettings
    @State private var searchText = ""
    @State private var isComposerOpen = false
    @State private var draftTrigger = ""
    @State private var draftText = ""
    @State private var editingID: UUID?
    @FocusState private var focusedField: FocusField?

    private var showComposer: Bool { isComposerOpen || settings.snippets.isEmpty }

    private var canSaveDraft: Bool {
        !draftTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredSnippets: [Snippet] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return settings.snippets }
        return settings.snippets.filter {
            $0.trigger.localizedCaseInsensitiveContains(query) || $0.text.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Say a trigger phrase and Quietype types the text instead.")
                Text(
                    """
                    Triggers work anywhere in a dictation and ignore case, punctuation and spacing. They match whole \
                    words, so pick phrases you won't say otherwise: “my LinkedIn link” rather than “address”.
                    """
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("Filter snippets…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                if showComposer && !settings.snippets.isEmpty {
                    Button("Close") { closeComposer() }
                } else {
                    Button("+ New Snippet") { openComposer() }
                        .buttonStyle(.borderedProminent)
                }
            }

            if showComposer {
                composerCard
            }

            if filteredSnippets.isEmpty {
                Spacer()
                Text(
                    settings.snippets.isEmpty
                        ? "Your saved snippets will appear here." : "No snippets match your filter."
                )
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredSnippets) { snippet in
                            if editingID == snippet.id {
                                expandedRow(snippet)
                            } else {
                                compactRow(snippet)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack {
                Text(countSummary).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("Click a row to edit · Expanded text is pasted exactly as written.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("New Snippet").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("⌘↩ to save").font(.caption2).foregroundStyle(.tertiary)
            }
            TextField("Trigger phrase, e.g. my LinkedIn link", text: $draftTrigger)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: .draftTrigger)
                .onSubmit { focusedField = .draftText }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $draftText)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 54)
                    .focused($focusedField, equals: .draftText)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                if draftText.isEmpty {
                    Text("Text to paste (⌘V supported)…")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
            if let draftClash = clash(forTrigger: draftTrigger, excluding: nil) {
                Text(draftClash).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Text("Expanded text is pasted verbatim.").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if !settings.snippets.isEmpty {
                    Button("Cancel") { closeComposer() }
                }
                Button("Save Snippet") { saveDraft() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSaveDraft)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    private func compactRow(_ snippet: Snippet) -> some View {
        let preview = snippet.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ↵ ")
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(snippet.trigger.isEmpty ? "(no trigger)" : snippet.trigger)
                    .fontWeight(.medium)
                    .foregroundStyle(snippet.trigger.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                Text("→")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(preview.isEmpty ? "(empty)" : preview)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button {
                    delete(snippet.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete snippet")
            }
            if let clash = clash(for: snippet) {
                Text(clash).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            isComposerOpen = false
            editingID = snippet.id
            focusedField = .editTrigger(snippet.id)
        }
    }

    private func expandedRow(_ snippet: Snippet) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Trigger, e.g. my LinkedIn", text: binding(snippet.id, \.trigger))
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .editTrigger(snippet.id))
                Button("Done") { editingID = nil }
                    .controlSize(.small)
                Button {
                    delete(snippet.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete snippet")
            }
            TextEditor(text: binding(snippet.id, \.text))
                .font(.system(.body, design: .monospaced))
                .frame(height: snippet.text.contains("\n") ? 72 : 44)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
            if let clash = clash(for: snippet) {
                Text(clash).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.4), lineWidth: 1)
        )
    }

    private var countSummary: String {
        let total = settings.snippets.count
        let shown = filteredSnippets.count
        let noun = total == 1 ? "snippet" : "snippets"
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(shown) of \(total) \(noun)"
        }
        return "\(total) \(noun)"
    }

    private func openComposer() {
        editingID = nil
        isComposerOpen = true
        focusedField = .draftTrigger
    }

    private func closeComposer() {
        isComposerOpen = false
        draftTrigger = ""
        draftText = ""
    }

    private func saveDraft() {
        guard canSaveDraft else { return }
        let trimmedTrigger = draftTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.snippets.insert(Snippet(trigger: trimmedTrigger, text: draftText), at: 0)
        draftTrigger = ""
        draftText = ""
        isComposerOpen = false
        searchText = ""
    }

    private func delete(_ id: UUID) {
        if editingID == id { editingID = nil }
        settings.snippets.removeAll { $0.id == id }
    }

    /// Bindings by id rather than index, so deleting a row never points a field at the wrong snippet.
    private func binding(_ id: UUID, _ field: WritableKeyPath<Snippet, String>) -> Binding<String> {
        Binding(
            get: { settings.snippets.first { $0.id == id }?[keyPath: field] ?? "" },
            set: { value in
                guard let index = settings.snippets.firstIndex(where: { $0.id == id }) else { return }
                settings.snippets[index][keyPath: field] = value
            }
        )
    }

    private func clash(for snippet: Snippet) -> String? {
        clash(forTrigger: snippet.trigger, excluding: snippet.id)
    }

    private func clash(forTrigger trigger: String, excluding id: UUID?) -> String? {
        let key = Snippet(trigger: trigger, text: "").key
        guard !key.isEmpty,
            settings.snippets.contains(where: { $0.id != id && $0.key == key })
        else { return nil }
        return "Another snippet has the same trigger; only one of them will be used."
    }
}

private struct HistoryTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading) {
            Toggle("Keep history", isOn: $settings.keepHistory)
            Text(
                settings.keepHistory
                    ? "Your last 1,000 dictations are saved on this Mac as plain text."
                    : "New dictations aren't saved. Entries already here stay until you clear them."
            )
            .font(.caption).foregroundStyle(.secondary)
            if controller.history.isEmpty {
                Spacer()
                Text("No dictations yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(controller.history) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.result.text).textSelection(.enabled)
                        if entry.result.raw != entry.result.text {
                            Text(entry.result.raw).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Text(timing(entry)).font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                    .contextMenu {
                        Button("Copy") { Paster.copy(entry.result.text) }
                        Button("Copy Raw Transcript") { Paster.copy(entry.result.raw) }
                    }
                }
            }
            if let error = controller.historyError {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                // An unreadable history leaves the list empty but a kept copy on disk to clear.
                Button("Clear History") { controller.clearHistory() }
                    .disabled(controller.history.isEmpty && controller.historyError == nil)
            }
        }
    }

    private func timing(_ entry: HistoryEntry) -> String {
        var parts = [
            String(format: "%.1fs audio", entry.audioSeconds),
            String(format: "%.0f ms transcribe", entry.transcribeSeconds * 1000),
        ]
        if let llm = entry.result.llmSeconds { parts.append(String(format: "%.0f ms cleanup", llm * 1000)) }
        parts.append(String(format: "%.0f ms total", entry.totalSeconds * 1000))
        parts.append(entry.result.path.displayName)
        if let snippets = entry.result.snippets { parts.append("snippets: " + snippets.joined(separator: ", ")) }
        if let note = entry.result.note { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

private struct InsightsTab: View {
    private enum ActivityWindow: Int, CaseIterable, Identifiable {
        case twoWeeks = 14
        case month = 30

        var id: Int { rawValue }
        var label: String { rawValue == 14 ? "14d" : "30d" }
    }

    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: AppController
    @State private var window: ActivityWindow = .twoWeeks
    @State private var confirmingReset = false

    private var stats: UsageStats { controller.usageStats }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("100% local · stored only on this Mac", systemImage: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Track usage", isOn: $settings.trackUsageStats)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if stats.totalDictations == 0 {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("No usage stats yet.")
                        .font(.headline)
                    Text(
                        settings.trackUsageStats
                            ? "Your word counts, speaking pace, streaks, and top apps will appear here."
                            : "Turn on “Track usage” to record local-only aggregate stats."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        kpiGrid
                        activityCard
                        HStack(alignment: .top, spacing: 10) {
                            topAppsCard
                            highlightsCard
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let error = controller.usageStatsError {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Counts persist beyond the 1,000-entry history cap. No transcript text is stored.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset Stats…") { confirmingReset = true }
                    .disabled(stats.totalDictations == 0 && controller.usageStatsError == nil)
            }
        }
        .alert("Reset local usage stats?", isPresented: $confirmingReset) {
            Button("Reset", role: .destructive) { controller.resetUsageStats() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears all saved local usage counts and charts. Your dictation history is not affected.")
        }
    }

    private var kpiGrid: some View {
        let currentStreak = stats.currentStreakDays()
        let longestStreak = stats.longestStreakDays()
        let paceText = stats.averageWordsPerMinute.map { "\(Int($0.rounded())) WPM" } ?? "—"
        let savedSeconds = stats.estimatedTimeSavedSeconds()

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            kpiCard(
                title: "Words Dictated",
                value: stats.totalWords.formatted(),
                subtitle:
                    "\(stats.totalDictations.formatted()) \(stats.totalDictations == 1 ? "dictation" : "dictations")"
            )
            kpiCard(
                title: "Speaking Pace",
                value: paceText,
                subtitle: "\(Self.formatDuration(stats.totalAudioSeconds)) spoken"
            )
            kpiCard(
                title: "Est. Time Saved",
                value: Self.formatDuration(savedSeconds),
                subtitle: "vs 40 WPM typing"
            )
            kpiCard(
                title: "Daily Streak",
                value: "\(currentStreak) \(currentStreak == 1 ? "day" : "days")",
                subtitle: "Best: \(longestStreak) \(longestStreak == 1 ? "day" : "days")"
            )
        }
    }

    private func kpiCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private var activityCard: some View {
        let points = stats.recentDays(window.rawValue)
        let periodWords = points.reduce(0) { $0 + $1.words }

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Daily Words")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("· \(periodWords.formatted()) words")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Picker("", selection: $window) {
                    ForEach(ActivityWindow.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 96)
            }

            Chart(points) { point in
                BarMark(
                    x: .value("Day", point.date, unit: .day),
                    y: .value("Words", point.words)
                )
                .foregroundStyle(Color.accentColor.gradient)
                .cornerRadius(3)
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: window == .twoWeeks ? 3 : 7)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        .font(.caption2)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine()
                    AxisValueLabel().font(.caption2)
                }
            }
            .frame(height: 112)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private var topAppsCard: some View {
        let apps = stats.topApps(limit: 5)
        let maxWords = max(apps.first?.usage.words ?? 1, 1)

        return VStack(alignment: .leading, spacing: 7) {
            Text("Top Apps")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if apps.isEmpty {
                Text("No app data yet.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(apps) { app in
                    let info = AppDisplayInfo.lookup(bundleID: app.bundleID)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if let icon = info.icon {
                                Image(nsImage: icon)
                                    .resizable()
                                    .frame(width: 14, height: 14)
                            }
                            Text(info.name)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("\(app.usage.words.formatted())w")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.accentColor.opacity(0.75))
                                .frame(
                                    width: max(4, geo.size.width * CGFloat(app.usage.words) / CGFloat(maxWords)),
                                    height: 4
                                )
                        }
                        .frame(height: 4)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private var highlightsCard: some View {
        let fastPercent = Int((stats.fastPathShare * 100).rounded())
        let avgWait = stats.averageLatencySeconds.map { String(format: "%.1fs avg", $0) } ?? "—"
        let peakHourText = stats.peakHour.map(Self.formatHour) ?? "—"
        let topSnippets = stats.topSnippets(limit: 3)

        return VStack(alignment: .leading, spacing: 6) {
            Text("Cleanup & Highlights")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            metricRow("Fast path (rules)", "\(fastPercent)% · \(stats.rulesCount)/\(stats.totalDictations)")
            metricRow("LLM cleanups", "\(stats.llmCount)")
            metricRow("Post-release wait", avgWait)
            metricRow("Fillers cleaned", stats.fillersRemoved.formatted())
            metricRow("Peak hour", peakHourText)
            metricRow("Snippets used", stats.snippetExpansions.formatted())
            if !topSnippets.isEmpty {
                Divider().padding(.vertical, 2)
                ForEach(topSnippets) { snippet in
                    metricRow("“\(snippet.trigger)”", "\(snippet.count)×")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        return remainingMinutes == 0 ? "\(hours)h" : "\(hours)h \(remainingMinutes)m"
    }

    private static func formatHour(_ hour: Int) -> String {
        switch hour {
        case 0: return "12 AM"
        case 1..<12: return "\(hour) AM"
        case 12: return "12 PM"
        default: return "\(hour - 12) PM"
        }
    }
}
