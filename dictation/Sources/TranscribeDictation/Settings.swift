import Foundation

/// Пути приложения Transcribe (те же, что у transcribe.sh и установщика).
enum Paths {
    static let installDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Transcribe", isDirectory: true)
    static let python = installDir.appendingPathComponent("gigaam/venv/bin/python")
    static let server = installDir.appendingPathComponent("bin/dictation_server.py")
    static let socket = installDir.appendingPathComponent("run/dictation.sock")
    static let settings = installDir.appendingPathComponent("dictation.json")
    static let historyDir = installDir.appendingPathComponent("dictation", isDirectory: true)
    static let history = historyDir.appendingPathComponent("history.jsonl")
    static let logs = installDir.appendingPathComponent("logs", isDirectory: true)
    static let serverLog = logs.appendingPathComponent("dictation_server.log")
}

/// Горячая клавиша: двойное нажатие модификатора или обычное сочетание.
struct Hotkey: Codable, Equatable {
    /// "double_tap" — дважды нажать модификатор `keyCode`; "combo" — сочетание `modifiers` + `keyCode`.
    var kind: String = "double_tap"
    /// Для double_tap: 58 — левый ⌥, 61 — правый ⌥, 55/54 — левый/правый ⌘, 59/62 — левый/правый ⌃.
    /// Для combo: код обычной клавиши, например 49 — пробел.
    var keyCode: Int = 58
    /// Для combo: "command", "option", "control", "shift".
    var modifiers: [String] = []
    /// Для combo: подпись клавиши, как её показала раскладка при записи сочетания («Space», «D»).
    var keyName: String? = nil

    static let doubleTapKeys: [(code: Int, name: String)] = [
        (58, "левый ⌥"), (61, "правый ⌥"), (55, "левый ⌘"), (54, "правый ⌘"), (59, "левый ⌃"), (62, "правый ⌃"),
    ]

    /// Подсказка, как остановить запись (на плашке).
    func stopLabel(singleTap: Bool) -> String {
        guard kind == "double_tap", singleTap else { return label }
        return Self.doubleTapKeys.first { $0.code == keyCode }?.name ?? "клавиша \(keyCode)"
    }

    var label: String {
        if kind == "combo" {
            let sym = ["control": "⌃", "option": "⌥", "shift": "⇧", "command": "⌘"]
            let mods = ["control", "option", "shift", "command"].filter { modifiers.contains($0) }.compactMap { sym[$0] }.joined()
            let key = keyName ?? (keyCode == 49 ? "Space" : "клавиша \(keyCode)")
            return mods + key
        }
        let name = Self.doubleTapKeys.first { $0.code == keyCode }?.name ?? "клавиша \(keyCode)"
        return "дважды \(name)"
    }
}

/// Настройки диктовки. Файл ~/Library/Application Support/Transcribe/dictation.json; пока нет окна
/// настроек (вариант B) — правятся в нём. Отсутствующие ключи берут значения по умолчанию.
struct DictationSettings: Codable {
    var hotkey = Hotkey()
    /// v4_rnnt (по умолчанию, с живым черновиком) или v3_e2e_rnnt (только чистовик).
    var model = "v4_rnnt"
    /// Задержка черновика: 160 | 320 | 640 мс — меньше задержка, больше ошибок в черновике.
    var contextMs = 320
    /// Модель в памяти: "keep" — держать всегда; "idle" — выгружать после idleMinutes простоя;
    /// "unload" — выгружать сразу после каждой диктовки.
    var memory = "keep"
    var idleMinutes = 30
    /// Вставлять под курсор (true) или только класть в буфер обмена (false).
    var autoPaste = true
    /// Сохранять историю диктовок локально (history.jsonl в папке приложения).
    var history = true
    /// auto | mps | cpu
    var device = "auto"
    /// UID микрофона (CoreAudio); пусто — микрофон по умолчанию в системе.
    var microphone = ""
    /// Короткие сигналы при старте и остановке записи.
    var sounds = true
    /// Для двойного нажатия: останавливать запись одиночным нажатием той же клавиши.
    var stopSingleTap = true
    /// «Умная» обработка: локальная модель убирает повторы и оговорки перед вставкой.
    /// ⇧ при остановке записи переключает её для одной фразы.
    var smartText = false
    /// Модель обработки: "t-lite-2.1" | "qwen3-4b" (см. SmartModels).
    var smartModel = "t-lite-2.1"

