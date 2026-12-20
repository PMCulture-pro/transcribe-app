import AppKit
import SwiftUI
import UniformTypeIdentifiers

// FEAT-8: окно расшифровки файлов — та же работа, что пункт «Транскрибировать» в Finder
// (transcribe.sh с настройками из settings.txt), но перетаскиванием и с видимой очередью.

final class FileJob: ObservableObject, Identifiable {
    enum Status { case queued, running, done, failed }
    let id = UUID()
    let url: URL
    @Published var status: Status = .queued
    @Published var started: Date?
    @Published var finished: Date?
    @Published var results: [URL] = []
    @Published var note = ""

    init(url: URL) { self.url = url }

    var elapsed: String {
        guard let s = started else { return "" }
        let secs = Int((finished ?? Date()).timeIntervalSince(s))
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

final class FilesModel: ObservableObject {
    @Published var jobs: [FileJob] = []
    @Published var tick = 0                    // перерисовка таймера
    private var timer: Timer?
    private var current: Process?

    static let script = Paths.installDir.appendingPathComponent("bin/transcribe.sh")
    static let suffixes = [".whisper.txt", ".gigaam.txt", ".gigaam-v4.txt"]

    func add(_ urls: [URL]) {
        for u in urls where !jobs.contains(where: { $0.url == u && $0.status != .done && $0.status != .failed }) {
            jobs.append(FileJob(url: u))
        }
        runNext()
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func clearFinished() {
        jobs.removeAll { $0.status == .done || $0.status == .failed }
    }

    /// Файлы по одному: transcribe.sh сам грузит GPU, параллельно — только медленнее.
    private func runNext() {
        guard current == nil, let job = jobs.first(where: { $0.status == .queued }) else { return }
        guard FileManager.default.isExecutableFile(atPath: Self.script.path)
                || FileManager.default.fileExists(atPath: Self.script.path) else {
            job.status = .failed
            job.note = "Не найден transcribe.sh — установите Transcribe (install.sh)"
            runNext()
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [Self.script.path, job.url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        job.status = .running
        job.started = Date()
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.finished(job, code: proc.terminationStatus) }
        }
        do {
            try p.run()
            current = p
            startTimer()
        } catch {
            job.status = .failed
            job.note = error.localizedDescription
            runNext()
        }
    }

    private func finished(_ job: FileJob, code: Int32) {
        current = nil
        job.finished = Date()
        let base = job.url.path
        let since = (job.started ?? Date()).addingTimeInterval(-2)
        job.results = Self.suffixes.compactMap { suffix in
            let path = base + suffix
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mod = attrs[.modificationDate] as? Date, mod >= since else { return nil }
            return URL(fileURLWithPath: path)
        }
        if code == 0 {
            job.status = .done
        } else {
            job.status = .failed
            job.note = job.results.isEmpty
                ? "Не удалось — подробности в ~/Library/Application Support/Transcribe/logs/"
                : "Часть движков не справилась — подробности в logs/"
        }
        if jobs.allSatisfy({ $0.status != .running && $0.status != .queued }) { stopTimer() }
        runNext()
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick += 1 }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

struct FilesView: View {
    @ObservedObject var model: FilesModel

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                    .foregroundColor(.secondary.opacity(0.5))
                VStack(spacing: 6) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 30)).foregroundColor(.secondary)
                    Text("Перетащите аудио или видео сюда").font(.headline)
                    Text("Результат — рядом с файлом, как из меню Finder. Настройки — settings.txt.")
                        .font(.caption).foregroundColor(.secondary)
                    Button("Выбрать файлы…") { model.choose() }.padding(.top, 4)
                }
            }
            .frame(height: 150)
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { DispatchQueue.main.async { model.add([url]) } }
                    }
                }
                return true
            }

            if model.jobs.isEmpty {
                Text("Очередь пуста").foregroundColor(.secondary).frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.jobs) { job in JobRow(job: job, tick: model.tick) }
                    }
                }
                HStack {
                    Spacer()
                    Button("Убрать завершённые") { model.clearFinished() }
                }
            }
        }
        .padding(16)
        .frame(width: 560, height: 460)
    }
}

struct JobRow: View {
    @ObservedObject var job: FileJob
    let tick: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                icon
                Text(job.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(statusText).font(.caption).foregroundColor(.secondary)
            }
            if !job.results.isEmpty {
                HStack(spacing: 8) {
                    ForEach(job.results, id: \.self) { r in
                        Button(label(for: r)) { NSWorkspace.shared.open(r) }.controlSize(.small)
                    }
                    Spacer()
                    Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting(job.results) }
                        .controlSize(.small)
                }
            }
            if !job.note.isEmpty { Text(job.note).font(.caption).foregroundColor(.orange) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder private var icon: some View {
        switch job.status {
        case .queued: Image(systemName: "clock").foregroundColor(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
        }
    }

    private var statusText: String {
        _ = tick
        switch job.status {
        case .queued: return "в очереди"
        case .running: return "идёт · \(job.elapsed)"
        case .done: return "готово · \(job.elapsed)"
        case .failed: return "ошибка · \(job.elapsed)"
        }
    }

    private func label(for url: URL) -> String {
        let n = url.lastPathComponent
        if n.hasSuffix(".gigaam-v4.txt") { return "GigaAM v4" }
        if n.hasSuffix(".gigaam.txt") { return "GigaAM v3" }
        if n.hasSuffix(".whisper.txt") { return "Whisper" }
        return n
    }
}
