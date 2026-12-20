import AVFoundation
import AudioToolbox

/// Запись с микрофона: 16 кГц, моно, int16 — формат, который ждёт сервер.
/// Звук никуда, кроме локального сервера, не уходит и на диск не пишется.
/// Микрофон — выбранный в настройках (по UID) или системный по умолчанию. Если устройство меняется
/// посреди диктовки (подключили или сняли AirPods), запись перезапускается на новом и продолжается.
final class AudioRecorder {
    /// Кусок звука (int16 LE, 16 кГц, моно) — вызывается на аудиопотоке.
    var onChunk: ((Data) -> Void)?
    /// Уровень громкости 0…1 — вызывается на аудиопотоке (~10–20 раз в секунду).
    var onLevel: ((Float) -> Void)?
    /// Имя микрофона, с которого идёт запись (после старта и после переключения) — на главном потоке.
    var onDevice: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var observer: NSObjectProtocol?
    private var microphoneUID = ""
    /// Сколько сэмплов (16 кГц) в начале записи заменить тишиной — там звучит сигнал старта.
    private var muteLeft = 0
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private(set) var running = false

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    /// `microphoneUID` пустой — микрофон по умолчанию. `muteFirst` — секунды тишины в начале
    /// (сигнал старта не должен попасть в распознавание).
    func start(microphoneUID: String, muteFirst: TimeInterval = 0) throws {
        guard !running else { return }
        self.microphoneUID = microphoneUID
        muteLeft = Int(muteFirst * 16_000)
        try startEngine()
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        teardown()
    }

    // MARK: -

    private func startEngine() throws {
        // Новый движок на каждую запись: подхватывает текущий микрофон и его формат.
        let engine = AVAudioEngine()
        let input = engine.inputNode
        var deviceName = AudioDevices.defaultInputName ?? "микрофон по умолчанию"
        if let dev = AudioDevices.device(uid: microphoneUID), let unit = input.audioUnit {
            var id = dev.id
            let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if st == noErr { deviceName = dev.name }
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw DictationError.message("Микрофон недоступен")
        }
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw DictationError.message("Не удалось настроить преобразование звука")
        }
        conv.downmix = true
        converter = conv
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            guard let self, let conv = self.converter else { return }
            self.reportLevel(buffer)
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: self.outFormat, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            conv.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
            let frames = Int(out.frameLength)
            if self.muteLeft > 0 {
                let m = min(self.muteLeft, frames)
                for i in 0..<m { ch[0][i] = 0 }
                self.muteLeft -= m
            }
            self.onChunk?(Data(bytes: ch[0], count: frames * 2))
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw DictationError.message("Микрофон не запустился: \(error.localizedDescription)")
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: .main) { [weak self] _ in
            self?.restartAfterDeviceChange()
        }
        let name = deviceName
        DispatchQueue.main.async { [weak self] in self?.onDevice?(name) }
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
    }

    private func restartAfterDeviceChange() {
        guard running else { return }
        teardown()
        // Устройство могло ещё не «встать» — пара попыток с паузой.
        for attempt in 0..<3 {
            do {
                try startEngine()
                return
            } catch {
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.3) }
            }
        }
    }

    private func reportLevel(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        let ch = data[0]
        for i in 0..<n { sum += ch[i] * ch[i] }
        let rms = (sum / Float(n)).squareRoot()
        // Шкала в децибелах: −50 дБ → 0, −10 дБ → 1.
        let db = 20 * log10(max(rms, 1e-6))
        onLevel?(min(1, max(0, (db + 50) / 40)))
    }
}
