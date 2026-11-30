import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Opens Talk on a double-tap of Option (needs Accessibility) or ⌃⌥Space (always works).
@MainActor
final class HotkeyMonitor {
    private let action: () -> Void
    private var monitors: [Any] = []
    private var optionDownAt: TimeInterval = 0
    private var lastTapAt: TimeInterval = 0
    private var hotKeyRef: EventHotKeyRef?
    private var noteHotKeyRef: EventHotKeyRef?
    /// ⌃⌥N: a new note, from anywhere.
    var onNewNote: (() -> Void)?
    private var handlerRef: EventHandlerRef?
    private var trustTimer: Timer?

    init(action: @escaping () -> Void) {
        self.action = action
    }

    var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    func start() {
        registerFallbackHotKey()
        installMonitors()
        if !accessibilityTrusted {
            // Ask once; afterwards the user can grant it from the menu.
            if !UserDefaults.standard.bool(forKey: "askedForAccessibility") {
                UserDefaults.standard.set(true, forKey: "askedForAccessibility")
                requestAccessibility()
            }
            watchForTrust()
        }
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        watchForTrust()
    }

    /// Global key monitors only start receiving events after trust is granted, so reinstall then.
    private func watchForTrust() {
        guard trustTimer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.accessibilityTrusted else { return }
                self.trustTimer?.invalidate()
                self.trustTimer = nil
                self.installMonitors()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trustTimer = timer
    }

    private func installMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        let flags: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlags(event) }
        }
        let keys: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.lastTapAt = 0 }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { keys($0); return $0 }) { monitors.append(m) }
    }

    private func handleFlags(_ event: NSEvent) {
        let isOption = event.keyCode == UInt16(kVK_Option) || event.keyCode == UInt16(kVK_RightOption)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard isOption else {
            optionDownAt = 0
            lastTapAt = 0
            return
        }
        if flags == .option {
            optionDownAt = event.timestamp
        } else if flags.isEmpty, optionDownAt > 0 {
            let held = event.timestamp - optionDownAt
            optionDownAt = 0
            guard held < 0.3 else { lastTapAt = 0; return }
            if lastTapAt > 0, event.timestamp - lastTapAt < 0.4 {
                lastTapAt = 0
                action()
            } else {
                lastTapAt = event.timestamp
            }
        } else {
            optionDownAt = 0
            lastTapAt = 0
        }
    }

    private func registerFallbackHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            var pressed = EventHotKeyID()
            if let event {
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { pressed.id == 2 ? monitor.onNewNote?() : monitor.action() }
            }
            return noErr
        }, 1, &spec, context, &handlerRef)
        let signature = OSType(0x5357_4244) // 'SWBD'
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: signature, id: 1),
                            GetApplicationEventTarget(), 0, &hotKeyRef)
        RegisterEventHotKey(UInt32(kVK_ANSI_N), UInt32(controlKey | optionKey), EventHotKeyID(signature: signature, id: 2),
                            GetApplicationEventTarget(), 0, &noteHotKeyRef)
    }
}
