import Foundation
import ScriptaCore
import ScriptaServices
import XCTest

final class TranscriptOverlapDeduperTests: XCTestCase {
    func testStripOverlapPrefix() {
        let prev = "you can basically see who are the most active users"
        let next = "who are the most active users who are the most active companies"
        let stripped = TranscriptOverlapDeduper.stripOverlapPrefix(previous: prev, next: next)
        XCTAssertEqual(stripped, "who are the most active companies")
    }

    func testCollapseInternalRepetition() {
        let text = "who are the most active users who are the most active users"
        let collapsed = TranscriptOverlapDeduper.collapseInternalRepetition(text)
        XCTAssertEqual(collapsed, "who are the most active users")
    }

    func testDedupeDropsEchoSegment() {
        let segments = [
            TranscriptSegment(start: 0, end: 4, text: "all the change logs written in GCS"),
            TranscriptSegment(start: 3.5, end: 7, text: "all the change logs written in GCS"),
            TranscriptSegment(start: 6.5, end: 10, text: "and then this is the UI on top of this"),
        ]
        let out = TranscriptOverlapDeduper.dedupe(segments)
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].text.lowercased().contains("gcs"))
        XCTAssertTrue(out[1].text.lowercased().contains("ui"))
    }

    func testDedupeStripsBoundaryRestate() {
        let segments = [
            TranscriptSegment(
                start: 1.0,
                end: 5.0,
                text: "you can basically see who are the most active users"
            ),
            TranscriptSegment(
                start: 4.2,
                end: 8.0,
                text: "who are the most active users who are the most active companies what changed"
            ),
        ]
        let out = TranscriptOverlapDeduper.dedupe(segments)
        XCTAssertEqual(out.count, 2)
        XCTAssertFalse(out[1].text.lowercased().hasPrefix("who are the most active users who"))
        XCTAssertTrue(out[1].text.lowercased().contains("companies"))
    }

    func testChunkOffsetsUseLongFileChunks() {
        // 30s chunk, 2s overlap → hop 28s
        let one = WhisperFileTranscriber.sampleRate * 30
        XCTAssertEqual(WhisperFileTranscriber.chunkOffsets(sampleCount: one), [0])

        let two = WhisperFileTranscriber.sampleRate * 50
        let hop = WhisperFileTranscriber.sampleRate * 28
        XCTAssertEqual(WhisperFileTranscriber.chunkOffsets(sampleCount: two), [0, hop])
    }
}
