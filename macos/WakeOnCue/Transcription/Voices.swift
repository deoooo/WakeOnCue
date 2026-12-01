@preconcurrency import AVFoundation
import Foundation
import Observation
import OSLog
import Security

/// A remembered person: a name and the average of their voice.
nonisolated struct Voiceprint: Codable, Identifiable, Hashable, Sendable {
  var id = UUID()
  var name: String
  var embedding: [Float]
  var samples: Int
  var lastHeard: Date
  var sampleExcerpt: VoiceExcerpt? = nil
}

/// Voiceprints in the login keychain, never in the library or anywhere else.
nonisolated enum VoiceprintKeychain {
  private static let service = (Bundle.main.bundleIdentifier ?? "com.deoooo.WakeOnCue.macos") + ".voiceprints"

  static func read<T: Decodable>(_ account: String, as type: T.Type) -> T? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  @discardableResult
  static func write<T: Encodable>(_ value: T?, _ account: String) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
    ]
    guard let value else {
      let status = SecItemDelete(query as CFDictionary)
      return status == errSecSuccess || status == errSecItemNotFound
    }
    guard let data = try? JSONEncoder().encode(value) else { return false }
    let changes = [kSecValueData as String: data]
    let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    if status == errSecSuccess { return true }
    guard status == errSecItemNotFound else { return false }
    var attributes = query
    attributes[kSecValueData as String] = data
    attributes[kSecAttrLabel as String] = "WakeOnCue 声纹"
    return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
  }
}

/// Who is speaking, from the voice. With the user's voiceprint, the microphone tells "我" from
/// "他人" by voice instead of by loudness. Others can be told apart as 说话人 1, 2… (nothing
/// kept) or, when the user turns on 记住声音 and names someone, recognized by name later.
/// Voiceprints live only in the keychain; one not heard for a year is deleted.
@Observable
final class Voices {
  private static let logger = Logger(subsystem: "com.deoooo.WakeOnCue.macos", category: "Voices")

  /// Cosine similarity needed to call a voice the user's, a remembered person's, or the same
  /// unnamed speaker as before. Checked against real recordings; see `calibrate`.
  static var meThreshold: Float { VoiceReference.meThreshold }
  static var personThreshold: Float = 0.55
  /// Wait this long after a sentence ends, so its audio is on disk.
  private static let settle: TimeInterval = 8

  /// sherpa-onnx's 3D-Speaker CAM++ model for Chinese and English, from its official release.
  nonisolated static let model = ReleaseFile(
    url: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx")!,
    bytes: 28_281_165,
    sha256: "53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b",
    folder: "speaker-models")

  nonisolated static var modelFile: URL {
    ASRModels.directory.appending(path: model.folder).appending(path: model.url.lastPathComponent)
  }

  enum ModelState: Equatable {
    case missing
    case downloading
    case ready
    case failed(String)
  }

  enum Enrollment: Equatable {
    case idle
    case listening(since: Date)
    case failed(String)
  }

  private(set) var modelState: ModelState = FileManager.default.fileExists(atPath: Voices.modelFile.path) ? .ready : .missing
  private(set) var enrollment: Enrollment = .idle
  private(set) var myVoice: [Float]? = VoiceprintKeychain.read("me", as: [Float].self)
  /// `myVoice` moved toward how this Mac's microphone hears the user; see `VoiceReference.adapted`.
  private(set) var myVoiceAdapted: [Float]? = VoiceprintKeychain.read("me-adapted", as: [Float].self)
  /// Re-checking the last days' sentences after the user's voice became known.
  private(set) var isRecheckingPast = false
  private(set) var people: [Voiceprint] = VoiceprintKeychain.read("people", as: [Voiceprint].self) ?? []
  /// After enrolling: how recent microphone sentences compare with the user's voice.
  private(set) var calibration: String?

