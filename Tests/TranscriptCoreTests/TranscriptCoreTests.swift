import Foundation
import XCTest
@testable import TranscriptCore

final class TranscriptCoreTests: XCTestCase {
    func testWhisperMillisecondsAndJapaneseTextAndTrackOffset() throws {
        let json = """
        {
          "model": {"type":"small", "multilingual":true},
          "transcription": [
            {"timestamps":{"from":"00:00:00,120","to":"00:00:02,340"},
             "offsets":{"from":120,"to":2340},"text":"  会議を始めます。  "},
            {"offsets":{"from":2340,"to":3000},"text":" \\n "}
          ]
        }
        """
        let segments = try WhisperJSONParser.parse(Data(json.utf8), source: "system", offsetSeconds: 5.25)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].startSeconds, 5.37, accuracy: 0.000_001)
        XCTAssertEqual(segments[0].endSeconds, 7.59, accuracy: 0.000_001)
        XCTAssertEqual(segments[0].text, "会議を始めます。")
        XCTAssertEqual(segments[0].source, "system")
        XCTAssertEqual(segments[0].sourceLabel, "システム音声")
    }

    func testMissingTranscriptionFieldIsNotTreatedAsSilence() {
        XCTAssertThrowsError(try WhisperJSONParser.parse(Data("{}".utf8), source: "system"))
    }

    func testMalformedAndReversedTimestampsAreRejected() {
        let bad = #"{"transcription":[{"offsets":{"from":2000,"to":1000},"text":"hello"}]}"#
        XCTAssertThrowsError(try WhisperJSONParser.parse(Data(bad.utf8), source: "system")) { error in
            XCTAssertEqual(error as? TranscriptError, .invalidSegment(0))
        }
        let missing = #"{"transcription":[{"text":"hello"}]}"#
        XCTAssertThrowsError(try WhisperJSONParser.parse(Data(missing.utf8), source: "system"))
        let negative = #"{"transcription":[{"offsets":{"from":-1,"to":1},"text":"hello"}]}"#
        XCTAssertThrowsError(try WhisperJSONParser.parse(Data(negative.utf8), source: "system"))
    }

    func testInvalidTrackOffsetsAreRejected() {
        let empty = Data(#"{"transcription":[]}"#.utf8)
        for offset in [-0.1, Double.infinity, Double.nan] {
            XCTAssertThrowsError(try WhisperJSONParser.parse(empty, source: "system", offsetSeconds: offset))
        }
    }

    func testMergingKeepsOverlappingSourcesAndUsesAbsoluteTimeline() {
        let system = TranscriptSegment(startSeconds: 10, endSeconds: 15, text: "相手", source: "system")
        let microphone = TranscriptSegment(startSeconds: 9, endSeconds: 12, text: "自分", source: "microphone")
        let merged = TranscriptRenderer.merged([[system], [microphone]])
        XCTAssertEqual(merged, [microphone, system])
        XCTAssertEqual(merged[0].sourceLabel, "マイク")
        XCTAssertEqual(merged[1].startSeconds, 10)
        XCTAssertEqual(merged[0].endSeconds, 12)
    }

    func testTimestampRoundingCarriesAcrossSecondsAndHours() {
        XCTAssertEqual(TranscriptTimestamp.format(seconds: 3_661.234), "01:01:01.234")
        XCTAssertEqual(TranscriptTimestamp.format(seconds: 3_599.9996, separator: ","), "01:00:00,000")
        XCTAssertEqual(TranscriptTimestamp.format(seconds: 360_000), "100:00:00.000")
        XCTAssertEqual(TranscriptTimestamp.format(seconds: -5), "00:00:00.000")
        XCTAssertEqual(TranscriptTimestamp.format(seconds: .infinity), "00:00:00.000")
    }

    func testSRTAndJSONPreserveJapaneseAndMachineSourceIDs() throws {
        let segments = [TranscriptSegment(startSeconds: 3_600.25, endSeconds: 3_601.5,
                                          text: "こんにちは\n\n次の話題です。", source: "microphone")]
        let srt = TranscriptRenderer.srt(segments)
        XCTAssertEqual(srt, "1\n01:00:00,250 --> 01:00:01,500\n[マイク] こんにちは\n次の話題です。\n")
        let data = try TranscriptRenderer.json(segments)
        let document = try JSONDecoder().decode(TranscriptRenderer.TranscriptDocument.self, from: data)
        XCTAssertEqual(document.segments, segments)
        XCTAssertEqual(document.timestampUnit, "seconds")
        XCTAssertEqual(document.schemaVersion, 1)
    }

    func testEmptyResultIsValidAndClearlyMarked() throws {
        let parsed = try WhisperJSONParser.parse(Data(#"{"transcription":[]}"#.utf8), source: "system")
        XCTAssertTrue(parsed.isEmpty)
        XCTAssertEqual(TranscriptRenderer.srt(parsed), "")
        XCTAssertTrue(TranscriptRenderer.plainText(parsed).contains("発話はありません"))
    }
}
