import Foundation
import OSLog
import WakeOnCueCore

/// Conversations synced from the paired Mac are kept as ordinary recordings on this iPhone, so
/// Review, Search, questions and playback work on them unchanged. See docs/sync-protocol.md.
enum MacConversation {
  /// Same key as `WatchRecordingImporter.sourceMetadataKey`.
  static let sourceKey = "source"
  /// `RecordingRecord.metadata["source"]` of a conversation from the Mac.
  static let sourceValue = "mac"
  static let conversationKey = "mac_conversation"
  static let dayKey = "mac_day"
  static let pairedMacKey = "mac_origin_id"
  static let localSpeakerMarksKey = "has_local_speaker_marks"
  static let digestKey = "mac_digest"
  static let audioDigestKey = "mac_audio_digest"
  static let sourcesKey = "mac_sources"
  /// How this iPhone laid out the transcript; a new layout rewrites conversations whose text is unchanged.
  static let formatKey = "mac_format"
  static let format = "3"
  /// Set on this iPhone's own recordings once the Mac's conversation includes them: they stop
  /// showing on their own.
  static let includedInKey = "included_in_mac_conversation"

  static func recordingID(for conversationID: String) -> String { "mac_\(conversationID)" }

  /// Pre-upgrade recordings have no origin field. Only the Mac paired at upgrade owns them.
  static func owner(of recording: RecordingRecord) -> String? {
    guard isFromMac(recording) else { return nil }
    return recording.metadata[pairedMacKey] ?? MacLibraryState.legacyMacID
  }

  static func isFromMac(_ recording: RecordingRecord) -> Bool {
    recording.metadata[MacConversation.sourceKey] == sourceValue
  }

  static func conversationID(of recording: RecordingRecord) -> String? {
    isFromMac(recording) ? recording.metadata[conversationKey] : nil
  }

  /// Whether Review, Search and questions list it: not when the Mac's version replaces it.
  static func isListed(_ recording: RecordingRecord) -> Bool {
    recording.metadata[includedInKey] == nil || recording.metadata[localSpeakerMarksKey] == "1"
  }

  /// This iPhone's recording ID for one the Mac names by the ID it was sent under.
  static func localRecordingID(_ device: SyncProtocol.DeviceRecording) -> String {
    guard device.source == "watch", let session = UUID(uuidString: device.recordingID) else {
      return device.recordingID
    }
    return WatchSessionSummary.recordingID(for: session)
  }
}

/// Where the Mac's audio is kept, chosen in Settings.
enum MacAudioPlacement: String, CaseIterable, Identifiable, Sendable {
  /// Downloaded to this iPhone and kept on the Mac.
  case both
  /// Left on the Mac; played from it while on the same network.
  case macOnly

  static let preferenceKey = "mac.audio-placement"
  var id: String { rawValue }

  static var current: MacAudioPlacement {
    get { MacAudioPlacement(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .both }
    set { UserDefaults.standard.set(newValue.rawValue, forKey: preferenceKey) }
  }
}

/// What this iPhone knows of the Mac's library, and edits waiting to go to it.
enum MacLibraryState {
  private struct File: Codable {
    var days: [String: String] = [:]
    var edits: [SyncProtocol.LibraryEdit] = []
  }

  private static let legacyOwnerKey = "mac.library.legacy-owner"

  static var legacyMacID: String? {
    let id = UserDefaults.standard.string(forKey: legacyOwnerKey)
    return id == "" ? nil : id
  }

  /// Capture the previous pairing before a change. An unpaired legacy library has no known owner.
  static func bindLegacyLibrary(to macID: String?) {
    guard UserDefaults.standard.object(forKey: legacyOwnerKey) == nil else { return }
    UserDefaults.standard.set(macID ?? "", forKey: legacyOwnerKey)
  }

