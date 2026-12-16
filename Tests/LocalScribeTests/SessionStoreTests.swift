import AVFoundation
import Foundation
import XCTest
@testable import LocalScribe

final class SessionStoreTests: XCTestCase {
    // Keep all tests inside a disposable directory, even when the app's library exists.
    private func makeStore() throws -> SessionStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let trash = folder.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        return SessionStore(root: folder.appendingPathComponent("Recordings")) { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
    }

    private func addSession(to store: SessionStore, time: TimeInterval = 0) throws -> RecordingSession {
        let tracks = ["system", "microphone"].map {
            SessionTrack(source: $0, filename: "\($0).wav", offsetSeconds: 0, durationSeconds: 1)
        }
        let session = RecordingSession(
            id: UUID(), title: "録音", createdAt: Date(timeIntervalSince1970: time),
            durationSeconds: 1, captureTarget: "Mac全体", includesMicrophone: true, status: .completed,
            tracks: tracks, warnings: [], lastError: nil
        )
        try store.save(session)
        let directory = store.directory(for: session.id)
        try Data(session.id.uuidString.utf8).write(to: directory.appendingPathComponent("transcript.txt"))
        for track in tracks {
            try Data(track.source.utf8).write(to: directory.appendingPathComponent(track.filename))
        }
        return session
    }

    @MainActor
    func testAutomaticMP3CanBeRetriedWithoutTranscriptOrLosingWAVs() async throws {
        let store = try makeStore()
        var session = try addSession(to: store)
        session.status = .recorded
        session.title = "テスト01"
        let dir = store.directory(for: session.id)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("transcript.txt"))
        try store.save(session)
        let model = AppModel(store: store)
        let failed = await model.saveAutomaticMP3(session, directory: dir, executable: nil)
        XCTAssertNil(failed.savedMP3Path)
        XCTAssertFalse(failed.warnings.isEmpty)
        XCTAssertEqual(failed.status, .recorded)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(try store.mp3Inputs(for: failed).count, 2)
        guard let executable = AppPaths.ffmpeg else { throw XCTSkip("FFmpeg 未導入") }
        for track in session.tracks {
            try autoreleasepool {
                let file = try AVAudioFile(forWriting: dir.appendingPathComponent(track.filename),
                                           settings: AudioTrackFormat.wavSettings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
                buffer.frameLength = 16_000
                let data = try XCTUnwrap(buffer.floatChannelData?[0])
                for i in 0..<16_000 { data[i] = Float(sin(Double(i) / 7)) * 0.1 }
                try file.write(from: buffer)
            }
        }
        let saved = await model.saveAutomaticMP3(session, directory: dir, executable: executable)
        XCTAssertTrue(saved.warnings.isEmpty, "\(saved.warnings)")
        XCTAssertEqual(saved.savedMP3Path, dir.appendingPathComponent("テスト01.mp3").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(saved.savedMP3Path)))
        XCTAssertEqual(try store.mp3Inputs(for: saved).count, 2)
        try store.save(saved)
        XCTAssertEqual(try store.load().sessions.first?.savedMP3Path, saved.savedMP3Path)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor
    func testTrashChangesSelectionOnlyWhenNecessaryAndClearsLastTranscript() async throws {
        let store = try makeStore()
        let first = try addSession(to: store, time: 10)
        let middle = try addSession(to: store, time: 5)
        let last = try addSession(to: store)
        let model = AppModel(store: store)
        XCTAssertEqual(model.selectedSessionID, first.id)
        model.trashRecording(id: middle.id)
        XCTAssertEqual(model.selectedSessionID, first.id)
        XCTAssertEqual(model.transcript, first.id.uuidString)
        let removed = store.root.deletingLastPathComponent().appendingPathComponent("Trash/\(middle.id.uuidString)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: removed.path).sorted(),
                       ["microphone.wav", "session.json", "system.wav", "transcript.txt"])
        XCTAssertEqual(try store.load().sessions.map(\.id), [first.id, last.id])
        model.trashRecording(id: first.id)
        XCTAssertEqual(model.selectedSessionID, last.id)
        XCTAssertEqual(model.transcript, last.id.uuidString)
        model.trashRecording(id: last.id)
        XCTAssertNil(model.selectedSessionID)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertTrue(model.transcript.isEmpty)
        XCTAssertTrue(try store.load().sessions.isEmpty)
    }

    @MainActor
    func testTrashFailureLeavesLibraryAndSelectionIntact() async throws {
        let store = try makeStore()
        let session = try addSession(to: store)
        let failing = SessionStore(root: store.root) { _ in throw CocoaError(.fileWriteNoPermission) }
        let model = AppModel(store: failing)
        model.trashRecording(id: session.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.selectedSessionID, session.id)
        XCTAssertEqual(model.transcript, session.id.uuidString)
        XCTAssertEqual(model.sessions, [session])
        XCTAssertEqual(try store.load().sessions, [session])
    }

    func testTrashRejectsSwappedMetadataAndLinkedFolder() throws {
        let store = try makeStore()
        let target = try addSession(to: store)
        let other = try addSession(to: store)
        let folder = store.directory(for: target.id)
        let otherFolder = store.directory(for: other.id)
        try Data(contentsOf: otherFolder.appendingPathComponent("session.json"))
            .write(to: folder.appendingPathComponent("session.json"))
        XCTAssertThrowsError(try store.trash(target.id))
        try store.save(target)
        let original = store.root.deletingLastPathComponent().appendingPathComponent("original")
        try FileManager.default.moveItem(at: folder, to: original)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: original)
        XCTAssertThrowsError(try store.trash(target.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try store.load().sessions, [other])
    }

    func testMP3TrackChoiceNeverSilentlyLosesASource() throws {
        let store = try makeStore()
        var session = try addSession(to: store)
        session.tracks[1].offsetSeconds = 0.4
        let both = try store.mp3Inputs(for: session)
        XCTAssertEqual(both.map { $0.url.lastPathComponent }, ["system.wav", "microphone.wav"])
        XCTAssertEqual(both.map(\.offsetSeconds), [0, 0.4])
        try FileManager.default.removeItem(at: both[0].url)
        XCTAssertThrowsError(try store.mp3Inputs(for: session))
        XCTAssertThrowsError(try store.mp3Inputs(for: session, source: "system"))
        XCTAssertEqual(try store.mp3Inputs(for: session, source: "microphone").map(\.url), [both[1].url])
        try FileManager.default.createSymbolicLink(at: both[0].url, withDestinationURL: both[1].url)
        XCTAssertThrowsError(try store.mp3Inputs(for: session))
        session.tracks[0].filename = "../system.wav"
        XCTAssertThrowsError(try store.mp3Inputs(for: session))
    }
}
