import AppKit
import ServiceManagement
import SwiftUI

// Окно настроек диктовки. Без @State (в Command Line Tools нет плагина SwiftUI-макросов):
// всё состояние — в ObservableObject, привязки — через $model.

/// Состояние окна настроек. Каждое изменение сразу сохраняется в dictation.json и применяется.
final class SettingsModel: ObservableObject {
    @Published var s: DictationSettings { didSet { if s != oldValue { changed(oldValue) } } }
    @Published var recording = false            // идёт запись сочетания клавиш
    @Published var microphones: [AudioDevices.Device] = []
    @Published var historyCount = 0
    @Published var loginItem = false
    @Published var loginItemNote = ""

    /// Вызывается после сохранения: (новые, старые) настройки.
    var onChange: ((DictationSettings, DictationSettings) -> Void)?

    init(settings: DictationSettings) {
        s = settings
        refresh()
    }

    func refresh() {
        microphones = AudioDevices.inputs()
        historyCount = History.count
        let status = SMAppService.mainApp.status
        loginItem = status == .enabled
        loginItemNote = status == .requiresApproval ? "Нужно разрешить в Настройках → Основные → Объекты входа" : ""
    }

    private func changed(_ old: DictationSettings) {
        s.save()
        onChange?(s, old)
    }

    func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginItemNote = "Не удалось: \(error.localizedDescription)"
        }
        refresh()
    }

    func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Очистить историю диктовок?"
        alert.informativeText = "Файл истории (\(historyCount) записей) будет удалён с этого Mac. Отменить нельзя."
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        if alert.runModal() == .alertFirstButtonReturn { History.clear() }
        refresh()
    }
}

