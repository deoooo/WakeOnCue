import CryptoKit
import Foundation
import SherpaOnnxC

/// The same 3D-Speaker CAM++ model as on Mac. Only the public model is downloaded.
/// Names and vectors use the device-only Keychain. The selected example stays in a
/// protected, backup-excluded directory on this iPhone.
actor RecordingVoiceRecognizer {
  static let shared = RecordingVoiceRecognizer()
  private static let source = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx")!
  static let modelDigest = "53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b"

  private struct Profile: Codable {
    let name: String
    let vector: [Float]
    let sampleID: UUID
    let model: String
  }

  private let root: URL
  private let keychainService: String
  private var extractor: VoiceEmbeddingExtractor?
  private var download: Task<URL, Error>?
  private var enrollments: [String: UUID] = [:]
  private var sampleDirectory: URL { root.appending(path: "Samples", directoryHint: .isDirectory) }
  var modelURL: URL { root.appending(path: Self.modelDigest + ".onnx") }

  init(root: URL = URL.applicationSupportDirectory.appending(path: "RecordingVoices", directoryHint: .isDirectory),
       keychainService: String = "com.deoooo.WakeOnCue.ios.recording-voices") {
    self.root = root
    self.keychainService = keychainService
  }

  func names() throws -> [String] {
    let profiles = try loadProfiles()
    try cleanSamples(keeping: profiles)
    return profiles.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  func sampleURL(for name: String) throws -> URL? {
    guard let profile = try loadProfiles().first(where: { $0.name == name }) else { return nil }
    let url = sampleURL(profile.sampleID)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  func remember(name: String, audioURL: URL, start: TimeInterval, end: TimeInterval) async throws {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw VoiceRecognitionError.invalidName }
    let request = UUID()
    enrollments[name] = request
    defer { if enrollments[name] == request { enrollments.removeValue(forKey: name) } }
    let sample = try await VoiceSample.read(audioURL, start: start, end: end)
    guard sample.hasEnoughAudio else { throw VoiceRecognitionError.insufficientSpeech }
    let model = try await loadModel(allowDownload: true)
    try Task.checkCancellation()
    guard enrollments[name] == request else { throw CancellationError() }
    let vector = try model.embedding(sample.samples)

    var profiles = try loadProfiles()
    let previous = profiles.first { $0.name == name }
    profiles.removeAll { $0.name == name }
    let profile = Profile(name: name, vector: vector, sampleID: UUID(), model: Self.modelDigest)
    profiles.append(profile)
    try Self.prepare(sampleDirectory)
    let newSample = sampleURL(profile.sampleID)
    try sample.writeWAV(to: newSample)
    do {
      try save(profiles)
    } catch {
      try? FileManager.default.removeItem(at: newSample)
      throw error
    }
    if let previous { try? FileManager.default.removeItem(at: sampleURL(previous.sampleID)) }
  }

  func forget(name: String) throws {
    enrollments.removeValue(forKey: name)
    let profiles = try loadProfiles().filter { $0.name != name }
    try save(profiles)
    try cleanSamples(keeping: profiles)
  }

  func suggestion(audioURL: URL, start: TimeInterval, end: TimeInterval) async throws -> String? {
    guard end - start >= 2, !(try loadProfiles()).isEmpty else { return nil }
    let sample = try await VoiceSample.read(audioURL, start: start, end: end)
    guard sample.hasEnoughAudio else { return nil }
    let model = try await loadModel(allowDownload: false)
    try Task.checkCancellation()
    let vector = try model.embedding(sample.samples)
    // Re-read after awaits so a voice forgotten during decoding cannot be suggested.
    let scores = try loadProfiles().filter { $0.model == Self.modelDigest && $0.vector.count == vector.count }
      .map { ($0.name, zip($0.vector, vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }) }
      .sorted { $0.1 > $1.1 }
    guard let best = scores.first, best.1 >= 0.55,
          scores.count == 1 || best.1 - scores[1].1 >= 0.08 else { return nil }
    return best.0
  }

  private func loadProfiles() throws -> [Profile] {
    guard let json = try KeychainStore.read(service: keychainService, account: "profiles") else { return [] }
    return try JSONDecoder().decode([Profile].self, from: Data(json.utf8))
  }

  private func save(_ profiles: [Profile]) throws {
    if profiles.isEmpty {
      try KeychainStore.delete(service: keychainService, account: "profiles")
    } else {
      let data = try JSONEncoder().encode(profiles)
      try KeychainStore.save(String(decoding: data, as: UTF8.self), service: keychainService, account: "profiles")
    }
  }

  private func sampleURL(_ id: UUID) -> URL { sampleDirectory.appending(path: id.uuidString + ".wav") }

  private func cleanSamples(keeping profiles: [Profile]) throws {
    guard FileManager.default.fileExists(atPath: sampleDirectory.path) else { return }
    let keep = Set(profiles.map { sampleURL($0.sampleID).lastPathComponent })
    for file in try FileManager.default.contentsOfDirectory(at: sampleDirectory, includingPropertiesForKeys: nil)
    where file.pathExtension == "wav" && !keep.contains(file.lastPathComponent) {
      try FileManager.default.removeItem(at: file)
    }
  }

  private static func prepare(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
  }

  private func loadModel(allowDownload: Bool) async throws -> VoiceEmbeddingExtractor {
    if let extractor { return extractor }
    if !FileManager.default.fileExists(atPath: modelURL.path) {
      guard allowDownload else { throw VoiceRecognitionError.modelUnavailable }
      try Self.prepare(root)
      if let download {
        _ = try await download.value
      } else {
        let destination = modelURL
        let task = Task { try await Self.downloadModel(to: destination) }
        download = task
        defer { download = nil }
        _ = try await task.value
      }
    }
    if let extractor { return extractor }
    do {
      let opened = try VoiceEmbeddingExtractor(url: modelURL)
      extractor = opened
      return opened
    } catch {
      // An invalid cached file must not make every explicit retry reuse the same bad model.
      try? FileManager.default.removeItem(at: modelURL)
      throw error
    }
  }

  private static func downloadModel(to destination: URL) async throws -> URL {
    let (temporary, response): (URL, URLResponse)
    do { (temporary, response) = try await URLSession.shared.download(from: source) }
    catch { throw VoiceRecognitionError.modelDownload }
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw VoiceRecognitionError.modelDownload }
    let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
    guard data.count == 28_281_165, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == modelDigest
    else { throw VoiceRecognitionError.modelIntegrity }
    try data.write(to: destination, options: [.atomic, .completeFileProtection])
    return destination
  }
}

