import Foundation
import WakeOnCueCore
import XCTest

@testable import WakeOnCue

final class RecordingAnnotationsTests: XCTestCase {
  @MainActor
  func testUnreadableAnnotationsAreNotOverwrittenByAnEdit() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "annotations-corrupt-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "recordings/rec-corrupt")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "annotations.json")
    let original = Data("unreadable existing annotations".utf8)
    try original.write(to: file)
    let service = RecordingAnnotationsService(rootDirectory: root)
    _ = service.annotations(for: "rec-corrupt")
    XCTAssertThrowsError(try service.addBookmark(recordingID: "rec-corrupt", position: 10))
    XCTAssertEqual(try Data(contentsOf: file), original)
  }

  @MainActor
  func testAnnotationsPersistAndCanBeReopened() throws {
    let root = FileManager.default.temporaryDirectory.appending(
      path: "recording-annotations-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: root) }
    let recordingID = "rec-persistence"

    let writer = RecordingAnnotationsService(rootDirectory: root)
    let bookmark = try writer.addBookmark(
      recordingID: recordingID,
      position: 125.75,
      title: "Decision"
    )
    try writer.setSpeakerAlias(
      recordingID: recordingID,
      clusterID: "speaker-1",
      alias: "Avery"
    )

    let reader = RecordingAnnotationsService(rootDirectory: root)
    let reopened = try reader.reload(recordingID: recordingID)

    XCTAssertEqual(reopened.bookmarks.count, 1)
    XCTAssertEqual(reopened.bookmarks.first?.id, bookmark.id)
    XCTAssertEqual(reopened.bookmarks.first?.position, 125.75)
    XCTAssertEqual(reopened.bookmarks.first?.title, "Decision")
    XCTAssertEqual(reopened.speakerAliases, ["speaker-1": "Avery"])
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath:
          root
          .appending(path: "recordings/\(recordingID)/annotations.json")
          .path
      )
    )
  }

  func testAliasChangesEffectiveRenderingAndBothExports() throws {
    let transcript = [
      segment(
        id: "one",
        start: 2_000,
        end: 4_500,
        text: "We should ship on Tuesday.",
        clusterID: "speaker-1",
        speakerName: "Speaker 1"
      )
    ]
    let aliases = ["speaker-1": "Avery"]

    XCTAssertEqual(effectiveSpeakerName(transcript[0].speaker, aliases: aliases), "Avery")
    XCTAssertEqual(
      RecordingTranscriptExporter.plainText(
        transcript: transcript,
        speakerAliases: aliases
      ),
      "[00:02] Avery: We should ship on Tuesday."
    )
    XCTAssertTrue(
      RecordingTranscriptExporter.srt(
        transcript: transcript,
        speakerAliases: aliases
      ).contains("Avery: We should ship on Tuesday.")
    )
    XCTAssertEqual(transcript[0].speaker?.displayName, "Speaker 1")
  }

  func testExportOmitsSpeakerLabelWhenTranscriptHasNone() {
    let segment = RealtimeTranscriptEvent(
      recordingID: "rec", segmentID: "s1", revision: 1, startMilliseconds: 1_000,
      endMilliseconds: 2_000, text: "Hello", isFinal: true, speaker: nil)
    XCTAssertEqual(
      RecordingTranscriptExporter.plainText(transcript: [segment], speakerAliases: [:]),
      "[00:01] Hello")
    XCTAssertTrue(
      RecordingTranscriptExporter.srt(transcript: [segment], speakerAliases: [:])
        .hasSuffix("\nHello"))
  }

  func testRecordingAliasWinsOverRecognizedSavedVoice() {
    let recognized = RealtimeSpeaker(clusterID: "speaker-1", personID: "p1", displayName: "Speaker 1")
    let anonymous = RealtimeSpeaker(clusterID: "speaker-2", displayName: "Speaker 2")
    let names = ["p1": "Avery"]

    XCTAssertEqual(effectiveSpeakerName(recognized, aliases: [:], personNames: names), "Avery")
    XCTAssertEqual(
      effectiveSpeakerName(recognized, aliases: ["speaker-1": "Morgan"], personNames: names),
      "Morgan")
    XCTAssertEqual(effectiveSpeakerName(anonymous, aliases: [:], personNames: names), "Speaker 2")
  }

  func testSRTSupportsHourLongTimestampsAndMultipleSpeakers() {
    let transcript = [
      segment(
        id: "later",
        start: 3_723_045,
        end: 3_725_900,
        text: "After the hour mark.",
        clusterID: "speaker-2",
        speakerName: "Speaker 2"
      ),
      segment(
        id: "earlier",
        start: 900,
        end: 2_100,
        text: "Opening note.",
        clusterID: "speaker-1",
        speakerName: "Speaker 1"
      ),
    ]

    let result = RecordingTranscriptExporter.srt(
      transcript: transcript,
      speakerAliases: ["speaker-1": "Avery", "speaker-2": "Morgan"]
    )

    XCTAssertEqual(
      result,
      """
      1
      00:00:00,900 --> 00:00:02,100
      Avery: Opening note.

      2
      01:02:03,045 --> 01:02:05,900
      Morgan: After the hour mark.
      """
    )
  }

  @MainActor
  func testOldRecordingCanBeMarkedAndRetranscribedWithoutRelabelingItsNeighbour() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "recordings/old")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let old = #"{"version":1,"bookmarks":[],"speakerAliases":{"s":"原来的别名"},"updatedAt":"2025-01-01T00:00:00Z"}"#
    try Data(old.utf8).write(to: directory.appending(path: "annotations.json"))
    let service = RecordingAnnotationsService(rootDirectory: root)
    let first = SpeakerTimeRange(startMS: 0, endMS: 4000)
    let next = SpeakerTimeRange(startMS: 4000, endMS: 7900)
    try service.setSpeakerMarks(recordingID: "old", ranges: [first], name: "林岚")
    try service.setSpeakerMarks(recordingID: "old", ranges: [next], name: "周店长")
    try service.rejectSpeaker(recordingID: "old", range: next, name: "林岚")
    let reopened = try RecordingAnnotationsService(rootDirectory: root).reload(recordingID: "old")
    XCTAssertEqual(reopened.speakerAliases["s"], "原来的别名")
    XCTAssertEqual(reopened.speakerMark(for: SpeakerTimeRange(startMS: 300, endMS: 3700))?.name, "林岚")
    XCTAssertNil(reopened.speakerMark(for: SpeakerTimeRange(startMS: 2000, endMS: 6000)))
    XCTAssertTrue(reopened.rejects("林岚", at: next))
    let segment = RealtimeTranscriptEvent(recordingID: "old", segmentID: "new-asr-id", revision: 2,
      startMilliseconds: 300, endMilliseconds: 3700, text: "好。", isFinal: true, speaker: nil)
    XCTAssertEqual(RecordingTranscriptExporter.plainText(transcript: [segment], speakerAliases: [:],
      speakerMarks: reopened.speakerMarks), "[00:00] 林岚: 好。")
    let trimmed = SpeakerTimeRange(startMS: 400, endMS: 3200)
    try service.setSpeakerMarks(recordingID: "old", ranges: [trimmed], name: "陈工", replacing: first)
    XCTAssertEqual(try service.reload(recordingID: "old").speakerMarks.map(\.range), [trimmed, next])
    XCTAssertThrowsError(try service.setSpeakerMarks(recordingID: "old", ranges: [.init(startMS: 1, endMS: 1)], name: "我"))
  }

  @MainActor
  func testCorrectionsReplaceShiftedAnchorsAndOnlySplitTheSelectedPartOfALongerMark() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = RecordingAnnotationsService(rootDirectory: root)
    let original = SpeakerTimeRange(startMS: 0, endMS: 4000)
    let shifted = SpeakerTimeRange(startMS: 300, endMS: 3700)
    try service.setSpeakerMarks(recordingID: "old", ranges: [original], name: "A")
    try service.setSpeakerMarks(recordingID: "old", ranges: [shifted], name: "B")
    XCTAssertEqual(service.annotations(for: "old").speakerMark(for: original)?.name, "B")
    let part = SpeakerTimeRange(startMS: 1000, endMS: 2000)
    try service.setSpeakerMarks(recordingID: "old", ranges: [part], name: nil)
    let marks = service.annotations(for: "old")
    XCTAssertNil(marks.speakerMark(for: part))
    XCTAssertEqual(marks.speakerMark(for: .init(startMS: 2100, endMS: 3600))?.name, "B")
  }

  @MainActor
  func testSimultaneousMacUtterancesKeepSeparateNamesAndSelections() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = RecordingAnnotationsService(rootDirectory: root)
    func range(_ id: Int64) -> SpeakerTimeRange {
      SpeakerTimeRange(RealtimeTranscriptEvent(recordingID: "mac", segmentID: "mac_\(id)", revision: 1,
        startMilliseconds: 300, endMilliseconds: 4400, text: "收到。", isFinal: true, speaker: nil, macSentenceIDs: [id]))
    }
    try service.setSpeakerMarks(recordingID: "mac", ranges: [range(7)], name: "林岚")
    XCTAssertNil(service.annotations(for: "mac").speakerMark(for: range(9)))
    try service.setSpeakerMarks(recordingID: "mac", ranges: [range(9)], name: "陈工")
    XCTAssertEqual(service.annotations(for: "mac").speakerMark(for: range(7))?.name, "林岚")
    try service.setSpeakerMarks(recordingID: "mac", ranges: [range(7)], name: nil)
    XCTAssertNil(service.annotations(for: "mac").speakerMark(for: range(7)))
    XCTAssertEqual(try service.reload(recordingID: "mac").speakerMark(for: range(9))?.name, "陈工")
  }

  @MainActor
  func testUntimedUtterancesAtSamePositionCanBeLabeledIndependently() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = RecordingAnnotationsService(rootDirectory: root)
    func utterance(_ id: String, _ words: String) -> SpeakerTimeRange {
      SpeakerTimeRange(RealtimeTranscriptEvent(recordingID: "old", segmentID: id, revision: 1,
        startMilliseconds: 0, endMilliseconds: 0, text: words, isFinal: true, speaker: nil))
    }
    try service.setSpeakerMarks(recordingID: "old", ranges: [utterance("1", "开会")], name: "林岚")
    let stored = try service.reload(recordingID: "old")
    XCTAssertEqual(stored.speakerMark(for: utterance("1", "开会"))?.name, "林岚")
    XCTAssertNil(stored.speakerMark(for: utterance("2", "散会")))
    XCTAssertNil(stored.speakerMark(for: utterance("1", "重转后换了段落")))
  }

  private func segment(
    id: String,
    start: Int,
    end: Int,
    text: String,
    clusterID: String,
    speakerName: String
  ) -> RealtimeTranscriptEvent {
    RealtimeTranscriptEvent(
      recordingID: "rec-test",
      segmentID: id,
      revision: 1,
      startMilliseconds: start,
      endMilliseconds: end,
      text: text,
      isFinal: true,
      speaker: RealtimeSpeaker(clusterID: clusterID, displayName: speakerName)
    )
  }
}