extension DictationSettings: Equatable {
    static func == (a: DictationSettings, b: DictationSettings) -> Bool {
        a.hotkey == b.hotkey && a.model == b.model && a.contextMs == b.contextMs && a.memory == b.memory
            && a.idleMinutes == b.idleMinutes && a.autoPaste == b.autoPaste && a.history == b.history
            && a.device == b.device && a.microphone == b.microphone
            && a.sounds == b.sounds && a.stopSingleTap == b.stopSingleTap
            && a.smartText == b.smartText && a.smartModel == b.smartModel
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Горячая клавиша") {
                Picker("Способ", selection: kindBinding) {
                    Text("Двойное нажатие модификатора").tag("double_tap")
                    Text("Сочетание клавиш").tag("combo")
                }
                if model.s.hotkey.kind == "double_tap" {
                    Picker("Клавиша", selection: $model.s.hotkey.keyCode) {
                        ForEach(Hotkey.doubleTapKeys, id: \.code) { k in Text(k.name).tag(k.code) }
                    }
                    Text("Два коротких нажатия подряд, без других клавиш между ними. Нужен «Мониторинг ввода».")
                        .font(.caption).foregroundColor(.secondary)
                    Toggle("Останавливать одиночным нажатием", isOn: $model.s.stopSingleTap)
                } else {
                    HStack {
                        Text("Сочетание")
                        Spacer()
                        ShortcutRecorder(model: model)
                            .frame(width: 200, height: 24)
                    }
                    Text("Нажмите на поле и затем нужное сочетание, например ⌥Space. Esc — отмена.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Text("Esc во время диктовки — отмена.").font(.caption).foregroundColor(.secondary)
                Toggle("Звуковые сигналы при старте и остановке", isOn: $model.s.sounds)
            }

            Section("Распознавание") {
                Picker("Модель", selection: $model.s.model) {
                    Text("GigaAM v4 — с живым черновиком").tag("v4_rnnt")
                    Text("GigaAM v3 — только чистовик").tag("v3_e2e_rnnt")
                }
                Picker("Задержка черновика", selection: $model.s.contextMs) {
                    Text("160 мс — быстрее, больше ошибок").tag(160)
                    Text("320 мс").tag(320)
                    Text("640 мс — точнее").tag(640)
                }
                .disabled(model.s.model != "v4_rnnt")
                Picker("Вычисления", selection: $model.s.device) {
                    Text("Авто (GPU, при сбое — CPU)").tag("auto")
                    Text("GPU (Metal)").tag("mps")
                    Text("CPU").tag("cpu")
                }
            }

            Section("Умная обработка текста") {
                Toggle("Убирать повторы, оговорки и брошенные фразы перед вставкой", isOn: $model.s.smartText)
                Picker("Модель", selection: $model.s.smartModel) {
                    ForEach(SmartModels.all, id: \.id) { m in
                        Text(SmartModels.installed(m.id) ? m.title : "\(m.title) — не скачана").tag(m.id)
                    }
                }
                Text("Локальная модель на этом Mac. ⇧ при остановке записи — переключить обработку для одной фразы. "
                     + "Исходный текст сохраняется в истории; если модель не справилась — вставится исходный.")
                    .font(.caption).foregroundColor(.secondary)
                if SmartModels.serverBinary == nil {
                    Text("Нет llama-server: brew install llama.cpp").font(.caption).foregroundColor(.orange)
                }
            }

            Section("Модели в памяти (распознавание ~900 МБ, обработка 3–6 ГБ)") {
                Picker("Режим", selection: $model.s.memory) {
                    Text("Держать всегда — каждая фраза сразу").tag("keep")
                    Text("Выгружать при простое").tag("idle")
                    Text("Выгружать после каждой диктовки").tag("unload")
                }
                if model.s.memory == "idle" {
                    Stepper(value: $model.s.idleMinutes, in: 1...240, step: 5) {
                        Text("Простой: \(model.s.idleMinutes) мин")
                    }
                }
                if model.s.memory != "keep" {
                    Text("После выгрузки первая фраза начнётся через ~2 с: модель загружается, звук при этом не теряется.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }

            Section("Микрофон") {
                Picker("Микрофон", selection: $model.s.microphone) {
                    Text("Системный по умолчанию").tag("")
                    ForEach(model.microphones, id: \.uid) { d in Text(d.name).tag(d.uid) }
                    if !model.s.microphone.isEmpty && !model.microphones.contains(where: { $0.uid == model.s.microphone }) {
                        Text("Отключён (будет системный)").tag(model.s.microphone)
                    }
                }
                Text("Если микрофон меняется во время диктовки (подключили AirPods), запись продолжается на новом.")
                    .font(.caption).foregroundColor(.secondary)
            }

            Section("Текст") {
                Toggle("Вставлять под курсор (иначе — только в буфер обмена)", isOn: $model.s.autoPaste)
                Toggle("Сохранять историю диктовок на этом Mac", isOn: $model.s.history)
                HStack {
                    Text("В истории: \(model.historyCount)")
                    Spacer()
                    Button("Открыть") { NSWorkspace.shared.open(Paths.history) }
                        .disabled(model.historyCount == 0)
                    Button("Очистить…") { model.clearHistory() }
                        .disabled(model.historyCount == 0)
                }
            }

            Section("Запуск") {
                Toggle("Запускать при входе в систему", isOn: loginBinding)
                if !model.loginItemNote.isEmpty {
                    Text(model.loginItemNote).font(.caption).foregroundColor(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)  // не влезло — прокрутка
    }

    private var kindBinding: Binding<String> {
        Binding(get: { model.s.hotkey.kind }, set: { kind in
            var h = model.s.hotkey
            guard h.kind != kind else { return }
            h.kind = kind
            if kind == "double_tap" {
                h = Hotkey()
            } else {
                h.keyCode = 49
                h.modifiers = ["option"]
                h.keyName = "Space"
            }
            model.s.hotkey = h
        })
    }

    private var loginBinding: Binding<Bool> {
        Binding(get: { model.loginItem }, set: { model.setLoginItem($0) })
    }
}

/// Поле записи сочетания клавиш: щёлкнули — нажали сочетание — записалось.
struct ShortcutRecorder: NSViewRepresentable {
    @ObservedObject var model: SettingsModel

    func makeNSView(context: Context) -> RecorderField {
        let v = RecorderField()
        v.onRecord = { code, mods, name in
            model.s.hotkey = Hotkey(kind: "combo", keyCode: code, modifiers: mods, keyName: name)
            model.recording = false
        }
        v.onState = { model.recording = $0 }
        return v
    }

    func updateNSView(_ v: RecorderField, context: Context) {
        v.label = model.recording ? "Нажмите сочетание…" : model.s.hotkey.label
        v.isRecording = model.recording
        v.needsDisplay = true
    }
}

final class RecorderField: NSView {
    var onRecord: ((Int, [String], String) -> Void)?
    var onState: ((Bool) -> Void)?
    var label = ""
    var isRecording = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onState?(true)
    }

    override func resignFirstResponder() -> Bool {
        onState?(false)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { super.keyDown(with: event); return }
        if event.keyCode == 53 { onState?(false); window?.makeFirstResponder(nil); return }  // Esc — отмена
        let f = event.modifierFlags
        var mods: [String] = []
        if f.contains(.control) { mods.append("control") }
        if f.contains(.option) { mods.append("option") }
        if f.contains(.shift) { mods.append("shift") }
        if f.contains(.command) { mods.append("command") }
        guard !mods.isEmpty else { NSSound.beep(); return }  // без модификатора — перехватит обычный ввод
        let name: String
        switch event.keyCode {
        case 49: name = "Space"
        case 36: name = "Return"
        case 48: name = "Tab"
        default: name = (event.charactersIgnoringModifiers ?? "?").uppercased()
        }
        onRecord?(Int(event.keyCode), mods, name)
        window?.makeFirstResponder(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        (isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.15) : NSColor.textBackgroundColor).setFill()
        path.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        let s = NSAttributedString(string: label, attributes: attrs)
        let size = s.size()
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

/// Окно-обёртка: одно на всё время работы программы.
final class WindowHost {
    private var window: NSWindow?
    private let title: String
    private let make: () -> NSView
    /// Желаемый размер содержимого для окон, которые можно растягивать; nil — размер задаёт содержимое.
    private let resizable: NSSize?

    init(title: String, resizable: NSSize? = nil, make: @escaping () -> NSView) {
        self.title = title
        self.resizable = resizable
        self.make = make
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = title
            w.isReleasedWhenClosed = false
            w.contentView = make()
            if let size = resizable {
                w.styleMask.insert(.resizable)
                w.setContentSize(size)
            }
            w.center()
            window = w
        }
        if resizable != nil { fitToScreen() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Окно целиком в видимой части экрана (без строки меню и Dock) — и после смены монитора или масштаба.
    private func fitToScreen() {
        guard let w = window, let area = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = w.frame
        f.size.width = min(f.width, area.width)
        f.size.height = min(f.height, area.height)
        f.origin.x = min(max(f.minX, area.minX), area.maxX - f.width)
        f.origin.y = min(max(f.minY, area.minY), area.maxY - f.height)
        if f != w.frame { w.setFrame(f, display: true) }
    }
}
