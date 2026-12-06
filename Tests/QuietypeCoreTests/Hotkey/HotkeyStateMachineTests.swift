import XCTest

@testable import QuietypeCore

final class HotkeyStateMachineTests: XCTestCase {
    func testHoldToTalk() {
        var m = HotkeyStateMachine()
        XCTAssertEqual(m.keyDown(at: 0), [.startRecording])
        XCTAssertEqual(m.keyDown(at: 0.1), []) // key repeat
        XCTAssertEqual(m.keyUp(at: 1.5), [.finishRecording])
        XCTAssertEqual(m.state, .idle)
    }

    func testSingleTapIsDiscarded() {
        var m = HotkeyStateMachine()
        XCTAssertEqual(m.keyDown(at: 0), [.startRecording])
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertEqual(m.deadline!, 0.45, accuracy: 1e-9)
        XCTAssertEqual(m.timeout(at: 0.3), [])
        XCTAssertEqual(m.timeout(at: 0.5), [.cancelRecording])
        XCTAssertFalse(m.isRecording)
    }

    func testDoubleTapStartsHandsFreeUntilNextTap() {
        var m = HotkeyStateMachine()
        _ = m.keyDown(at: 0)
        _ = m.keyUp(at: 0.1)
        XCTAssertEqual(m.keyDown(at: 0.3), [.enterHandsFree])
        XCTAssertEqual(m.keyUp(at: 0.35), [])
        XCTAssertEqual(m.state, .handsFree)
        XCTAssertEqual(m.timeout(at: 30), [])
        XCTAssertEqual(m.keyDown(at: 30), [.finishRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 30.1), [])
        XCTAssertEqual(m.state, .idle)
    }

    func testSlowSecondTapStartsFresh() {
        var m = HotkeyStateMachine()
        _ = m.keyDown(at: 0)
        _ = m.keyUp(at: 0.1)
        XCTAssertEqual(m.keyDown(at: 1.0), [.cancelRecording, .startRecording])
    }

    func testEscapeCancels() {
        var m = HotkeyStateMachine()
        XCTAssertEqual(m.cancel(), [])
        _ = m.keyDown(at: 0)
        XCTAssertEqual(m.cancel(), [.cancelRecording])
        XCTAssertEqual(m.keyUp(at: 2), [])
    }

    func testSingleTapWithHoldToTalkDisabledProducesNoRecordingActions() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.timeout(at: 0.5), [])
        XCTAssertEqual(m.state, .idle)
    }

    func testLongPressWithHoldToTalkDisabledProducesNoRecordingActions() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertEqual(m.keyDown(at: 0.4), []) // key repeat
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 1.5), [])
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.keyDown(at: 1.6), [])
        XCTAssertFalse(m.isRecording)
    }

    func testDoubleTapWithHoldToTalkDisabledStartsHandsFreeUntilNextTap() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyDown(at: 0.3), [.startRecording, .enterHandsFree])
        XCTAssertTrue(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 0.35), [])
        XCTAssertEqual(m.state, .handsFree)
        XCTAssertEqual(m.keyDown(at: 1), [.finishRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 1.1), [])
        XCTAssertEqual(m.state, .idle)
    }

    func testEscapeWithHoldToTalkDisabledClearsPendingTapAndCancelsHandsFree() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertEqual(m.cancel(), [])
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.keyDown(at: 0.2), [])
        XCTAssertEqual(m.keyUp(at: 0.25), [])
        XCTAssertEqual(m.keyDown(at: 0.3), [.startRecording, .enterHandsFree])
        XCTAssertEqual(m.keyUp(at: 0.35), [])
        XCTAssertEqual(m.cancel(), [.cancelRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.state, .idle)
    }

    func testStaleFirstTapWithHoldToTalkDisabledStartsFreshWithoutTimer() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertEqual(m.keyDown(at: 1), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 1.1), [])
        XCTAssertEqual(m.keyDown(at: 1.2), [.startRecording, .enterHandsFree])
    }

    func testHoldOnlyDiscardsShortPressOnReleaseWithoutTimer() {
        var m = HotkeyStateMachine(doubleTapEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [.startRecording])
        XCTAssertTrue(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 0.1), [.cancelRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.state, .idle)
        XCTAssertNil(m.deadline)
        XCTAssertEqual(m.timeout(at: 1), [])
    }

    func testHoldOnlyTreatsTwoQuickTapsAsSeparateShortPresses() {
        var m = HotkeyStateMachine(doubleTapEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [.startRecording])
        XCTAssertEqual(m.keyUp(at: 0.1), [.cancelRecording])
        XCTAssertEqual(m.keyDown(at: 0.2), [.startRecording])
        XCTAssertNil(m.deadline)
        XCTAssertEqual(m.keyUp(at: 0.25), [.cancelRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertNil(m.deadline)
    }

    func testHoldOnlyFinishesLongPressStartingSoonAfterShortTap() {
        var m = HotkeyStateMachine(doubleTapEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [.startRecording])
        XCTAssertEqual(m.keyUp(at: 0.1), [.cancelRecording])
        XCTAssertEqual(m.keyDown(at: 0.2), [.startRecording])
        XCTAssertTrue(m.isRecording)
        XCTAssertEqual(m.keyDown(at: 0.6), []) // key repeat
        XCTAssertEqual(m.timeout(at: 0.7), [])
        XCTAssertEqual(m.keyUp(at: 0.8), [.finishRecording])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.state, .idle)
        XCTAssertNil(m.deadline)
    }

    func testDisablingBothGesturesIgnoresTapsHoldsAndEscapeWithoutTimer() {
        var m = HotkeyStateMachine(holdToTalkEnabled: false, doubleTapEnabled: false)
        XCTAssertEqual(m.keyDown(at: 0), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertNil(m.deadline)
        XCTAssertEqual(m.keyDown(at: 0.2), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 0.25), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertNil(m.deadline)
        XCTAssertEqual(m.timeout(at: 1), [])
        XCTAssertEqual(m.keyDown(at: 1.1), [])
        XCTAssertEqual(m.keyDown(at: 1.5), []) // key repeat during hold
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.keyUp(at: 1.6), [])
        XCTAssertNil(m.deadline)
        XCTAssertEqual(m.keyDown(at: 2), [])
        XCTAssertEqual(m.cancel(), []) // Escape while key is down
        XCTAssertEqual(m.keyUp(at: 2.1), [])
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.state, .idle)
        XCTAssertNil(m.deadline)
    }
}
