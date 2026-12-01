import Foundation
import Testing

struct VoiceReferenceTests {
  /// A unit vector pointing mostly along `axis`, tilted toward `toward` by `tilt`.
  private func voice(_ axis: Int, toward other: Int = 1, tilt: Float = 0, dimensions: Int = 8) -> [Float] {
    var vector = [Float](repeating: 0, count: dimensions)
    vector[axis] = 1
    vector[other] += tilt
    return VoiceReference.normalized(vector)
  }

  @Test func sameVoiceIsMeOthersAreNot() {
    let me = voice(0)
    #expect(VoiceReference.isMe(voice(0, toward: 3, tilt: 0.5), reference: me))  // similarity ≈ 0.89
    #expect(!VoiceReference.isMe(voice(2), reference: me))
    #expect(!VoiceReference.isMe(voice(2, toward: 0, tilt: 0.5), reference: me))  // ≈ 0.45
  }

  @Test func adaptingNeedsEnoughClearlyMineSentences() {
    let enrolled = voice(0)
    let fewMine = Array(repeating: voice(0, toward: 1, tilt: 0.6), count: VoiceReference.adaptMinimum - 1)
    let others = Array(repeating: voice(4), count: 50)
    #expect(VoiceReference.adapted(enrolled, with: fewMine + others) == nil)
  }

  @Test func adaptingMovesTowardHowTheMicrophoneHearsTheUser() {
    let enrolled = voice(0)
    // Across the room the same voice sounds a little different (tilted toward axis 1).
    let heard = voice(0, toward: 1, tilt: 0.8)
    let candidates = Array(repeating: heard, count: 20) + Array(repeating: voice(5), count: 40)
    let adapted = try! #require(VoiceReference.adapted(enrolled, with: candidates))
    #expect(VoiceReference.similarity(adapted, heard) > VoiceReference.similarity(enrolled, heard))
    #expect(VoiceReference.similarity(adapted, enrolled) > 0.9)
    // Other people's voices do not leak in.
    #expect(abs(VoiceReference.similarity(adapted, voice(5))) < 0.01)
  }

}

struct SummarySpeakerTests {
  private let start = Date(timeIntervalSince1970: 1_793_786_400)

  private func sentence(_ channel: AudioChannel, _ speaker: Speaker, name: String? = nil) -> Sentence {
    Sentence(
      id: 1, start: start, end: start.addingTimeInterval(3), channel: channel, speaker: speaker,
      source: "", text: "把权限写进文档。", speakerName: name)
  }

  @Test func unknownVoiceIsNotTheUser() {
    let lines = [
      sentence(.microphone, .me), sentence(.microphone, .other),
      sentence(.microphone, .other, name: "说话人 2"), sentence(.remote, .me),
    ]
    let labels = SummaryMaterial.forSummary(lines, knowsMyVoice: false).map(\.speakerLabel)
    #expect(labels == ["现场", "他人", "说话人 2", "我"])
    #expect(SummaryMaterial.numbered(SummaryMaterial.forSummary(lines, knowsMyVoice: false)).contains("现场：把权限写进文档"))
  }

  @Test func knownVoiceKeepsMe() {
    let lines = [sentence(.microphone, .me), sentence(.microphone, .other)]
    #expect(SummaryMaterial.forSummary(lines, knowsMyVoice: true).map(\.speakerLabel) == ["我", "他人"])
  }
}

@MainActor
struct SpeakerLabelTests {
  @Test func selectedSentencesSurviveReopenAndReruns() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try Store(directory: folder)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let ids = (0..<4).map { index in
      let time = start.addingTimeInterval(Double(index) * 5)
      let id = store.insertSentence(start: time, end: time.addingTimeInterval(3), channel: .microphone, speaker: .other, source: "Mac 麦克风", text: "对话")
      store.setSpeaker(id: id, speaker: .other, name: "说话人 2")
      return id
    }
    let person = UUID()
    store.proposeSpeaker(id: ids[1], personID: person)
    #expect(store.sentences(ids: [ids[1]])[0].speakerName == "说话人 2")
    store.rejectSpeaker(id: ids[1], personID: person)
    store.proposeSpeaker(id: ids[1], personID: person)
    try store.labelSpeakers(ids: [ids[0], ids[2]], name: "小林", editID: "1")
    store.setSpeaker(id: ids[0], speaker: .other, name: "说话人 3")
    let reopened = try Store(directory: folder)
    try reopened.labelSpeakers(ids: [ids[0]], name: "其他名字", editID: "1")
    let lines = reopened.sentences(ids: ids)
    #expect(lines.map(\.speakerName) == ["小林", "说话人 2", "小林", "说话人 2"])
    #expect(lines.map(\.manuallyLabeled) == [true, false, true, false])
    #expect(lines[1].candidateID == nil)
    #expect(lines[1].rejectedCandidates == [person])
    try reopened.labelSpeakers(ids: [ids[0]], name: nil)
    #expect(reopened.sentences(ids: [ids[0]]).first?.speakerLabel == "说话人 2")
    #expect(throws: (any Error).self) { try reopened.labelSpeakers(ids: [ids[3], -1], name: "错误", editID: "2") }
    #expect(reopened.sentences(ids: [ids[3]]).first?.manuallyLabeled == false)
    try reopened.labelSpeakers(ids: [ids[3]], name: "我", editID: "2")
    #expect(reopened.sentences(ids: [ids[3]]).first?.speaker == .me)
  }

  @Test func upgradesPreexistingNamedAndAnonymousSentences() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
      let old = try SQLiteDatabase(url: folder.appending(path: "library.sqlite"))
      try old.execute("""
        CREATE TABLE sentence (id INTEGER PRIMARY KEY, start REAL, end REAL, channel TEXT,
          speaker TEXT, source TEXT, text TEXT, speaker_name TEXT)
        """)
      try old.execute("INSERT INTO sentence VALUES (1,100,104,'microphone','other','Mac','内容','小林'), (2,105,109,'microphone','other','Mac','另一句','说话人 2')")
    }
    let upgraded = try Store(directory: folder)
    let rows = upgraded.sentences(ids: [1, 2])
    #expect(rows.map(\.manuallyLabeled) == [true, false])
    #expect(rows.map(\.speakerLabel) == ["小林", "说话人 2"])
    upgraded.setSpeaker(id: 1, speaker: .me, name: nil)
    try upgraded.labelSpeakers(ids: [2], name: "李先生")
    #expect(upgraded.sentences(ids: [1, 2]).map(\.speakerName) == ["小林", "李先生"])
  }

  @Test func audioOnlyRangeRemainsAfterAudioRetentionAndHidesWithPrivateTime() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try Store(directory: folder)
    let interval = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 4)
    let excerpt = VoiceExcerpt(interval: interval, channel: .remote, source: "iPhone")
    let mark = VoiceRangeLabel(id: UUID(), excerpt: excerpt, name: "林")
    try store.saveVoiceRange(mark)
    let reopened = try Store(directory: folder)
    #expect(reopened.voiceRangeLabels(in: interval) == [mark])
    reopened.addMark(.privateRange, start: interval.start, end: interval.end)
    #expect(reopened.voiceRangeLabels(in: interval).isEmpty)
    #expect(throws: (any Error).self) { try reopened.saveVoiceRange(mark) }
    reopened.purge(interval)
    reopened.removeMarks(.privateRange, overlapping: interval)
    #expect(reopened.voiceRangeLabels(in: interval).isEmpty)
  }
}
