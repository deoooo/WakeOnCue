import Foundation
import WakeOnCueCore
import XCTest

@testable import WakeOnCue

@MainActor
final class MacLibraryTests: XCTestCase {
  private var root: URL!
  private var layout: RecordingFileLayout!
  private var store: RecordingStore!
  private var library: RecordingLibraryService!
  private let legacyOwnerKey = "mac.library.legacy-owner"
  private var savedOwner: String?
  private let day = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-86_400)

  override func setUp() async throws {
    // These fixtures begin with the unpaired, pre-upgrade store regardless of simulator pairing.
    savedOwner = UserDefaults.standard.string(forKey: legacyOwnerKey)
    UserDefaults.standard.set("", forKey: legacyOwnerKey)
    root = FileManager.default.temporaryDirectory.appending(path: "mac-library-\(UUID())")
    layout = try RecordingFileLayout(root: root)
    store = try RecordingStore(databaseURL: layout.databaseURL)
    library = RecordingLibraryService(layout: layout, store: store, macOutboxRoot: root.appending(path: "outbox"))
    MacLibraryState.reset(for: nil)
  }

  override func tearDown() async throws {
    library = nil
    store = nil
    try? FileManager.default.removeItem(at: root)
    MacLibraryState.reset(for: nil)
    UserDefaults.standard.set(savedOwner, forKey: legacyOwnerKey)
  }

  private var dayKey: String {
    let parts = Calendar.current.dateComponents([.year, .month, .day], from: day)
    return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
  }

  private func conversation(_ id: String, at hour: Double, text: String, devices: [SyncProtocol.DeviceRecording] = []) -> SyncProtocol.LibraryConversation {
    let start = day.addingTimeInterval(hour * 3_600)
    return SyncProtocol.LibraryConversation(
      id: id, start: start, end: start.addingTimeInterval(120), sources: ["Mac"], title: nil, overview: nil,
      keyPoints: [], todos: [],
      sentences: [
        .init(id: 1, start: start, end: start.addingTimeInterval(5), speaker: "me", name: nil, text: text),
        .init(id: 2, start: start.addingTimeInterval(60), end: start.addingTimeInterval(120), speaker: "other", name: "小林", text: "好的"),
      ],
      deviceRecordings: devices, digest: "\(id)-\(text)")
  }

  private var importer: MacLibraryImporter { MacLibraryImporter(store: store, layout: layout, library: library) }

  func testDayBecomesRecordingsWithTranscriptAndHidesTheIPhonesOwnCopy() async throws {
    // This iPhone recorded the same talk and sent it to the Mac.
    let own = RecordingRecord(
      id: "rec_own", createdAt: day.addingTimeInterval(9 * 3_600), startedAt: day.addingTimeInterval(9 * 3_600),
      status: .recording, localAudioPath: try layout.sourceAudioURL(recordingID: "rec_own").path,
      deviceModel: "test", appVersion: "test")
    try await store.createRecording(own, createPayloadPath: "", enqueueUpload: false)
    try await store.completeLocally(recordingID: "rec_own", duration: 60)

    let first = SyncProtocol.LibraryDay(day: dayKey, digest: "d1", conversations: [
      conversation("c1", at: 9, text: "早上好", devices: [.init(source: "iphone", recordingID: "rec_own")]),
      conversation("c9", at: 14, text: "下午"),
    ])
    let changed = try await importer.apply(first, language: .simplifiedChinese)
    XCTAssertEqual(Set(changed.map(\.id)), ["mac_c1", "mac_c9"])
    XCTAssertEqual(MacLibraryState.days(for: nil)[dayKey], "d1")

    let listed = try await library.recordings(startedIn: DateInterval(start: day, duration: 86_400))
    XCTAssertEqual(listed.map(\.id), ["mac_c9", "mac_c1"], "The iPhone's own copy is no longer listed")
    let transcript = try JSONDecoder().decode(
      [RealtimeTranscriptEvent].self, from: Data(contentsOf: layout.transcriptURL(recordingID: "mac_c1")))
    XCTAssertEqual(transcript.map(\.text), ["早上好", "好的"], "Different speakers stay apart")
    XCTAssertEqual(transcript[1].startMilliseconds, 60_000)
    XCTAssertEqual(transcript[0].speaker?.personID, RealtimeSpeaker.selfPersonID)
    XCTAssertEqual(transcript[1].speaker?.displayName, "小林")

    // Unchanged digests change nothing; a changed one rewrites; a missing one is removed.
    let second = SyncProtocol.LibraryDay(day: dayKey, digest: "d2", conversations: [
      conversation("c1", at: 9, text: "早上好", devices: [.init(source: "iphone", recordingID: "rec_own")]),
    ])
    let again = try await importer.apply(second, language: .simplifiedChinese)
    XCTAssertTrue(again.isEmpty)
    let remaining = try await library.recordings(startedIn: DateInterval(start: day, duration: 86_400))
    XCTAssertEqual(remaining.map(\.id), ["mac_c1"])
    let gone = try await store.wasPermanentlyDeleted(recordingID: "mac_c9")
    XCTAssertTrue(gone)
  }

  func testDeletingOnTheIPhoneQueuesAnEditAndIsNotUndoneByTheNextDay() async throws {
    let day1 = SyncProtocol.LibraryDay(day: dayKey, digest: "d1", conversations: [conversation("c1", at: 9, text: "早")])
    _ = try await importer.apply(day1, language: .english)
    let recording = try await store.recording(id: "mac_c1")
    try await library.moveToTrash(recordingID: recording.id)
    MacLibraryState.enqueue(.delete, recording: recording)
    XCTAssertEqual(MacLibraryState.pendingEdits(for: nil).map(\.kind), [.delete])
    XCTAssertEqual(MacLibraryState.pendingEdits(for: nil).first?.conversationID, "c1")

    // The Mac has not applied the delete yet and sends the conversation again.
    let changed = try await importer.apply(
      SyncProtocol.LibraryDay(day: dayKey, digest: "d2", conversations: [conversation("c1", at: 9, text: "早，改")]),
      language: .english)
    XCTAssertTrue(changed.isEmpty)
    let stillDeleted = try await store.recording(id: "mac_c1").isDeleted
    XCTAssertTrue(stillDeleted)

    MacLibraryState.removeEdits(ids: MacLibraryState.pendingEdits(for: nil).map(\.id), macID: nil)
    XCTAssertTrue(MacLibraryState.pendingEdits(for: nil).isEmpty)
  }

  func testRenameReplacesOneNotYetSent() async throws {
    _ = try await importer.apply(
      SyncProtocol.LibraryDay(day: dayKey, digest: "d1", conversations: [conversation("c1", at: 9, text: "早")]),
      language: .english)
    let recording = try await store.recording(id: "mac_c1")
    MacLibraryState.enqueue(.rename, recording: recording, value: "一")
    MacLibraryState.enqueue(.rename, recording: recording, value: "二")
    XCTAssertEqual(MacLibraryState.pendingEdits(for: nil).map(\.value), ["二"])
  }

  func testConfirmedMacSpeakerAndPendingPhoneCorrectionSurvivePull() async throws {
    var c = conversation("c1", at: 9, text: "我们周五见")
    c.audioDigest = "same-original-audio"
    c.sentences[0].manual = true
    c.sentences[0].name = "周店长"
    let annotations = RecordingAnnotationsService(fileLayout: layout)
    let importer = MacLibraryImporter(store: store, layout: layout, library: library, annotations: annotations)
    _ = try await importer.apply(.init(day: dayKey, digest: "d1", conversations: [c]), language: .english)
    let recording = try await store.recording(id: "mac_c1")
    let cachedAudio = try layout.downloadedAudioURL(recordingID: recording.id)
    try Data("offline audio".utf8).write(to: cachedAudio)
    let range = SpeakerTimeRange(startMS: 0, endMS: 5000)
    XCTAssertEqual(annotations.annotations(for: recording.id).speakerMark(for: range)?.macSentenceIDs, [1])
    try MacLibraryState.enqueueSpeaker(recording: recording, ids: [1], name: "林岚")
    c.digest = "updated-while-offline"
    _ = try await importer.apply(.init(day: dayKey, digest: "d2", conversations: [c]), language: .english)
    XCTAssertEqual(annotations.annotations(for: recording.id).speakerMark(for: range)?.name, "林岚")
    MacLibraryState.removeEdits(ids: MacLibraryState.pendingEdits(for: nil).map(\.id), macID: nil)
    c.sentences[0].name = "陈工"
    c.digest = "later-mac-edit"
    _ = try await importer.apply(.init(day: dayKey, digest: "d3", conversations: [c]), language: .english)
    XCTAssertEqual(annotations.annotations(for: recording.id).speakerMark(for: range)?.name, "陈工")
    XCTAssertTrue(FileManager.default.fileExists(atPath: cachedAudio.path))
    c.audioDigest = "changed-private-audio-mask"
    c.digest = "privacy-update"
    _ = try await importer.apply(.init(day: dayKey, digest: "d4", conversations: [c]), language: .english)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cachedAudio.path))
  }

  func testMarkingOneSentenceInAReadingParagraphExportsOnlyThatSentenceWithItsName() async throws {
    var c = conversation("c1", at: 9, text: "我们先试用。")
    c.sentences[1] = .init(id: 2, start: c.start.addingTimeInterval(6), end: c.start.addingTimeInterval(9),
                           speaker: "me", name: nil, text: "周五见。")
    _ = try await importer.apply(.init(day: dayKey, digest: "d1", conversations: [c]), language: .english)
    let file = try layout.transcriptURL(recordingID: "mac_c1")
    let paragraphs = try JSONDecoder().decode([RealtimeTranscriptEvent].self, from: Data(contentsOf: file))
    XCTAssertEqual(paragraphs.count, 1)
    let lines = try XCTUnwrap(paragraphs.first).individualSentences
    XCTAssertEqual(lines.map(\.macSentenceIDs), [[1], [2]])
    let second = RecordingSpeakerMark(range: SpeakerTimeRange(lines[1]), name: "林岚", macSentenceIDs: [2])
    let result = RecordingTranscriptExporter.plainText(transcript: paragraphs, speakerAliases: [:], speakerMarks: [second])
    XCTAssertEqual(result, "[00:00] Me: 我们先试用。\n[00:06] 林岚: 周五见。")
  }

  func testChangingMacIsolatesIdenticalIDsAndKeepsTheOriginalEditsAndAudio() async throws {
    let firstID = UUID().uuidString
    let secondID = UUID().uuidString
    defer { MacLibraryState.reset(for: firstID); MacLibraryState.reset(for: secondID) }
    let first = MacLibraryImporter(store: store, layout: layout, library: library, pairedMacID: firstID)
    let second = MacLibraryImporter(store: store, layout: layout, library: library, pairedMacID: secondID)
    let dayA = SyncProtocol.LibraryDay(day: dayKey, digest: "day-A", conversations: [conversation("c1", at: 9, text: "A")])
    let dayB = SyncProtocol.LibraryDay(day: dayKey, digest: "day-B", conversations: [conversation("c1", at: 9, text: "B")])
    let firstResult = try await first.apply(dayA, language: .english)
    let recordingA = try XCTUnwrap(firstResult.first)
    try MacLibraryState.enqueueSpeaker(recording: recordingA, ids: [1], name: "甲")
    MacLibraryState.enqueue(.delete, recording: recordingA)
    let audio = try layout.downloadedAudioURL(recordingID: recordingA.id)
    try Data("A audio".utf8).write(to: audio)
    let secondResult = try await second.apply(dayB, language: .english)
    let recordingB = try XCTUnwrap(secondResult.first)
    XCTAssertNotEqual(recordingA.id, recordingB.id)
    XCTAssertEqual(MacLibraryState.pendingEdits(for: firstID).map(\.kind), [.speaker, .delete])
    XCTAssertTrue(MacLibraryState.pendingEdits(for: secondID).isEmpty)
    XCTAssertEqual(MacLibraryState.days(for: firstID)[dayKey], "day-A")
    XCTAssertEqual(MacLibraryState.days(for: secondID)[dayKey], "day-B")
    let bTranscription = try Data(contentsOf: layout.transcriptURL(recordingID: recordingB.id))
    XCTAssertFalse(String(decoding: bTranscription, as: UTF8.self).contains("甲"))
    let waiting = try await second.recordingsNeedingAudio()
    XCTAssertEqual(waiting.map(\.id), [recordingB.id])
    _ = try await second.apply(.init(day: dayKey, digest: "", conversations: []), language: .english)
    let retained = try await store.recording(id: recordingA.id)
    XCTAssertFalse(retained.isDeleted)
    XCTAssertEqual(try Data(contentsOf: audio), Data("A audio".utf8))
    let aTranscription = try Data(contentsOf: layout.transcriptURL(recordingID: recordingA.id))
    let aEvents = try JSONDecoder().decode([RealtimeTranscriptEvent].self, from: aTranscription)
    XCTAssertEqual(aEvents.first?.text, "A")
    XCTAssertFalse(MacLibraryState.pendingEdits(for: firstID).isEmpty)
  }

  func testUpgradeKeepsTheUnscopedIDQueueAndTombstonesWithThePreviouslyPairedMac() async throws {
    UserDefaults.standard.removeObject(forKey: legacyOwnerKey)
    let firstID = UUID().uuidString
    let secondID = UUID().uuidString
    defer { MacLibraryState.reset(for: secondID) }
    let contents = SyncProtocol.LibraryDay(day: dayKey, digest: "old-day", conversations: [conversation("c1", at: 9, text: "old")])
    _ = try await importer.apply(contents, language: .english)
    let old = try await store.recording(id: "mac_c1")
    MacLibraryState.enqueue(.rename, recording: old, value: "original title")
    MacLibraryState.bindLegacyLibrary(to: firstID)
    MacLibraryState.bindLegacyLibrary(to: secondID)
    XCTAssertEqual(MacConversation.owner(of: old), firstID)
    let second = MacLibraryImporter(store: store, layout: layout, library: library, pairedMacID: secondID)
    let secondResult = try await second.apply(contents, language: .english)
    let secondRecording = try XCTUnwrap(secondResult.first)
    XCTAssertNotEqual(secondRecording.id, old.id)
    XCTAssertTrue(MacLibraryState.pendingEdits(for: secondID).isEmpty)
    XCTAssertEqual(MacLibraryState.pendingEdits(for: firstID).map(\.value), ["original title"])
    let first = MacLibraryImporter(store: store, layout: layout, library: library, pairedMacID: firstID)
    _ = try await first.apply(contents, language: .english)
    let preserved = try await store.recording(id: old.id)
    XCTAssertEqual(preserved.id, old.id)
    try await library.moveToTrash(recordingID: old.id)
    try await library.deletePermanently(recordingID: old.id)
    _ = try await first.apply(contents, language: .english)
    let stillDeleted = try await store.wasPermanentlyDeleted(recordingID: old.id)
    XCTAssertTrue(stillDeleted)
    let untouched = try await store.recording(id: secondRecording.id)
    XCTAssertFalse(untouched.isDeleted)
  }

  func testOfflineRebindUsesOriginalIDWhenTwoSentencesHaveTheSameTimes() async throws {
    let macID = UUID().uuidString
    defer { MacLibraryState.reset(for: macID) }
    let annotations = RecordingAnnotationsService(fileLayout: layout)
    let scoped = MacLibraryImporter(store: store, layout: layout, library: library, annotations: annotations, pairedMacID: macID)
    var c = conversation("c1", at: 9, text: "A")
    c.sentences[1].start = c.sentences[0].start
    c.sentences[1].end = c.sentences[0].end
    c.sentences[0].manual = false
    c.sentences[1].manual = false
    let inserted = try await scoped.apply(.init(day: dayKey, digest: "original", conversations: [c]), language: .english)
    let recording = try XCTUnwrap(inserted.first)
    var range = SpeakerTimeRange(startMS: 0, endMS: 5000)
    range.macSentenceID = 2
    try annotations.setSpeakerMarks(recordingID: recording.id, ranges: [range], name: "乙")
    c.digest = "refresh"
    _ = try await scoped.apply(.init(day: dayKey, digest: "updated", conversations: [c]), language: .english)
    XCTAssertEqual(MacLibraryState.pendingEdits(for: macID).map(\.sentenceIDs), [[2]])
    XCTAssertEqual(annotations.annotations(for: recording.id).speakerMark(for: range)?.macSentenceIDs, [2])
  }

  func testConfirmedNamesComeOnlyFromTheRemovableAnnotation() {
    var line = conversation("c1", at: 9, text: "A").sentences[1]
    line.manual = true
    line.speaker = "me"
    XCTAssertNil(MacLibraryImporter.speaker(line, language: .english))
    line.manual = nil
    XCTAssertEqual(MacLibraryImporter.speaker(line, language: .english)?.displayName, line.name)
  }

  func testShortSentencesReadAsParagraphs() {
    let start = day.addingTimeInterval(9 * 3_600)
    func line(_ id: Int64, _ from: TimeInterval, _ to: TimeInterval, _ text: String, _ speaker: String = "me") -> SyncProtocol.LibrarySentence {
      .init(id: id, start: start.addingTimeInterval(from), end: start.addingTimeInterval(to), speaker: speaker, name: nil, text: text)
    }
    let groups = MacLibraryImporter.paragraphs([
      line(1, 0, 2, "你这个。"), line(2, 3, 5, "现在都有个老。"), line(3, 6, 8, "对，对。"),
      line(4, 20, 22, "年份。"),  // a long pause
      line(5, 23, 25, "可以。", "other"),  // someone else
      line(6, 26, 90, "很长很长的一段话"), line(7, 91, 93, "接着说"),  // past a minute
    ])
    XCTAssertEqual(groups.map { $0.map(\.id) }, [[1, 2, 3], [4], [5], [6], [7]])
  }

  func testWatchRecordingsAreNamedTheWayThisIPhoneImportedThem() {
    let session = UUID()
    XCTAssertEqual(
      MacConversation.localRecordingID(.init(source: "watch", recordingID: session.uuidString)),
      WatchSessionSummary.recordingID(for: session))
    XCTAssertEqual(MacConversation.localRecordingID(.init(source: "iphone", recordingID: "rec_1")), "rec_1")
  }
}