private final class VoiceEmbeddingExtractor {
  private let handle: OpaquePointer

  init(url: URL) throws {
    let extractor = url.path.withCString { path in
      "cpu".withCString { cpu in
        var config = SherpaOnnxSpeakerEmbeddingExtractorConfig(model: path, num_threads: 2, debug: 0, provider: cpu)
        return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
      }
    }
    guard let extractor else { throw VoiceRecognitionError.modelUnavailable }
    handle = extractor
  }

  deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(handle) }

  func embedding(_ samples: [Float]) throws -> [Float] {
    guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(handle) else { throw VoiceRecognitionError.modelUnavailable }
    defer { SherpaOnnxDestroyOnlineStream(stream) }
    samples.withUnsafeBufferPointer { SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(VoiceSample.rate), $0.baseAddress, Int32($0.count)) }
    SherpaOnnxOnlineStreamInputFinished(stream)
    guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(handle, stream) != 0,
          let values = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(handle, stream)
    else { throw VoiceRecognitionError.insufficientSpeech }
    defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(values) }
    let vector = UnsafeBufferPointer(start: values, count: Int(SherpaOnnxSpeakerEmbeddingExtractorDim(handle)))
    let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
    guard length.isFinite, length > 0 else { throw VoiceRecognitionError.insufficientSpeech }
    return vector.map { $0 / length }
  }
}