  private static func url(for macID: String?) -> URL {
    let folder = URL.applicationSupportDirectory.appending(path: "MacLibrary", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let macID, macID != legacyMacID {
      return folder.appending(path: "state-\(SyncProtocol.digest(macID)).json")
    }
    return folder.appending(path: "state.json")
  }

  private static let lock = NSLock()

  private static func read(from url: URL) throws -> File {
    do {
      return try JSONDecoder.sync.decode(File.self, from: Data(contentsOf: url))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return File()
    }
  }

  private static func update(for macID: String?, _ change: (inout File) -> Void) {
    lock.withLock {
      let url = url(for: macID)
      guard var file = try? read(from: url) else { return }
      change(&file)
      if let data = try? JSONEncoder.sync.encode(file) { try? data.write(to: url, options: .atomic) }
    }
  }

  /// Day → digest of every day received.
  static func days(for macID: String?) -> [String: String] { lock.withLock { (try? read(from: url(for: macID)).days) ?? [:] } }

  static func setDigest(_ digest: String, day: String, macID: String?) { update(for: macID) { $0.days[day] = digest } }

  static func pendingEdits(for macID: String?) -> [SyncProtocol.LibraryEdit] {
    lock.withLock { (try? read(from: url(for: macID)).edits) ?? [] }
  }

  static func enqueue(_ kind: SyncProtocol.LibraryEdit.Kind, recording: RecordingRecord, value: String? = nil) {
    guard let conversationID = MacConversation.conversationID(of: recording) else { return }
    let edit = SyncProtocol.LibraryEdit(
      id: UUID().uuidString.lowercased(), conversationID: conversationID, start: recording.startedAt,
      end: recording.startedAt.addingTimeInterval(max(1, recording.duration)), kind: kind, value: value, madeAt: .now)
    update(for: MacConversation.owner(of: recording)) { file in
      // A newer rename replaces one not yet sent.
      if kind == .rename { file.edits.removeAll { $0.kind == .rename && $0.conversationID == conversationID } }
      file.edits.append(edit)
    }
  }

  static func enqueueSpeaker(recording: RecordingRecord, ids: [Int64], name: String?) throws {
    guard let conversationID = MacConversation.conversationID(of: recording), !ids.isEmpty else { return }
    let edit = SyncProtocol.LibraryEdit(
      id: UUID().uuidString.lowercased(), conversationID: conversationID, start: recording.startedAt,
      end: recording.startedAt.addingTimeInterval(max(1, recording.duration)), kind: .speaker,
      value: name, madeAt: .now, sentenceIDs: ids)
    let url = url(for: MacConversation.owner(of: recording))
    try lock.withLock {
      var file = try read(from: url)
      file.edits.append(edit)
      try JSONEncoder.sync.encode(file).write(to: url, options: [.atomic])
    }
  }

  static func removeEdits(ids: [String], macID: String?) {
    let sent = Set(ids)
    update(for: macID) { $0.edits.removeAll { sent.contains($0.id) } }
  }

  static func reset(for macID: String?) { update(for: macID) { $0 = File() } }

  /// When this iPhone lays out transcripts differently, every day is asked for again.
  static func refetchIfFormatChanged(for macID: String?) {
    let key = macID.map { "mac.library.format.\($0)" } ?? "mac.library.format"
    guard UserDefaults.standard.string(forKey: key) != MacConversation.format else { return }
    update(for: macID) { $0.days = [:] }
    UserDefaults.standard.set(MacConversation.format, forKey: key)
  }
}

/// Applies days received from the Mac to the recordings on this iPhone.
@MainActor
struct MacLibraryImporter {
  private static let logger = Logger(subsystem: "com.deoooo.WakeOnCue", category: "MacLibrary")
  /// Conversations this recent are summarized on this iPhone as soon as they arrive.
  static let summarizeWithin: TimeInterval = 3 * 86_400
  /// Audio is fetched once a conversation has been quiet this long.
  static let settleTime: TimeInterval = 10 * 60

  let store: RecordingStore
  let layout: RecordingFileLayout
  let library: RecordingLibraryService

  let annotations: RecordingAnnotationsService
  let pairedMacID: String?

  init(store: RecordingStore, layout: RecordingFileLayout, library: RecordingLibraryService,
       annotations: RecordingAnnotationsService? = nil, pairedMacID: String? = nil) {
    self.store = store
    self.layout = layout
    self.library = library
    self.annotations = annotations ?? RecordingAnnotationsService(fileLayout: layout)
    self.pairedMacID = pairedMacID
  }

