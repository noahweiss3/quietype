import AppKit
import QuietypeCore

/// Watches the dictation key system-wide and feeds the hotkey state machine.
/// Needs Accessibility permission; without it macOS delivers no global key events.
@MainActor
final class HotkeyMonitor {
    private static let escapeKeyCode: UInt16 = 53

    var key: DictationKey {
        // Switching keys mid-recording must stop the recorder, not just forget about it.
        didSet {
            dispatch(machine.cancel())
            keyIsDown = false
        }
    }
    var onAction: (HotkeyStateMachine.Action) -> Void = { _ in }
    /// The dictation key went down while nothing was in progress: the first tap of a possible
    /// double-tap, or the start of a hold. Lets slow-starting work (the lip-sample camera) begin early.
    var onFirstPress: () -> Void = {}

    private var machine: HotkeyStateMachine
    private var monitors: [Any] = []
    private var keyIsDown = false
    private var timer: Timer?

    init(key: DictationKey, holdToTalkEnabled: Bool, doubleTapEnabled: Bool) {
        self.key = key
        machine = HotkeyStateMachine(holdToTalkEnabled: holdToTalkEnabled, doubleTapEnabled: doubleTapEnabled)
    }

    func setGestures(holdToTalkEnabled: Bool, doubleTapEnabled: Bool) {
        guard machine.holdToTalkEnabled != holdToTalkEnabled || machine.doubleTapEnabled != doubleTapEnabled else {
            return
        }
        // Keep tracking the physical key so an in-progress press must be released before the next gesture.
        let actions = machine.cancel()
        machine = HotkeyStateMachine(holdToTalkEnabled: holdToTalkEnabled, doubleTapEnabled: doubleTapEnabled)
        dispatch(actions)
    }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in self?.handle(event) }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return event
        }
        monitors = [global, local].compactMap { $0 }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    /// Cancels whatever is in progress (used when recording can't start).
    func reset() {
        _ = machine.cancel()
        scheduleTimeout()
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == Self.escapeKeyCode, machine.state != .idle, machine.state != .stoppingTapDown {
                dispatch(machine.cancel())
            }
            return
        }
        guard event.keyCode == key.keyCode else { return }
        let down = event.modifierFlags.contains(key.flag)
        guard down != keyIsDown else { return }
        keyIsDown = down
        if down, machine.state == .idle { onFirstPress() }
        dispatch(down ? machine.keyDown(at: event.timestamp) : machine.keyUp(at: event.timestamp))
    }

    private func dispatch(_ actions: [HotkeyStateMachine.Action]) {
        actions.forEach(onAction)
        scheduleTimeout()
    }

    private func scheduleTimeout() {
        timer?.invalidate()
        timer = nil
        guard let deadline = machine.deadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        // Scheduled on the main run loop, so it fires on the main thread.
        timer = Timer.scheduledTimer(withTimeInterval: delay + 0.01, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dispatch(self.machine.timeout(at: ProcessInfo.processInfo.systemUptime))
            }
        }
    }
}
