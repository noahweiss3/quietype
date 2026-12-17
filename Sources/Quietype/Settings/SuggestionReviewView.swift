import AppKit
import QuietypeCore
import SwiftUI

/// The menu bar's review window: pending dictionary suggestions one card at a time, each with the
/// dictation it came from. Add (↩), Not now (esc, this session only) or Never suggest.
struct SuggestionReviewView: View {
    private enum Exit {
        case forward
        case drop
    }

    private struct Tally {
        var added = 0
        var notNow = 0
        var never = 0
    }

    @ObservedObject var model: DictionarySuggestionsModel
    @ObservedObject var settings: AppSettings
    let openDictionary: () -> Void
    let close: () -> Void

    @State private var reviewed = 0
    @State private var tally = Tally()
    @State private var meant = ""
    /// Set while a card animates out, so a second ↩ or esc can't act on the next one.
    @State private var busy = false
    @State private var exit = Exit.forward
    /// Dictionary lines just added, highlighted for a moment.
    @State private var freshLines: Set<String> = []
    /// Height of the card layout, so "All caught up" keeps the window the same size.
    @State private var reviewHeight: CGFloat?
    @FocusState private var fieldFocused: Bool

    /// Fixed, so the window doesn't change size from card to card. Fits a retry card with its hint.
    private static let cardHeight: CGFloat = 222