  @ObservationIgnored private let store: Store
  @ObservationIgnored private let preferences: Preferences
  @ObservationIgnored private let models: ASRModels
  @ObservationIgnored private let recorder: Recorder
  @ObservationIgnored private var embedder: SpeakerEmbedder?
  @ObservationIgnored private var queue: [Sentence] = []
  /// Hours whose speakers changed; the summaries of these hours are redone.
  @ObservationIgnored var onSpeakersChanged: (([Date]) -> Void)?
  @ObservationIgnored private var running = false
  /// Unnamed speakers heard today, by label, for 区分说话人.
  @ObservationIgnored private var clustering = SpeakerClustering()
  @ObservationIgnored private var clusteringDay: Date?
  private(set) var checkingHour: Date?
  private(set) var previewing: VoiceExcerpt?
  @ObservationIgnored private var previewEngine: AVAudioEngine?
  @ObservationIgnored private var previewTask: Task<Void, Never>?
  @ObservationIgnored private var enrollmentAudio: EnrollmentBuffer?

  init(store: Store, preferences: Preferences, models: ASRModels, recorder: Recorder) {
    self.store = store
    self.preferences = preferences
    self.models = models
    self.recorder = recorder
  }

  /// What the user's voice is compared with: the enrolled voice, adapted when possible.
  var reference: [Float]? {
    if let myVoiceAdapted, myVoice != nil { return myVoiceAdapted }
    return myVoice
  }

  /// "我" means the user's voice, not just whatever the microphone heard.
  var knowsMyVoice: Bool { reference != nil }

  /// Anything to do with voices at all.
  var isActive: Bool {
    reference != nil || preferences.splitSpeakers || (preferences.rememberVoices && !people.isEmpty)
  }

  // MARK: Model

  /// Downloads the voice model (and the shared runtime) from the official releases.
  func prepareModel() async -> Bool {
    if modelState == .ready { return loadEmbedder() }
    guard modelState != .downloading else { return false }
    modelState = .downloading
    do {
      try await models.ensureRuntime()
      let downloader = Downloader(url: Self.model.url, resumeData: nil)
      guard case .finished(let location) = await downloader.run() else { throw downloader.error ?? URLError(.cannotLoadFromNetwork) }
      guard try ASRModels.sha256(of: location) == Self.model.sha256 else {
        try? FileManager.default.removeItem(at: location)
        throw URLError(.cannotDecodeContentData)
      }
      try FileManager.default.createDirectory(at: Self.modelFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: Self.modelFile)
      try FileManager.default.moveItem(at: location, to: Self.modelFile)
      modelState = .ready
    } catch {
      modelState = .failed("声纹模型下载失败：\(error.localizedDescription)")
      return false
    }
    return loadEmbedder()
  }

  @discardableResult
  private func loadEmbedder() -> Bool {
    if embedder != nil { return true }
    do {
      embedder = try SpeakerEmbedder(runtime: ASRModels.runtimeFolder, model: Self.modelFile)
      return true
    } catch {
      modelState = .failed(error.localizedDescription)
      return false
    }
  }

  // MARK: My voice

  /// "开始朗读": keeps the next microphone audio in memory, nowhere else.
  func startEnrollment() async {
    guard await prepareModel() else { return }
    guard recorder.isRecording else {
      enrollment = .failed("录音暂停时没法录入，请先继续录音")
      return
    }
    let buffer = EnrollmentBuffer()
    enrollmentAudio = buffer
    recorder.audioOut.setTap { channel, timed in
      guard channel == .microphone else { return }
      buffer.append(timed)
    }
    enrollment = .listening(since: .now)
  }

