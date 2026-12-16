import AVFoundation
import Darwin
import Foundation
import TranscriptCore

enum BackupRecovery {
    // Import existing 0.3.0 files only. New recordings are continuous.
    private static let framesPerSegment = 180 * 16_000
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func exportMP3(from directory: URL, to destination: URL, executable: URL) throws -> String {
        try withAudio(from: directory) { inputs in
            try MP3Exporter.export(inputs: inputs, to: destination, executable: executable)
        }
    }

    // Joined PCM is private to this operation and is discarded even if encoding fails.
    static func withAudio(from directory: URL, export: ([MP3Exporter.Input]) throws -> Void) throws -> String {
        let fm = FileManager.default
        let folder = directory.isFileURL ? open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1
        guard folder >= 0 else { throw Failure(message: "バックアップの実フォルダを選び、読み取り権限を確認してください。") }
        defer { close(folder) }
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var inputs: [MP3Exporter.Input] = []
        var recovered: [String] = []
        var firstDuration: Int?
        var warnings: [String] = []
        do {
            let files = Set(try fm.contentsOfDirectory(atPath: directory.path))
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            for source in ["system", "microphone"] {
                func filename(_ index: Int) -> String { source + String(format: "_%03d.wav", index) }
                guard let last = (1...999).last(where: { files.contains(filename($0)) }) else { continue }
                let url = staging.appendingPathComponent("\(source).wav")
                // Finalize the WAV header before handing the file to FFmpeg.
                let frames = try autoreleasepool { () throws -> Int in
                    let output = try AVAudioFile(forWriting: url, settings: AudioTrackFormat.wavSettings,
                                                 commonFormat: .pcmFormatInt16, interleaved: true)
                    var written = 0
                    for index in 1...last {
                        let name = filename(index)
                        guard files.contains(name) else {
                            warnings.append("\(name) が欠けているため、以降は省きました。")
                            break
                        }
                        guard let audio = autoreleasepool(invoking: { try? read(name, folder: folder, staging: staging) }) else {
                            warnings.append("\(name) を読み取れないため、この区間以降は省きました。")
                            break
                        }
                        let count = Int(audio.frameLength)
                        guard written + count <= 2_000_000_000 else {
                            warnings.append("WAV の長さの上限により \(name) 以降は省きました。")
                            break
                        }
                        try output.write(from: audio)
                        written += count
                        // A short segment may be the end of a crashed recording. Never shift later audio forward.
                        if count < framesPerSegment && index < last {
                            warnings.append("\(name) が3分未満のため、後続の音声は省きました。")
                            break
                        }
                    }
                    return written
                }
                if frames > 0 {
                    if let firstDuration, firstDuration != frames {
                        warnings.append("2つの音声の長さが異なります。短い方が終わった後は片方の音声だけです。")
                    }
                    firstDuration = frames
                    inputs.append(.init(url: url, offsetSeconds: 0))
                    recovered.append("\(sourceLabel(source)) \(durationLabel(Double(frames) / 16_000))")
                }
            }
            guard !inputs.isEmpty else {
                throw Failure(message: (warnings + ["system_001.wav または microphone_001.wav（16 kHz・モノラル・16 bit PCM）のあるフォルダを選んでください。"]).joined(separator: "\n"))
            }
            try export(inputs)
        } catch let error as CocoaError {
            throw Failure(message: "復元用のファイルを扱えません。アクセス権と空き容量を確認してください。\n\(error.localizedDescription)")
        }
        return ([recovered.joined(separator: " / ")] + warnings).joined(separator: "\n")
    }

    // Open relative to the original directory descriptor. Decode a bounded private snapshot,
    // never a path that can change between format validation and decoding.
    private static func read(_ name: String, folder: Int32, staging: URL) throws -> AVAudioPCMBuffer? {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1,
              (45...Int64(framesPerSegment * 2 + 65_536)).contains(info.st_size)
        else { return nil }
        let byteCount = Int(info.st_size)
        var data = Data(capacity: byteCount)
        while data.count < byteCount {
            guard let block = try file.read(upToCount: min(256 * 1024, byteCount - data.count)),
                  !block.isEmpty else { return nil }
            data.append(block)
        }
        guard data.starts(with: "RIFF".utf8), data[8..<12].elementsEqual("WAVE".utf8) else { return nil }
        let size = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        guard Int(UInt32(littleEndian: size)) + 8 == data.count else { return nil }

        let copy = staging.appendingPathComponent(name)
        try data.write(to: copy, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: copy) }
        let input = try AVAudioFile(forReading: copy, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = input.fileFormat
        guard format.commonFormat == .pcmFormatInt16, format.sampleRate == 16_000, format.channelCount == 1,
              input.length > 0, input.length <= framesPerSegment,
              let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)),
              let block = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 8192),
              let target = buffer.int16ChannelData?[0], let samples = block.int16ChannelData?[0]
        else { return nil }
        while buffer.frameLength < buffer.frameCapacity {
            let count = min(block.frameCapacity, buffer.frameCapacity - buffer.frameLength)
            try input.read(into: block, frameCount: count)
            guard block.frameLength > 0 else { return nil }
            target.advanced(by: Int(buffer.frameLength)).update(from: samples, count: Int(block.frameLength))
            buffer.frameLength += block.frameLength
        }
        return buffer
    }
}
