import Foundation
import Darwin
import TranscriptCore

struct TranscriptionConfiguration: Sendable {
    let executableURL: URL
    let modelURL: URL
    let language: String
    let useGPU: Bool
}

struct TranscriptionInput: Sendable {
    let source: String
    let audioURL: URL
    let offsetSeconds: Double
}

struct TranscriptionResult: Sendable {
    let text: String
    let segments: [TranscriptSegment]
    let textURL: URL
    let srtURL: URL
    let jsonURL: URL
}

enum TranscriptionServiceError: LocalizedError {
    case alreadyRunning
    case executableMissing(String)
    case modelMissing(String)
    case noAudio
    case invalidAudio(String)
    case invalidLanguage
    case processFailed(Int32, String)
    case resultMissing(String)
    case invalidResult(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "文字起こしはすでに実行中です。"
        case .executableMissing(let path):
            return "whisper-cli を実行できません。初回セットアップを実行するか、設定で実行ファイルを選択してください。\n\(path)"
        case .modelMissing(let path):
            return "Whisper モデルを読み込めません。初回セットアップでダウンロードするか、設定で ggml モデルを選択してください。\n\(path)"
        case .noAudio:
            return "文字起こしできる録音がありません。音声を再生して録音し直してください。"
        case .invalidAudio(let path):
            return "録音ファイルを読み込めないか、音声データが空です。\n\(path)"
        case .invalidLanguage:
            return "認識言語が不正です。日本語は ja、自動判定は auto を指定してください。"
        case .processFailed(let status, let log):
            return "whisper-cli が終了コード \(status) で停止しました。GPU 使用を無効にして再試行するか、モデルと実行ファイルを確認してください。録音は保存されています。\n\(log)"
        case .resultMissing(let path):
            return "whisper-cli の JSON 出力がありません。対応する whisper-cli を設定してください。\n\(path)"
        case .invalidResult(let details):
            return "文字起こし JSON を読み取れませんでした。録音と診断ログは保存されています。\n\(details)"
        }
    }
}

/// Runs an installed local whisper-cli. This service never makes network requests.
/// CLI flags and JSON format are documented at:
/// https://github.com/ggml-org/whisper.cpp/blob/master/examples/cli/README.md
/// https://github.com/ggml-org/whisper.cpp/blob/master/examples/cli/cli.cpp
@MainActor
final class TranscriptionService {
    var onStatus: ((String) -> Void)?
    private var activeProcess: WhisperSubprocess?
    private var isRunning = false
    private var cancellationRequested = false

    func cancel() {
        cancellationRequested = true
        activeProcess?.cancel()
    }

    func transcribe(
        inputs: [TranscriptionInput],
        directory: URL,
        configuration: TranscriptionConfiguration
    ) async throws -> TranscriptionResult {
        guard !isRunning else { throw TranscriptionServiceError.alreadyRunning }
        isRunning = true
        cancellationRequested = false
        defer {
            activeProcess = nil
            isRunning = false
        }

        try checkCancellation()
        guard configuration.executableURL.isFileURL,
              FileManager.default.isExecutableFile(atPath: configuration.executableURL.path) else {
            throw TranscriptionServiceError.executableMissing(configuration.executableURL.path)
        }
        guard isReadableRegularFile(configuration.modelURL, minimumBytes: 4) else {
            throw TranscriptionServiceError.modelMissing(configuration.modelURL.path)
        }
        guard !inputs.isEmpty else { throw TranscriptionServiceError.noAudio }

        let language = configuration.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !language.isEmpty, language.count <= 12,
              language.unicodeScalars.allSatisfy({ (97...122).contains(Int($0.value)) || $0.value == 45 }) else {
            throw TranscriptionServiceError.invalidLanguage
        }

        for input in inputs {
            guard isReadableRegularFile(input.audioURL, minimumBytes: 45) else {
                throw TranscriptionServiceError.invalidAudio(input.audioURL.path)
            }
        }

        // Keep diagnostic JSON/logs in a unique run directory. A failed retry cannot
        // accidentally read a successful previous run's output as its own result.
        let runDirectory = directory.appendingPathComponent("transcription-runs", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        var trackSegments: [[TranscriptSegment]] = []

        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let label = sourceLabel(input.source)
            onStatus?("\(label)を文字起こし中（\(index + 1)/\(inputs.count)）")
            let prefix = runDirectory.appendingPathComponent("track-\(index + 1)")
            let logURL = prefix.appendingPathExtension("log")
            let jsonURL = prefix.appendingPathExtension("json")
            var arguments = [
                "--model", configuration.modelURL.path,
                "--file", input.audioURL.path,
                "--language", language,
                "--output-json", "--output-file", prefix.path,
                "--threads", String(min(8, max(1, ProcessInfo.processInfo.activeProcessorCount - 1)))
            ]
            if !configuration.useGPU { arguments.append("--no-gpu") }

            let runner = WhisperSubprocess()
            activeProcess = runner
            let status = try await runner.run(
                executableURL: configuration.executableURL,
                arguments: arguments,
                workingDirectory: runDirectory,
                logURL: logURL
            )
            activeProcess = nil
            try checkCancellation()

            guard status == 0 else {
                throw TranscriptionServiceError.processFailed(status, readLogTail(logURL))
            }
            guard FileManager.default.fileExists(atPath: jsonURL.path) else {
                throw TranscriptionServiceError.resultMissing(jsonURL.path)
            }
            do {
                // Reading/parsing is moved off the main actor so long transcripts
                // do not freeze the window. No audio is uploaded or deleted.
                let segments = try await Task.detached(priority: .userInitiated) {
                    try WhisperJSONParser.parse(Data(contentsOf: jsonURL), source: input.source,
                                                offsetSeconds: input.offsetSeconds)
                }.value
                trackSegments.append(segments)
            } catch {
                throw TranscriptionServiceError.invalidResult(error.localizedDescription)
            }
        }

        try checkCancellation()
        onStatus?("文字起こし結果を保存中")
        let merged = TranscriptRenderer.merged(trackSegments)
        let text = TranscriptRenderer.plainText(merged)
        let textURL = directory.appendingPathComponent("transcript.txt")
        let srtURL = directory.appendingPathComponent("transcript.srt")
        let jsonURL = directory.appendingPathComponent("transcript.json")

        // Each export is replaced atomically; raw recordings are never modified.
        try Data(text.utf8).write(to: textURL, options: .atomic)
        try Data(TranscriptRenderer.srt(merged).utf8).write(to: srtURL, options: .atomic)
        try TranscriptRenderer.json(merged).write(to: jsonURL, options: .atomic)
        onStatus?(merged.isEmpty ? "認識できた発話はありませんでした" : "文字起こしが完了しました")
        return TranscriptionResult(text: text, segments: merged, textURL: textURL, srtURL: srtURL, jsonURL: jsonURL)
    }