  private func recordingID(for conversationID: String) async throws -> String {
    let legacy = MacConversation.recordingID(for: conversationID)
    guard let pairedMacID else { return legacy }
    // Preserve old URLs, files, and deletion tombstones when this was the original Mac.
    do {
      let record = try await store.recording(id: legacy)
      if MacConversation.owner(of: record) == pairedMacID { return legacy }
    } catch RecordingStoreError.notFound {
      if pairedMacID == MacLibraryState.legacyMacID { return legacy }
    }
    return "mac_\(SyncProtocol.digest(pairedMacID))_\(conversationID)"
  }

  /// Returns the recordings that should be summarized now.
  func apply(_ day: SyncProtocol.LibraryDay, language: AppLanguage) async throws -> [RecordingRecord] {
    var toSummarize: [RecordingRecord] = []
    var kept: Set<String> = []
    for conversation in day.conversations {
      let id = try await recordingID(for: conversation.id)
      kept.insert(id)
      if let recording = try await apply(conversation, recordingID: id, day: day.day, language: language),
        recording.startedAt > Date().addingTimeInterval(-Self.summarizeWithin)
      {
        toSummarize.append(recording)
      }
      for device in conversation.deviceRecordings {
        let local = MacConversation.localRecordingID(device)
        if let own = try? await store.recording(id: local), own.metadata[MacConversation.includedInKey] == nil {
          var values = [MacConversation.includedInKey: conversation.id]
          if !annotations.annotations(for: local).speakerMarks.isEmpty { values[MacConversation.localSpeakerMarksKey] = "1" }
          try await store.updateRecordingMetadata(recordingID: local, values: values)
        }
      }
    }
    // Gone from the Mac's day: deleted or made private there, or merged into another conversation.
    if let start = ConversationDay.start(day.day) {
      let interval = DateInterval(start: start, duration: 86_400 + 3_600)
      for recording in try await library.recordings(startedIn: interval, includingUnlisted: true)
      where MacConversation.isFromMac(recording) && MacConversation.owner(of: recording) == pairedMacID
        && recording.metadata[MacConversation.dayKey] == day.day
        && !kept.contains(recording.id)
      {
        try? await library.moveToTrash(recordingID: recording.id)
        try? await library.deletePermanently(recordingID: recording.id)
      }
    }
    MacLibraryState.setDigest(day.digest, day: day.day, macID: pairedMacID)
    return toSummarize
  }

  /// Creates or updates one conversation. Returns it when its text is new or changed.
  private func apply(
    _ conversation: SyncProtocol.LibraryConversation, recordingID: String, day: String, language: AppLanguage
  ) async throws -> RecordingRecord? {
    let duration = max(1, conversation.end.timeIntervalSince(conversation.start))
    var metadata = [
      MacConversation.sourceKey: MacConversation.sourceValue,
      MacConversation.conversationKey: conversation.id,
      MacConversation.dayKey: day,
      MacConversation.digestKey: conversation.digest,
      MacConversation.audioDigestKey: conversation.audioDigest ?? conversation.digest,
      MacConversation.sourcesKey: conversation.sources.joined(separator: ","),
      MacConversation.formatKey: MacConversation.format,
    ]
    metadata[MacConversation.pairedMacKey] = pairedMacID
    let existing: RecordingRecord?
    do {
      existing = try await store.recording(id: recordingID)
    } catch RecordingStoreError.notFound {
      // Deleted for good on this iPhone: the delete is on its way to the Mac.
      if try await store.wasPermanentlyDeleted(recordingID: recordingID) { return nil }
      existing = nil
    }
    if let existing {
      // In Recently Deleted here; the Mac has not applied the delete yet.
      if existing.isDeleted { return nil }
      guard existing.metadata[MacConversation.digestKey] != conversation.digest
        || existing.metadata[MacConversation.formatKey] != MacConversation.format
      else { return nil }
      try await store.updateDuration(recordingID: recordingID, duration: duration)
    } else {
      let recording = RecordingRecord(
        id: recordingID, createdAt: conversation.end, startedAt: conversation.start, status: .recording,
        localAudioPath: try layout.sourceAudioURL(recordingID: recordingID).path, uploadStatus: .pending,
        deviceModel: "Mac", appVersion: "mac", metadata: metadata.filter { $0.key != MacConversation.digestKey })
      try await store.createRecording(recording, createPayloadPath: "", enqueueUpload: false)
      try await store.completeLocally(recordingID: recordingID, duration: duration, endedAt: conversation.end)
    }
    if let title = conversation.title, (try? await store.recording(id: recordingID))?.resolvedTitle != title {
      _ = try await store.updateRecordingTitle(recordingID: recordingID, title: title)
    }
    let current = try await store.recording(id: recordingID)
    try writeTranscript(conversation, recording: current, language: language)
    try await store.updateRecordingMetadata(recordingID: recordingID, values: metadata)
    // Naming or correcting a sentence does not invalidate an offline copy of the same audio.
    if let existing, existing.metadata[MacConversation.audioDigestKey] != metadata[MacConversation.audioDigestKey],
      let audio = try? layout.downloadedAudioURL(recordingID: recordingID) {
      try? FileManager.default.removeItem(at: audio)
    }
    return try await store.recording(id: recordingID)
  }

