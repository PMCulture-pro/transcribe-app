import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

/// Transcribe Dictation — диктовка (FEAT-9) и расшифровка файлов (FEAT-8).
/// Горячая клавиша → запись → живой черновик на плашке → горячая клавиша → чистовик под курсор.
/// Всё локально: звук идёт только в локальный сервер распознавания через unix-сокет.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum State { case idle, starting, recording, finishing }

    private var settings = DictationSettings.load()
    private lazy var server = ServerManager(settings: settings)
    private lazy var hotkeys = HotkeyMonitor(hotkey: settings.hotkey)
    private let recorder = AudioRecorder()
    private let overlay = OverlayPanel()
    private var statusItem: NSStatusItem!
    private var session: DictationSession?
    private var state = State.idle
    private var pendingAudio: [Data] = []     // звук, записанный, пока поднимается сервер
    private var cancelledWhileStarting = false
    private var tapRetry: Timer?
    private let serverQueue = DispatchQueue(label: "dictation.server")
    private lazy var settingsModel: SettingsModel = {
        let m = SettingsModel(settings: settings)
        m.onChange = { [weak self] new, old in self?.apply(new, old: old) }
        return m
    }()
    private lazy var settingsWindow = WindowHost(title: "Настройки диктовки") { [unowned self] in
        NSHostingView(rootView: SettingsView(model: self.settingsModel))
    }
    private let filesModel = FilesModel()
    private lazy var filesWindow = WindowHost(title: "Расшифровка файлов") { [unowned self] in
        NSHostingView(rootView: FilesView(model: self.filesModel))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        hotkeys.onTrigger = { [weak self] in self?.toggle() }
        hotkeys.onEscape = { [weak self] in self?.cancel() }
        AudioRecorder.requestPermission { _ in }
        // Запрос «Универсального доступа» (вставка, глотание Esc) — системное окно с переходом в Настройки.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        startHotkeys()
        // Держать модель наготове с самого старта — только в режиме «держать всегда».
        if settings.memory == "keep" {
            serverQueue.async { [server] in try? server.ensureRunning() }
        }
        recorder.onChunk = { [weak self] data in
            DispatchQueue.main.async { self?.handleChunk(data) }
        }
        recorder.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.overlay.model.push(level: level) }
        }
        recorder.onDevice = { [weak self] name in self?.overlay.model.device = name }
    }

    /// Настройки поменяли в окне — применяем сразу, без перезапуска программы.
    private func apply(_ new: DictationSettings, old: DictationSettings) {
        settings = new
        hotkeys.update(hotkey: new.hotkey)
        if new.hotkey.kind == "double_tap" && !hotkeys.tapActive { startHotkeys() }
        refreshMenu()
        guard new.serverDiffers(from: old) else { return }
        server.update(settings: new)
        guard state == .idle else { return }   // идущую диктовку не рвём — сервер сменится со следующей
        serverQueue.async { [server] in
            server.stop()
            Thread.sleep(forTimeInterval: 0.5)
            if new.memory == "keep" { try? server.ensureRunning() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
    }

    // MARK: Горячая клавиша и разрешение «Мониторинг ввода»

    private func startHotkeys() {
        if settings.hotkey.kind == "combo" {
            hotkeys.start()
            refreshMenu()
            return
        }
        if hotkeys.start() { refreshMenu(); return }
        // Нет «Мониторинга ввода»: просим и пробуем снова, пока пользователь не выдаст.
        CGRequestListenEventAccess()
        refreshMenu()
        tapRetry?.invalidate()
        tapRetry = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.hotkeys.start() { t.invalidate(); self.refreshMenu() }
        }
    }

    // MARK: Диктовка

    private func toggle() {
        switch state {
        case .idle: begin()
        case .starting, .recording: finish()
        case .finishing: break
        }
    }

    private func begin() {
        let fresh = DictationSettings.load()   // ручные правки dictation.json — со следующей диктовки
        if fresh != settings { settingsModel.s = fresh } else { server.update(settings: settings) }
        let m = overlay.model
        m.hotkeyLabel = settings.hotkey.stopLabel(singleTap: settings.stopSingleTap)
        m.text = ""
        m.message = ""
        m.draftAvailable = !settings.model.hasPrefix("v3")
        m.phase = .starting
        m.levels = Array(repeating: 0.05, count: m.levels.count)
        pendingAudio = []
        cancelledWhileStarting = false
        state = .starting
        hotkeys.captureEscape = true
        hotkeys.singleTapStops = settings.stopSingleTap && settings.hotkey.kind == "double_tap"
        overlay.show()
        setStatusIcon(recording: true)
        if settings.sounds { Sounds.playStart() }

        do {
            try recorder.start(microphoneUID: settings.microphone,
                               muteFirst: settings.sounds ? Sounds.startDuration : 0)
        } catch {
            fail(error.localizedDescription)
            return
        }
        let contextMs = settings.contextMs
        serverQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.server.ensureRunning()
                guard let conn = SocketConnection(path: Paths.socket.path) else {
                    throw DictationError.message("Не удалось подключиться к серверу распознавания")
                }
                let s = DictationSession(conn: conn)
                DispatchQueue.main.async { self.attach(session: s, contextMs: contextMs) }
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
            }
        }
    }

    private func attach(session s: DictationSession, contextMs: Int) {
        if cancelledWhileStarting || state == .idle { return }
        s.onPartial = { [weak self] text in
            guard let self, self.state == .recording || self.state == .finishing else { return }
            self.overlay.model.text = text
        }
        s.onFinal = { [weak self] text, audio in self?.deliver(text: text, audio: audio) }
        s.onError = { [weak self] msg in self?.fail(msg) }
        s.onCancelled = { [weak self] in self?.reset() }
        guard s.start(contextMs: contextMs) else {
            fail("Сервер распознавания не принял поток")
            return
        }
        session = s
        for chunk in pendingAudio { s.sendAudio(chunk) }
        pendingAudio = []
        if state == .starting {
            state = .recording
            overlay.model.phase = .recording
        } else if state == .finishing {
            s.finish()   // «стоп» нажали, пока поднимался сервер
        }
    }

    private func handleChunk(_ data: Data) {
        switch state {
        case .starting: pendingAudio.append(data)
        case .recording: session?.sendAudio(data)
        default: break
        }
    }

    private func finish() {
        recorder.stop()
        hotkeys.singleTapStops = false
        if settings.sounds { Sounds.playStop() }
        let wasStarting = state == .starting
        state = .finishing
        overlay.model.phase = .finishing
        if !wasStarting { session?.finish() }   // иначе — в attach(), когда сервер поднимется
    }

    private func cancel() {
        guard state != .idle else { return }
        recorder.stop()
        if settings.sounds && state != .finishing { Sounds.playStop() }
        if state == .starting { cancelledWhileStarting = true }
        session?.markFinished()
        session?.cancel()
        reset()
    }

    private func deliver(text: String, audio: Double) {
        session?.markFinished()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty {
            if settings.history { History.append(text: clean, audio: audio, model: settings.model) }
            if settings.autoPaste {
                if !Paster.paste(clean + " ") {
                    showError("Нет «Универсального доступа» — текст в буфере обмена, вставьте Cmd+V")
                    session = nil
                    return
                }
            } else {
                Paster.copy(clean)
            }
            overlay.model.text = clean
        }
        reset(hideAfter: clean.isEmpty ? 0 : 0.25)
    }

    private func fail(_ message: String) {
        recorder.stop()
        session?.markFinished()
        session = nil
        showError(message)
    }

    private func showError(_ message: String) {
        hotkeys.singleTapStops = false
        overlay.model.message = message
        overlay.model.phase = .error
        overlay.show()
        state = .idle
        hotkeys.captureEscape = false
        setStatusIcon(recording: false)
        overlay.hide(after: 4)
    }

    private func reset(hideAfter delay: TimeInterval = 0) {
        hotkeys.singleTapStops = false
        session = nil
        pendingAudio = []
        state = .idle
        hotkeys.captureEscape = false
        setStatusIcon(recording: false)
        overlay.hide(after: delay)
    }

    // MARK: Строка меню

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setStatusIcon(recording: false)
        refreshMenu()
    }

    private func setStatusIcon(recording: Bool) {
        let name = recording ? "mic.fill" : "waveform"
        statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Диктовка")
    }

    private func refreshMenu() {
        let menu = NSMenu()
        fillMenu(menu)
        menu.delegate = self
        statusItem.menu = menu
    }

    fileprivate func fillMenu(_ menu: NSMenu) {
        let tapOK = settings.hotkey.kind == "combo" || hotkeys.tapActive
        menu.addItem(withTitle: "Диктовка: \(settings.hotkey.label)", action: nil, keyEquivalent: "")
        if !tapOK {
            menu.addItem(item("⚠︎ Нет «Мониторинга ввода» — открыть настройки…", #selector(openInputMonitoring)))
        }
        if !Paster.canPaste {
            menu.addItem(item("⚠︎ Нет «Универсального доступа» — открыть настройки…", #selector(openAccessibility)))
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            menu.addItem(item("⚠︎ Нет доступа к микрофону — открыть настройки…", #selector(openMicrophone)))
        }
        menu.addItem(.separator())
        menu.addItem(item("Расшифровать файлы…", #selector(openFiles)))
        menu.addItem(.separator())
        let recent = History.recent(10)
        menu.addItem(withTitle: recent.isEmpty ? "История пуста" : "Последние диктовки (щелчок — копировать)",
                     action: nil, keyEquivalent: "")
        let fmt = DateFormatter()
        fmt.dateFormat = "dd.MM HH:mm"
        for e in recent {
            let short = e.text.count > 60 ? String(e.text.prefix(60)) + "…" : e.text
            let when = e.date.map { fmt.string(from: $0) + "  " } ?? ""
            let i = item(when + short, #selector(copyHistoryItem(_:)))
            i.representedObject = e.text
            i.indentationLevel = 1
            menu.addItem(i)
        }
        if !recent.isEmpty {
            menu.addItem(item("Открыть всю историю", #selector(openHistory)))
            menu.addItem(item("Очистить историю…", #selector(clearHistory)))
        }
        menu.addItem(.separator())
        menu.addItem(item("Настройки…", #selector(openSettingsWindow), key: ","))
        menu.addItem(item("Файл настроек dictation.json…", #selector(openSettings)))
        menu.addItem(item("Перезапустить сервер распознавания", #selector(restartServer)))
        menu.addItem(item("Лог сервера", #selector(openLog)))
        menu.addItem(.separator())
        menu.addItem(item("Выйти", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        if let t = sender.representedObject as? String { Paster.copy(t) }
    }

    @objc private func openSettingsWindow() {
        settingsModel.refresh()
        settingsWindow.show()
    }

    @objc private func openFiles() { filesWindow.show() }

    @objc private func openHistory() {
        if !FileManager.default.fileExists(atPath: Paths.history.path) { NSSound.beep(); return }
        NSWorkspace.shared.open([Paths.history], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Очистить историю диктовок?"
        alert.informativeText = "Файл истории будет удалён с этого Mac. Отменить нельзя."
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { History.clear() }
        settingsModel.refresh()
    }

    @objc private func openSettings() {
        settings.save()   // файл со всеми ключами, даже если его ещё не было
        NSWorkspace.shared.open([Paths.settings], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func restartServer() {
        let fresh = DictationSettings.load()
        if fresh != settings { settingsModel.s = fresh }
        server.update(settings: settings)
        serverQueue.async { [server, settings] in
            server.stop()
            Thread.sleep(forTimeInterval: 0.5)
            if settings.memory == "keep" { try? server.ensureRunning() }
        }
    }

    @objc private func openLog() { NSWorkspace.shared.open(Paths.serverLog) }

    @objc private func openInputMonitoring() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openMicrophone() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

extension AppDelegate: NSMenuDelegate {
    /// Разрешения могли выдать, пока программа работала, — пункты собираются заново при каждом открытии.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        fillMenu(menu)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
