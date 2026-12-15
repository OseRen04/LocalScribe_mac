import AVFoundation
import Foundation
import TranscriptCore

/// One directory per recording; atomic metadata and transcript writes leave raw audio intact.
final class SessionStore {
    let root: URL
    private let moveToTrash: (URL) throws -> Void
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(root: URL = AppPaths.recordings, moveToTrash: @escaping (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        self.root = root
        self.moveToTrash = moveToTrash
    }

    func directory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func isSessionDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    private func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false
    }

    func trash(_ id: UUID) throws {
        let folder = directory(for: id)
        let metadata = folder.appendingPathComponent("session.json")
        // Recheck at confirmation time, since the folder is also accessible in Finder.
        guard isSessionDirectory(folder), isRegularFile(metadata),
              try decoder.decode(RecordingSession.self, from: Data(contentsOf: metadata)).id == id
        else { throw StoreError.invalidFolder }
        try moveToTrash(folder)
    }

    func mp3Inputs(for session: RecordingSession, source: String? = nil) throws -> [MP3Exporter.Input] {
        let tracks = session.tracks.filter { source == nil || $0.source == source }
        guard !tracks.isEmpty, Set(tracks.map(\.source)).count == tracks.count,
              isSessionDirectory(directory(for: session.id)) else { throw StoreError.invalidAudio }
        // Never silently drop a missing track from a requested mix.
        return try tracks.map { track in
            guard ["system", "microphone"].contains(track.source),
                  track.filename == "\(track.source).wav",
                  let url = playableURL(for: track, in: session.id), isRegularFile(url)
            else { throw StoreError.invalidAudio }
            return MP3Exporter.Input(url: url, offsetSeconds: track.offsetSeconds)
        }
    }

    private enum StoreError: LocalizedError {
        case invalidFolder, invalidAudio

        var errorDescription: String? {
            switch self {
            case .invalidFolder: return "録音フォルダと履歴の対応を確認できません。"
            case .invalidAudio: return "録音ファイルを確認できません。保存先のWAVを確認してください。"
            }
        }
    }

    func save(_ session: RecordingSession) throws {
        let directory = directory(for: session.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try encoder.encode(session).write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }

    func load() throws -> (sessions: [RecordingSession], warnings: [String]) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let directories = try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var sessions: [RecordingSession] = []
        var warnings: [String] = []
        for directory in directories {
            guard isSessionDirectory(directory) else { continue }
            let metadataURL = directory.appendingPathComponent("session.json")
            guard FileManager.default.fileExists(atPath: metadataURL.path) else { continue }
            do {
                var session = try decoder.decode(RecordingSession.self, from: Data(contentsOf: metadataURL))
                guard session.id.uuidString == directory.lastPathComponent else {
                    warnings.append("保存フォルダのIDが一致しません: \(directory.lastPathComponent)")
                    continue
                }
                if session.status == .recording || session.status == .transcribing
                    || (session.status == .failed && session.tracks.isEmpty) {
                    if session.status != .failed {
                        session.status = .interrupted
                        session.lastError = "前回の処理が中断されました。音声ファイルを確認して文字起こしを再実行できます。"
                    }
                    let recovered = recoverTracks(for: session.id)
                    session.tracks = recovered
                    session.durationSeconds = max(session.durationSeconds, recovered.map(\.durationSeconds).max() ?? 0)
                    try save(session)
                }
                sessions.append(session)
            } catch {
                warnings.append("\(directory.lastPathComponent) の履歴を読み込めません: \(error.localizedDescription)")
            }
        }
        return (sessions.sorted { $0.createdAt > $1.createdAt }, warnings)
    }

    func transcriptText(for id: UUID) -> String {
        (try? String(contentsOf: directory(for: id).appendingPathComponent("transcript.txt"), encoding: .utf8)) ?? ""
    }

    func recoverTracks(for id: UUID) -> [SessionTrack] {
        // Recover only our known filenames. No path from edited metadata is trusted.
        ["system", "microphone"].compactMap { source in
            let filename = "\(source).wav"
            let url = directory(for: id).appendingPathComponent(filename)
            guard let audio = try? AVAudioFile(forReading: url), audio.length > 0,
                  audio.processingFormat.sampleRate > 0 else { return nil }
            return SessionTrack(source: source, filename: filename, offsetSeconds: 0,
                                durationSeconds: Double(audio.length) / audio.processingFormat.sampleRate)
        }
    }

    func playableURL(for track: SessionTrack, in id: UUID) -> URL? {
        // Session metadata is local but may have been edited. Keep reads in its session directory.
        guard track.filename == URL(fileURLWithPath: track.filename).lastPathComponent,
              !track.filename.hasPrefix(".") else { return nil }
        let url = directory(for: id).appendingPathComponent(track.filename)
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }
}
