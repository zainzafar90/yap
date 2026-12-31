import Foundation
import Carbon
import AppKit

/// A key event copied out of the event tap callback.
///
/// The callback runs on its own thread (see `ShortcutListener.start()`), so it only
/// copies plain values and hands them to the main actor in order.
struct ShortcutEvent: Sendable {
    let type:         CGEventType
    let keyCode:      Int
    let flags:        CGEventFlags
    let isAutorepeat: Bool
}

/// State shared with the event tap thread. `port` is set before that thread starts, and
/// `runLoop` by the thread itself before `start()` carries on; neither changes after.
private final class TapContext: @unchecked Sendable {
    var port: CFMachPort?
    var runLoop: CFRunLoop?
    let isTrusted: @Sendable () -> Bool
    let forward:   @Sendable (ShortcutEvent) -> Void

    init(
        isTrusted: @escaping @Sendable () -> Bool,
        forward: @escaping @Sendable (ShortcutEvent) -> Void
    ) {
        self.isTrusted = isTrusted
        self.forward   = forward
    }
}

/// Everything the tap thread needs, bundled so it can cross into the thread's closure.
private struct TapThreadArguments: @unchecked Sendable {
    let context: TapContext
    let source:  CFRunLoopSource
    let port:    CFMachPort
}

/// Called on the tap thread for every event, and for the out-of-band
/// "tap was disabled" notifications.
private func shortcutTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let context = Unmanaged<TapContext>.fromOpaque(refcon).takeUnretainedValue()

    // macOS switches a tap off when its callback is too slow (`ByTimeout`) or after
    // certain user input. It never switches it back on by itself, so do it right here,
    // before anything else, unless the user has taken Accessibility access away.
    // These notifications don't carry a real event, so don't read from `event`.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = context.port, context.isTrusted() { CGEvent.tapEnable(tap: port, enable: true) }
        context.forward(ShortcutEvent(type: type, keyCode: 0, flags: [], isAutorepeat: false))
        return Unmanaged.passUnretained(event)
    }

    context.forward(ShortcutEvent(
        type:         type,
        keyCode:      Int(event.getIntegerValueField(.keyboardEventKeycode)),
        flags:        event.flags,
        isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    ))
    return Unmanaged.passUnretained(event)
}

@MainActor
class ShortcutListener {
    var onActivate:   (() -> Void)?
    var onDeactivate: (() -> Void)?

    var shortcut:          ShortcutBinding = .default          // push-to-talk (hold)
    var handsFreeShortcut: ShortcutBinding = .defaultHandsFree  // hands-free (double-tap)

    private(set) var eventTap: CFMachPort?
    private var tapContext: TapContext?
    private var watchdog: Timer?
    private var isListening = false   // between a successful `start()` and `stop()`

    // Push-to-talk state
    private var pushIsDown = false

    // Hands-free state
    private var freeIsDown      = false
    private var freeIsActive    = false
    private var freeLastTapTime: Date?
    private let doubleTapWindow: TimeInterval = 0.35

    private(set) var isAccessibilityGranted = false

    /// How the listener learns what is physically held after the tap was off and
    /// key-up events may have been lost. Replaceable so tests don't need a keyboard.
    var currentModifierFlags: () -> CGEventFlags = {
        CGEventSource.flagsState(.combinedSessionState)
    }
    var isKeyPressed: (Int) -> Bool = { keyCode in
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
    /// Whether Yap still has Accessibility access. A disabled tap is only switched back
    /// on while it does. Set before `start()`; replaceable for tests.
    var isTrusted: @Sendable () -> Bool = { AXIsProcessTrusted() }

    func resetState() {
        pushIsDown      = false
        freeIsDown      = false
        freeIsActive    = false
        freeLastTapTime = nil
    }

    nonisolated static func checkAccessibilityPermission() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": false] as CFDictionary)
    }

    // MARK: - Event tap lifecycle

    @discardableResult
    func start() -> Bool {
        if eventTap != nil { return true }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        let context = TapContext(isTrusted: isTrusted) { [weak self] event in
            // `DispatchQueue.main` delivers in order, which key-down before key-up needs.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handleEvent(event) }
            }
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: shortcutTapCallback,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            print("[ShortcutListener] Failed to create event tap — grant Accessibility permission.")
            isAccessibilityGranted = false
            return false
        }
        context.port = tap