    enum CodingKeys: String, CodingKey {
        case hotkey, model, contextMs = "context_ms", memory, idleMinutes = "idle_minutes"
        case autoPaste = "auto_paste", history, device, microphone, sounds, stopSingleTap = "stop_single_tap"
        case smartText = "smart_text", smartModel = "smart_model"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DictationSettings()
        hotkey = (try? c.decodeIfPresent(Hotkey.self, forKey: .hotkey)) ?? d.hotkey
        model = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? d.model
        contextMs = (try? c.decodeIfPresent(Int.self, forKey: .contextMs)) ?? d.contextMs
        memory = (try? c.decodeIfPresent(String.self, forKey: .memory)) ?? d.memory
        idleMinutes = (try? c.decodeIfPresent(Int.self, forKey: .idleMinutes)) ?? d.idleMinutes
        autoPaste = (try? c.decodeIfPresent(Bool.self, forKey: .autoPaste)) ?? d.autoPaste
        history = (try? c.decodeIfPresent(Bool.self, forKey: .history)) ?? d.history
        device = (try? c.decodeIfPresent(String.self, forKey: .device)) ?? d.device
        microphone = (try? c.decodeIfPresent(String.self, forKey: .microphone)) ?? d.microphone
        sounds = (try? c.decodeIfPresent(Bool.self, forKey: .sounds)) ?? d.sounds
        stopSingleTap = (try? c.decodeIfPresent(Bool.self, forKey: .stopSingleTap)) ?? d.stopSingleTap
        smartText = (try? c.decodeIfPresent(Bool.self, forKey: .smartText)) ?? d.smartText
        smartModel = (try? c.decodeIfPresent(String.self, forKey: .smartModel)) ?? d.smartModel
        if SmartModels.model(smartModel) == nil { smartModel = d.smartModel }
        if ![160, 320, 640].contains(contextMs) { contextMs = d.contextMs }
        if !["keep", "idle", "unload"].contains(memory) { memory = d.memory }
        idleMinutes = max(1, idleMinutes)
    }

    /// Изменились параметры, с которыми запущен сервер (нужен перезапуск)?
    func serverDiffers(from o: DictationSettings) -> Bool {
        model != o.model || contextMs != o.contextMs || device != o.device || memory != o.memory
            || idleMinutes != o.idleMinutes
    }

    /// Аргументы сервера, соответствующие настройке памяти.
    var serverMemoryArgs: [String] {
        switch memory {
        case "idle": return ["--unload-after", String(idleMinutes * 60), "--exit-idle"]
        case "unload": return ["--unload-after", "0", "--exit-idle"]
        default: return ["--unload-after", "-1"]
        }
    }

    static func load() -> DictationSettings {
        let url = Paths.settings
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(DictationSettings.self, from: data) {
            return s
        }
        let s = DictationSettings()
        if !FileManager.default.fileExists(atPath: url.path) { s.save() }
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? FileManager.default.createDirectory(at: Paths.installDir, withIntermediateDirectories: true)
        try? data.write(to: Paths.settings, options: .atomic)
    }
}

/// История диктовок: JSON Lines, только локально, файл доступен лишь пользователю (0600).
enum History {
    /// `raw` — исходный текст, если вставлен обработанный моделью (`smartModel`).
    static func append(text: String, audio: Double, model: String, raw: String? = nil, smartModel: String? = nil) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Paths.historyDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        var row: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "text": text, "audio": (audio * 100).rounded() / 100, "model": model,
        ]
        if let raw, raw != text { row["raw"] = raw; row["smart_model"] = smartModel ?? "" }
        guard var line = try? JSONSerialization.data(withJSONObject: row, options: []) else { return }
        line.append(0x0A)
        let path = Paths.history.path
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
    }

    struct Entry { let date: Date?; let text: String; let raw: String? }

    /// Последние `limit` записей, новые первыми.
    static func recent(_ limit: Int) -> [Entry] {
        guard let data = try? String(contentsOf: Paths.history, encoding: .utf8) else { return [] }
        let iso = ISO8601DateFormatter()
        var out: [Entry] = []
        for line in data.split(separator: "\n").reversed() {
            guard out.count < limit else { break }
            if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               let text = obj["text"] as? String, !text.isEmpty {
                out.append(Entry(date: (obj["ts"] as? String).flatMap { iso.date(from: $0) }, text: text,
                                 raw: obj["raw"] as? String))
            }
        }
        return out
    }

    static func last() -> String? { recent(1).first?.text }

    static var count: Int {
        guard let data = try? String(contentsOf: Paths.history, encoding: .utf8) else { return 0 }
        return data.split(separator: "\n").count
    }

    static func clear() {
        try? FileManager.default.removeItem(at: Paths.history)
    }
}