  /// "完成": averages 3-second windows of the reading into the user's voiceprint, then forgets the audio.
  func finishEnrollment() {
    recorder.audioOut.setTap(nil)
    let samples = enrollmentAudio?.take() ?? []
    enrollmentAudio = nil
    guard Double(samples.count) / 16_000 >= 10 else {
      enrollment = .failed("读的时间太短了，请读满 10 秒以上")
      return
    }
    guard let embedder else { return }
    let window = 3 * 16_000
    var vectors: [[Float]] = []
    var start = 0
    while start + window <= samples.count {
      if let vector = embedder.embedding(Array(samples[start..<(start + window)])) { vectors.append(vector) }
      start += window / 2
    }
    guard let voice = SpeakerEmbedder.mean(vectors) else {
      enrollment = .failed("没能从录音里提取声纹，请在安静的地方再试一次")
      return
    }
    myVoice = voice
    VoiceprintKeychain.write(voice, "me")
    myVoiceAdapted = nil
    VoiceprintKeychain.write([Float]?.none, "me-adapted")
    enrollment = .idle
    Task {
      await recheckPast(adapting: true)
      await calibrate()
    }
  }

  private func recentMicrophoneSentences(days: Double, limit: Int) -> [Sentence] {
    let interval = DateInterval(start: .now.addingTimeInterval(-days * 86_400), end: .now)
    return Array(store.sentences(in: interval)
      .filter { $0.channel == .microphone && $0.end.timeIntervalSince($0.start) >= VoiceReference.minimumSeconds }
      .suffix(limit))
  }

  /// Once the user's voice is known, checks the last week's microphone sentences again, so the
  /// summaries stop treating everyone in the room as the user. After enrolling, the voice is first
  /// adapted to these sentences. Changed hours are summarized again.
  func recheckPast(days: Double = 7, adapting: Bool = false) async {
    guard reference != nil, !isRecheckingPast, await prepareModel() else { return }
    isRecheckingPast = true
    defer { isRecheckingPast = false }
    let interval = DateInterval(start: .now.addingTimeInterval(-days * 86_400), end: .now.addingTimeInterval(-Self.settle))
    let sentences = store.sentences(in: interval).filter { $0.channel == .microphone }
    var embeddings: [Int64: [Float]] = [:]
    for sentence in sentences {
      if let embedding = await embedding(of: sentence) { embeddings[sentence.id] = embedding }
    }
    if adapting, let myVoice {
      let candidates = sentences
        .filter { $0.end.timeIntervalSince($0.start) >= VoiceReference.minimumSeconds }
        .compactMap { embeddings[$0.id] }
      if let adapted = VoiceReference.adapted(myVoice, with: candidates) {
        myVoiceAdapted = adapted
        VoiceprintKeychain.write(adapted, "me-adapted")
        Self.logger.notice("Adapted the enrolled voice to \(candidates.count) sentences")
      } else {
        Self.logger.notice("Adapting: too few of \(candidates.count) sentences close to the enrolled voice")
      }
    }
    var changed = Set<Date>()
    for sentence in sentences {
      guard let embedding = embeddings[sentence.id] else { continue }
      if classify(sentence, embedding: embedding) { changed.insert(Calendar.current.hourStart(sentence.start)) }
    }
    Self.logger.notice("Rechecked \(sentences.count) sentences, speakers changed in \(changed.count) hours")
    if !changed.isEmpty { onSpeakersChanged?(changed.sorted()) }
  }

  /// Compares the last 200 microphone sentences of two seconds or more with the user's voice,
  /// logs the spread, and says how many would count as "我" at the current threshold.
  func calibrate() async {
    guard myVoice != nil, let reference, await prepareModel() else { return }
    calibration = "正在用最近的录音检查…"
    var similarities: [Float] = []
    for sentence in recentMicrophoneSentences(days: 2, limit: 200) {
      if let embedding = await embedding(of: sentence) { similarities.append(VoiceReference.similarity(embedding, reference)) }
    }
    guard !similarities.isEmpty else {
      calibration = nil
      return
    }
    var buckets = [Int](repeating: 0, count: 10)
    for value in similarities { buckets[min(9, max(0, Int(value * 10)))] += 1 }
    let mine = similarities.filter { $0 >= Self.meThreshold }.count
    Self.logger.notice("Calibration: \(similarities.count) sentences, buckets \(buckets, privacy: .public), me at \(Self.meThreshold): \(mine)")
    calibration = "最近 \(similarities.count) 句里，约 \(mine * 100 / similarities.count)% 认成了你的声音，其余算作他人。"
  }

