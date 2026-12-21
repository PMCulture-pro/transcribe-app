import AppKit
import SwiftUI

/// Состояние плашки диктовки.
final class OverlayModel: ObservableObject {
    enum Phase { case starting, recording, finishing, polishing, error }
    @Published var phase: Phase = .starting
    @Published var text = ""
    @Published var message = ""
    @Published var levels: [CGFloat] = Array(repeating: 0.05, count: 14)
    @Published var hotkeyLabel = ""
    @Published var draftAvailable = true
    @Published var device = ""
    @Published var smart = false        // для этой фразы включена умная обработка
    @Published var note = ""            // строка-пояснение под текстом (например, обработка не удалась)
    var raw = ""                        // исходный текст на время обработки
    var audio = 0.0

    func push(level: Float) {
        levels.removeFirst()
        levels.append(max(0.05, CGFloat(level)))
    }
}

struct OverlayView: View {
    // Без @State: в Command Line Tools нет плагина SwiftUI-макросов, только в Xcode.
    @ObservedObject var model: OverlayModel

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            indicator.frame(width: 64, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.6))
                Text(bodyText)
                    .font(.system(size: 14))
                    .foregroundColor(model.text.isEmpty || model.phase == .error ? .white.opacity(0.75) : .white)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 560, height: 96, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
    }

    private var title: String {
        switch model.phase {
        case .starting: return "Запускаю распознавание…"
        case .recording:
            let mic = model.device.isEmpty ? "" : "🎙 \(model.device) · "
            let sm = model.smart ? "✨ " : ""
            return "\(sm)\(mic)\(model.hotkeyLabel) — готово · Esc — отмена"
        case .finishing: return model.smart ? "Распознаю целиком… затем ✨ обработка" : "Распознаю целиком…"
        case .polishing: return "✨ Привожу текст в порядок… · Esc — вставить как есть"
        case .error: return "Ошибка"
        }
    }

    private var bodyText: String {
        if model.phase == .error { return model.message }
        if !model.note.isEmpty { return model.note }
        if !model.text.isEmpty { return model.text }
        if model.phase == .recording || model.phase == .starting {
            return model.draftAvailable ? "Говорите…" : "Говорите… (у этой модели нет живого черновика)"
        }
        return ""
    }

    @ViewBuilder private var indicator: some View {
        switch model.phase {
        case .recording, .starting:
            HStack(alignment: .center, spacing: 2) {
                TimelineView(.animation) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                        .opacity(0.35 + 0.65 * (0.5 + 0.5 * sin(t * 4.5)))
                }
                .frame(width: 8, height: 8)
                .padding(.trailing, 4)
                ForEach(Array(model.levels.enumerated()), id: \.offset) { _, v in
                    Capsule().fill(Color.green.opacity(0.9))
                        .frame(width: 2.5, height: max(3, 34 * v))
                }
            }
            .animation(.linear(duration: 0.08), value: model.levels)
        case .finishing, .polishing:
            ProgressView().controlSize(.small).colorScheme(.dark)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow).font(.system(size: 22))
        }
    }
}

/// Плавающая панель поверх всех окон: не забирает фокус и не мешает кликам.
final class OverlayPanel {
    let model = OverlayModel()
    private let panel: NSPanel

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 96),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: OverlayView(model: model))
    }

    func show() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.midX - 280, y: vf.maxY - 96 - 10))
        }
        panel.orderFrontRegardless()
    }

    func hide(after delay: TimeInterval = 0) {
        if delay <= 0 { panel.orderOut(nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.panel.orderOut(nil) }
    }

    var visible: Bool { panel.isVisible }
}