  private func writeTranscript(
    _ conversation: SyncProtocol.LibraryConversation, recording: RecordingRecord, language: AppLanguage
  ) throws {
    let recordingID = recording.id
    // The conversation starts with its first sentence; its own `start` is only exact to the second.
    let origin = conversation.sentences.first?.start ?? conversation.start
    var sentences = conversation.sentences
    let hasManualProvenance = sentences.contains { $0.manual != nil }
    // A new edit may have arrived locally while a library pull was in flight.
    let pending = MacLibraryState.pendingEdits(for: pairedMacID).filter { $0.kind == .speaker && $0.conversationID == conversation.id }
    var overlays: [Int64: SyncProtocol.LibraryEdit] = [:]
    for edit in pending {
      for id in edit.sentenceIDs ?? [] { overlays[id] = edit }
    }
    // A legacy cached paragraph has no source IDs. Rebind an offline mark only when
    // its time bounds point to exactly one original utterance on this paired Mac.
    if hasManualProvenance, let pairedMacID,
      MacConversation.owner(of: recording) == pairedMacID,
      abs(recording.startedAt.timeIntervalSince(origin)) < 1 {
      let unbound = annotations.annotations(for: recording.id).speakerMarks.filter { $0.macSentenceIDs == nil }
      if !unbound.isEmpty {
        let byTime = Dictionary(grouping: sentences) { sentence in
          SpeakerTimeRange(startMS: max(0, Int(sentence.start.timeIntervalSince(origin) * 1000)),
                           endMS: max(0, Int(sentence.end.timeIntervalSince(origin) * 1000)))
        }
        for mark in unbound {
          let time = SpeakerTimeRange(startMS: mark.range.startMS, endMS: mark.range.endMS, channel: mark.range.channel)
          var matches = byTime[time] ?? []
          if let id = mark.range.macSentenceID { matches = matches.filter { $0.id == id } }
          if let point = mark.range.pointIdentity {
            matches = matches.filter { "mac_\($0.id)/\(SyncProtocol.digest($0.text))" == point }
          }
          guard matches.count == 1, let line = matches.first, overlays[line.id] == nil else { continue }
          if line.manual != true || line.name != mark.name {
            try MacLibraryState.enqueueSpeaker(recording: recording, ids: [line.id], name: mark.name)
            if let i = sentences.firstIndex(where: { $0.id == line.id }) {
              sentences[i].name = mark.name
              sentences[i].manual = true
            }
          }
        }
      }
    }
    for i in sentences.indices {
      if let edit = overlays[sentences[i].id] {
        sentences[i].name = edit.value
        sentences[i].manual = edit.value != nil || sentences[i].manual == true
      }
    }
    var manualMarks: [RecordingSpeakerMark] = []
    let events = Self.paragraphs(sentences).map { paragraph in
      let event = RealtimeTranscriptEvent(
        recordingID: recordingID, segmentID: "mac_\(paragraph[0].id)", revision: 1,
        startMilliseconds: max(0, Int(paragraph[0].start.timeIntervalSince(origin) * 1_000)),
        endMilliseconds: max(0, Int((paragraph.map(\.end).max() ?? paragraph[0].end).timeIntervalSince(origin) * 1_000)),
        text: paragraph.map(\.text).joined(), isFinal: true, speaker: Self.speaker(paragraph[0], language: language),
        macSentenceIDs: paragraph.map(\.id),
        macLines: paragraph.count > 1 ? paragraph.map {
          MacTranscriptLine(id: $0.id, startMS: max(0, Int($0.start.timeIntervalSince(origin) * 1000)),
            endMS: max(0, Int($0.end.timeIntervalSince(origin) * 1000)), text: $0.text)
        } : nil)
      if paragraph[0].manual == true, let name = paragraph[0].name {
        manualMarks += event.individualSentences.map {
          RecordingSpeakerMark(range: SpeakerTimeRange($0), name: name, macSentenceIDs: $0.macSentenceIDs)
        }
      }
      return event
    }
    if hasManualProvenance { try annotations.applyMacMarks(recordingID: recordingID, marks: manualMarks) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let url = try layout.transcriptURL(recordingID: recordingID)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(events).write(to: url, options: .atomic)
    try RecordingFileLayout.protect(url)
  }

  /// The Mac cuts speech at every punctuation mark, so "对，对。" is a sentence of its own. Reading
  /// is easier in paragraphs: the same speaker, barely pausing, up to about a minute.
  /// Half the pauses between the Mac's sentences are under 2 s and four in five under 5 s.
  static let paragraphPause: TimeInterval = 5
  static let paragraphLength: TimeInterval = 60
  static let paragraphCharacters = 160

  static func paragraphs(_ sentences: [SyncProtocol.LibrarySentence]) -> [[SyncProtocol.LibrarySentence]] {
    var result: [[SyncProtocol.LibrarySentence]] = []
    for sentence in sentences.sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
      if var last = result.last, let previous = last.last,
        previous.speaker == sentence.speaker, previous.name == sentence.name, previous.manual == sentence.manual,
        sentence.start.timeIntervalSince(max(previous.end, previous.start)) <= paragraphPause,
        sentence.end.timeIntervalSince(last[0].start) <= paragraphLength,
        last.reduce(0, { $0 + $1.text.count }) + sentence.text.count <= paragraphCharacters
      {
        last.append(sentence)
        result[result.count - 1] = last
      } else {
        result.append([sentence])
      }
    }
    return result
  }

