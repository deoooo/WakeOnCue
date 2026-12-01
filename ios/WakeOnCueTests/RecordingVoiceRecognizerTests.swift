import AVFoundation
import Foundation
import XCTest

@testable import WakeOnCue

final class RecordingVoiceRecognizerTests: XCTestCase {
  /// A 44.1 kHz source with both silence and sound proves offsets survive resampling.
  func testSelectedAudioOnlyIsAuditionedAndShortOrSilentSpeechIsRejected() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
    let frames = 44_100 * 5
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = buffer.frameCapacity
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for i in 0..<frames {
      let wave = i < 88_200 ? Float.zero : sin(Float(i) * 0.1) * 0.2
      channels[0][i] = wave
      channels[1][i] = wave
    }
    do {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }
    let silent = try await VoiceSample.read(url, start: 0, end: 2)
    XCTAssertFalse(silent.hasEnoughAudio)
    let short = try await VoiceSample.read(url, start: 2, end: 2.5)
    XCTAssertFalse(short.hasEnoughAudio)
    let selected = try await VoiceSample.read(url, start: 2, end: 5)
    let clip = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: clip) }
    try selected.writeWAV(to: clip)
    let sample = try await VoiceSample.read(clip, start: 0, end: 10)
    XCTAssertEqual(Double(sample.samples.count) / 16_000, 3, accuracy: 0.03)
    XCTAssertTrue(sample.hasEnoughAudio)
  }

  /// Optional real-model regression. Set WAKEONCUE_SPEAKER_FIXTURES to a directory with the
  /// official CAM++ model named model.onnx and the three WAVs from the speaker-recongition-models
  /// release. CI can run the rest of the suite offline without downloading any voice assets.
  func testKnownVoiceAndDifferentSpeakerWithOfficialRecordings() async throws {
    guard let path = ProcessInfo.processInfo.environment["WAKEONCUE_SPEAKER_FIXTURES"] else {
      throw XCTSkip("Set WAKEONCUE_SPEAKER_FIXTURES to run the real-model fixture.")
    }
    let fixtures = URL(fileURLWithPath: path, isDirectory: true)
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = "com.deoooo.WakeOnCue.tests.\(UUID())"
    defer { try? KeychainStore.delete(service: service, account: "profiles") }
    let recognizer = RecordingVoiceRecognizer(root: root, keychainService: service)
    let model = await recognizer.modelURL
    try FileManager.default.copyItem(at: fixtures.appending(path: "model.onnx"), to: model)
    try await recognizer.remember(name: "Fangjun", audioURL: fixtures.appending(path: "fangjun-sr-2.wav"), start: 0, end: 5)
    let rememberedSample = try await recognizer.sampleURL(for: "Fangjun")
    let saved = try XCTUnwrap(rememberedSample)
    XCTAssertEqual(try saved.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    let reopened = RecordingVoiceRecognizer(root: root, keychainService: service)
    let matched = try await reopened.suggestion(audioURL: fixtures.appending(path: "fangjun-sr-1.wav"), start: 0, end: 3)
    let other = try await reopened.suggestion(audioURL: fixtures.appending(path: "leijun-sr-1.wav"), start: 0, end: 4)
    XCTAssertEqual(matched, "Fangjun")
    XCTAssertNil(other)
    try await reopened.forget(name: "Fangjun")
    let remaining = try await reopened.names()
    XCTAssertTrue(remaining.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    let afterForgetting = try await reopened.suggestion(audioURL: fixtures.appending(path: "fangjun-sr-1.wav"), start: 0, end: 3)
    XCTAssertNil(afterForgetting)
  }
}
