import Combine
import Foundation

enum SessionStatus: String, Codable {
    case recording, recorded, transcribing, completed, interrupted, failed

    var label: String {
        switch self {
        case .recording: return "録音中"
        case .recorded: return "録音済み"
        case .transcribing: return "文字起こし中"
        case .completed: return "完了"
        case .interrupted: return "中断"
        case .failed: return "要確認"
        }
    }
}

struct SessionTrack: Codable, Equatable {
    var source: String
    var filename: String
    var offsetSeconds: Double
    var durationSeconds: Double
}

struct RecordingSession: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var createdAt: Date
    var durationSeconds: Double
    var captureTarget: String
    var includesMicrophone: Bool
    var status: SessionStatus
    var tracks: [SessionTrack]
    var warnings: [String]
    var lastError: String?
    // Optional so libraries from 0.1/0.2 can still be opened without migration.
    var savedMP3Path: String?
    var backupPath: String?

    var exportTitle: String {
        title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}

enum AppPaths {
    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalScribe", isDirectory: true)
    }
    static var recordings: URL { support.appendingPathComponent("Recordings", isDirectory: true) }
    static var defaultExecutable: URL {
        support.appendingPathComponent("runtime/whisper.cpp/build/bin/whisper-cli")
    }
    static var defaultModel: URL { support.appendingPathComponent("models/ggml-small.bin") }
    static var ffmpeg: URL? {
        // Finder launches do not inherit the user's shell PATH.
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    static func expandedURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath)
    }
}

@MainActor
final class AppPreferences: ObservableObject {
    @Published var automaticMP3: Bool {
        didSet { UserDefaults.standard.set(automaticMP3, forKey: "automaticMP3") }
    }
    @Published var mp3Folder: String {
        didSet { UserDefaults.standard.set(mp3Folder, forKey: "mp3Folder") }
    }
    @Published var backupEnabled: Bool {
        didSet { UserDefaults.standard.set(backupEnabled, forKey: "backupEnabled") }
    }
    @Published var backupFolder: String {
        didSet { UserDefaults.standard.set(backupFolder, forKey: "backupFolder") }
    }
    @Published var executablePath: String {
        didSet { UserDefaults.standard.set(executablePath, forKey: "executablePath") }
    }
    @Published var modelPath: String {
        didSet { UserDefaults.standard.set(modelPath, forKey: "modelPath") }
    }
    @Published var language: String {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    @Published var useGPU: Bool {
        didSet { UserDefaults.standard.set(useGPU, forKey: "useGPU") }
    }
    @Published var transcribeAfterRecording: Bool {
        didSet { UserDefaults.standard.set(transcribeAfterRecording, forKey: "transcribeAfterRecording") }
    }

    init() {
        let defaults = UserDefaults.standard
        automaticMP3 = defaults.object(forKey: "automaticMP3") as? Bool ?? true
        mp3Folder = defaults.string(forKey: "mp3Folder") ?? ""
        backupEnabled = defaults.object(forKey: "backupEnabled") as? Bool ?? true
        backupFolder = defaults.string(forKey: "backupFolder") ?? ""
        executablePath = defaults.string(forKey: "executablePath") ?? AppPaths.defaultExecutable.path
        modelPath = defaults.string(forKey: "modelPath") ?? AppPaths.defaultModel.path
        language = defaults.string(forKey: "language") ?? "ja"
        useGPU = defaults.object(forKey: "useGPU") as? Bool ?? true
        transcribeAfterRecording = defaults.object(forKey: "transcribeAfterRecording") as? Bool
            ?? FileManager.default.isExecutableFile(atPath: AppPaths.defaultExecutable.path)
    }

    var executableURL: URL { AppPaths.expandedURL(executablePath) }
    var modelURL: URL { AppPaths.expandedURL(modelPath) }
    var executableExists: Bool {
        FileManager.default.isExecutableFile(atPath: executableURL.path)
    }
    var modelExists: Bool {
        let values = try? modelURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && (values?.fileSize ?? 0) > 1_000_000
    }
    var isReady: Bool { executableExists && modelExists }

    func restoreDefaults() {
        automaticMP3 = true
        mp3Folder = ""
        backupEnabled = true
        backupFolder = ""
        executablePath = AppPaths.defaultExecutable.path
        modelPath = AppPaths.defaultModel.path
        language = "ja"
        useGPU = true
        transcribeAfterRecording = true
    }
}

func sourceLabel(_ source: String) -> String {
    switch source {
    case "system": return "システム音声"
    case "microphone": return "マイク"
    default: return source
    }
}

func durationLabel(_ seconds: Double) -> String {
    let whole = Int(max(0, seconds.isFinite ? seconds : 0).rounded(.down))
    if whole >= 3_600 {
        return String(format: "%d:%02d:%02d", whole / 3_600, (whole / 60) % 60, whole % 60)
    }
    return String(format: "%02d:%02d", whole / 60, whole % 60)
}