    private var current: PendingSuggestion? { model.pending.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let current {
                VStack(alignment: .leading, spacing: 12) {
                    progress
                    ZStack {
                        card(current)
                            .id(current.id)
                            .transition(
                                .asymmetric(insertion: .offset(x: 26).combined(with: .opacity), removal: removal))
                    }
                    actions(current)
                }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    reviewHeight = $0
                }
                .onExitCommand { notNow(current) }
            } else {
                done
                    .frame(height: reviewHeight, alignment: .top)
                    .transition(.offset(x: 26).combined(with: .opacity))
            }
            dictionaryPeek
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .frame(width: 420)
    }

    private var removal: AnyTransition {
        switch exit {
        case .forward: .offset(x: -30).combined(with: .opacity)
        case .drop: .offset(y: 12).combined(with: .scale(scale: 0.97)).combined(with: .opacity)
        }
    }

    // MARK: Progress

    private var progress: some View {
        let total = reviewed + model.pending.count
        return HStack(spacing: 10) {
            Text("\(reviewed + 1) of \(total)")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if total <= 24 {
                HStack(spacing: 4) {
                    ForEach(0..<total, id: \.self) { index in
                        Capsule()
                            .fill(
                                index < reviewed
                                    ? Color.accentColor.opacity(0.45)
                                    : index == reviewed ? Color.accentColor : Color.primary.opacity(0.12)
                            )
                            .frame(height: 3)
                    }
                }
            } else {
                ProgressView(value: Double(reviewed), total: Double(total))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
        }
        .animation(.easeOut(duration: 0.3), value: reviewed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Suggestion \(reviewed + 1) of \(total)")
    }

    // MARK: Card

    private func card(_ pending: PendingSuggestion) -> some View {
        let suggestion = pending.suggestion
        return VStack(alignment: .leading, spacing: 8) {
            kindChip(suggestion.kind)
            switch suggestion.kind {
            case .spellingVariants:
                term(suggestion.suggestedTerm ?? "")
                FlowLayout {
                    Text("Heard as")
                    ForEach(suggestion.variants.prefix(5), id: \.self) { chip($0) }
                    Text("\(suggestion.occurrences) times")
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            case .spelledOut:
                term(suggestion.suggestedTerm ?? "")
                FlowLayout {
                    Text("You spelled it out letter by letter:")
                    chip(suggestion.variants.first ?? "")
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            case .retryBurst:
                retryHead(pending)
            }
            Spacer(minLength: 0)
            if let context = pending.context {
                contextFooter(context)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: Self.cardHeight)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.085))
        )
    }

    private func kindChip(_ kind: DictionarySuggestion.Kind) -> some View {
        Label(kind.label, systemImage: kind.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(kind.tint)
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(kind.tint.opacity(0.17), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func term(_ term: String) -> some View {
        Text(verbatim: term)
            .font(.system(size: 26, weight: .bold))
            .tracking(-0.5)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.top, 2)
    }

    private func chip(_ text: String, struck: Bool = false) -> some View {
        Text(verbatim: text)
            .strikethrough(struck, color: .secondary)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(Color.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    @ViewBuilder
    private func retryHead(_ pending: PendingSuggestion) -> some View {
        let variants = pending.suggestion.variants
        let tries = variants.count > 1 ? "\(variants.count) ways" : "\(pending.suggestion.occurrences) times"
        Text("What did you mean?")
            .font(.system(size: 18, weight: .semibold))
            .padding(.top, 2)
        FlowLayout {
            Text("You said it \(tries), then moved on:")
            ForEach(variants.prefix(5), id: \.self) { chip($0, struck: true) }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
        TextField("Type the correct spelling", text: $meant)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($fieldFocused)
            .onSubmit { add(pending) }
            .onAppear { Task { fieldFocused = true } }
        let term = meant.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = DictionarySuggestionsModel.isValidTerm(term) ? model.replacedVariants(of: pending, by: term) : []
        if !replaced.isEmpty {
            Text("Also replaces \(replaced.map { "“\($0)”" }.joined(separator: ", ")).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func contextFooter(_ context: SuggestionContext) -> some View {
        let app = context.appBundleID.map { AppDisplayInfo.lookup(bundleID: $0) }
        return VStack(alignment: .leading, spacing: 4) {
            Divider()
                .padding(.bottom, 5)
            HStack(spacing: 6) {
                if let icon = app?.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                Text([app?.name, Self.when(context.date)].compactMap { $0 }.joined(separator: " · "))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            Text(Self.quote(context))
                .font(.system(size: 12).italic())
                .foregroundStyle(.primary.opacity(0.78))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The excerpt in quotes, with the spellings that produced the suggestion marked.
    private static func quote(_ context: SuggestionContext) -> AttributedString {
        var quote = AttributedString("“\(context.text)”")
        for mark in context.highlights where !mark.isEmpty {
            var start = quote.startIndex
            while start < quote.endIndex, let range = quote[start...].range(of: mark, options: .caseInsensitive) {
                quote[range].font = .system(size: 12, weight: .semibold)
                quote[range].foregroundColor = .primary
                quote[range].backgroundColor = Color.yellow.opacity(0.3)
                start = range.upperBound
            }
        }
        return quote
    }

    private static func when(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today, \(date.formatted(date: .omitted, time: .shortened))" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.relative(presentation: .named))
    }

    // MARK: Actions

    private func actions(_ pending: PendingSuggestion) -> some View {
        HStack(spacing: 8) {
            QuietButton(title: "Never suggest") { never(pending) }
                .help("Don’t suggest this word again")
            Spacer()
            Button {
                notNow(pending)
            } label: {
                KeyedLabel(title: "Not now", key: "esc")
            }
            .keyboardShortcut(.cancelAction)
            .help("Skip it until Quietype restarts")
            Button {
                add(pending)
            } label: {
                KeyedLabel(title: "Add to Dictionary", key: "↩")
            }
            .keyboardShortcut(.defaultAction)
            .disabled(model.lines(for: pending, term: meant).isEmpty)
        }
    }

    private func add(_ pending: PendingSuggestion) {
        let term = pending.kind == .retryBurst ? meant : nil
        guard !busy, !model.lines(for: pending, term: term).isEmpty else { return }
        advance(.forward) {
            let lines = model.add(pending, term: term)
            tally.added += 1
            flash(lines)
        }
    }

    private func notNow(_ pending: PendingSuggestion) {
        guard !busy else { return }
        advance(.forward) {
            model.notNow(pending)
            tally.notNow += 1
        }
    }

    private func never(_ pending: PendingSuggestion) {
        guard !busy else { return }
        advance(.drop) {
            model.neverSuggest(pending)
            tally.never += 1
        }
    }

    /// Picks how the card leaves, lets that render, then makes the change that removes it.
    private func advance(_ exit: Exit, _ change: @escaping () -> Void) {
        busy = true
        self.exit = exit
        fieldFocused = false
        Task {
            try? await Task.sleep(for: .milliseconds(16))
            withAnimation(.easeInOut(duration: 0.28)) {
                change()
                reviewed += 1
            }
            meant = ""
            try? await Task.sleep(for: .milliseconds(300))
            busy = false
        }
    }

    private func flash(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        freshLines.formUnion(lines)
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 1)) { freshLines.subtract(lines) }
        }
    }

    // MARK: Done

    private var done: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.green)
                .frame(width: 48, height: 48)
                .background(Color.green.opacity(0.16), in: Circle())
                .padding(.bottom, 4)
            Text("All caught up")
                .font(.system(size: 17, weight: .bold))
            HStack(spacing: 6) {
                stat(tally.added, "added")
                stat(tally.notNow, "not now")
                stat(tally.never, "never")
            }
            .padding(.vertical, 4)
            Text("“Not now” words come back the next time Quietype starts. Nothing leaves this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Done", action: close)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 8)
            // Esc closes too.
            Button("Close", action: close)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 18)
        .padding(.horizontal, 8)
    }

    private func stat(_ count: Int, _ label: String) -> some View {
        Text("\(Text("\(count)").fontWeight(.semibold).foregroundStyle(.primary)) \(label)")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: Dictionary

    /// The end of the dictionary, so each Add visibly lands.
    private var dictionaryPeek: some View {
        let lines = settings.dictionaryText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(3)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                Text("Dictionary")
                    .fontWeight(.semibold)
                Text(" · last lines")
                Spacer()
                Button("Open in Settings…", action: openDictionary)
                    .buttonStyle(.link)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                if lines.isEmpty {
                    Text("No terms yet")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .frame(height: 17)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    let fresh = freshLines.contains(line)
                    Text(verbatim: line)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(height: 17)
                        .background(Color.accentColor.opacity(fresh ? 0.28 : 0))
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Color.accentColor).frame(width: 2).opacity(fresh ? 1 : 0)
                        }
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        }
    }
}

/// A button title with its key in a lighter weight, like "Not now esc".
private struct KeyedLabel: View {
    let title: String
    let key: String

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            Text(key)
                .font(.system(size: 11))
                .opacity(0.6)
        }
    }
}

/// A borderless secondary-text button that brightens on hover.
private struct QuietButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
    }
}

/// Lays out words and chips left to right, wrapping like text.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 3

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(of: subviews, width: proposal.width ?? .infinity)
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(of: subviews, width: bounds.width) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2), proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private func rows(of subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > width { size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if !row.items.isEmpty, row.width + spacing + size.width > width {
                rows.append(row)
                row = Row()
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append((index, size))
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}
