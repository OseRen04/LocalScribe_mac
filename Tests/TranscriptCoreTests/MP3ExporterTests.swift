import Foundation
import XCTest
@testable import TranscriptCore

final class MP3ExporterTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testInvalidInputsAndFailedEncoderPreserveFilesAndRemoveStaging() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("system.wav")
        let destination = directory.appendingPathComponent("existing.mp3")
        let original = Data(repeating: 1, count: 512)
        let existing = Data("original".utf8)
        try original.write(to: source)
        try existing.write(to: destination)
        let input = MP3Exporter.Input(url: source, offsetSeconds: 0)
        let missing = directory.appendingPathComponent("missing-ffmpeg")
        let invalidOffsets = [-1, Double.nan, Double.infinity, Double.greatestFiniteMagnitude]
        let invalidTracks = invalidOffsets.map { [MP3Exporter.Input(url: source, offsetSeconds: $0)] }
        for invalid in invalidTracks + [[], [input, input, input]] {
            XCTAssertThrowsError(try MP3Exporter.export(inputs: invalid, to: destination, executable: missing)) {
                XCTAssertEqual($0 as? MP3Exporter.Failure, .input)
            }
        }
        XCTAssertThrowsError(try MP3Exporter.export(inputs: [input], to: source, executable: missing)) {
            XCTAssertEqual($0 as? MP3Exporter.Failure, .destination)
        }
        XCTAssertThrowsError(try MP3Exporter.export(inputs: [input], to: destination, executable: missing)) {
            XCTAssertEqual($0 as? MP3Exporter.Failure, .unavailable)
        }
        // Exercise failure after launch and a successful exit without any output.
        for command in ["/usr/bin/false", "/usr/bin/true"] {
            XCTAssertThrowsError(try MP3Exporter.export(inputs: [input], to: destination,
                                                         executable: URL(fileURLWithPath: command)))
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["existing.mp3", "system.wav"])
    }

    func testFFmpegRoundTripSingleTrackAndOffsetMix() throws {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("FFmpeg が未導入のため MP3 結合テストを省略します。")
        }
        let executable = URL(fileURLWithPath: path)
        let directory = try temporaryDirectory()
        func run(_ arguments: [String]) throws {
            let child = Process()
            child.executableURL = executable
            child.arguments = ["-nostdin", "-loglevel", "error", "-y"] + arguments
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
        }

        let first = directory.appendingPathComponent("参加者 1.wav")
        let second = directory.appendingPathComponent("参加者 2.wav")
        let mp3 = directory.appendingPathComponent("会議 & 記録.mp3")
        let decoded = directory.appendingPathComponent("samples.raw")
        try run(["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000:duration=0.2", first.path])
        try run(["-f", "lavfi", "-i", "sine=frequency=660:sample_rate=16000:duration=0.2", second.path])
        let system = MP3Exporter.Input(url: first, offsetSeconds: 0)
        let microphone = MP3Exporter.Input(url: second, offsetSeconds: 0.4)
        try MP3Exporter.export(inputs: [system], to: mp3, executable: executable)
        try run(["-f", "mp3", "-i", mp3.path, "-f", "u8", decoded.path])
        // Some decoders retain 529 padding samples. Accept at most one 16 kHz
        // MP3 frame of padding, never a shorter track or a shifted second tone.
        let single = try Data(contentsOf: decoded)
        XCTAssertTrue((3_200...3_776).contains(single.count), "Single: \(single.count) samples")
        XCTAssertTrue(single.contains { abs(Int($0) - 128) > 4 })

        try MP3Exporter.export(inputs: [system, microphone], to: mp3, executable: executable)
        try run(["-f", "mp3", "-i", mp3.path, "-f", "u8", decoded.path])
        let samples = try Data(contentsOf: decoded)
        // 200 ms of tone, 200 ms of silence, and 200 ms of tone. Avoid codec transitions.
        XCTAssertTrue((9_600...10_176).contains(samples.count), "Mix: \(samples.count) samples")
        guard samples.count >= 9_600 else { return }
        let firstOnset = try XCTUnwrap(samples.firstIndex { abs(Int($0) - 128) > 4 })
        let secondOnset = try XCTUnwrap(samples[5_600...].firstIndex { abs(Int($0) - 128) > 4 })
        XCTAssertLessThan(firstOnset, 576)
        XCTAssertEqual(Double(secondOnset - firstOnset) / 16_000, 0.4, accuracy: 0.005)
        XCTAssertTrue(samples[800..<2_400].contains { abs(Int($0) - 128) > 4 })
        XCTAssertTrue(samples[4_000..<5_600].allSatisfy { abs(Int($0) - 128) <= 1 })
        XCTAssertTrue(samples[7_200..<8_800].contains { abs(Int($0) - 128) > 4 })

        let previousMP3 = try Data(contentsOf: mp3)
        try Data(repeating: 0, count: 512).write(to: second)
        XCTAssertThrowsError(try MP3Exporter.export(inputs: [system, microphone], to: mp3, executable: executable))
        XCTAssertEqual(try Data(contentsOf: mp3), previousMP3)
    }
}
