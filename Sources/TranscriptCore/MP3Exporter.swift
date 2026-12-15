import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Synchronous, streaming export. Call from a background task, after the save panel confirms replacement.
public enum MP3Exporter {
    public struct Input: Sendable {
        public let url: URL
        public let offsetSeconds: Double

        public init(url: URL, offsetSeconds: Double) {
            self.url = url
            self.offsetSeconds = offsetSeconds
        }
    }

    enum Failure: LocalizedError, Equatable {
        case input, destination, unavailable, encoding(Int32), saving

        var errorDescription: String? {
            switch self {
            case .input:
                return "録音の音声ファイルまたは開始時刻に問題があります。保存先の WAV を確認してください。"
            case .destination:
                return "拡張子が .mp3 のファイルを保存先に指定してください。"
            case .unavailable:
                return "FFmpeg を起動できません。Homebrew で brew install ffmpeg を実行してください。"
            case .encoding(let status):
                return "MP3 への変換に失敗しました（FFmpeg 終了コード \(status)）。録音の再生、空き容量、libmp3lame への対応を確認してください。"
            case .saving:
                return "MP3 を保存できません。保存先のアクセス権と空き容量を確認してください。"
            }
        }
    }

    public static func export(inputs: [Input], to destination: URL, executable: URL) throws {
        let manager = FileManager.default
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp3" else {
            throw Failure.destination
        }
        guard (1...2).contains(inputs.count) else { throw Failure.input }

        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n",
                         "-xerror", "-abort_on", "empty_output"]
        var filters: [String] = []
        for (index, input) in inputs.enumerated() {
            guard input.url.isFileURL, input.url.pathExtension.lowercased() == "wav",
                  let info = try? input.url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, (info.fileSize ?? 0) > 44,
                  manager.isReadableFile(atPath: input.url.path),
                  input.offsetSeconds >= 0,
                  let samples = Int32(exactly: (input.offsetSeconds * 16_000).rounded()) else {
                throw Failure.input
            }
            // Capture already pads the WAVs on the session timeline. Apply only explicit offsets.
            arguments += ["-protocol_whitelist", "file", "-f", "wav", "-i", input.url.path]
            filters.append("[\(index):a:0]aformat=sample_rates=16000:channel_layouts=mono:sample_fmts=fltp,adelay=\(samples)S[a\(index)]")
        }
        if inputs.count == 2 {
            filters.append("[a0][a1]amix=inputs=2:duration=longest:dropout_transition=0:normalize=1[mix]")
        }
        guard executable.isFileURL, manager.isExecutableFile(atPath: executable.path) else {
            throw Failure.unavailable
        }

        // Stage beside the destination so a failed encode cannot truncate a previous export.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".LocalScribe-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let output = staging.appendingPathComponent("recording.mp3")
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments + [
            "-filter_complex", filters.joined(separator: ";"), "-map", inputs.count == 2 ? "[mix]" : "[a0]",
            "-map_metadata", "-1", "-c:a", "libmp3lame", "-b:a", "64k", "-f", "mp3", output.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.unavailable }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let info = try? output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, (info.fileSize ?? 0) > 0 else {
            throw Failure.encoding(process.terminationStatus)
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
        guard rename(output.path, destination.path) == 0 else { throw Failure.saving }
    }
}
