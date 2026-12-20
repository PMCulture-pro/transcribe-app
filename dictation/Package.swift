// swift-tools-version: 6.0
// Программа диктовки Transcribe (FEAT-9): хоткей → запись → живой текст на плашке → вставка под курсор.
// Распознавание — локальный сервер scripts/dictation_server.py (GigaAM) через unix-сокет.
// Сборка и подпись: scripts/build_dictation.sh (без Xcode, Command Line Tools достаточно).
import PackageDescription

let package = Package(
    name: "TranscribeDictation",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "TranscribeDictation",
            path: "Sources/TranscribeDictation"
        ),
    ],
    swiftLanguageModes: [.v5]
)
