import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let settings = AppSettings()
    private lazy var controller = AppController(settings: settings)
    private let navigation = SettingsNavigation()
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var meetingWindow: NSWindow?
    private var reviewWindow: NSWindow?
    private var lipSampleWindow: NSWindow?
    /// The open lip-reading session, told when its window closes so the camera turns off.
    private var lipSampleSession: LipSampleSession?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon(recording: false, meeting: false, suggestions: 0)
        // Each publisher delivers its new value before the property changes, so use the values,
        // not the objects.
        controller.$isRecording
            .combineLatest(
                controller.meeting.$state.map(\.isActive),
                controller.suggestions.$pending.map(\.count)
            )
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] recording, meeting, suggestions in
                self?.updateIcon(recording: recording, meeting: meeting, suggestions: suggestions)
            }.store(in: &cancellables)

        controller.start()
        if !settings.hasCompletedSetup || !Permissions.accessibilityGranted { showSettings() }
    }

    /// Permissions may have changed in System Settings while the app was in the background.
    func applicationDidBecomeActive(_ notification: Notification) {
        controller.refreshPermissions()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.meeting.saveNow()
    }

    /// The waveform, red while recording or taking meeting notes. Otherwise a small count beside it
    /// says how many dictionary suggestions wait for review.
    private func updateIcon(recording: Bool, meeting: Bool, suggestions: Int) {
        guard let button = statusItem.button else { return }
        let name = meeting ? "record.circle" : recording ? "waveform.circle.fill" : "waveform"
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Quietype")
        button.contentTintColor = recording || meeting ? .systemRed : nil
        let showsCount = suggestions > 0 && !recording && !meeting
        button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        button.title = showsCount ? "\(suggestions)" : ""
        button.imagePosition = showsCount ? .imageLeading : .imageOnly
        let words = suggestions == 1 ? "1 suggested word" : "\(suggestions) suggested words"
        button.toolTip = showsCount ? "Quietype · \(words) to review" : nil
        button.setAccessibilityLabel(showsCount ? "Quietype, \(words) to review" : "Quietype")
    }

    // Rebuilt every time it opens, so status and history are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        controller.refreshPermissions()

        menu.addItem(disabled(settings.dictationHint))
        menu.addItem(disabled("Speech: \(controller.speechState.summary)"))
        let model = controller.cleanup
        let cleanup =
            settings.cleanupMode == .rulesOnly
            ? "Off"
            : model.isDownloaded || model.state != .notLoaded
                ? model.state.summary : "Model not downloaded"
        menu.addItem(disabled("Cleanup: \(cleanup)"))
        if !controller.accessibilityGranted {
            menu.addItem(item("Grant Accessibility Access…") { Permissions.promptForAccessibility() })
        }
        menu.addItem(.separator())

        let pending = controller.suggestions.pending
        if !pending.isEmpty {
            let title = pending.count == 1 ? "Review 1 New Word…" : "Review \(pending.count) New Words…"
            let review = item(title) { [weak self] in self?.showSuggestionReview() }
            review.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            review.badge = NSMenuItemBadge(count: pending.count)
            let names = pending.prefix(4).map(\.shortName).joined(separator: ", ")
            let peek = pending.count > 4 ? names + ", …" : names
            if #available(macOS 14.4, *) { review.subtitle = peek } else { review.toolTip = peek }
            menu.addItem(review)
        }
        // Only while lip-reading sample collection is turned on (see LipSampleRecorder).
        if controller.lipSampleRecorder.isEnabled {
            let samples = item("Lip-Reading Samples…") { [weak self] in self?.showLipSampleSession() }
            samples.image = NSImage(systemSymbolName: "mouth", accessibilityDescription: nil)
            menu.addItem(samples)
        }
        if !pending.isEmpty || controller.lipSampleRecorder.isEnabled { menu.addItem(.separator()) }

        let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for entry in controller.history.prefix(10) {
            let text = entry.result.text.replacingOccurrences(of: "\n", with: " ")
            let title = text.count > 60 ? String(text.prefix(60)) + "…" : text
            let row = item(title) { Paster.copy(entry.result.text) }
            let seconds = String(format: "%.2f", entry.totalSeconds)
            row.toolTip = "Click to copy. \(seconds)s after release, \(entry.result.path.displayName)"
            submenu.addItem(row)
        }
        if controller.history.isEmpty { submenu.addItem(disabled("Nothing yet")) }
        recent.submenu = submenu
        menu.addItem(recent)
        menu.addItem(item("Paste Last Dictation") { [weak self] in self?.controller.pasteLast() })
        menu.addItem(.separator())
        switch controller.meeting.state {
        case .starting, .recording:
            menu.addItem(item("Stop Meeting Notes") { [weak self] in Task { await self?.controller.meeting.stop() } })
            menu.addItem(item("Show Meeting Notes…") { [weak self] in self?.showMeeting() })
        case .finishing:
            menu.addItem(disabled("Finishing Meeting Notes…"))
            menu.addItem(item("Show Meeting Notes…") { [weak self] in self?.showMeeting() })
        case .idle, .finished:
            menu.addItem(
                item("Start Meeting Notes") { [weak self] in
                    self?.showMeeting()
                    Task { await self?.controller.meeting.start() }
                })
            if meetingWindow != nil || controller.meeting.state == .finished {
                menu.addItem(item("Show Meeting Notes…") { [weak self] in self?.showMeeting() })
            }
        }
        menu.addItem(.separator())
        menu.addItem(item("Settings…", key: ",") { [weak self] in self?.showSettings() })
        menu.addItem(item("Quit Quietype", key: "q") { NSApp.terminate(nil) })
    }

    /// Opens Settings, on `tab` if given.
    func showSettings(tab: SettingsTab? = nil) {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 560),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Quietype"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(
                rootView: SettingsView(
                    settings: settings, controller: controller, suggestions: controller.suggestions,
                    navigation: navigation))
            window.center()
            settingsWindow = window
        }
        if let tab { navigation.tab = tab }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Opens the one-at-a-time review of dictionary suggestions. Each opening starts a fresh tally.
    func showSuggestionReview() {
        if reviewWindow?.isVisible != true {
            let review = SuggestionReviewView(
                model: controller.suggestions, settings: settings,
                openDictionary: { [weak self] in self?.showSettings(tab: .dictionary) },
                close: { [weak self] in self?.reviewWindow?.close() }
            )
            let hosting = NSHostingController(rootView: review)
            hosting.sizingOptions = [.preferredContentSize]
            if let reviewWindow {
                reviewWindow.contentViewController = hosting
            } else {
                let window = NSWindow(contentViewController: hosting)
                window.styleMask = [.titled, .closable]
                window.title = "Review Suggested Words"
                window.isReleasedWhenClosed = false
                window.delegate = self
                reviewWindow = window
            }
            reviewWindow?.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        reviewWindow?.makeKeyAndOrderFront(nil)
    }

    /// Opens the lip-reading session: sentences from past dictations to mouth silently on camera.
    /// Each opening starts a fresh round.
    func showLipSampleSession() {
        if lipSampleWindow?.isVisible != true {
            let session = LipSampleSession(recorder: controller.lipSampleRecorder) { [weak self] in
                self?.controller.history ?? []
            }
            lipSampleSession = session
            let view = LipSampleSessionView(session: session) { [weak self] in self?.lipSampleWindow?.close() }
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = [.preferredContentSize]
            if let lipSampleWindow {
                lipSampleWindow.contentViewController = hosting
            } else {
                let window = NSWindow(contentViewController: hosting)
                window.styleMask = [.titled, .closable]
                window.title = "Lip-Reading Samples"
                window.isReleasedWhenClosed = false
                window.delegate = self
                lipSampleWindow = window
            }
            lipSampleWindow?.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        lipSampleWindow?.makeKeyAndOrderFront(nil)
    }

    /// Releases closed windows and their SwiftUI hosting hierarchies so idle memory doesn't retain
    /// off-screen backing stores; also turns the camera off when the lip-sample window closes.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === lipSampleWindow {
            lipSampleSession?.end()
            lipSampleSession = nil
            lipSampleWindow = nil
        } else if window === settingsWindow {
            settingsWindow = nil
        } else if window === reviewWindow {
            reviewWindow = nil
        } else if window === meetingWindow {
            meetingWindow = nil
        }
        window.contentViewController = nil
        window.contentView = nil
    }

    func showMeeting() {
        if meetingWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Meeting Notes"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: MeetingView(meeting: controller.meeting))
            window.center()
            meetingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        meetingWindow?.makeKeyAndOrderFront(nil)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, key: String = "", action: @escaping () -> Void) -> NSMenuItem {
        ClosureMenuItem(title: title, keyEquivalent: key, action: action)
    }

    /// Accessory apps don't get a default menu bar, so without an Edit menu SwiftUI text inputs
    /// ignore standard shortcuts like ⌘C, ⌘V, ⌘X, ⌘A, and ⌘Z.
    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Quietype")
        appMenu.addItem(item("Settings…", key: ",") { [weak self] in self?.showSettings() })
        appMenu.addItem(.separator())
        appMenu.addItem(
            NSMenuItem(title: "Quit Quietype", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(
            NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        return mainMenu
    }
}

/// NSMenuItem that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
