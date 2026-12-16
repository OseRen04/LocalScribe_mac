import AVFoundation
import Foundation
import XCTest
@testable import LocalScribe

/// Tests inject PCM instead of requesting access to a real microphone or display.
final class SystemAudioTapTests: XCTestCase {
    private enum TestError: Error { case denied, storage }

    private final class Input: WholeMacInput {
        var denied = false
        var starts = 0
        var stops = 0
        var send: ((AVAudioPCMBuffer, Double?) -> Void)?

        func start(onFailure: @escaping (String) -> Void) async throws {
            starts += 1
            if denied { throw TestError.denied }
        }

        func receive(_ callback: @escaping (AVAudioPCMBuffer, Double?) -> Void) {
            send = callback
        }

        func stop() {
            stops += 1
            send = nil
        }
    }

    func testOnlyExplicitLegacyOrPerAppTargetsUseScreenCapture() {
        XCTAssertFalse(CaptureTarget.mac.usesScreenCaptureKit)
        XCTAssertTrue(CaptureTarget.legacyMac.usesScreenCaptureKit)
        XCTAssertTrue(CaptureTarget.application(42).usesScreenCaptureKit)
        XCTAssertEqual(CaptureTarget.application(42).applicationID, 42)
    }

    func testBorrowedBuffersAreCopiedForBothStereoLayouts() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                     channels: 2, interleaved: interleaved))
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
            input.frameLength = 32
            let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
            for i in source.indices {
                memset(try XCTUnwrap(source[i].mData), Int32(i + 1), Int(source[i].mDataByteSize))
            }
            let copy = try XCTUnwrap(SystemAudioTap.copyInput(input.audioBufferList, format: format))
            let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            XCTAssertEqual(copy.frameLength, 32)
            XCTAssertEqual(source.count, output.count)
            for i in source.indices {
                memset(try XCTUnwrap(source[i].mData), 0, Int(source[i].mDataByteSize))
                let bytes = try XCTUnwrap(output[i].mData).assumingMemoryBound(to: UInt8.self)
                XCTAssertEqual(bytes[Int(output[i].mDataByteSize) - 1], UInt8(i + 1))
            }
        }
    }

    @MainActor
    func testDenialDoesNotCreateHistoryAndFailedStorageReleasesTap() async throws {
        let input = Input()
        let service = AudioCaptureService(makeSystemTap: { input })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        input.denied = true
        do {
            try await service.start(directory: directory, target: .mac, includeMicrophone: false) {
                XCTFail("A permission failure must not create a session")
            }
            XCTFail("Expected permission failure")
        } catch TestError.denied {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        input.denied = false
        do {
            try await service.start(directory: directory, target: .mac, includeMicrophone: false) {
                throw TestError.storage
            }
            XCTFail("Expected storage failure")
        } catch TestError.storage {}
        XCTAssertEqual(input.starts, 2)
        XCTAssertEqual(input.stops, 1)
    }

    @MainActor
    func testAudioOnlyRouteWritesContinuousWAVAndOptionalMP3WithoutBackup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root)
        let input = Input()
        let service = AudioCaptureService(makeSystemTap: { input })
        let model = AppModel(store: store)
        XCTAssertEqual(model.target, .mac)
        var session = RecordingSession(id: UUID(), title: "テスト", createdAt: Date(), durationSeconds: 0,
                                       captureTarget: model.selectedTargetName, includesMicrophone: false,
                                       status: .recording, tracks: [], warnings: [], lastError: nil)
        let dir = store.directory(for: session.id)
        try await service.start(directory: dir, target: model.target, includeMicrophone: false) {
            try store.save(session)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        pcm.frameLength = 12_000
        let data = try XCTUnwrap(pcm.floatChannelData)
        for i in 0..<12_000 {
            let value = Float(sin(Double(i) / 11)) * 0.2
            data[0][i] = value
            data[1][i] = value
        }
        let emit = try XCTUnwrap(input.send)
        emit(pcm, nil)
        let result = try await service.stop()
        let repeated = try await service.stop()
        XCTAssertEqual(input.stops, 1)
        XCTAssertEqual(result.tracks.map(\.source), ["system"])
        XCTAssertEqual(repeated.tracks.map(\.url), result.tracks.map(\.url))
        let main = try AVAudioFile(forReading: dir.appendingPathComponent("system.wav"))
        XCTAssertGreaterThan(main.length, 0)
        XCTAssertNil(session.backupPath)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       ["session.json", "system.wav"])
        session.status = .recorded
        session.tracks = store.recoverTracks(for: session.id)
        XCTAssertEqual(try store.mp3Inputs(for: session).count, 1)
        if let executable = AppPaths.ffmpeg {
            let saved = await model.saveAutomaticMP3(session, directory: dir, executable: executable)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(saved.savedMP3Path)))
        }
    }
}
