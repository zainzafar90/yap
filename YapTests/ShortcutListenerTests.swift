import XCTest
import CoreGraphics
@testable import Yap

/// Drives `ShortcutListener` with synthetic events, so no keyboard, event tap or
/// Accessibility permission is needed.
@MainActor
final class ShortcutListenerTests: XCTestCase {

    private let none = ShortcutBinding(modifiers: [], keyCode: nil)   // invalid, so ignored
    private let cmdShiftY = ShortcutBinding(modifiers: [.command, .shift], keyCode: 16)
    private let cmdShift: CGEventFlags = [.maskCommand, .maskShift]

    private var activations   = 0
    private var deactivations = 0

    private func makeListener(push: ShortcutBinding, handsFree: ShortcutBinding) -> ShortcutListener {
        let listener = ShortcutListener()
        listener.shortcut          = push
        listener.handsFreeShortcut = handsFree
        listener.onActivate   = { [unowned self] in self.activations += 1 }
        listener.onDeactivate = { [unowned self] in self.deactivations += 1 }
        activations = 0
        deactivations = 0
        return listener
    }

    private func event(
        _ type: CGEventType, key: Int = 0, flags: CGEventFlags = [], autorepeat: Bool = false
    ) -> ShortcutEvent {
        ShortcutEvent(type: type, keyCode: key, flags: flags, isAutorepeat: autorepeat)
    }

    /// Pretend the keyboard is in this state when the listener checks after an outage.
    private func setKeyboard(_ listener: ShortcutListener, flags: CGEventFlags, pressedKeys: Set<Int>) {
        listener.currentModifierFlags = { flags }
        listener.isKeyPressed         = { pressedKeys.contains($0) }
    }

    // MARK: - Normal operation

    func testPushToTalkWithModifierOnlyShortcut() {
        let listener = makeListener(push: .default, handsFree: none)   // fn
        listener.handleEvent(event(.flagsChanged, flags: .maskSecondaryFn))
        XCTAssertEqual(activations, 1)
        listener.handleEvent(event(.flagsChanged, flags: []))
        XCTAssertEqual(deactivations, 1)
    }

    func testPushToTalkWithKeyShortcutIgnoresAutorepeat() {
        let listener = makeListener(push: cmdShiftY, handsFree: none)
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift, autorepeat: true))
        XCTAssertEqual(activations, 1)
        listener.handleEvent(event(.keyUp, key: 16, flags: cmdShift))
        XCTAssertEqual(deactivations, 1)
    }

    func testPushToTalkIgnoresOtherKeys() {
        let listener = makeListener(push: cmdShiftY, handsFree: none)
        listener.handleEvent(event(.keyDown, key: 17, flags: cmdShift))
        listener.handleEvent(event(.keyDown, key: 16, flags: .maskCommand))
        XCTAssertEqual(activations, 0)
    }

    func testHandsFreeStartsOnDoubleTapAndStopsOnSingleTap() {
        let listener = makeListener(push: none, handsFree: .defaultHandsFree)   // option
        for flags: CGEventFlags in [.maskAlternate, [], .maskAlternate, []] {
            listener.handleEvent(event(.flagsChanged, flags: flags))
        }
        XCTAssertEqual(activations, 1)
        listener.handleEvent(event(.flagsChanged, flags: .maskAlternate))
        XCTAssertEqual(deactivations, 1)
    }

    // MARK: - After the event tap was switched off

    func testTapDisabledEndsPushToTalkWhoseKeyUpWasLost() {
        let listener = makeListener(push: cmdShiftY, handsFree: none)
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))
        XCTAssertEqual(activations, 1)

        // The key was released while the tap was off, so no key-up ever arrived.
        setKeyboard(listener, flags: [], pressedKeys: [])
        listener.handleEvent(event(.tapDisabledByTimeout))
        XCTAssertEqual(deactivations, 1)

        // ...and the hotkey works again.
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))
        XCTAssertEqual(activations, 2)
    }

    func testTapDisabledEndsModifierOnlyPushToTalkWhoseReleaseWasLost() {
        let listener = makeListener(push: .default, handsFree: none)
        listener.handleEvent(event(.flagsChanged, flags: .maskSecondaryFn))
        setKeyboard(listener, flags: [], pressedKeys: [])
        listener.handleEvent(event(.tapDisabledByUserInput))
        XCTAssertEqual(deactivations, 1)
    }

    func testTapDisabledKeepsRecordingWhileKeyIsStillHeld() {
        let listener = makeListener(push: cmdShiftY, handsFree: none)
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))
        setKeyboard(listener, flags: cmdShift, pressedKeys: [16])
        listener.handleEvent(event(.tapDisabledByTimeout))
        XCTAssertEqual(deactivations, 0)

        // Releasing it later still ends the recording.
        listener.handleEvent(event(.keyUp, key: 16, flags: cmdShift))
        XCTAssertEqual(deactivations, 1)
    }

    func testTapDisabledWithNothingHeldDoesNothing() {
        let listener = makeListener(push: cmdShiftY, handsFree: .defaultHandsFree)
        setKeyboard(listener, flags: [], pressedKeys: [])
        listener.handleEvent(event(.tapDisabledByTimeout))
        XCTAssertEqual(activations, 0)
        XCTAssertEqual(deactivations, 0)
    }

    func testTapDisabledDoesNotEndHandsFreeRecording() {
        let listener = makeListener(push: none, handsFree: .defaultHandsFree)
        for flags: CGEventFlags in [.maskAlternate, [], .maskAlternate, []] {
            listener.handleEvent(event(.flagsChanged, flags: flags))
        }
        XCTAssertEqual(activations, 1)

        setKeyboard(listener, flags: [], pressedKeys: [])
        listener.handleEvent(event(.tapDisabledByTimeout))
        XCTAssertEqual(deactivations, 0, "a hands-free recording runs until the user taps to stop it")

        listener.handleEvent(event(.flagsChanged, flags: .maskAlternate))
        XCTAssertEqual(deactivations, 1)
    }

    func testTapDisabledClearsHandsFreeKeyThatNeverCameUp() {
        let handsFree = ShortcutBinding(modifiers: [.command, .shift], keyCode: 16)
        let listener = makeListener(push: none, handsFree: handsFree)
        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))   // first tap; key-up lost
        setKeyboard(listener, flags: [], pressedKeys: [])
        listener.handleEvent(event(.tapDisabledByTimeout))

        listener.handleEvent(event(.keyDown, key: 16, flags: cmdShift))   // second tap of the double-tap
        XCTAssertEqual(activations, 1, "without the resync the stale key-down swallows this tap")
    }

    // MARK: - Lifecycle

    func testStopWithoutStartIsHarmless() {
        let listener = ShortcutListener()
        listener.stop()
        listener.healthCheck()
        XCTAssertNil(listener.eventTap)
    }
}