  static func speaker(_ sentence: SyncProtocol.LibrarySentence, language: AppLanguage) -> RealtimeSpeaker? {
    // Confirmed names live in the annotations sidecar so an offline removal is visible immediately.
    if sentence.manual == true { return nil }
    if let name = sentence.name, !name.isEmpty {
      return RealtimeSpeaker(clusterID: "mac-\(name)", displayName: name)
    }
    if sentence.speaker == "me" {
      return RealtimeSpeaker(clusterID: "mac-me", personID: RealtimeSpeaker.selfPersonID, displayName: "Me")
    }
    return RealtimeSpeaker(clusterID: "mac-other", displayName: language.localized("Someone else"))
  }

  /// Mac conversations whose audio is not on this iPhone yet, newest first.
  func recordingsNeedingAudio(limit: Int = 50) async throws -> [RecordingRecord] {
    var found: [RecordingRecord] = []
    var offset = 0
    while found.count < limit {
      let page = try await store.recordings(limit: 200, offset: offset)
      // A conversation that may still be going on would be downloaded again with every sentence.
      let settled = Date().addingTimeInterval(-Self.settleTime)
      for recording in page where MacConversation.isFromMac(recording) && MacConversation.owner(of: recording) == pairedMacID
        && recording.startedAt.addingTimeInterval(recording.duration) < settled
      {
        guard let url = try? layout.downloadedAudioURL(recordingID: recording.id),
          !FileManager.default.fileExists(atPath: url.path)
        else { continue }
        found.append(recording)
      }
      if page.count < 200 { break }
      offset += 200
    }
    return Array(found.sorted { $0.startedAt > $1.startedAt }.prefix(limit))
  }
}

/// "yyyy-MM-dd" day keys in this iPhone's time zone.
enum ConversationDay {
  static func start(_ key: String) -> Date? {
    let parts = key.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
  }
}