  func cancelEnrollment() {
    recorder.audioOut.setTap(nil)
    enrollmentAudio = nil
    enrollment = .idle
  }

  func forgetMyVoice() {
    myVoice = nil
    myVoiceAdapted = nil
    VoiceprintKeychain.write([Float]?.none, "me")
    VoiceprintKeychain.write([Float]?.none, "me-adapted")
  }

  // MARK: Remembered people

  /// Turning 记住声音 off deletes every voiceprint; names already in recordings stay.
  func setRemembering(_ on: Bool) {
    preferences.rememberVoices = on
    if !on {
      people = []
      VoiceprintKeychain.write([Voiceprint]?.none, "people")
    }
  }

  func forget(_ person: Voiceprint) {
    people.removeAll { $0.id == person.id }
    savePeople()
  }

  /// Removes voices not heard for a year, and settles the previous day's small speaker clusters.
  func cleanUp() {
    let cutoff = Date().addingTimeInterval(-365 * 86_400)
    if people.contains(where: { $0.lastHeard < cutoff }) {
      people.removeAll { $0.lastHeard < cutoff }
      savePeople()
    }
    let today = Calendar.current.startOfDay(for: .now)
    for day in clustering.days where day < today { consolidateClusters(day: day) }
  }

  private func savePeople() {
    VoiceprintKeychain.write(people, "people")
  }

  func candidate(for sentence: Sentence) -> Voiceprint? {
    guard preferences.rememberVoices, !sentence.manuallyLabeled, let id = sentence.candidateID else { return nil }
    return people.first { $0.id == id }
  }

  func label(_ sentences: [Sentence], name: String?) throws {
    try store.labelSpeakers(ids: sentences.map(\.id), name: name)
    if let name, let index = people.firstIndex(where: { $0.name == name }),
      sentences.contains(where: { $0.candidateID == people[index].id }) {
      people[index].lastHeard = .now
      savePeople()
    }
    onSpeakersChanged?(Set(sentences.map { Calendar.current.hourStart($0.start) }).sorted())
  }

  /// Labels have already been saved when this runs, so an unavailable model or audio cannot lose the edit.
  func remember(_ excerpt: VoiceExcerpt, as name: String) async -> String? {
    guard preferences.rememberVoices else { return "已保存名字。请开启「记住声音」后再添加样本。" }
    guard await prepareModel(), let embedder else { return "已保存名字。声音模型尚未就绪，未添加样本。" }
    let pcm = await samples(for: excerpt)
    guard let embedding = await Task.detached(priority: .utility, operation: { embedder.embedding(pcm) }).value else {
      return "已保存名字。这段原音不足以提取声纹，请选择较长的单人片段。"
    }
    guard preferences.rememberVoices, !Task.isCancelled, available(excerpt) else { return "已保存名字，未添加声音样本。" }
    var updated = people
    if let index = updated.firstIndex(where: { $0.name == name }) {
      let person = updated[index]
      if person.sampleExcerpt != excerpt {
        updated[index].embedding = SpeakerEmbedder.normalized(zip(person.embedding, embedding).map {
          ($0.0 * Float(person.samples) + $0.1) / Float(person.samples + 1)
        })
        updated[index].samples += 1
      }
      updated[index].sampleExcerpt = excerpt
      updated[index].lastHeard = .now
    } else {
      updated.append(Voiceprint(name: name, embedding: embedding, samples: 1, lastHeard: .now, sampleExcerpt: excerpt))
    }
    guard VoiceprintKeychain.write(updated, "people") else { return "已保存名字。钥匙串未能保存声音样本，请重试。" }
    people = updated
    let hour = Calendar.current.hourStart(excerpt.interval.start)
    Task { await findCandidates(in: DateInterval(start: hour, duration: 3_600)) }
    return nil
  }