        // Run the tap on its own thread. On the main thread, any stall of a couple of
        // seconds made macOS give up on the tap and switch it off for good.
        let arguments = TapThreadArguments(context: context, source: source, port: tap)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            arguments.context.runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), arguments.source, .commonModes)
            CGEvent.tapEnable(tap: arguments.port, enable: true)
            ready.signal()
            // The tap holds an unretained pointer to the context, so keep it alive.
            withExtendedLifetime(arguments.context) { CFRunLoopRun() }
        }
        thread.name = "net.zainzafar.yap.shortcut-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()   // `removeTap()` needs the thread's run loop

        eventTap = tap
        tapContext = context
        isListening = true
        isAccessibilityGranted = true
        startWatchdog()
        return true
    }

    func stop() {
        isListening = false
        watchdog?.invalidate()
        watchdog = nil
        removeTap()
    }

    private func removeTap() {
        // Invalidating the port removes the tap. (Disabling it first would just send the
        // callback a "disabled" notification.)
        if let tap = eventTap { CFMachPortInvalidate(tap) }
        // It doesn't wake the tap thread, though, so tell its run loop to finish.
        if let runLoop = tapContext?.runLoop {
            // `@Sendable`, because this runs on the tap thread and not the main actor.
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { @Sendable in
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(runLoop)
        }
        eventTap = nil
        tapContext = nil
    }

    // MARK: - Recovery

    /// Safety net: if the tap has gone away, create a new one; if it is off without us
    /// having been told, switch it back on.
    private func startWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.healthCheck() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    func healthCheck() {
        guard isListening else { return }
        if let tap = eventTap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) { return }
        isAccessibilityGranted = isTrusted()

        if let tap = eventTap, CFMachPortIsValid(tap) {
            if isAccessibilityGranted { CGEvent.tapEnable(tap: tap, enable: true) }
        } else {
            // The watchdog stays alive if this fails, so the next check tries again.
            removeTap()
            if isAccessibilityGranted { start() }
        }
        resyncAfterTapOutage()
    }

    /// While the tap was off, key-up (or modifier-release) events were lost. If we still
    /// think a key is held, check what really is, so push-to-talk can't stay stuck on
    /// and the hotkey can't stay stuck "down".
    func resyncAfterTapOutage() {
        let flags = currentModifierFlags()

        if pushIsDown, !isHeld(shortcut, flags: flags) {
            pushIsDown = false
            onDeactivate?()
        }
        if freeIsDown, !isHeld(handsFreeShortcut, flags: flags) {
            freeIsDown = false
        }
    }

    private func isHeld(_ binding: ShortcutBinding, flags: CGEventFlags) -> Bool {
        guard binding.matchesExactModifiers(flags) else { return false }
        guard let keyCode = binding.keyCode else { return true }
        return isKeyPressed(keyCode)
    }

    // MARK: - Event handling

    func handleEvent(_ event: ShortcutEvent) {
        if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
            resyncAfterTapOutage()
            return
        }

        if shortcut.isValid {
            if let keyCode = shortcut.keyCode {
                handlePushKeyBased(event, keyCode: keyCode)
            } else {
                handlePushModifierOnly(event)
            }
        }
        if handsFreeShortcut.isValid {
            if let keyCode = handsFreeShortcut.keyCode {
                handleFreeKeyBased(event, keyCode: keyCode)
            } else {
                handleFreeModifierOnly(event)
            }
        }
    }

    // MARK: - Push-to-talk (hold)

    private func handlePushModifierOnly(_ event: ShortcutEvent) {
        guard event.type == .flagsChanged else { return }
        let down = shortcut.matchesExactModifiers(event.flags)
        if down && !pushIsDown  { pushIsDown = true;  onActivate?() }
        if !down && pushIsDown  { pushIsDown = false; onDeactivate?() }
    }

    private func handlePushKeyBased(_ event: ShortcutEvent, keyCode: Int) {
        switch event.type {
        case .keyDown:
            guard !event.isAutorepeat else { return }
            guard event.keyCode == keyCode, shortcut.matchesExactModifiers(event.flags) else { return }
            guard !pushIsDown else { return }
            pushIsDown = true; onActivate?()
        case .keyUp:
            guard event.keyCode == keyCode else { return }
            if pushIsDown { pushIsDown = false; onDeactivate?() }
        case .flagsChanged:
            guard pushIsDown else { return }
            if !shortcut.matchesExactModifiers(event.flags) { pushIsDown = false; onDeactivate?() }
        default: return
        }
    }

    // MARK: - Hands-free (double-tap to start, single tap to stop)

    private func onFreeTap() {
        if freeIsActive {
            freeIsActive    = false
            freeLastTapTime = nil
            onDeactivate?()
        } else {
            let now = Date()
            if let last = freeLastTapTime, now.timeIntervalSince(last) <= doubleTapWindow {
                freeIsActive    = true
                freeLastTapTime = nil
                onActivate?()
            } else {
                freeLastTapTime = now
            }
        }
    }

    private func handleFreeModifierOnly(_ event: ShortcutEvent) {
        guard event.type == .flagsChanged else { return }
        let down = handsFreeShortcut.matchesExactModifiers(event.flags)
        if down && !freeIsDown {
            freeIsDown = true
            onFreeTap()
        } else if !down && freeIsDown {
            freeIsDown = false
        }
    }

    private func handleFreeKeyBased(_ event: ShortcutEvent, keyCode: Int) {
        switch event.type {
        case .keyDown:
            guard !event.isAutorepeat else { return }
            guard event.keyCode == keyCode, handsFreeShortcut.matchesExactModifiers(event.flags) else { return }
            guard !freeIsDown else { return }
            freeIsDown = true
            onFreeTap()
        case .keyUp:
            guard event.keyCode == keyCode else { return }
            freeIsDown = false
        default: return
        }
    }
}
