import AppKit

/// Сигналы старта и остановки записи — как у системной диктовки по смыслу, но свои:
/// синтезируются в коде (две короткие ноты с мягким затуханием), файлов звуков в проекте нет.
/// Старт — вверх (ля → ми), остановка — вниз (ми → ля).
enum Sounds {
    /// Сколько звучит сигнал старта: столько в начале записи заглушается, чтобы он не попал в текст.
    static let startDuration: TimeInterval = 0.2

    static let start = make(notes: [880.0, 1318.5])
    static let stop = make(notes: [1318.5, 880.0])

    static func playStart() { play(start) }
    static func playStop() { play(stop) }

    private static func play(_ sound: NSSound?) {
        guard let sound else { return }
        sound.stop()
        sound.play()
    }

    /// WAV 44.1 кГц, моно, 16 бит в памяти → NSSound.
    private static func make(notes: [Double]) -> NSSound? {
        let rate = 44_100.0
        let noteLen = 0.085, gap = 0.015, volume = 0.32
        var samples: [Int16] = []
        for (i, freq) in notes.enumerated() {
            let n = Int(noteLen * rate)
            for k in 0..<n {
                let t = Double(k) / rate
                // Быстрая атака 4 мс и экспоненциальное затухание — «колокольчик», без щелчков.
                let attack = min(1, t / 0.004)
                let decay = exp(-t * 28)
                // Основной тон + немного второй гармоники — мягче чистого синуса.
                let v = (sin(2 * .pi * freq * t) + 0.25 * sin(4 * .pi * freq * t)) / 1.25
                samples.append(Int16(max(-1, min(1, v * attack * decay * volume)) * 32767))
            }
            if i < notes.count - 1 { samples += Array(repeating: 0, count: Int(gap * rate)) }
        }
        samples += Array(repeating: 0, count: Int(0.01 * rate))
        return NSSound(data: wav(samples, rate: Int(rate)))
    }

    private static func wav(_ samples: [Int16], rate: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(samples.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        samples.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}