  private func segments(for excerpt: VoiceExcerpt) -> [AudioSegment] {
    guard excerpt.interval.duration > 0, store.marks(overlapping: excerpt.interval).isEmpty else { return [] }
    return store.segments(overlapping: excerpt.interval).filter {
      $0.channel == excerpt.channel && ($0.channel == .microphone || $0.source == excerpt.source)
        && FileManager.default.fileExists(atPath: store.audioDirectory.appending(path: $0.path).path)
    }
  }

  func available(_ excerpt: VoiceExcerpt) -> Bool { !segments(for: excerpt).isEmpty }

  private func samples(for excerpt: VoiceExcerpt) async -> [Float] {
    let segments = segments(for: excerpt)
    let directory = store.audioDirectory
    let start = excerpt.interval.start
    let end = min(excerpt.interval.end, start.addingTimeInterval(30))
    return await Task.detached(priority: .utility) {
      Refiner.samples(from: segments, start: start, end: end, directory: directory)
    }.value
  }

  func stopPreview() {
    previewTask?.cancel()
    previewEngine?.stop()
    previewEngine = nil
    previewing = nil
  }

  func preview(_ excerpt: VoiceExcerpt) {
    let wasPlaying = previewing == excerpt
    stopPreview()
    guard !wasPlaying else { return }
    previewing = excerpt
    previewTask = Task {
      let pcm = await samples(for: excerpt)
      guard !Task.isCancelled, previewing == excerpt else { return }
      guard !pcm.isEmpty, available(excerpt),
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
        let samples = buffer.floatChannelData?[0] else { stopPreview(); return }
      buffer.frameLength = buffer.frameCapacity
      pcm.withUnsafeBufferPointer { samples.initialize(from: $0.baseAddress!, count: pcm.count) }
      let engine = AVAudioEngine()
      let node = AVAudioPlayerNode()
      engine.attach(node)
      engine.connect(node, to: engine.mainMixerNode, format: format)
      do { try engine.start() } catch { stopPreview(); return }
      previewEngine = engine
      node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak engine] _ in
        Task { @MainActor in
          if let self, self.previewEngine === engine { self.stopPreview() }
        }
      }
      node.play()
    }
  }

  func findCandidates(in interval: DateInterval) async {
    guard preferences.rememberVoices, !people.isEmpty, checkingHour == nil, await prepareModel() else { return }
    checkingHour = interval.start
    defer { checkingHour = nil }
    for sentence in store.sentences(in: interval) where !sentence.manuallyLabeled {
      guard preferences.rememberVoices, !Task.isCancelled else { return }
      if let embedding = await embedding(of: sentence) { suggest(sentence, embedding: embedding) }
    }
  }

  private func suggest(_ sentence: Sentence, embedding: [Float]) {
    guard preferences.rememberVoices, !people.isEmpty, !sentence.manuallyLabeled else { return }
    let matches = people.map { ($0, SpeakerEmbedder.similarity(embedding, $0.embedding)) }.sorted { $0.1 > $1.1 }
    let best = matches.first
    let candidate = best.flatMap { candidate -> UUID? in
      guard candidate.1 >= Self.personThreshold, candidate.1 - (matches.dropFirst().first?.1 ?? -1) >= 0.05,
        !sentence.rejectedCandidates.contains(candidate.0.id) else { return nil }
      return candidate.0.id
    }
    store.proposeSpeaker(id: sentence.id, personID: candidate)
  }

  // MARK: Recognition

  /// A new microphone sentence; its speaker is checked once its audio is on disk.
  func enqueue(_ sentence: Sentence) {
    guard isActive else { return }
    queue.append(sentence)
    guard !running else { return }
    running = true
    Task {
      while !queue.isEmpty {
        let next = queue.removeFirst()
        let wait = next.end.addingTimeInterval(Self.settle).timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        await identify(next)
      }
      running = false
    }
  }

  private func embedding(of sentence: Sentence) async -> [Float]? {
    guard let embedder else { return nil }
    let pcm = await samples(for: VoiceExcerpt(sentence))
    guard !pcm.isEmpty else { return nil }
    return await Task.detached(priority: .utility) { embedder.embedding(pcm) }.value
  }

  /// Sets the sentence's speaker from its voice. Returns whether it changed.
  @discardableResult
  private func identify(_ sentence: Sentence) async -> Bool {
    // A name the user gave stays; only 我 / 他人 / 说话人 N are worked out here.
    if sentence.manuallyLabeled { return false }
    guard reference != nil || preferences.splitSpeakers || preferences.rememberVoices || modelState == .ready else { return false }
    guard await prepareModel(), let embedding = await embedding(of: sentence) else { return false }
    return classify(sentence, embedding: embedding)
  }

  private func classify(_ sentence: Sentence, embedding: [Float]) -> Bool {
    if sentence.manuallyLabeled { return false }
    suggest(sentence, embedding: embedding)
    guard sentence.channel == .microphone else { return false }
    if let reference {
      if VoiceReference.isMe(embedding, reference: reference) { return set(sentence, .me, nil) }
    } else if sentence.speaker == .me {
      return false
    }
    let seconds = sentence.end.timeIntervalSince(sentence.start)
    let name = preferences.splitSpeakers
      ? cluster(embedding, day: Calendar.current.startOfDay(for: sentence.start), seconds: seconds) : nil
    return set(sentence, .other, name)
  }

  private func set(_ sentence: Sentence, _ speaker: Speaker, _ name: String?) -> Bool {
    guard sentence.speaker != speaker || sentence.speakerName != name else { return false }
    store.setSpeaker(id: sentence.id, speaker: speaker, name: name)
    return true
  }

  /// The day's unnamed speaker this voice belongs to, or a new 说话人 N.
  private func cluster(_ embedding: [Float], day: Date, seconds: TimeInterval) -> String? {
    if let clusteringDay, clusteringDay != day { consolidateClusters(day: clusteringDay) }
    clusteringDay = day
    return clustering.assign(embedding: embedding, day: day, seconds: seconds)
  }

  /// Merges the day's 1–2 sentence speakers into a nearby bigger speaker, or back to "他人", and
  /// asks for the affected hours' summaries again.
  private func consolidateClusters(day: Date) {
    let merges = clustering.consolidate(day: day)
    guard !merges.isEmpty else { return }
    let interval = DateInterval(start: day, duration: 86_400)
    let affected = store.sentences(in: interval).filter { sentence in
      merges.contains { $0.from == sentence.speakerName }
    }
    let hours = Set(affected.map { Calendar.current.hourStart($0.start) }).sorted()
    for merge in merges {
      if let to = merge.to {
        store.renameSpeaker(merge.from, to: to, in: interval)
      } else {
        store.revertSpeaker(name: merge.from, in: interval)
      }
    }
    if !hours.isEmpty { onSpeakersChanged?(hours) }
  }
}

/// Microphone audio kept in memory while the user reads for their voiceprint.
nonisolated final class EnrollmentBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [Float] = []

  func append(_ timed: TimedBuffer) {
    guard let data = timed.buffer.floatChannelData?[0] else { return }
    let chunk = Array(UnsafeBufferPointer(start: data, count: Int(timed.buffer.frameLength)))
    lock.withLock { if samples.count < 16_000 * 60 { samples += chunk } }
  }

  func take() -> [Float] {
    lock.withLock {
      defer { samples = [] }
      return samples
    }
  }
}