    private func checkCancellation() throws {
        if cancellationRequested || Task.isCancelled { throw CancellationError() }
    }

    private func isReadableRegularFile(_ url: URL, minimumBytes: Int) -> Bool {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) >= minimumBytes
    }

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "system": return "システム音声"
        case "microphone": return "マイク"
        default: return String(source.prefix(100))
        }
    }

    private func readLogTail(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "診断ログを開けませんでした。" }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            try handle.seek(toOffset: length > 4_096 ? length - 4_096 : 0)
            let bytes = try handle.read(upToCount: 4_096) ?? Data()
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "診断ログを読み取れませんでした。"
        }
    }
}

/// A one-shot subprocess with serialized startup, cancellation and completion.
/// Logging directly to a file removes pipe-buffer deadlocks and avoids unbounded
/// in-memory output. No shell participates in argument interpretation.
private final class WhisperSubprocess: @unchecked Sendable {
    private let lock = NSLock()
    private let launchQueue = DispatchQueue(label: "LocalScribe.whisper.launch", qos: .userInitiated)
    private var process: Process?
    private var continuation: CheckedContinuation<Int32, Error>?
    private var logHandle: FileHandle?
    private var cancelled = false
    private var started = false
    private var finished = false

    func run(executableURL: URL, arguments: [String], workingDirectory: URL, logURL: URL) async throws -> Int32 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                launchQueue.async { [self] in
                    start(executableURL: executableURL, arguments: arguments,
                          workingDirectory: workingDirectory, logURL: logURL,
                          continuation: continuation)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func start(
        executableURL: URL,
        arguments: [String],
        workingDirectory: URL,
        logURL: URL,
        continuation: CheckedContinuation<Int32, Error>
    ) {
        lock.lock()
        self.continuation = continuation
        if cancelled {
            lock.unlock()
            complete(.failure(CancellationError()))
            return
        }

        do {
            guard FileManager.default.createFile(atPath: logURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let log = try FileHandle(forWritingTo: logURL)
            let child = Process()
            child.executableURL = executableURL
            child.arguments = arguments
            child.currentDirectoryURL = workingDirectory
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = log
            child.standardError = log
            child.terminationHandler = { [weak self] exited in
                self?.complete(.success(exited.terminationStatus))
            }
            process = child
            logHandle = log
            // Keep this short critical section through launch. cancel() cannot
            // miss the interval between publishing the Process and its PID.
            try child.run()
            started = true
            lock.unlock()
        } catch {
            lock.unlock()
            complete(.failure(error))
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let child = process
        let shouldTerminate = started && !finished && child?.isRunning == true
        if shouldTerminate, let child {
            _ = Darwin.kill(child.processIdentifier, SIGTERM)
        }
        lock.unlock()

        if shouldTerminate, let child {
            // whisper may be inside a long GPU operation. Bound cancellation
            // latency while only targeting the same still-active child process.
            launchQueue.asyncAfter(deadline: .now() + 2) { [weak self, weak child] in
                guard let self, let child else { return }
                self.lock.lock()
                if !self.finished, self.process === child, child.isRunning {
                    _ = Darwin.kill(child.processIdentifier, SIGKILL)
                }
                self.lock.unlock()
            }
        }
    }

    private func complete(_ result: Result<Int32, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let process = self.process
        self.process = nil
        let handle = logHandle
        logHandle = nil
        let wasCancelled = cancelled
        lock.unlock()

        process?.terminationHandler = nil
        try? handle?.close()
        if wasCancelled {
            continuation?.resume(throwing: CancellationError())
        } else {
            continuation?.resume(with: result)
        }
    }
}
