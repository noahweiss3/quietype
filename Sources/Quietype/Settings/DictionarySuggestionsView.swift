import QuietypeCore
import SwiftUI

extension DictionarySuggestion.Kind {
    var symbol: String {
        switch self {
        case .spellingVariants: "ear"
        case .spelledOut: "textformat.abc"
        case .retryBurst: "arrow.counterclockwise"
        }
    }

    var label: String {
        switch self {
        case .spellingVariants: "Heard several ways"
        case .spelledOut: "Spelled out"
        case .retryBurst: "Retried"
        }
    }

    var tint: Color {
        switch self {
        case .spellingVariants: .purple
        case .spelledOut: .orange
        case .retryBurst: .teal
        }
    }
}

/// The kind's symbol on a tinted rounded square.
struct SuggestionKindTile: View {
    let kind: DictionarySuggestion.Kind
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(kind.tint)
            .frame(width: size, height: size)
            .background(kind.tint.opacity(0.17), in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityLabel(kind.label)
    }
}

/// The Dictionary tab's suggestions, pinned above the editor. Collapses to one line with Hide and
/// disappears when nothing is pending.
struct DictionarySuggestionsSection: View {
    @ObservedObject var model: DictionarySuggestionsModel
    @AppStorage("dictionarySuggestionsCollapsed") private var collapsed = false
    /// Rows showing "Added to Dictionary" before they leave.
    @State private var added: Set<String> = []
    /// When the last suggestion went, while "All suggestions reviewed" shows.
    @State private var doneShownAt: Date?
    @State private var rowsHeight: CGFloat = 0

    private static let accent = Color.accentColor

    var body: some View {
        Group {
            if !model.pending.isEmpty {
                if collapsed { collapsedBar } else { panel }
            } else if doneShownAt != nil {
                doneLine
            }
        }
        .animation(.spring(duration: 0.35, bounce: 0.1), value: model.pending.map(\.id))
        .animation(.easeOut(duration: 0.25), value: collapsed)
        // Confirms the last one went, then fades out, leaving just the editor.
        .onChange(of: model.pending.isEmpty) { wasEmpty, isEmpty in
            doneShownAt = nil
            guard isEmpty, !wasEmpty else { return }
            let shownAt = Date()
            doneShownAt = shownAt
            Task {
                try? await Task.sleep(for: .seconds(4))
                guard doneShownAt == shownAt else { return }
                withAnimation(.easeOut(duration: 0.4)) { doneShownAt = nil }
            }
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Self.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Suggested for your Dictionary")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Found in your recent dictation · computed on this Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Hide") { collapsed = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Collapse suggestions to one line")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.pending) { pending in
                        Divider().opacity(0.7)
                        SuggestionRow(
                            pending: pending, model: model, isAdded: added.contains(pending.id),
                            add: { term in add(pending, term: term) },
                            dismiss: { model.neverSuggest(pending) }
                        )
                        .transition(
                            .asymmetric(
                                insertion: .opacity,
                                removal: .offset(x: 20).combined(with: .opacity)))
                    }
                }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    rowsHeight = $0
                }
            }
            // As tall as the rows, up to about three of them; past that it scrolls.
            .frame(height: min(max(rowsHeight, 1), 196))
            .scrollBounceBehavior(.basedOnSize)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        }
        .background(
            LinearGradient(
                colors: [Self.accent.opacity(0.13), Self.accent.opacity(0.06)], startPoint: .top, endPoint: .bottom)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Self.accent.opacity(0.32))
        )
        .transition(.opacity.combined(with: .offset(y: -6)))
    }

    private var collapsedBar: some View {
        let count = model.pending.count
        return Button {
            collapsed = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Self.accent)
                Text("**\(count)** suggested \(count == 1 ? "word" : "words") from your dictation")
                Spacer(minLength: 8)
                Text("Review")
                    .foregroundStyle(Self.accent)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Self.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Self.accent.opacity(0.28))
        )
        .help("Show suggested words")
        .transition(.opacity)
    }

    private var doneLine: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.green)
            Text("All suggestions reviewed. New ones will show up here.")
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .transition(.opacity.combined(with: .offset(y: -6)))
    }

    /// Shows "Added to Dictionary" on the row for a moment, then adds it, which removes the row.
    private func add(_ pending: PendingSuggestion, term: String?) {
        guard !added.contains(pending.id), !model.lines(for: pending, term: term).isEmpty else { return }
        withAnimation(.easeOut(duration: 0.15)) { _ = added.insert(pending.id) }
        Task {
            try? await Task.sleep(for: .milliseconds(520))
            model.add(pending, term: term)
            added.remove(pending.id)
        }
    }
}

private struct SuggestionRow: View {
    let pending: PendingSuggestion
    @ObservedObject var model: DictionarySuggestionsModel
    let isAdded: Bool
    let add: (String?) -> Void
    let dismiss: () -> Void
    @State private var meant = ""

    private var suggestion: DictionarySuggestion { pending.suggestion }
    private var trimmedMeant: String { meant.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAddMeant: Bool { DictionarySuggestionsModel.isValidTerm(trimmedMeant) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SuggestionKindTile(kind: suggestion.kind)
                .padding(.top, -1)
            VStack(alignment: .leading, spacing: 6) {
                message
                    .fixedSize(horizontal: false, vertical: true)
                if suggestion.kind == .retryBurst {
                    retryForm
                }
            }
            .padding(.top, 4)
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                if suggestion.kind != .retryBurst, let term = suggestion.suggestedTerm {
                    Button("Add “\(term)”") { add(nil) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                }
                DismissButton(action: dismiss)
            }
            .padding(.top, 2)
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .overlay {
            if isAdded {
                Label("Added to Dictionary", systemImage: "checkmark")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
                    .transition(.opacity)
            }
        }
    }

    private var message: Text {
        let count = Text(verbatim: "(\(suggestion.occurrences)×)").foregroundStyle(.secondary)
        switch suggestion.kind {
        case .spellingVariants:
            let heard = Text(verbatim: suggestion.variants.joined(separator: ", ")).fontWeight(.semibold)
            return Text("Heard as \(heard) \(count)")
        case .spelledOut:
            let spelled = Text(verbatim: suggestion.variants.first ?? "").fontWeight(.semibold)
            return suggestion.occurrences > 1
                ? Text("You spelled out \(spelled) \(count)") : Text("You spelled out \(spelled)")
        case .retryBurst:
            let tries = Text(verbatim: suggestion.variants.joined(separator: " · ")).fontWeight(.semibold)
            return Text("You retried this \(suggestion.occurrences)×: \(tries) — what did you mean?")
        }
    }

    private var retryForm: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Correct spelling", text: $meant)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 170)
                    .onSubmit(addMeant)
                Button("Add", action: addMeant)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canAddMeant)
            }
            if canAddMeant {
                let replaced = model.replacedVariants(of: pending, by: trimmedMeant)
                if !replaced.isEmpty {
                    Text("Also replaces \(replaced.map { "“\($0)”" }.joined(separator: ", ")).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func addMeant() {
        guard canAddMeant else { return }
        add(trimmedMeant)
    }
}

/// A small round ✕ that hides a suggestion for good.
private struct DismissButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(hovering ? .primary : .tertiary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Don’t suggest this again")
        .accessibilityLabel("Dismiss suggestion")
    }
}
