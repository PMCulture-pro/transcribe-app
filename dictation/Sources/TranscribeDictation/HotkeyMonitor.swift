import AppKit
import Carbon
import CoreGraphics

/// Горячая клавиша диктовки и Esc.
/// - double_tap: перехват CGEventTap на flagsChanged (нужен «Мониторинг ввода»). Двойное нажатие = два
///   коротких нажатия модификатора (удержание ≤ 300 мс, пауза ≤ 400 мс) без других клавиш между ними —
///   иначе модификатор использовали для символа или сочетания.
/// - combo: обычное сочетание через Carbon RegisterEventHotKey (разрешений не требует).
/// Esc во время диктовки отменяет её и не доходит до активного окна (если есть «Универсальный доступ»).
final class HotkeyMonitor {
    var onTrigger: (() -> Void)?
    var onEscape: (() -> Void)?
    /// Глотать Esc (диктовка идёт) — выставляет AppDelegate.
    var captureEscape = false
    /// Идёт запись и одиночное нажатие должно её остановить (для двойного нажатия) — выставляет AppDelegate.
    var singleTapStops = false

    private var hotkey: Hotkey
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    // Состояние распознавания двойного нажатия.
    private var downAt: TimeInterval = 0
    private var lastTapAt: TimeInterval = 0
    private var otherKey = false
    private var modifierDown = false
    private let maxHold = 0.30, maxGap = 0.40

    private static var current: HotkeyMonitor?

    init(hotkey: Hotkey) { self.hotkey = hotkey }

    var tapActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    /// Запускает перехват. false — не удалось (нет разрешения «Мониторинг ввода»).
    @discardableResult
    func start() -> Bool {
        HotkeyMonitor.current = self
        if hotkey.kind == "combo" { registerCombo() }
        return installTap()
    }

    func update(hotkey: Hotkey) {
        guard hotkey != self.hotkey else { return }
        self.hotkey = hotkey
        unregisterCombo()
        if hotkey.kind == "combo" { registerCombo() }
    }

    // MARK: CGEventTap: двойное нажатие модификатора и Esc

    private func installTap() -> Bool {
        if tapActive { return true }
        // Перехват, созданный до выдачи разрешения, macOS держит выключенным — он не оживёт, нужен новый.
        removeTap()
        guard CGPreflightListenEventAccess() || AXIsProcessTrusted() else { return false }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, _ in
            guard let me = HotkeyMonitor.current else { return Unmanaged.passUnretained(event) }
            return me.handle(type: type, event: event)
        }
        // Активный перехват нужен, чтобы «съесть» Esc; без «Универсального доступа» — только чтение.
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: callback, userInfo: nil)
            ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                 eventsOfInterest: mask, callback: callback, userInfo: nil)
        guard let tap else { return false }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        if !tapActive { removeTap(); return false }
        return true
    }

    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    private static let deviceMask: [Int64: UInt64] = [
        58: 0x20, 61: 0x40,       // левый / правый ⌥
        55: 0x08, 54: 0x10,       // левый / правый ⌘
        59: 0x01, 62: 0x2000,     // левый / правый ⌃
        56: 0x02, 60: 0x04,       // левый / правый ⇧
    ]

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let now = ProcessInfo.processInfo.systemUptime
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 53, captureEscape {  // Esc
                DispatchQueue.main.async { self.onEscape?() }
                return nil
            }
            otherKey = true
            lastTapAt = 0
            return Unmanaged.passUnretained(event)
        case .flagsChanged:
            guard hotkey.kind == "double_tap" else { return Unmanaged.passUnretained(event) }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code == Int64(hotkey.keyCode), let bit = Self.deviceMask[code] else {
                lastTapAt = 0  // нажали другой модификатор — серия прервана
                return Unmanaged.passUnretained(event)
            }
            let pressed = event.flags.rawValue & bit != 0
            if pressed {
                modifierDown = true
                downAt = now
                otherKey = false
            } else if modifierDown {
                modifierDown = false
                let hold = now - downAt
                if hold <= maxHold && !otherKey {
                    if singleTapStops {
                        // Идёт запись: одного короткого нажатия достаточно, чтобы закончить.
                        singleTapStops = false
                        lastTapAt = 0
                        DispatchQueue.main.async { self.onTrigger?() }
                    } else if lastTapAt > 0 && now - lastTapAt <= maxGap {
                        lastTapAt = 0
                        DispatchQueue.main.async { self.onTrigger?() }
                    } else {
                        lastTapAt = now
                    }
                } else {
                    lastTapAt = 0
                }
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: Carbon: обычное сочетание

    private func registerCombo() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        if handlerRef == nil {
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { HotkeyMonitor.current?.onTrigger?() }
                return noErr
            }, 1, &spec, nil, &handlerRef)
        }
        var mods: UInt32 = 0
        if hotkey.modifiers.contains("command") { mods |= UInt32(cmdKey) }
        if hotkey.modifiers.contains("option") { mods |= UInt32(optionKey) }
        if hotkey.modifiers.contains("control") { mods |= UInt32(controlKey) }
        if hotkey.modifiers.contains("shift") { mods |= UInt32(shiftKey) }
        let id = EventHotKeyID(signature: OSType(0x5452_4E53), id: 1)  // 'TRNS'
        RegisterEventHotKey(UInt32(hotkey.keyCode), mods, id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func unregisterCombo() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
    }
}
