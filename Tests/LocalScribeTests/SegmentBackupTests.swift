import AVFoundation
import Foundation
import XCTest
@testable import LocalScribe

final class SegmentBackupTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func pcm(_ count: Int, value: Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.initialize(repeating: value, count: count)
        return buffer
    }

    private func samples(_ url: URL, from start: AVAudioFramePosition = 0) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        file.framePosition = start
        let count = AVAudioFrameCount(file.length - start)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        try file.read(into: buffer)
        let pointer = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: pointer, count: Int(buffer.frameLength)))
    }

    func testExactThreeMinuteBoundaryAndTailPreserveCorrectionAndSilence() throws {
        let directory = try temporaryFolder().appendingPathComponent("Backup")
        let queue = DispatchQueue(label: "test.backup")
        var counts: [Int] = []
        let backup = SegmentBackup(directory: directory, source: "system", queue: queue) { source, number, error in
            XCTAssertEqual(source, "system")
            XCTAssertNil(error)
            counts.append(number)
        }
        let head = try pcm(2_879_997, value: 0.25)
        let crossing = try pcm(7, value: 0)
        let data = try XCTUnwrap(crossing.floatChannelData?[0])
        data[0] = 0.5
        data[2] = -0.5
        data[3] = -0.25
        data[6] = 0.75
        queue.suspend()
        backup.append(head)
        backup.append(crossing)
        data.update(repeating: 0, count: 7) // The producer may immediately reuse its PCM.
        queue.resume()
        queue.sync {}

        let first = directory.appendingPathComponent("system_001.wav")
        let second = directory.appendingPathComponent("system_002.wav")
        XCTAssertEqual(counts, [1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try AVAudioFile(forReading: first).length, 2_880_000)
        let end = try samples(first, from: 2_879_996)
        XCTAssertEqual(end.count, 4)
        for (actual, expected) in zip(end, [Float(0.25), 0.5, 0, -0.5]) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
        }
        XCTAssertNil(backup.finish())
        XCTAssertNil(backup.finish())
        XCTAssertEqual(counts, [1, 2])
        let tail = try samples(second)
        XCTAssertEqual(tail.count, 4)
        for (actual, expected) in zip(tail, [Float(-0.25), 0, 0, 0.75]) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
        }
    }

    func testBothSourcesCanShareFolderWithoutEmptyTrailingSegment() throws {
        let directory = try temporaryFolder().appendingPathComponent("Backup")
        let system = SegmentBackup(directory: directory, source: "system") { _, _, _ in }
        let mic = SegmentBackup(directory: directory, source: "microphone") { _, _, _ in }
        let audio = try pcm(2_880_000, value: 0.5)
        system.append(audio)
        mic.append(audio)
        system.flush()
        mic.flush()
        XCTAssertNil(system.finish())
        XCTAssertNil(mic.finish())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["microphone_001.wav", "system_001.wav"])
    }

    func testDisconnectedParentAndExistingDestinationRemainUntouched() throws {
        let root = try temporaryFolder()
        let missing = root.appendingPathComponent("unmounted")
        let audio = try pcm(12, value: 0.25)
        let existing = root.appendingPathComponent("microphone_001.wav")
        let original = Data("keep".utf8)
        try original.write(to: existing)
        for directory in [missing.appendingPathComponent("Backup"), root] {
            var failures: [String] = []
            let backup = SegmentBackup(directory: directory, source: "microphone") { _, count, warning in
                XCTAssertEqual(count, 0)
                if let warning { failures.append(warning) }
            }
            backup.append(audio)
            let warning = try XCTUnwrap(backup.finish())
            XCTAssertEqual(failures, [warning])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["microphone_001.wav"])
    }

    func testBlockedVolumeHasBoundedQueueAndBoundedStop() throws {
        let directory = try temporaryFolder().appendingPathComponent("Backup")
        let queue = DispatchQueue(label: "test.stalled")
        let audio = try pcm(16, value: 0.25)
        for iterations in [1, 513] {
            var failures: [String] = []
            let backup = SegmentBackup(directory: directory, source: "system", queue: queue) { _, _, message in
                if let message { failures.append(message) }
            }
            queue.suspend()
            for _ in 0..<iterations { backup.append(audio) }
            XCTAssertEqual(failures.count, iterations == 1 ? 0 : 1)
            let warning = backup.finish(deadline: .now())
            queue.resume()
            queue.sync {}
            XCTAssertNotNil(warning)
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first, warning)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
