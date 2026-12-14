import AppKit
import Carbon
import CoreGraphics
import IOKit
import IOKit.hidsystem

/// Runs the Hyper Key: `hidutil` remaps the chosen source key to F18, and an
/// HID-level event tap turns F18 down/up into real ⌃⌥⌘(⇧) presses/releases, so
/// every app (and skhd) sees a consistent modifier state. Requires
/// Accessibility; without it the mapping is removed so the source key is never
/// left dead. Main thread only.
public final class HyperKeyController {
    private static let f18KeyCode: Int64 = 79
    private static let escKeyCode: CGKeyCode = 53

    private var reducer = HyperKeyReducer()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var quickPress: HyperQuickPress = .none
    private var flags: CGEventFlags = []
    /// (keycode, flag) of each hyper modifier, in press order.
    private var modifierKeys: [(CGKeyCode, CGEventFlags)] = []
    /// While held: under Secure Input the tap can miss the hyper keyUp, so poll
    /// the key's state then, and release the modifiers instead of leaving them stuck.
    private var heldWatch: Timer?

    public init() {}

    public var isRunning: Bool { tap != nil }

    /// `.none` (or missing Accessibility) disables: removes our mapping, stops the tap.
    public func apply(source: HyperSource, quickPress: HyperQuickPress, includeShift: Bool) {
        self.quickPress = quickPress
        modifierKeys = [(59, .maskControl), (58, .maskAlternate), (55, .maskCommand)]
        if includeShift { modifierKeys.append((56, .maskShift)) }
        flags = modifierKeys.reduce(into: CGEventFlags()) { $0.insert($1.1) }
        if source != .none && PermissionsHelper.hasAccessibility() { startTap() } else { stopTap() }
        // Tap first: if it couldn't be created, the key stays as it is.
        setMapping(HyperKeyPlan.mapping(configured: source, tapRunning: isRunning))
    }

    public func shutdown() {
        apply(source: .none, quickPress: .none, includeShift: true)
    }

    // MARK: - hidutil

    /// Whether our `source → F18` mapping is currently in effect. True when
    /// unreadable, so an odd `hidutil` reply never triggers a rewrite loop.
    public func isMapped(_ source: HyperSource) -> Bool {
        guard let current = HyperKeyMapping.parse(Self.hidutil(["property", "--get", "UserKeyMapping"])) else { return true }
        return HyperKeyMapping.contains(current, source: source)
    }

    private func setMapping(_ source: HyperSource) {
        guard let current = HyperKeyMapping.parse(Self.hidutil(["property", "--get", "UserKeyMapping"])) else {
            NSLog("yabai-dockstack: unreadable hidutil mapping — leaving it untouched")
            return
        }
        let next = HyperKeyMapping.merged(existing: current, source: source)
        guard next != current else { return }
        _ = Self.hidutil(["property", "--set", HyperKeyMapping.hidutilJSON(next)])
    }

    @discardableResult
    private static func hidutil(_ args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Event tap

    private func startTap() {
        guard tap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HyperKeyController>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        // HID level first (ahead of skhd); fall back to a session tap if refused.
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask,
                                           callback: callback, userInfo: me)
                ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                     options: .defaultTap, eventsOfInterest: mask,
                                     callback: callback, userInfo: me) else {
            NSLog("yabai-dockstack: hyper key tap could not be created")
            return
        }
        tap = port
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func stopTap() {
        releaseIfHeld()
        if let port = tap { CGEvent.tapEnable(tap: port, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil
        runLoopSource = nil
        reducer = HyperKeyReducer()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = tap { CGEvent.tapEnable(tap: port, enable: true) }
            releaseIfHeld()  // the F18 release may have been missed
            return Unmanaged.passUnretained(event)
        }
        let isHyper = event.getIntegerValueField(.keyboardEventKeycode) == Self.f18KeyCode
        let e: HyperKeyReducer.Event
        switch (type, isHyper) {
        case (.keyDown, true): e = .hyperDown
        case (.keyUp, true): e = .hyperUp
        case (.keyDown, false): e = .keyDown
        case (.keyUp, false): e = .keyUp
        default: return Unmanaged.passUnretained(event)
        }
        switch reducer.handle(e) {
        case .pass:
            return Unmanaged.passUnretained(event)
        case .addHyperFlags:
            event.flags = event.flags.union(flags)
            return Unmanaged.passUnretained(event)
        case .swallow:
            return nil
        case .pressModifiers:
            postModifiers(down: true)
            startHeldWatch()
            return nil
        case .releaseModifiers:
            postModifiers(down: false)
            stopHeldWatch()
            return nil
        case .quickPress:
            postModifiers(down: false)
            stopHeldWatch()
            DispatchQueue.main.async { [quickPress] in Self.perform(quickPress) }
            return nil
        }
    }

    /// Real modifier key-downs (cumulative flags) or key-ups (reverse order).
    private func postModifiers(down: Bool) {
        let src = CGEventSource(stateID: .hidSystemState)
        var current: CGEventFlags = down ? [] : flags
        for (code, flag) in down ? modifierKeys : modifierKeys.reversed() {
            if down { current.insert(flag) } else { current.remove(flag) }
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.type = .flagsChanged
            e.flags = current
            e.post(tap: .cghidEventTap)
        }
    }

    private func releaseIfHeld() {
        if reducer.held { postModifiers(down: false) }
        reducer = HyperKeyReducer()
        stopHeldWatch()
    }

    private func startHeldWatch() {
        heldWatch?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Only trust the polled key state under Secure Input — the case where
            // the tap misses keyUps. Otherwise the tap's own keyUp is authoritative.
            guard IsSecureEventInputEnabled(),
                  !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(Self.f18KeyCode)) else { return }
            if self.reducer.handle(.hyperFoundUp) == .releaseModifiers { self.postModifiers(down: false) }
            self.stopHeldWatch()
        }
        RunLoop.main.add(t, forMode: .common)
        heldWatch = t
    }

    private func stopHeldWatch() {
        heldWatch?.invalidate()
        heldWatch = nil
    }

    private static func perform(_ action: HyperQuickPress) {
        switch action {
        case .none:
            break
        case .escape:
            // Explicit empty flags: the source state may still report the
            // just-released hyper modifiers.
            let src = CGEventSource(stateID: .hidSystemState)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: escKeyCode, keyDown: down) else { continue }
                e.flags = []
                e.post(tap: .cghidEventTap)
            }
        case .toggleCapsLock:
            toggleCapsLock()
        }
    }

    private static func toggleCapsLock() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &conn) == KERN_SUCCESS else { return }
        defer { IOServiceClose(conn) }
        var on = false
        IOHIDGetModifierLockState(conn, Int32(kIOHIDCapsLockState), &on)
        IOHIDSetModifierLockState(conn, Int32(kIOHIDCapsLockState), !on)
    }
}
