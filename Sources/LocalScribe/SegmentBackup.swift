import AVFoundation
import Foundation

/// Receives only the corrected 16 kHz mono frames written to the main WAV.
/// The capture queue owns append/finish and the segment cursor. Only the
/// independent serial queue touches the backup directory and AVAudioFile.
final class SegmentBackup: @unchecked Sendable {
    static let framesPerSegment = 180 * 16_000
    private let directory: URL
    private let source: String
    private let report: (String, Int, String?) -> Void
    private let queue: DispatchQueue
    // At most 512 owned chunks of 8,192 floats (16 MiB per source).
    private let slots = DispatchSemaphore(value: 512)
    private let done = DispatchGroup()
    private var cursor = 0
    private var finished = false
    private struct Chunk: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

    private var file: AVAudioFile?
    private var stagedFrames: AVAudioFramePosition = 0
    private var staging: URL?
    private let lock = NSLock()
    private var completed = 0
    private var failure: String?
    private var warning: String? { lock.withLock { failure } }

    init(directory: URL, source: String,
         queue: DispatchQueue = DispatchQueue(label: "local.localscribe.backup", qos: .utility),
         onProgress: @escaping (String, Int, String?) -> Void) {
        self.directory = directory
        self.source = source
        self.queue = queue
        self.report = onProgress
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard !finished, warning == nil, buffer.frameLength > 0 else { return }
        guard buffer.format.sampleRate == 16_000, buffer.format.channelCount == 1,
              let samples = buffer.floatChannelData?[0] else {
            fail("音声形式を確認できません。")
            return
        }
        var offset = 0
        while offset < Int(buffer.frameLength) {
            let count = min(8_192, Self.framesPerSegment - cursor, Int(buffer.frameLength) - offset)
            guard slots.wait(timeout: .now()) == .success else {
                fail("予備の保存先への書き込みが追いつきません。")
                return
            }
            // Silence padding and converter output may be reused immediately.
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(count)),
                  let output = copy.floatChannelData?[0] else {
                slots.signal()
                fail("音声を複製するメモリが不足しています。")
                return
            }
            copy.frameLength = AVAudioFrameCount(count)
            output.update(from: samples.advanced(by: offset), count: count)
            let chunk = Chunk(buffer: copy)
            cursor += count
            offset += count
            let boundary = cursor == Self.framesPerSegment
            if boundary { cursor = 0 }
            queue.async { [self] in
                defer { slots.signal() }
                guard warning == nil else { return }
                do {
                    try autoreleasepool {
                        if file == nil { try openSegment() }
                        guard let file else { throw CocoaError(.fileWriteUnknown) }
                        try file.write(from: chunk.buffer)
                        stagedFrames += AVAudioFramePosition(chunk.buffer.frameLength)
                    }
                    if boundary { try publish() }
                } catch { fail(error.localizedDescription) }
            }
        }
    }

    /// Schedule both tails before waiting, so a stalled track cannot hold up the other.
    func flush() {
        guard !finished else { return }
        finished = true
        queue.async(group: done) { [self] in
            if warning == nil {
                do { try publish() } catch { fail(error.localizedDescription) }
            }
            file = nil
            if let staging { try? FileManager.default.removeItem(at: staging) }
        }
    }

    /// Both main WAVs have already been closed. An unresponsive secondary
    /// volume must not block stop or app termination indefinitely.
    func finish(deadline: DispatchTime = .now() + 5) -> String? {
        flush()
        if done.wait(timeout: deadline) == .timedOut {
            fail("予備の保存先から応答がありません。")
        }
        return warning
    }

    private func openSegment() throws {
        let manager = FileManager.default
        if completed == 0 {
            // Both sources may create the same leaf. Never recreate a missing
            // parent, e.g. the mount point of a disconnected external disk.
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            } catch let error as CocoaError where error.code == .fileWriteFileExists { }
        }
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let url = directory.appendingPathComponent(".\(UUID().uuidString).wav")
        staging = url
        file = try AVAudioFile(forWriting: url, settings: AudioTrackFormat.wavSettings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private func publish() throws {
        guard let url = staging, file != nil else { return }
        // Count the PCM we submitted. A writer's position can lag while the
        // container still has buffered output. Release it before validation.
        let frames = stagedFrames
        stagedFrames = 0
        autoreleasepool {
            #if compiler(>=6)
            if #available(macOS 15.0, *) { file?.close() }
            #endif
            file = nil
        }
        let length = try autoreleasepool { try AVAudioFile(forReading: url).length }
        guard frames > 0, length == frames else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "予備WAVが不完全です（\(length) / \(frames) フレーム）。"
            ])
        }
        let number = completed + 1
        let name = source + String(format: "_%03d.wav", number)
        guard warning == nil else { return }
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent(name))
        staging = nil
        lock.withLock {
            completed = number
            if failure == nil { report(source, number, nil) }
        }
    }

    private func fail(_ reason: String) {
        lock.withLock {
            guard failure == nil else { return }
            let message = "\(sourceLabel(source))の予備保存を中断しました。\(reason)"
            failure = message
            report(source, completed, message)
        }
    }
}
