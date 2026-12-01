import AVFoundation
import CoreMedia
import Foundation

enum VoiceRecognitionError: LocalizedError {
  case invalidSelection, insufficientSpeech, invalidName, modelUnavailable, modelDownload, modelIntegrity

  var errorDescription: String? {
    switch self {
    case .invalidSelection: AppLanguage.localized("Select a passage with available audio.")
    case .insufficientSpeech: AppLanguage.localized("Choose at least two seconds of clear speech from one person.")
    case .invalidName: AppLanguage.localized("Enter a speaker name.")
    case .modelUnavailable: AppLanguage.localized("The voice model could not be opened. Try remembering the voice again.")
    case .modelDownload: AppLanguage.localized("The voice model could not be downloaded. Check your connection and try again.")
    case .modelIntegrity: AppLanguage.localized("The downloaded voice model could not be verified. Try again.")
    }
  }
}

/// Decodes only the chosen range. The same 16 kHz mono signal is used for listening and matching.
struct VoiceSample {
  static let rate = 16_000
  static let maximumDuration: TimeInterval = 12
  let samples: [Float]

  static func read(_ url: URL, start: TimeInterval, end: TimeInterval) async throws -> VoiceSample {
    guard start.isFinite, end.isFinite, start >= 0, end > start else { throw VoiceRecognitionError.invalidSelection }
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
      throw VoiceRecognitionError.invalidSelection
    }
    let duration = try await asset.load(.duration).seconds
    let seconds = min(duration - start, end - start, maximumDuration)
    guard seconds.isFinite, seconds > 0 else { throw VoiceRecognitionError.invalidSelection }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
    ])
    reader.timeRange = CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: Int32(rate)),
      duration: CMTime(seconds: seconds, preferredTimescale: Int32(rate)))
    guard reader.canAdd(output) else { throw VoiceRecognitionError.invalidSelection }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? VoiceRecognitionError.invalidSelection }
    var samples: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
      try Task.checkCancellation()
      guard let block = CMSampleBufferGetDataBuffer(buffer) else { throw VoiceRecognitionError.invalidSelection }
      let length = CMBlockBufferGetDataLength(block)
      if length == 0 { continue }
      guard length.isMultiple(of: MemoryLayout<Float>.size) else { throw VoiceRecognitionError.invalidSelection }
      var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
      let status = chunk.withUnsafeMutableBytes { bytes in
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
      }
      guard status == kCMBlockBufferNoErr else { throw VoiceRecognitionError.invalidSelection }
      samples.append(contentsOf: chunk)
    }
    guard reader.status == .completed, !samples.isEmpty else { throw reader.error ?? VoiceRecognitionError.invalidSelection }
    return VoiceSample(samples: samples)
  }

  /// Skip clipped short phrases, silence and almost-silent passages before asking the model.
  var hasEnoughAudio: Bool {
    guard samples.count >= 2 * Self.rate else { return false }
    let frame = Self.rate / 50
    var audible = 0
    for offset in stride(from: 0, through: samples.count - frame, by: frame) {
      let energy = samples[offset..<(offset + frame)].reduce(Float(0)) { $0 + $1 * $1 }
      if energy / Float(frame) > 0.000_004 { audible += 1 }
      if audible >= 50 { return true }
    }
    return false
  }

  func writeWAV(to url: URL) throws {
    var data = Data(capacity: 44 + samples.count * 2)
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let bytes = UInt32(samples.count * 2)
    data.append(contentsOf: "RIFF".utf8)
    append(UInt32(36) + bytes)
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(UInt32(Self.rate))
    append(UInt32(Self.rate * 2))
    append(UInt16(2))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(bytes)
    for value in samples {
      append(Int16((min(1, max(-1, value.isFinite ? value : 0)) * Float(Int16.max)).rounded()))
    }
    try data.write(to: url, options: [.atomic, .completeFileProtection])
  }
}
