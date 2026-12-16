import AppKit
import AVFoundation
import Combine
import Foundation
import TranscriptCore
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    enum Activity { case idle, starting, recording, stopping, transcribing, exportingMP3 }

    @Published private(set) var activity: Activity = .idle
    @Published private(set) var operationPending = false
    @Published private(set) var sessions: [RecordingSession] = []
    @Published var selectedSessionID: UUID? {
        didSet {
            stopPlayback()
            transcript = selectedSessionID.map { store.transcriptText(for: $0) } ?? ""
        }
    }
    @Published var recordingTitle = ""
    @Published var applicationID: Int32? = nil
    @Published var includeMicrophone = true
    @Published private(set) var applications: [CaptureApplication] = []
    @Published private(set) var refreshingApplications = false
    @Published private(set) var transcript = ""
    @Published private(set) var systemLevel: Float = 0
    @Published private(set) var microphoneLevel: Float = 0
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var statusMessage = "録音できます"
    @Published var errorMessage: String?
    @Published private(set) var playingSource: String?
    @Published var showingSettings = false
    @Published private(set) var backupCounts: [String: Int] = [:]
    @Published private(set) var backupErrors: [String: String] = [:]
    private var recordingAssertion: NSObjectProtocol?

    let preferences = AppPreferences()
    let store: SessionStore
    private let capture = AudioCaptureService()
    private let transcriber = TranscriptionService()
    private var activeSessionID: UUID?
    private var operation: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var startupFailure: String?
    private var isTerminating = false

    var isBusy: Bool { activity != .idle || operationPending }
    var selectedSession: RecordingSession? { sessions.first { $0.id == selectedSessionID } }
    var canTranscribe: Bool {
        !isBusy && preferences.isReady && !(selectedSession?.tracks.isEmpty ?? true)
    }
    var selectedTargetName: String {
        guard let applicationID else { return "Mac全体" }
        return applications.first { $0.id == applicationID }?.name ?? "選択したアプリ"
    }

    init(store: SessionStore = SessionStore()) {
        self.store = store
        capture.onBackup = { [weak self] source, count, message in
            guard let self, self.activeSessionID != nil else { return }
            self.backupCounts[source] = count
            if let message { self.backupErrors[source] = message }
        }
        capture.onLevel = { [weak self] source, level in
            if source == "system" { self?.systemLevel = level }
            if source == "microphone" { self?.microphoneLevel = level }
        }
        capture.onFailure = { [weak self] message in
            guard let self else { return }
            if self.activity == .starting || (self.activity == .recording && self.operationPending) {
                self.startupFailure = message
            } else if self.activity == .recording && !self.isTerminating {
                self.scheduleOperation { await self.finishRecording(autoTranscribe: false, failure: message) }
            }
        }
        transcriber.onStatus = { [weak self] message in self?.statusMessage = message }
        do {
            let loaded = try store.load()
            sessions = loaded.sessions
            selectedSessionID = sessions.first?.id
            transcript = selectedSessionID.map { store.transcriptText(for: $0) } ?? ""
            if !loaded.warnings.isEmpty { errorMessage = loaded.warnings.joined(separator: "\n") }
        } catch {
            errorMessage = "保存フォルダを開けません: \(error.localizedDescription)"
        }
    }

    func refreshApplications() {
        guard !refreshingApplications, !isBusy else { return }
        refreshingApplications = true
        Task {
            defer { refreshingApplications = false }
            do {
                applications = try await capture.applications()
                if let current = applicationID, !applications.contains(where: { $0.id == current }) {
                    // Never silently fall back to recording all applications.
                    errorMessage = "選択したアプリが終了しました。録音対象を選び直してください。"
                }
            } catch {
                errorMessage = "アプリ一覧を取得できません。macOSの画面収録権限を確認してください。\n\(error.localizedDescription)"
            }
        }
    }

    func startRecording() {
        guard !isBusy, !refreshingApplications, !isTerminating else { return }
        scheduleOperation { await self.beginRecording() }
    }

    func stopRecording() {
        guard activity == .recording, !operationPending, !isTerminating else { return }
        scheduleOperation { await self.finishRecording(autoTranscribe: self.preferences.transcribeAfterRecording) }
    }

    func transcribeSelected() {
        guard !isBusy, !isTerminating, let id = selectedSessionID else { return }
        scheduleOperation { await self.runTranscription(id: id) }
    }

    // Reserve synchronously: rapid clicks must not replace a still-running task's handle.
    private func scheduleOperation(_ action: @escaping @MainActor () async -> Void) {
        guard !operationPending else { return }
        operationPending = true
        operation = Task {
            await action()
            operationPending = false
            operation = nil
            if activity == .recording, let failure = startupFailure, !isTerminating {
                startupFailure = nil
                scheduleOperation { await self.finishRecording(autoTranscribe: false, failure: failure) }
            }
        }
    }

    func cancelTranscription() {
        guard activity == .transcribing else { return }
        statusMessage = "文字起こしを中止しています…"
        transcriber.cancel()
        operation?.cancel()
    }

    private func beginRecording() async {
        guard activity == .idle, !isTerminating else { return }
        if let applicationID, !applications.contains(where: { $0.id == applicationID }) {
            errorMessage = "録音対象のアプリが見つかりません。一覧を更新して選び直してください。"
            return
        }
        stopPlayback()
        activity = .starting
        statusMessage = "録音の準備中…"
        errorMessage = nil
        startupFailure = nil
        backupCounts = [:]
        backupErrors = [:]
        let title = recordingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日 HH:mm の録音"
        var session = RecordingSession(
            id: UUID(), title: title.isEmpty ? formatter.string(from: Date()) : title,
            createdAt: Date(), durationSeconds: 0, captureTarget: selectedTargetName,
            includesMicrophone: includeMicrophone, status: .recording,
            tracks: [], warnings: [], lastError: nil
        )
        let folder = store.directory(for: session.id)
        let backup = preferences.backupEnabled
            ? (preferences.backupFolder.isEmpty
                ? folder.appendingPathComponent("Backup", isDirectory: true)
                : URL(fileURLWithPath: preferences.backupFolder, isDirectory: true)
                    .appendingPathComponent(session.id.uuidString, isDirectory: true))
            : nil
        session.backupPath = backup?.path
        do {
            try store.save(session)
            replaceInMemory(session)
            activeSessionID = session.id
            selectedSessionID = session.id
            try await capture.start(directory: folder, applicationID: applicationID,
                                    includeMicrophone: includeMicrophone, backupDirectory: backup)
            recordingAssertion = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled], reason: "LocalScribe 録音中")
            recordingStartedAt = Date()
            activity = .recording
            statusMessage = "録音中 · 停止すると音声を保存します"
            if let failure = startupFailure {
                await finishRecording(autoTranscribe: false, failure: failure)
            }
        } catch {
            // start() tears down partially initialized inputs. Keep the session and any files.
            session.status = .failed
            session.lastError = error.localizedDescription
            session.tracks = store.recoverTracks(for: session.id)
            session.durationSeconds = session.tracks.map(\.durationSeconds).max() ?? 0
            persist(session)
            activity = .idle
            activeSessionID = nil
            recordingStartedAt = nil
            errorMessage = "録音を開始できません: \(error.localizedDescription)"
            statusMessage = "録音を開始できませんでした"
        }
    }

    private func finishRecording(autoTranscribe: Bool, failure: String? = nil) async {
        guard activity == .recording, let id = activeSessionID,
              var session = sessions.first(where: { $0.id == id }) else { return }
        activity = .stopping
        statusMessage = "音声ファイルを保存しています…"
        do {
            let result = try await capture.stop()
            session.durationSeconds = result.durationSeconds
            session.tracks = result.tracks.map {
                SessionTrack(source: $0.source, filename: $0.url.lastPathComponent,
                             offsetSeconds: $0.offsetSeconds, durationSeconds: $0.durationSeconds)
            }
            session.warnings = result.warnings
            session.status = failure == nil ? .recorded : .interrupted
            session.lastError = failure
            persist(session)
            resetCaptureState()
            statusMessage = "録音を保存しました"
            if preferences.automaticMP3 && !session.tracks.isEmpty {
                let destination = preferences.mp3Folder.isEmpty
                    ? store.directory(for: id) : URL(fileURLWithPath: preferences.mp3Folder, isDirectory: true)
                session = await saveAutomaticMP3(session, directory: destination, executable: AppPaths.ffmpeg)
                persist(session)
            }
            if let failure {
                errorMessage = "録音が中断されました。保存できた音声は残しています。\n\(failure)"
            } else if session.tracks.isEmpty {
                errorMessage = "音声を取得できませんでした。録音権限と、対象アプリから音が出ているかを確認してください。"
            } else if autoTranscribe && !isTerminating {
                if preferences.isReady {
                    await runTranscription(id: id)
                } else {
                    statusMessage = "録音済み · 文字起こし環境は未設定です"
                }
            }
        } catch {
            session.status = .failed
            session.lastError = error.localizedDescription
            session.tracks = store.recoverTracks(for: session.id)
            session.durationSeconds = max(session.durationSeconds, session.tracks.map(\.durationSeconds).max() ?? 0)
            persist(session)
            resetCaptureState()
            errorMessage = "録音の終了処理に失敗しました。保存フォルダ内の音声は削除していません。\n\(error.localizedDescription)"
            statusMessage = "保存フォルダを確認してください"
        }
    }

    private func resetCaptureState() {
        if let recordingAssertion {
            ProcessInfo.processInfo.endActivity(recordingAssertion)
            self.recordingAssertion = nil
        }
        activity = .idle
        activeSessionID = nil
        recordingStartedAt = nil
        systemLevel = 0
        microphoneLevel = 0
    }

    // Save the MP3 before optional transcription. Failure never changes the recording's status.
    func saveAutomaticMP3(_ recording: RecordingSession, directory: URL, executable: URL?) async -> RecordingSession {
        var session = recording
        activity = .exportingMP3
        statusMessage = "MP3に変換しています…"
        defer { activity = .idle }
        do {
            guard let executable else { throw ExportError.missingFFmpeg }
            let inputs = try store.mp3Inputs(for: session)
            let output = try await Task.detached(priority: .userInitiated) {
                try MP3Exporter.exportAutomatically(inputs: inputs, directory: directory,
                                                    title: recording.title, executable: executable)
            }.value
            session.savedMP3Path = output.path
            statusMessage = "MP3を保存しました · \(output.lastPathComponent)"
        } catch {
            statusMessage = "WAVを保存しました · MP3の自動保存に失敗"
            session.warnings.append("MP3の自動保存に失敗しました。WAVは残っています。\n\(error.localizedDescription)")
        }
        return session
    }

    private func runTranscription(id: UUID) async {
        guard activity == .idle, !isTerminating,
              var session = sessions.first(where: { $0.id == id }) else { return }
        guard preferences.isReady else {
            errorMessage = "whisper-cliまたはモデルがありません。Setup.commandを実行するか、設定でファイルを指定してください。"
            showingSettings = true
            return
        }
        let inputs = session.tracks.compactMap { track -> TranscriptionInput? in
            guard track.durationSeconds > 0, let url = store.playableURL(for: track, in: id) else { return nil }
            return TranscriptionInput(source: track.source, audioURL: url, offsetSeconds: track.offsetSeconds)
        }
        guard !inputs.isEmpty else {
            errorMessage = "文字起こしできる音声ファイルがありません。保存フォルダを確認してください。"
            return
        }
        stopPlayback()
        selectedSessionID = id
        activity = .transcribing
        errorMessage = nil
        statusMessage = "ローカルモデルを読み込んでいます…"
        session.status = .transcribing
        session.lastError = nil
        persist(session)
        defer { activity = .idle }
        do {
            let result = try await transcriber.transcribe(
                inputs: inputs, directory: store.directory(for: id),
                configuration: TranscriptionConfiguration(
                    executableURL: preferences.executableURL, modelURL: preferences.modelURL,
                    language: preferences.language, useGPU: preferences.useGPU
                )
            )
            session.status = .completed
            session.lastError = nil
            persist(session)
            transcript = result.text
            statusMessage = result.segments.isEmpty ? "処理完了 · 発話を検出できませんでした" : "文字起こしを保存しました"
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            session.status = cancelled ? .recorded : .failed
            session.lastError = cancelled ? nil : error.localizedDescription
            persist(session)
            statusMessage = cancelled ? "文字起こしを中止しました · 音声は保存済みです" : "文字起こしに失敗しました"
            if !cancelled { errorMessage = error.localizedDescription }
        }
    }

    private func replaceInMemory(_ session: RecordingSession) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) { sessions[index] = session }
        else { sessions.insert(session, at: 0) }
    }

    private func persist(_ session: RecordingSession) {
        replaceInMemory(session)
        do { try store.save(session) }
        catch { errorMessage = "履歴の保存に失敗しました。音声フォルダを確認してください。\n\(error.localizedDescription)" }
    }

    func showRecordingFolder() {
        let url = selectedSessionID.map { store.directory(for: $0) } ?? store.root
        NSWorkspace.shared.open(url)
    }

    func trashRecording(id: UUID) {
        guard !isBusy, !isTerminating, let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = selectedSessionID == id
        if wasSelected { stopPlayback() }
        do {
            try store.trash(id)
            sessions.remove(at: index)
            if wasSelected {
                selectedSessionID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
            }
            errorMessage = nil
            statusMessage = "録音フォルダをゴミ箱に移しました"
        } catch {
            errorMessage = "ゴミ箱に移せませんでした。\n\(error.localizedDescription)"
        }
    }

    private enum ExportError: LocalizedError {
        case missingFFmpeg
        var errorDescription: String? { "MP3保存にはFFmpegが必要です。ターミナルで brew install ffmpeg を実行してください。" }
    }

    func revealMP3(_ path: String) {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "mp3", FileManager.default.fileExists(atPath: path) else {
            errorMessage = "MP3が見つかりません。保存先を確認するか、もう一度書き出してください。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func recoverBackup() {
        guard !isBusy, !isTerminating else { return }
        guard let executable = AppPaths.ffmpeg else {
            errorMessage = ExportError.missingFFmpeg.localizedDescription
            return
        }
        let folder = NSOpenPanel()
        folder.title = "3分ごとのWAVがあるフォルダを選択"
        folder.canChooseDirectories = true
        folder.canChooseFiles = false
        folder.allowsMultipleSelection = false
        if let path = selectedSession?.backupPath {
            folder.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard folder.runModal() == .OK, let source = folder.url else { return }
        let panel = NSSavePanel()
        panel.title = "予備録音からMP3を復元"
        panel.allowedContentTypes = [.mp3]
        panel.nameFieldStringValue = "復元した録音.mp3"
        guard panel.runModal() == .OK, let destination = panel.url, !isBusy, !isTerminating else { return }
        stopPlayback()
        activity = .exportingMP3
        errorMessage = nil
        statusMessage = "予備録音からMP3を復元しています…"
        scheduleOperation {
            defer { self.activity = .idle }
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    try BackupRecovery.exportMP3(from: source, to: destination, executable: executable)
                }.value
                self.statusMessage = "復元したMP3を保存しました"
                let alert = NSAlert()
                alert.messageText = "復元したMP3を保存しました"
                alert.informativeText = "\(destination.lastPathComponent)\n\(summary)"
                alert.addButton(withTitle: "閉じる")
                alert.addButton(withTitle: "Finderで表示")
                if !self.isTerminating && alert.runModal() == .alertSecondButtonReturn {
                    self.revealMP3(destination.path)
                }
            } catch {
                self.statusMessage = "MP3を復元できませんでした"
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func exportMP3(source: String? = nil) {
        guard !isBusy, !isTerminating, let session = selectedSession, !session.tracks.isEmpty else { return }
        guard let executable = AppPaths.ffmpeg else {
            errorMessage = ExportError.missingFFmpeg.localizedDescription
            return
        }
        let panel = NSSavePanel()
        panel.title = "MP3で保存"
        panel.allowedContentTypes = [.mp3]
        panel.canCreateDirectories = true
        let suffix = source.map { " - \(sourceLabel($0))" } ?? ""
        panel.nameFieldStringValue = "\(MP3Exporter.filenameStem(session.title))\(suffix).mp3"
        guard panel.runModal() == .OK, let destination = panel.url,
              !isBusy, !isTerminating, selectedSessionID == session.id else { return }

        stopPlayback()
        errorMessage = nil
        activity = .exportingMP3
        statusMessage = "MP3に変換しています…"
        scheduleOperation {
            defer { self.activity = .idle }
            do {
                let inputs = try self.store.mp3Inputs(for: session, source: source)
                try await Task.detached(priority: .userInitiated) {
                    try MP3Exporter.export(inputs: inputs, to: destination, executable: executable)
                }.value
                self.statusMessage = "MP3を保存しました · \(destination.lastPathComponent)"
            } catch {
                self.statusMessage = "MP3を保存できませんでした"
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func copyTranscript() {
        guard !transcript.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)
        statusMessage = "文字起こしをコピーしました"
    }

    func exportTranscript(extension ext: String) {
        guard let session = selectedSession else { return }
        let source = store.directory(for: session.id).appendingPathComponent("transcript.\(ext)")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let panel = NSSavePanel()
        panel.title = "文字起こしを書き出す"
        panel.nameFieldStringValue = "\(session.exportTitle).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try Data(contentsOf: source).write(to: destination, options: .atomic)
            statusMessage = "\(ext.uppercased())を書き出しました"
        } catch { errorMessage = "書き出しに失敗しました: \(error.localizedDescription)" }
    }

    func togglePlayback(_ track: SessionTrack) {
        guard !isBusy, let id = selectedSessionID else { return }
        if playingSource == track.source { stopPlayback(); return }
        stopPlayback()
        guard let url = store.playableURL(for: track, in: id) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            guard player.play() else { throw PlaybackError.failed }
            self.player = player
            playingSource = track.source
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.player?.isPlaying != true { self.stopPlayback() }
                }
            }
        } catch { errorMessage = "音声を再生できません: \(error.localizedDescription)" }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingSource = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    func prepareForTermination() async {
        isTerminating = true
        stopPlayback()
        while operationPending {
            if activity == .transcribing { cancelTranscription() }
            guard let current = operation else { break }
            await current.value
        }
        if activity == .recording {
            await finishRecording(autoTranscribe: false, failure: startupFailure)
        }
    }

    enum PlaybackError: LocalizedError {
        case failed
        var errorDescription: String? { "音声デバイスを開始できませんでした。" }
    }
}
