import AppKit
import QuietypeCore
import SwiftUI

/// The menu bar's lip-reading session window: one sentence from a past dictation at a time, to
/// mouth silently while the camera records. Record and Stop (space), Skip (esc).
struct LipSampleSessionView: View {
    @ObservedObject var session: LipSampleSession
    let close: () -> Void

    /// Height of the take layout, so the end of the round keeps the window the same size.
    @State private var takeHeight: CGFloat?

    /// Fixed, so the window doesn't change size from sentence to sentence.
    private static let cardHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let prompt = session.current {
                VStack(alignment: .leading, spacing: 12) {
                    progress
                    ZStack {
                        card(prompt)
                            .id(prompt.id)
                            .transition(
                                .asymmetric(
                                    insertion: .offset(x: 26).combined(with: .opacity),
                                    removal: .offset(x: -30).combined(with: .opacity)))
                    }
                    actions
                    footer
                }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    takeHeight = $0
                }
            } else if session.prompts.isEmpty {
                empty
            } else {
                done
                    .frame(height: takeHeight, alignment: .top)
                    .transition(.offset(x: 26).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .frame(width: 420)
    }

    private var isRecording: Bool {
        if case .recording = session.phase { return true }
        return false
    }

    // MARK: Progress

    private var progress: some View {
        let total = session.prompts.count
        let done = session.outcomes.count
        return HStack(spacing: 10) {
            Text("\(done + 1) of \(total)")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                ForEach(0..<total, id: \.self) { index in
                    Capsule()
                        .fill(fill(at: index))
                        .frame(height: 3)
                }
            }
        }
        .animation(.easeOut(duration: 0.3), value: done)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sentence \(done + 1) of \(total), \(session.saved) saved")
    }

    /// Saved sentences are tinted, skipped ones grey, the current one solid.
    private func fill(at index: Int) -> Color {
        let outcomes = session.outcomes
        if index < outcomes.count {
            return outcomes[index] == .saved ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.22)
        }
        return index == outcomes.count ? Color.accentColor : Color.primary.opacity(0.12)
    }

    // MARK: Card

    private func card(_ prompt: LipSamplePrompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            status
            Text(verbatim: prompt.text)
                .font(.system(size: 19, weight: .semibold))
                .lineSpacing(2)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            source(prompt)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: Self.cardHeight)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isRecording ? Color.red.opacity(0.6) : Color.primary.opacity(0.085))
        )
        .animation(.easeOut(duration: 0.2), value: isRecording)
    }

    /// What the camera is doing, as a chip like the review window's.
    @ViewBuilder
    private var status: some View {
        switch session.phase {
        case .idle:
            chip(tint: .indigo) { Label("Mouth it silently", systemImage: "mouth") }
        case .starting:
            chip(tint: .secondary) { Label("Starting camera…", systemImage: "camera") }
        case .recording(let since):
            chip(tint: .red) {
                HStack(spacing: 5) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 7))
                        .symbolEffect(.pulse)
                    Text("Recording")
                    TimelineView(.periodic(from: since, by: 1)) { context in
                        Text(
                            Duration.seconds(max(context.date.timeIntervalSince(since), 0)).formatted(
                                .time(pattern: .minuteSecond))
                        )
                        .monospacedDigit()
                        .opacity(0.8)
                    }
                }
            }
        case .saving:
            chip(tint: .secondary) { Label("Saving…", systemImage: "arrow.down.circle") }
        }
    }

    private func chip(tint: Color, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.17), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    /// Where the sentence came from, so it's easy to say it the way it was first said.
    private func source(_ prompt: LipSamplePrompt) -> some View {
        let app = prompt.appBundleID.map { AppDisplayInfo.lookup(bundleID: $0) }
        let from = app.map { "From your dictation in \($0.name)" } ?? "From a past dictation"
        return VStack(alignment: .leading, spacing: 0) {
            Divider()
                .padding(.bottom, 9)
            HStack(spacing: 6) {
                if let icon = app?.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                Text("\(from) · \(Self.when(prompt.date))")
                    .lineLimit(1)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    private static func when(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.relative(presentation: .named))
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: 8) {
            Spacer()
            Button(action: session.skip) {
                KeyedLabel(title: "Skip", key: "esc")
            }
            .keyboardShortcut(.cancelAction)
            .disabled(session.phase == .saving)
            .help(session.phase == .idle ? "Show another sentence" : "Drop this take and show another sentence")
            Button(action: session.toggleRecording) {
                recordLabel
                    .frame(minWidth: 128)
            }
            .keyboardShortcut(.space, modifiers: [])
            .buttonStyle(.borderedProminent)
            .tint(session.phase == .idle ? .accentColor : .red)
            .disabled(session.phase == .saving)
        }
        .controlSize(.large)
    }

    private var recordLabel: some View {
        let idle = session.phase == .idle
        return HStack(spacing: 6) {
            Image(systemName: idle ? "record.circle" : "stop.fill")
            Text(idle ? "Record" : "Stop")
                .fontWeight(.semibold)
            Text("space")
                .font(.system(size: 11))
                .opacity(0.7)
        }
    }

    // MARK: Footer

    /// The lighting tip, or why the last take didn't save.
    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let notice = session.notice {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(Self.message(notice))
                    .foregroundStyle(.primary.opacity(0.85))
                if notice == .noCameraAccess {
                    Button("Open Privacy Settings…", action: Permissions.openCameraSettings)
                        .buttonStyle(.link)
                }
            } else {
                Image(systemName: "lightbulb")
                Text("Tip: record some with the lamp off.")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
    }

    private static func message(_ notice: LipSampleSession.Notice) -> String {
        switch notice {
        case .tooShort: "That take wasn’t saved. Takes need at least a second of video."
        case .timedOut: "Stopped after 30 seconds, and the take wasn’t saved."
        case .cameraFailed: "The camera couldn’t record. Check that no other app is using it."
        case .noCameraAccess: "Quietype can’t use the camera."
        case .busy: "Finish the dictation first, then record."
        }
    }

    // MARK: End of round

    private var done: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.green)
                .frame(width: 48, height: 48)
                .background(Color.green.opacity(0.16), in: Circle())
                .padding(.bottom, 4)
            Text("Round done")
                .font(.system(size: 17, weight: .bold))
            HStack(spacing: 6) {
                stat(session.saved, "saved")
                stat(session.skipped, "skipped")
            }
            .padding(.vertical, 4)
            Text("Clips are in Application Support › Quietype › LipSamples. Nothing leaves this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Show in Finder", action: showClips)
                .buttonStyle(.link)
                .font(.caption)
            HStack(spacing: 8) {
                if session.hasMore {
                    Button("Another Round", action: session.nextRound)
                }
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
            closeOnEscape
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 18)
        .padding(.horizontal, 8)
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "text.bubble")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(Color.primary.opacity(0.07), in: Circle())
                .padding(.bottom, 4)
            Text("No sentences yet")
                .font(.system(size: 17, weight: .bold))
            Text(
                "The sentences to mouth come from your own past dictations. "
                    + "Keep history on in Settings › History, dictate for a while, then come back."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            Button("Done", action: close)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 8)
            closeOnEscape
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 8)
    }

    /// Esc closes the window too.
    private var closeOnEscape: some View {
        Button("Close", action: close)
            .keyboardShortcut(.cancelAction)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    private func stat(_ count: Int, _ label: String) -> some View {
        Text("\(Text("\(count)").fontWeight(.semibold).foregroundStyle(.primary)) \(label)")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func showClips() {
        try? FileManager.default.createDirectory(
            at: lipSampleDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(lipSampleDirectory)
    }
}

/// A button title with its key in a lighter weight, like "Skip esc".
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
