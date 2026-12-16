import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Synchronous, streaming export. Call from a background task.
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

    /// The save panel has already confirmed any replacement.
    public static func export(inputs: [Input], to destination: URL, executable: URL) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp3" else {
            throw Failure.destination
        }
        try encode(inputs: inputs, directory: destination.deletingLastPathComponent(), executable: executable) { output in
            guard rename(output.path, destination.path) == 0 else { throw Failure.saving }
        }
    }

    public static func exportAutomatically(inputs: [Input], directory: URL, title: String, executable: URL) throws -> URL {
        guard directory.isFileURL, (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { throw Failure.saving }
        let name = filenameStem(title)
        return try encode(inputs: inputs, directory: directory, executable: executable) { output in
            var index = 1
            while true {
                let suffix = index == 1 ? "" : " (\(index))"
                let destination = directory.appendingPathComponent("\(name)\(suffix).mp3", isDirectory: false)
                // Claim the name and publish the complete file in one operation, even across app instances.
                #if canImport(Darwin)
                let result = renamex_np(output.path, destination.path, UInt32(RENAME_EXCL))
                #else
                let result = link(output.path, destination.path)
                #endif
                if result == 0 { return destination }
                guard errno == EEXIST else { throw Failure.saving }
                index += 1
            }
        }
    }

    public static func filenameStem(_ title: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:\\"))
        let cleaned = title.components(separatedBy: forbidden).joined(separator: "-")
        var name = ""
        // Leave room for the extension and collision suffix, including on decomposing filesystems.
        var remaining = 200
        for character in cleaned {
            remaining -= String(character).decomposedStringWithCanonicalMapping.utf8.count
            guard remaining >= 0 else { break }
            name.append(character)
        }
        let edges = CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines)
        name = name.trimmingCharacters(in: edges)
        while name.lowercased().hasSuffix(".mp3") {
            name.removeLast(4)
            name = name.trimmingCharacters(in: edges)
        }
        return name.isEmpty ? "録音" : name
    }

    private static func encode<T>(inputs: [Input], directory: URL, executable: URL,
                                  publish: (URL) throws -> T) throws -> T {
        let manager = FileManager.default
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
        let staging = directory.appendingPathComponent(".LocalScribe-\(UUID().uuidString)", isDirectory: true)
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
        return try publish(output)
    }
}
