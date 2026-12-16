import AVFoundation
import Foundation
import XCTest
@testable import LocalScribe

final class BackupRecoveryTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ url: URL, seconds: Int = 1, sample: Int16 = 100, rate: Double = 16_000) throws {
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                                     channels: 1, interleaved: true))
            let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                       commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
            buffer.frameLength = buffer.frameCapacity
            let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
            samples.initialize(repeating: sample, count: Int(buffer.frameLength))
            for _ in 0..<seconds { try file.write(from: buffer) }
        }
    }

    func testLosslessJoinAndIndependentGapCutoff() throws {
        let directory = try folder()
        let first = directory.appendingPathComponent("system_001.wav")
        try write(first, seconds: 180)
        try write(directory.appendingPathComponent("system_002.wav"), sample: -300)
        try write(directory.appendingPathComponent("microphone_001.wav"), seconds: 180)
        try write(directory.appendingPathComponent("microphone_003.wav"))
        let original = try Data(contentsOf: first)
        var joined: [URL] = []
        let summary = try BackupRecovery.withAudio(from: directory) { inputs in
            joined = inputs.map(\.url)
            XCTAssertEqual(joined.map(\.lastPathComponent), ["system.wav", "microphone.wav"])
            let system = try AVAudioFile(forReading: XCTUnwrap(joined.first), commonFormat: .pcmFormatInt16, interleaved: true)
            XCTAssertEqual(system.length, 181 * 16_000)
            system.framePosition = 180 * 16_000 - 1
            let boundary = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: system.processingFormat, frameCapacity: 2))
            try system.read(into: boundary)
            let samples = try XCTUnwrap(boundary.int16ChannelData?[0])
            XCTAssertEqual(samples[0], 100)
            XCTAssertEqual(samples[1], -300)
            XCTAssertEqual(try AVAudioFile(forReading: XCTUnwrap(joined.last)).length, 180 * 16_000)
        }
        XCTAssertTrue(summary.contains("03:01"))
        XCTAssertTrue(summary.contains("microphone_002.wav"))
        XCTAssertFalse(joined.isEmpty)
        XCTAssertTrue(joined.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try Data(contentsOf: first), original)
    }

    func testShortSegmentStopsBeforeLaterFilesAndMissingFirstIsReported() throws {
        let directory = try folder()
        try write(directory.appendingPathComponent("microphone_001.wav"))
        try write(directory.appendingPathComponent("microphone_002.wav"))
        try write(directory.appendingPathComponent("system_002.wav"))
        let summary = try BackupRecovery.withAudio(from: directory) { inputs in
            XCTAssertEqual(inputs.map { $0.url.lastPathComponent }, ["microphone.wav"])
            XCTAssertEqual(try AVAudioFile(forReading: XCTUnwrap(inputs.first).url).length, 16_000)
        }
        XCTAssertTrue(summary.contains("system_001.wav"))
        XCTAssertTrue(summary.contains("microphone_001.wav"))
    }

    func testExportPreservesBackupWhenReplacingAnMP3() throws {
        guard let ffmpeg = AppPaths.ffmpeg else { throw XCTSkip("FFmpeg が見つかりません。") }
        let directory = try folder()
        let source = directory.appendingPathComponent("microphone_001.wav")
        let mp3 = directory.appendingPathComponent("復元 音声.mp3")
        try write(source)
        let original = try Data(contentsOf: source)
        let previous = Data("previous".utf8)
        try previous.write(to: mp3)
        XCTAssertThrowsError(try BackupRecovery.exportMP3(from: directory, to: mp3, executable: directory.appendingPathComponent("missing")))
        XCTAssertEqual(try Data(contentsOf: mp3), previous)
        let summary = try BackupRecovery.exportMP3(from: directory, to: mp3, executable: ffmpeg)
        XCTAssertTrue(summary.contains("マイク 00:01"))
        XCTAssertGreaterThan(try AVAudioFile(forReading: mp3).length, 0)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testRejectsInvalidRateSymlinksAndTruncatedFiles() throws {
        let directory = try folder()
        let valid = directory.appendingPathComponent("other.wav")
        let source = directory.appendingPathComponent("system_001.wav")
        try write(valid)
        try write(directory.appendingPathComponent("microphone_001.wav"), rate: 8_000)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: valid)
        XCTAssertThrowsError(try BackupRecovery.withAudio(from: directory) { _ in XCTFail() })
        try FileManager.default.removeItem(at: source)
        try Data(contentsOf: valid).dropLast(8).write(to: source)
        XCTAssertThrowsError(try BackupRecovery.withAudio(from: directory) { _ in XCTFail() })
        try FileManager.default.removeItem(at: source)
        try write(source)
        let link = directory.appendingPathComponent("folder-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        XCTAssertThrowsError(try BackupRecovery.withAudio(from: link) { _ in XCTFail() })
    }
}
