import AVFoundation
import Foundation
import Observation
import UIKit
import WakeOnCueCore
import WidgetKit

/// The transcription and summary services that recordings are sent to.
@MainActor
struct RecordingProcessingServices {
  var canTranscribe: () -> Bool
  var transcribe: (_ audioURL: URL, _ recordingID: String) async throws -> [RealtimeTranscriptEvent]
  var supportsSpokenLanguage: () async -> Bool = { true }
  var canSummarize: () -> Bool
  var summarize: (_ transcript: [RealtimeTranscriptEvent], _ title: String?) async throws
    -> RecordingSummary

  /// Uses the services the user configured in Settings, otherwise Apple's on-device frameworks.
  static func configured(by settings: AppSettings) -> RecordingProcessingServices {
    RecordingProcessingServices(
      canTranscribe: { settings.activeSpeechEndpoint != nil || OnDeviceIntelligence.canTranscribe },
      transcribe: { audioURL, recordingID in
        if let endpoint = settings.activeSpeechEndpoint {
          return try await ThirdPartyTranscriber.transcribe(
            audioURL: audioURL,
            recordingID: recordingID,
            language: settings.spokenLanguage.recognitionCode,
            endpoint: endpoint
          )
        }
        return try await OnDeviceIntelligence.transcribe(
          audioURL: audioURL,
          recordingID: recordingID,
          spokenLanguage: settings.spokenLanguage
        )
      },
      supportsSpokenLanguage: {
        guard settings.activeSpeechEndpoint == nil else { return true }
        return await OnDeviceIntelligence.supports(spokenLanguage: settings.spokenLanguage)
      },
      canSummarize: {
        settings.activeLanguageModelProvider != nil || OnDeviceIntelligence.canSummarize
      },
      summarize: { transcript, title in
        if let provider = settings.activeLanguageModelProvider {
          return try await ThirdPartyIntelligence.summarize(
            transcript,
            title: title,
            language: AppLanguage.current,
            provider: provider
          )
        }
        return try await OnDeviceIntelligence.summarize(
          transcript,
          title: title,
          language: AppLanguage.current
        )
      }
    )
  }
}

@MainActor
@Observable
final class AppModel {
  private(set) var currentRecording: RecordingRecord?
  /// Forwards Watch and iPhone audio to the paired Mac.
  let macUploader = MacUploader()
  private(set) var lastFinishedRecording: RecordingRecord?
  private(set) var recentRecordings: [RecordingRecord] = []
  private(set) var currentSyncProgress = RecordingSyncProgress()
  private(set) var recentSyncProgress: [String: RecordingSyncProgress] = [:]
  private(set) var elapsed: TimeInterval = 0
  private(set) var microphonePermission = AVAudioApplication.shared.recordPermission
  private(set) var captureFeedback = RecordingCaptureFeedback.idle
  private(set) var isBusy = false
  private(set) var isSavingSettings = false
  private(set) var settingsStatusMessage: String?
  private(set) var settingsStatusIsError = false
  /// Recordings whose audio is being prepared, played, shared or transcribed, with how many
  /// such jobs each has; several can overlap.
  private var audioJobs: [String: Int] = [:]

  func isAudioBusy(_ recordingID: String) -> Bool { audioJobs[recordingID] != nil }

  private func beginAudioJob(_ recordingID: String) { audioJobs[recordingID, default: 0] += 1 }

  private func endAudioJob(_ recordingID: String) {
    guard let count = audioJobs[recordingID] else { return }
    audioJobs[recordingID] = count > 1 ? count - 1 : nil
  }
  private(set) var playingRecordingID: String?
  private(set) var playbackIsPlaying = false
  private(set) var playbackPosition: TimeInterval = 0
  private(set) var playbackDuration: TimeInterval = 0
  private(set) var retranscribingRecordingID: String?
  private(set) var retranscriptionProgress = 0.0
  private(set) var retranscriptionStatusMessage: String?
  private(set) var transcriptVersion = 0
  private(set) var voiceSamplesRevision = 0
  private(set) var isSpeakerPreviewPlaying = false
  private(set) var speakerNames: [String] = []
  @ObservationIgnored private var speakerPreviewPlayer: AVAudioPlayer?
  @ObservationIgnored private var speakerPreviewRecordingID: String?
  @ObservationIgnored private var speakerPreviewStop: Task<Void, Never>?
  @ObservationIgnored private var speakerPreviewRevision = 0
  /// Recordings being transcribed or summarized on this iPhone.
  private(set) var onDeviceProcessingRecordingIDs: Set<String> = []
  /// Changes when recordings leave or return to the library, or their titles change.
  private(set) var libraryVersion = 0
  /// Summaries read from disk, keyed by recording ID. Populated lazily off the main thread by
  /// `summaries(for:)`; a nil entry means "no summary", so a miss is cached too.
  private var summaryCache: [String: RecordingSummary?] = [:]
  /// Recordings whose summary files are being read right now, so parallel card bodies ask once.
  private var loadingSummaries: Set<String> = []
  /// Bumped when a background summary read finishes, so views can refresh their rows.
  private(set) var summaryCacheVersion = 0
  var errorMessage: String?
  var selectedTab = AppTab.review
  var settingsPresented = false
  var shareItem: RecordingShareItem?

  let settings: AppSettings
  @ObservationIgnored var processingServices: RecordingProcessingServices

  @ObservationIgnored private let fileLayout: RecordingFileLayout
  @ObservationIgnored private let store: RecordingStore
  @ObservationIgnored private let library: RecordingLibraryService
  @ObservationIgnored private let liveActivity = RecordingLiveActivityController()
  @ObservationIgnored private var capture: AudioCaptureService?
  /// Changes when recording controls change `currentRecording`, so a refresh that read the store
  /// before then does not put the old state back.
  @ObservationIgnored private var recordingLifecycleRevision = 0
  @ObservationIgnored private var chunkConsumer: Task<Void, Never>?
  @ObservationIgnored private var timerTask: Task<Void, Never>?
  @ObservationIgnored private var commandObserver: RecordingCommandObserver?
  @ObservationIgnored private var started = false
  @ObservationIgnored private var tickCount = 0
  @ObservationIgnored private var audioPlayer: AVAudioPlayer?
  @ObservationIgnored private var playbackMonitor: Task<Void, Never>?
  /// Work that sends or writes a recording's content, so deleting the recording can stop it.
  @ObservationIgnored private var processingTasks: [String: Set<Task<Void, Error>>] = [:]

  var canTranscribeRecordings: Bool {
    processingServices.canTranscribe()
  }

  var canSummarizeRecordings: Bool {
    processingServices.canSummarize()
  }

  init() throws {
    let fileLayout = try RecordingFileLayout()
    let settings = AppSettings()
    self.fileLayout = fileLayout
    self.settings = settings
    processingServices = .configured(by: settings)
    let store = try RecordingStore(databaseURL: fileLayout.databaseURL)
    self.store = store
    library = RecordingLibraryService(layout: fileLayout, store: store)
    // Recently Deleted and permanently deleted recordings never go to the Mac.
    macUploader.disposition = { [library] recordingID in
      await library.macForwardingDisposition(recordingID: recordingID)
    }
    macUploader.libraryImporter = { [store, fileLayout, library, weak macUploader] in
      MacLibraryImporter(store: store, layout: fileLayout, library: library, annotations: .shared,
        pairedMacID: macUploader?.pairing?.macID)
    }
    macUploader.onSpeakerEditConflict = { [weak self] in
      self?.errorMessage = AppLanguage.localized("A speaker label could not sync because the original passage was deleted or made private on the Mac.")
    }
    macUploader.onLibraryChanged = { [weak self] changed in
      guard let self else { return }
      await self.refresh()
      self.libraryVersion += 1
      self.transcriptVersion += 1
      // One at a time, newest first: summaries share the on-device model.
      Task {
        for recording in changed.sorted(by: { $0.startedAt > $1.startedAt }) {
          await self.processOnDevice(recording: recording, regenerateSummary: true)
        }
      }
    }
    RecordingIntentDispatcher.shared.install { [weak self] command in
      guard let self else { return }
      await self.start()
      await self.handle(command: command)
    }
    PhoneWatchBridge.shared.install(
      requestHandler: { [weak self] request in
        guard let self else { return WatchBridgeReply(failure: .failed("iPhone app is closing")) }
        return await self.handle(watchRequest: request)
      },
      inboxHandler: { [weak self] in
        guard let self else { return }
        await self.start()
        await self.importWatchRecordings()
      }
    )
    PhoneWatchBridge.shared.activate()
  }

  static func bootstrap() -> AppModel {
    do {
      return try AppModel()
    } catch {
      fatalError("WakeOnCue cannot initialize reliable local storage: \(error)")
    }
  }

  func start() async {
    guard !started else {
      await processPendingCommand()
      return
    }
    started = true
    commandObserver = RecordingCommandObserver { [weak self] in
      Task { @MainActor in await self?.processPendingCommand() }
    }
    // Quick path first, so the UI becomes responsive while heavy recovery work still runs.
    do {
      try await store.rebaseLocalFilePaths(to: fileLayout.root)
      await Self.cancelRetiredBackgroundUploads()
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Recovery failed: %@"), error.localizedDescription)
    }
    startTimer()
    await processPendingCommand()
    // Recovery, Watch import and Mac sync are heavy with days of recordings; run them on a
    // background task so a long recovery never blocks the first screen.
    Task { [weak self] in
      await self?.runRecoveryAndSync()
    }
    // Callers of `start` often have a command of their own, such as a shortcut starting a recording.
    Task { [weak self] in await self?.runLibraryUpkeep() }
  }

  /// The heavy part of starting: finishes interrupted recordings, assembles their M4A, imports
  /// Watch sessions and forwards everything to the Mac. All of it re-runs on the next launch, so
  /// a failure here must never hold up opening the app.
  private func runRecoveryAndSync() async {
    do {
      let interrupted = try await store.recoverAfterProcessTermination()
      let recovery = RecordingRecoveryService(fileLayout: fileLayout)
      let prepareAudio: @Sendable (String) async -> Void = { [weak self] recordingID in
        _ = try? await self?.prepareM4A(recordingID: recordingID)
      }
      let interruptedOutcome = await recovery.finishInterrupted(
        interrupted, store: store, prepareAudio: prepareAudio)
      for recording in interruptedOutcome.finished where recording.status == .completed {
        rememberLastFinished(recording)
      }
      let retiredOutcome = await recovery.finishRetiredUploads(
        store: store, prepareAudio: prepareAudio)
      if let failure = interruptedOutcome.firstError ?? retiredOutcome.firstError {
        errorMessage = String(format: AppLanguage.localized("Recovery failed: %@"), failure)
      }
      await importWatchRecordings()
      await refresh()
      await liveActivity.removeStaleActivities(activeRecordingID: currentRecording?.id)
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Recovery failed: %@"), error.localizedDescription)
    }
  }

  /// Never holds up a command, because starting a recording comes first. All of it runs again
  /// on the next launch, so a failure here need not interrupt opening the app.
  private func runLibraryUpkeep() async {
    try? await library.removeFilesOfDeletedRecordings()
    for recordingID in (try? await library.purgeExpiredRecordings()) ?? [] {
      RecordingAnnotationsService.shared.removeCachedAnnotations(recordingID: recordingID)
    }
    try? await library.backfillSummaryDetails()
    await refresh()
    libraryVersion += 1
  }

  /// Recordings that started within `interval`, newest first, for the Review tab.
  func recordings(startedIn interval: DateInterval) async throws -> [RecordingRecord] {
    try await library.recordings(startedIn: interval)
  }

  func requestMicrophonePermission() async -> Bool {
    let granted = await AVAudioApplication.requestRecordPermission()
    microphonePermission = AVAudioApplication.shared.recordPermission
    return granted
  }

  func startRecording() async {
    guard currentRecording == nil, !isBusy else { return }
    isBusy = true
    defer { isBusy = false }
    var startupStage = "requesting microphone permission"
    do {
      guard await requestMicrophonePermission() else {
        throw RecordingUIError.microphoneDenied
      }
      startupStage = "preparing local recording files"
      let now = Date()
      let recordingID =
        "rec_\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
      let sourceURL = try fileLayout.sourceAudioURL(recordingID: recordingID)
      let recording = RecordingRecord(
        id: recordingID,
        createdAt: now,
        startedAt: now,
        status: .recording,
        localAudioPath: sourceURL.path,
        uploadStatus: .pending,
        deviceModel: DeviceInformation.modelIdentifier,
        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
          as? String ?? "unknown",
        metadata: [:]
      )
      let payloadURL = try fileLayout.createPayload(recording: recording)
      let capture = AudioCaptureService(
        recordingID: recordingID,
        fileLayout: fileLayout,
        testFixtureURL: Self.debugAudioFixtureURL
      )
      stopSpeakerPreview()
      if playingRecordingID != nil { stopPlayback() }
      self.capture = capture
      configure(capture)
      startupStage = "starting the iPhone audio session"
      do {
        try await capture.start()
        startupStage = "saving the recording session"
        try await store.createRecording(
          recording,
          createPayloadPath: payloadURL.path,
          enqueueUpload: false
        )
      } catch {
        try? await capture.stop()
        self.capture = nil
        throw error
      }
      startupStage = "publishing the recording state"
      setCurrentRecording(recording)
      elapsed = 0
      consumeChunks(from: capture, recordingID: recordingID)
      publishSharedState(isRecording: true, isPaused: false, recordingID: recordingID)
      await liveActivity.start(recording: recording)
      await refresh()
      writeStartupDiagnostic("PASS | recording_id=\(recordingID)")
    } catch {
      publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
      let detail = String(reflecting: error)
      writeStartupDiagnostic("FAIL | stage=\(startupStage) | error=\(detail)")
      errorMessage =
        String(
          format: AppLanguage.localized("Could not start recording: %@"),
          error.localizedDescription
        )
    }
  }

  private func writeStartupDiagnostic(_ message: String) {
    let url = fileLayout.root.appending(path: "last-recording-start.txt")
    let payload = "\(Date().ISO8601Format()) | \(message)\n"
    try? payload.write(to: url, atomically: true, encoding: .utf8)
    try? RecordingFileLayout.protect(url)
    print("WakeOnCue recording diagnostic: \(payload)")
  }

  func pauseRecording() async {
    guard let recording = currentRecording, recording.status == .recording,
      let capture, !isBusy
    else { return }
    isBusy = true
    defer { isBusy = false }
    do {
      try await capture.pause()
      try await recordPause(recordingID: recording.id, duration: capture.duration)
      if var paused = currentRecording { paused.status = .paused; setCurrentRecording(paused) }
      PhoneWatchBridge.shared.publish(watchSnapshot())
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func resumeRecording() async {
    guard let recording = currentRecording, recording.status == .paused,
      let capture, !isBusy
    else { return }
    isBusy = true
    defer { isBusy = false }
    do {
      try await capture.resume()
      try await recordResume(recordingID: recording.id, duration: capture.duration)
      if var resumed = currentRecording { resumed.status = .recording; setCurrentRecording(resumed) }
      PhoneWatchBridge.shared.publish(watchSnapshot())
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func finishRecording() async {
    guard let recording = currentRecording,
      [.recording, .paused].contains(recording.status),
      let capture, !isBusy
    else { return }
    isBusy = true
    // Stopping the audio session ends the app's background audio time.
    let backgroundTime = BackgroundTime.begin(name: "Finish \(recording.id)")
    defer {
      backgroundTime.end()
      isBusy = false
    }
    do {
      try await capture.stop()
      let duration = capture.duration
      await chunkConsumer?.value
      chunkConsumer = nil
      self.capture = nil
      captureFeedback = .idle
      if duration <= 0, try await store.chunks(recordingID: recording.id).isEmpty {
        try await discardEmptyRecording(recordingID: recording.id)
        return
      }
      try await store.transition(
        recordingID: recording.id,
        to: .finishing,
        duration: duration
      )
      var finishingRecording = try await store.recording(id: recording.id)
      finishingRecording.duration = duration
      setCurrentRecording(finishingRecording)
      elapsed = duration
      publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
      await refresh()
      let shareableAudio = try await prepareM4A(recordingID: recording.id)
      try await store.completeLocally(recordingID: recording.id, duration: duration)
      queueForMac(recording: finishingRecording, audio: shareableAudio, duration: duration)
      let finishedRecording = try await store.recording(id: recording.id)
      rememberLastFinished(finishedRecording)
      setCurrentRecording(nil)
      currentSyncProgress = .init()
      elapsed = 0
      publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
      let progress = try await syncProgress(for: finishedRecording)
      if finishedRecording.status == .completed {
        await liveActivity.end(
          recording: finishedRecording,
          progress: progress
        )
      } else {
        await liveActivity.update(
          recording: finishedRecording,
          progress: progress
        )
      }
      await refresh()
      Task { await self.processOnDevice(recording: finishedRecording, audioURL: shareableAudio) }
    } catch {
      if self.capture == nil {
        await refresh()
        if var stranded = currentRecording,
          [.recording, .paused].contains(stranded.status)
        {
          stranded.status = .finishing
          setCurrentRecording(stranded)
        }
        publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
      }
      errorMessage = error.localizedDescription
    }
  }

  func finishLocally() async {
    guard let recording = currentRecording ?? lastFinishedRecording,
      [.finishing, .uploading, .failed].contains(recording.status),
      !isBusy
    else { return }
    isBusy = true
    defer { isBusy = false }
    do {
      if recording.duration <= 0, try await store.chunks(recordingID: recording.id).isEmpty {
        try await discardEmptyRecording(recordingID: recording.id)
        return
      }
      // Playing or sharing assembles the audio again, so a failure here must not trap the user
      // on the Finishing screen.
      _ = try? await prepareM4A(recordingID: recording.id)
      try await store.completeLocally(
        recordingID: recording.id,
        duration: recording.duration
      )
      let finishedRecording = try await store.recording(id: recording.id)
      rememberLastFinished(finishedRecording)
      if currentRecording?.id == recording.id { setCurrentRecording(nil) }
      currentSyncProgress = .init()
      elapsed = 0
      publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
      await liveActivity.end(
        recording: finishedRecording,
        progress: try await syncProgress(for: finishedRecording)
      )
      await refresh()
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Could not finish locally: %@"),
        error.localizedDescription
      )
    }
  }

  /// A finished iPhone recording goes to the paired Mac as one piece.
  private func queueForMac(recording: RecordingRecord, audio: URL, duration: TimeInterval) {
    do {
      try MacOutbox.enqueue(
        file: audio, id: "iphone-\(recording.id)", source: "iphone", recordingID: recording.id, index: 1,
        startedAt: recording.startedAt, duration: duration)
      // Its bookmarks, including "记下刚才" from the Watch, go along at their real times.
      try MacOutbox.enqueue(marks: MacOutbox.marks(
        of: RecordingAnnotationsService.shared.annotations(for: recording.id).bookmarks,
        recordingID: recording.id, startedAt: recording.startedAt))
    } catch {
      errorMessage = error.localizedDescription
    }
    Task { await macUploader.sync() }
  }

  /// Finished before any audio arrived, so there is nothing to keep or to play.
  private func discardEmptyRecording(recordingID: String) async throws {
    try await store.completeLocally(recordingID: recordingID, duration: 0)
    try await library.moveToTrash(recordingID: recordingID)
    try await library.deletePermanently(recordingID: recordingID)
    setCurrentRecording(nil)
    currentSyncProgress = .init()
    elapsed = 0
    publishSharedState(isRecording: false, isPaused: false, recordingID: nil)
    await liveActivity.removeStaleActivities(activeRecordingID: nil)
    await refresh()
    libraryVersion += 1
    errorMessage = AppLanguage.localized("The recording was too short to save.")
  }

  private func setCurrentRecording(_ recording: RecordingRecord?) {
    recordingLifecycleRevision += 1
    currentRecording = recording
  }

  func handle(url: URL) async {
    if url.scheme == "wakeoncue", url.host == "pair" {
      // The Camera app scanned the Mac's QR code: ask before connecting, in Settings › Mac.
      guard let code = SyncProtocol.Pairing(url: url) else { return }
      settingsPresented = true
      macUploader.flow.offer(code)
      return
    }
    guard url.scheme == "wakeoncue", url.host == "recording" else { return }
    switch url.path {
    case "/start": SharedRecordingState.enqueue(.start)
    case "/pause": SharedRecordingState.enqueue(.pause)
    case "/resume": SharedRecordingState.enqueue(.resume)
    case "/finish": SharedRecordingState.enqueue(.finish)
    default: break
    }
    await processPendingCommand()
  }

  func saveSettings() async {
    guard !isSavingSettings else { return }
    guard currentRecording == nil else {
      settingsStatusIsError = true
      settingsStatusMessage = String(
        localized: "Finish the current recording before changing settings.")
      return
    }
    isSavingSettings = true
    settingsStatusIsError = false
    settingsStatusMessage = AppLanguage.localized("Testing configured services…")
    defer { isSavingSettings = false }
    do {
      // Saves exactly what was checked, whatever happens to the form during the checks.
      let draft = settings.aiProviderDraft
      let speechEndpoint = try settings.candidateSpeechEndpoint()
      let languageModelProvider = try settings.candidateLanguageModelProvider()

      // Checks cost the user a small API call, so unchanged services are not checked again.
      if let speechEndpoint, speechEndpoint != settings.activeSpeechEndpoint {
        try await ThirdPartyTranscriber.verify(endpoint: speechEndpoint)
      }
      if let languageModelProvider, languageModelProvider != settings.activeLanguageModelProvider {
        try await ThirdPartyLanguageModel.verify(provider: languageModelProvider)
      }

      try settings.persistAIProviders(
        draft, speech: speechEndpoint, languageModel: languageModelProvider)
      await refresh()
      settingsStatusIsError = false
      settingsStatusMessage = AppLanguage.localized("Settings saved.")
      try? await Task.sleep(for: .milliseconds(500))
      settingsPresented = false
    } catch {
      settingsStatusIsError = true
      settingsStatusMessage = error.localizedDescription
    }
  }

  func cancelSettings() {
    guard !isSavingSettings else { return }
    settings.restorePersistedSettings()
    settingsPresented = false
  }

  func togglePlayback(for recording: RecordingRecord) async {
    stopSpeakerPreview()
    if playingRecordingID == recording.id, let audioPlayer {
      if audioPlayer.isPlaying {
        audioPlayer.pause()
        playbackIsPlaying = false
        playbackPosition = audioPlayer.currentTime
      } else {
        guard audioPlayer.play() else {
          errorMessage = String(
            format: AppLanguage.localized("Could not play this recording: %@"),
            RecordingUIError.playbackFailed.localizedDescription
          )
          return
        }
        playbackIsPlaying = true
        startPlaybackMonitor(for: audioPlayer)
      }
      return
    }
    await startPlayback(for: recording, at: 0)
  }

  func seekPlayback(
    for recording: RecordingRecord,
    to requestedTime: TimeInterval,
    autoplay: Bool = true
  ) async {
    stopSpeakerPreview()
    if playingRecordingID != recording.id || audioPlayer == nil {
      await startPlayback(for: recording, at: requestedTime, autoplay: autoplay)
      return
    }
    guard let audioPlayer else { return }
    audioPlayer.currentTime = min(max(0, requestedTime), audioPlayer.duration)
    playbackPosition = audioPlayer.currentTime
    if autoplay, !audioPlayer.isPlaying {
      guard audioPlayer.play() else { return }
      playbackIsPlaying = true
      startPlaybackMonitor(for: audioPlayer)
    }
  }

  private func startPlayback(
    for recording: RecordingRecord,
    at requestedTime: TimeInterval,
    autoplay: Bool = true
  ) async {
    // Playback takes over the audio session, which would silently stop the recording.
    guard capture == nil else {
      errorMessage = AppLanguage.localized(
        "Finish the current recording before playing another one.")
      return
    }
    beginAudioJob(recording.id)
    defer { endAudioJob(recording.id) }
    do {
      let file = try await audioFile(for: recording)
      // Preparing can take a while, and a download can outlast the screen that asked for it.
      guard await !isRecordingDeleted(recording.id) else { return }
      guard capture == nil else { return }
      stopSpeakerPreview()
      stopPlayback()
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default)
      try session.setActive(true)
      let player = try AVAudioPlayer(contentsOf: file)
      player.prepareToPlay()
      player.currentTime = min(max(0, requestedTime), player.duration)
      if autoplay, !player.play() { throw RecordingUIError.playbackFailed }
      audioPlayer = player
      playingRecordingID = recording.id
      playbackDuration = player.duration
      playbackPosition = player.currentTime
      playbackIsPlaying = autoplay
      startPlaybackMonitor(for: player)
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Could not play this recording: %@"),
        error.localizedDescription
      )
    }
  }

  private func hasLocalSpeakerAudio(_ recording: RecordingRecord) async -> Bool {
    let files = FileManager.default
    if files.fileExists(atPath: recording.localAudioPath) { return true }
    if let cached = try? fileLayout.downloadedAudioURL(recordingID: recording.id),
      files.fileExists(atPath: cached.path) { return true }
    guard let chunks = try? await store.chunks(recordingID: recording.id), !chunks.isEmpty else { return false }
    return chunks.allSatisfy { files.fileExists(atPath: $0.localPath) }
  }

  func hasSpeakerAudio(_ recording: RecordingRecord) async -> Bool {
    if await hasLocalSpeakerAudio(recording) { return true }
    guard let paired = macUploader.pairing else { return false }
    return MacConversation.owner(of: recording) == paired.macID
  }

  func saveSpeaker(
    _ name: String, recording: RecordingRecord, ranges: [SpeakerTimeRange], remember: Bool,
    replacing: SpeakerTimeRange? = nil
  ) async throws {
    try await stopIfDeleted(recordingID: recording.id)
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let sample = ranges.first else { throw RecordingAnnotationsError.invalidSpeakerRange }
    let annotations = RecordingAnnotationsService.shared
    let sourceIDs = try macSpeakerIDs(for: recording, ranges: ranges)
    // Save locally first. An interrupted outbox write leaves a local mark that survives a pull.
    try annotations.setSpeakerMarks(recordingID: recording.id, ranges: ranges, name: trimmed, replacing: replacing)
    if !MacConversation.isFromMac(recording) {
      try await store.updateRecordingMetadata(recordingID: recording.id, values: [MacConversation.localSpeakerMarksKey: "1"])
    }
    if !sourceIDs.isEmpty {
      try enqueueSpeakerChanges(recording, ids: sourceIDs.values.flatMap { $0 }, name: trimmed)
      try annotations.setSpeakerMarks(recordingID: recording.id, ranges: ranges, name: trimmed, macSentenceIDs: sourceIDs)
    }
    guard remember else { return }
    beginAudioJob(recording.id)
    defer { endAudioJob(recording.id) }
    do {
      try await runStoppableByDeletion(recordingID: recording.id) { [self] in
        let file = try await audioFile(for: recording)
        try await stopIfDeleted(recordingID: recording.id)
        try await RecordingVoiceRecognizer.shared.remember(name: trimmed, audioURL: file, start: sample.start, end: sample.end)
      }
      voiceSamplesRevision &+= 1
      await refreshSpeakerNames()
    } catch {
      throw SpeakerSampleError.labelSaved(error.localizedDescription)
    }
  }

  func removeSpeaker(recording: RecordingRecord, range: SpeakerTimeRange) async throws {
    try await stopIfDeleted(recordingID: recording.id)
    let annotations = RecordingAnnotationsService.shared
    let mark = annotations.annotations(for: recording.id).speakerMark(for: range)
    let ids = try macSpeakerIDs(for: recording, ranges: [range])[range] ?? (mark?.range == range ? mark?.macSentenceIDs : nil)
    try enqueueSpeakerChanges(recording, ids: ids ?? [], name: nil)
    try annotations.setSpeakerMarks(recordingID: recording.id, ranges: [range], name: nil)
    if !MacConversation.isFromMac(recording), annotations.annotations(for: recording.id).speakerMarks.isEmpty {
      try await store.updateRecordingMetadata(recordingID: recording.id, values: [MacConversation.localSpeakerMarksKey: "0"])
    }
  }

  private func macSpeakerIDs(for recording: RecordingRecord, ranges: [SpeakerTimeRange]) throws -> [SpeakerTimeRange: [Int64]] {
    guard MacConversation.owner(of: recording) != nil else { return [:] }
    let url = try fileLayout.transcriptURL(recordingID: recording.id)
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    let selected = Set(ranges)
    let events = try JSONDecoder().decode([RealtimeTranscriptEvent].self, from: Data(contentsOf: url))
    var result: [SpeakerTimeRange: [Int64]] = [:]
    for event in events.flatMap(\.individualSentences) where selected.contains(SpeakerTimeRange(event)) {
      result[SpeakerTimeRange(event)] = event.macSentenceIDs
    }
    return result
  }

  private func enqueueSpeakerChanges(_ recording: RecordingRecord, ids: [Int64], name: String?) throws {
    guard !ids.isEmpty, MacConversation.owner(of: recording) != nil else { return }
    for start in stride(from: 0, to: ids.count, by: 256) {
      try MacLibraryState.enqueueSpeaker(recording: recording, ids: Array(ids[start..<min(start + 256, ids.count)]), name: name)
    }
    Task { await macUploader.sync() }
  }

  func refreshSpeakerNames() async {
    if let names = try? await RecordingVoiceRecognizer.shared.names() { speakerNames = names }
  }

  func forgetSpeaker(named name: String) async throws {
    try await RecordingVoiceRecognizer.shared.forget(name: name)
    voiceSamplesRevision &+= 1
    await refreshSpeakerNames()
  }

  func savedSpeakerSample(named name: String) async -> SpeakerSuggestion? {
    guard let url = try? await RecordingVoiceRecognizer.shared.sampleURL(for: name) else { return nil }
    return SpeakerSuggestion(name: name, sampleURL: url)
  }

  func suggestSpeakers(recording: RecordingRecord, ranges: [SpeakerTimeRange]) async throws -> [SpeakerTimeRange: SpeakerSuggestion] {
    let recognizer = RecordingVoiceRecognizer.shared
    guard !ranges.isEmpty, !(try await recognizer.names()).isEmpty, await hasLocalSpeakerAudio(recording) else { return [:] }
    try await stopIfDeleted(recordingID: recording.id)
    beginAudioJob(recording.id)
    defer { endAudioJob(recording.id) }
    let file = try await audioFile(for: recording)
    let annotations = RecordingAnnotationsService.shared
    var matches: [SpeakerTimeRange: SpeakerSuggestion] = [:]
    for range in ranges where range.isValid {
      try Task.checkCancellation()
      if annotations.annotations(for: recording.id).speakerMark(for: range) != nil { continue }
      let suggestedName: String?
      do {
        suggestedName = try await recognizer.suggestion(audioURL: file, start: range.start, end: range.end)
      } catch VoiceRecognitionError.invalidSelection {
        continue
      } catch VoiceRecognitionError.insufficientSpeech {
        continue
      }
      if let name = suggestedName,
        !annotations.annotations(for: recording.id).rejects(name, at: range),
        let match = await savedSpeakerSample(named: name) {
        matches[range] = match
      }
    }
    return matches
  }

  func rejectSpeaker(_ suggestion: SpeakerSuggestion, recording: RecordingRecord, range: SpeakerTimeRange) throws {
    try RecordingAnnotationsService.shared.rejectSpeaker(recordingID: recording.id, range: range, name: suggestion.name)
  }

  func previewSpeaker(recording: RecordingRecord, range: SpeakerTimeRange) async throws {
    stopSpeakerPreview()
    speakerPreviewRecordingID = recording.id
    let revision = speakerPreviewRevision
    beginAudioJob(recording.id)
    defer { endAudioJob(recording.id) }
    let url = try await audioFile(for: recording)
    try await stopIfDeleted(recordingID: recording.id)
    guard revision == speakerPreviewRevision else { return }
    try playSpeakerPreview(url, start: range.start, end: range.end)
  }

  func previewSpeakerSample(_ suggestion: SpeakerSuggestion) throws {
    stopSpeakerPreview()
    try playSpeakerPreview(suggestion.sampleURL, start: 0, end: nil)
  }

  private func playSpeakerPreview(_ url: URL, start: Double, end: Double?) throws {
    guard capture == nil, currentRecording == nil else { throw SpeakerSampleError.recordingInProgress }
    let player = try AVAudioPlayer(contentsOf: url)
    let duration = min(end ?? player.duration, player.duration) - start
    guard start >= 0, duration > 0 else { throw RecordingAnnotationsError.invalidSpeakerRange }
    if let audioPlayer, audioPlayer.isPlaying {
      audioPlayer.pause()
      playbackIsPlaying = false
      playbackPosition = audioPlayer.currentTime
    }
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: .default)
    try session.setActive(true)
    player.currentTime = start
    guard player.play() else { throw RecordingUIError.playbackFailed }
    isSpeakerPreviewPlaying = true
    speakerPreviewPlayer = player
    speakerPreviewStop = Task {
      try? await Task.sleep(for: .seconds(duration))
      if !Task.isCancelled { stopSpeakerPreview() }
    }
  }

  func stopSpeakerPreview() {
    speakerPreviewRevision &+= 1
    speakerPreviewRecordingID = nil
    speakerPreviewStop?.cancel()
    speakerPreviewStop = nil
    guard let player = speakerPreviewPlayer else { return }
    player.stop()
    isSpeakerPreviewPlaying = false
    speakerPreviewPlayer = nil
    if audioPlayer == nil, capture == nil {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  /// The recording's audio on this iPhone. A Mac conversation whose audio is not here yet is
  /// fetched from the Mac, when it is on the same network.
  private func audioFile(for recording: RecordingRecord) async throws -> URL {
    do {
      return try await RecordingAudioFileProvider(fileLayout: fileLayout).file(
        for: recording, chunks: try await store.chunks(recordingID: recording.id))
    } catch {
      guard MacConversation.isFromMac(recording) else { throw error }
      return try await macUploader.downloadAudioNow(for: recording)
    }
  }

  private func startPlaybackMonitor(for player: AVAudioPlayer) {
    playbackMonitor?.cancel()
    playbackMonitor = Task { @MainActor [weak self, weak player] in
      while !Task.isCancelled {
        guard let self, let player, self.audioPlayer === player else { return }
        self.playbackPosition = player.currentTime
        self.playbackDuration = player.duration
        self.playbackIsPlaying = player.isPlaying
        if !player.isPlaying, player.currentTime >= max(0, player.duration - 0.05) {
          self.stopPlayback()
          return
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  func share(recording: RecordingRecord) async {
    beginAudioJob(recording.id)
    defer { endAudioJob(recording.id) }
    do {
      let file = try await audioFile(for: recording)
      guard await !isRecordingDeleted(recording.id) else { return }
      shareItem = RecordingShareItem(url: file)
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Could not prepare the recording file: %@"),
        error.localizedDescription
      )
    }
  }

  func transcript(for recordingID: String) async throws -> [RealtimeTranscriptEvent] {
    let url = try fileLayout.transcriptURL(recordingID: recordingID)
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let segments = try JSONDecoder().decode(
      [RealtimeTranscriptEvent].self,
      from: Data(contentsOf: url)
    )
    return segments.sorted {
      if $0.startMilliseconds == $1.startMilliseconds { return $0.id < $1.id }
      return $0.startMilliseconds < $1.startMilliseconds
    }
  }

  func retranscribe(recording: RecordingRecord) async {
    guard retranscribingRecordingID == nil else { return }
    guard canTranscribeRecordings else {
      errorMessage = AppLanguage.localized(
        "Transcription needs iOS 26 or later, or a transcription service in Settings."
      )
      return
    }
    retranscribingRecordingID = recording.id
    retranscriptionProgress = 0
    retranscriptionStatusMessage = AppLanguage.localized("Transcribing…")
    beginAudioJob(recording.id)
    defer {
      retranscribingRecordingID = nil
      retranscriptionStatusMessage = nil
      endAudioJob(recording.id)
    }
    do {
      try await runStoppableByDeletion(recordingID: recording.id) { [self] in
        try await stopIfDeleted(recordingID: recording.id)
        let file = try await audioFile(for: recording)
        try await stopIfDeleted(recordingID: recording.id)
        let segments = try await processingServices.transcribe(file, recording.id)
        try await stopIfDeleted(recordingID: recording.id)
        guard !segments.isEmpty else { return }
        try writeTranscript(segments, recordingID: recording.id)
        retranscriptionProgress = 1
        transcriptVersion += 1
      }
    } catch {
      guard await !wasStoppedByDeletion(error, recordingID: recording.id) else { return }
      errorMessage = String(
        format: AppLanguage.localized("Could not retranscribe this recording: %@"),
        error.localizedDescription
      )
    }
  }

  private func runStoppableByDeletion(
    recordingID: String,
    operation: @escaping @MainActor () async throws -> Void
  ) async throws {
    let task = Task { @MainActor in try await operation() }
    processingTasks[recordingID, default: []].insert(task)
    defer {
      processingTasks[recordingID]?.remove(task)
      if processingTasks[recordingID]?.isEmpty == true { processingTasks[recordingID] = nil }
    }
    try await task.value
  }

  /// Checked before each step, because a service may not stop as soon as it is cancelled.
  private func stopIfDeleted(recordingID: String) async throws {
    try Task.checkCancellation()
    if await isRecordingDeleted(recordingID) { throw CancellationError() }
  }

  private func isRecordingDeleted(_ recordingID: String) async -> Bool {
    do {
      return try await store.recording(id: recordingID).isDeleted
    } catch RecordingStoreError.notFound {
      return (try? await store.wasPermanentlyDeleted(recordingID: recordingID)) == true
    } catch {
      return false
    }
  }

  /// Which of these recordings were deleted, so that an answer stops linking to them.
  func deletedRecordingIDs(among recordingIDs: Set<String>) async -> Set<String> {
    var deleted: Set<String> = []
    for recordingID in recordingIDs where await isRecordingDeleted(recordingID) {
      deleted.insert(recordingID)
    }
    return deleted
  }

  func transcriptionSupportsSpokenLanguage() async -> Bool {
    await processingServices.supportsSpokenLanguage()
  }

  /// The store's errors are in English. These can reach the user when a screen is out of date.
  private func deletionFailureReason(_ error: Error) -> String {
    switch error {
    case RecordingStoreError.recordingInProgress:
      AppLanguage.localized("This recording is still being recorded or finished.")
    case RecordingStoreError.notInRecentlyDeleted:
      AppLanguage.localized("This recording is no longer in Recently Deleted.")
    case RecordingStoreError.notFound:
      AppLanguage.localized("This recording no longer exists.")
    default:
      error.localizedDescription
    }
  }

  /// A cancelled service can report its own error, which the user should not see as a failure.
  private func wasStoppedByDeletion(_ error: Error, recordingID: String) async -> Bool {
    if error is CancellationError { return true }
    return await isRecordingDeleted(recordingID)
  }

  private func writeTranscript(_ segments: [RealtimeTranscriptEvent], recordingID: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let transcriptURL = try fileLayout.transcriptURL(recordingID: recordingID)
    try encoder.encode(segments).write(to: transcriptURL, options: [.atomic])
    try RecordingFileLayout.protect(transcriptURL)
  }

  private func stopPlayback() {
    playbackMonitor?.cancel()
    playbackMonitor = nil
    audioPlayer?.stop()
    audioPlayer = nil
    playingRecordingID = nil
    playbackIsPlaying = false
    playbackPosition = 0
    playbackDuration = 0
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func openSystemSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    UIApplication.shared.open(url)
  }

  /// Moves a recording to Recently Deleted. Returns whether it moved.
  @discardableResult
  func moveToTrash(_ recording: RecordingRecord) async -> Bool {
    do {
      try await library.moveToTrash(recordingID: recording.id)
    } catch {
      errorMessage = String(
        format: AppLanguage.localized("Could not delete this recording: %@"),
        deletionFailureReason(error)
      )
      return false
    }
    if MacConversation.isFromMac(recording) {
      MacLibraryState.enqueue(.delete, recording: recording)
      Task { await macUploader.sync() }
    }
    for task in processingTasks[recording.id] ?? [] { task.cancel() }
    if speakerPreviewRecordingID == recording.id { stopSpeakerPreview() }
    if playingRecordingID == recording.id { stopPlayback() }
    if lastFinishedRecording?.id == recording.id { lastFinishedRecording = nil }
    invalidateSummaryCache([recording.id])
    await refresh()
    libraryVersion += 1
    return true
  }

  func restore(_ recording: RecordingRecord) async {
    do {
      try await library.restore(recordingID: recording.id)
      if MacConversation.isFromMac(recording) {
        MacLibraryState.enqueue(.restore, recording: recording)
        Task { await macUploader.sync() }
      }
    } catch {
      errorMessage = deletionFailureReason(error)
    }
    invalidateSummaryCache([recording.id])
    await refresh()
    libraryVersion += 1
  }

  func deletedRecordings() async throws -> [RecordingRecord] {
    try await library.deletedRecordings()
  }

  func deletePermanently(_ recordings: [RecordingRecord]) async {
    var failure: String?
    for recording in recordings {
      // Processing and preparing audio write into the recording's folder, bringing it back.
      guard !onDeviceProcessingRecordingIDs.contains(recording.id),
        retranscribingRecordingID != recording.id,
        !isAudioBusy(recording.id)
      else {
        failure = AppLanguage.localized(
          "This recording is still being processed. Try again when it finishes.")
        continue
      }
      do {
        try await library.deletePermanently(recordingID: recording.id)
        RecordingAnnotationsService.shared.removeCachedAnnotations(recordingID: recording.id)
        invalidateSummaryCache([recording.id])
      } catch {
        failure = String(
          format: AppLanguage.localized("Could not delete this recording: %@"),
          deletionFailureReason(error)
        )
      }
    }
    if let failure { errorMessage = failure }
    libraryVersion += 1
  }

  func refresh() async {
    let revision = recordingLifecycleRevision
    do {
      if let currentID = currentRecording?.id,
        let stored = try? await store.recording(id: currentID)
      {
        guard revision == recordingLifecycleRevision else { return }
        var displayed = stored
        if let capture, [.recording, .paused].contains(stored.status) {
          displayed.duration = capture.duration
          elapsed = capture.duration
        } else {
          elapsed = stored.duration
        }
        if stored.status == .completed {
          rememberLastFinished(stored)
          currentRecording = nil
          currentSyncProgress = .init()
          elapsed = 0
          let progress = try await syncProgress(for: stored)
          await liveActivity.end(
            recording: stored,
            progress: progress
          )
        } else if [.uploading, .failed].contains(stored.status) {
          if stored.status == .uploading { rememberLastFinished(stored) }
          currentRecording = nil
          currentSyncProgress = .init()
          elapsed = 0
        } else if [.recording, .paused, .finishing].contains(stored.status) {
          currentRecording = displayed
          let progress = try await syncProgress(for: displayed)
          guard revision == recordingLifecycleRevision else { return }
          currentSyncProgress = progress
          await liveActivity.update(
            recording: displayed,
            progress: progress
          )
        }
      } else if capture == nil {
        let active = try await store.activeRecording()
        guard revision == recordingLifecycleRevision, capture == nil else { return }
        currentRecording = active
        elapsed = currentRecording?.duration ?? 0
        if let currentRecording {
          currentSyncProgress = try await syncProgress(for: currentRecording)
        } else {
          currentSyncProgress = .init()
        }
      }
      recentRecordings = try await store.recordings(limit: 20)
      if let lastFinishedID = lastFinishedRecording?.id,
        let refreshedLastFinished = recentRecordings.first(where: { $0.id == lastFinishedID })
      {
        lastFinishedRecording = refreshedLastFinished
      }
      // One aggregate query for the whole page instead of one chunk scan per recording.
      let progressByRecording = try await store.syncProgress(
        for: recentRecordings.map(\.id)
      )
      recentSyncProgress = progressByRecording
      if let lastFinishedRecording,
        let progress = progressByRecording[lastFinishedRecording.id]
      {
        if lastFinishedRecording.status == .completed {
          await liveActivity.end(
            recording: lastFinishedRecording,
            progress: progress
          )
        } else {
          await liveActivity.update(
            recording: lastFinishedRecording,
            progress: progress
          )
        }
      }
      let isRecording =
        currentRecording.map {
          [.recording, .paused].contains($0.status)
        } ?? false
      publishSharedState(
        isRecording: isRecording,
        isPaused: currentRecording?.status == .paused,
        recordingID: isRecording ? currentRecording?.id : nil
      )
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func processPendingCommand() async {
    guard let command = SharedRecordingState.consumePendingCommand() else { return }
    await handle(command: command)
  }

  private func syncProgress(for recording: RecordingRecord) async throws
    -> RecordingSyncProgress
  {
    let persisted = try await store.syncProgress(recordingID: recording.id)
    return persisted.includingUnindexedDuration(recording.duration)
  }

  private func rememberLastFinished(_ recording: RecordingRecord) {
    guard (lastFinishedRecording?.createdAt ?? .distantPast) <= recording.createdAt else { return }
    lastFinishedRecording = recording
  }

  /// A command from the Watch, a widget or Shortcuts can arrive while another is still running;
  /// waiting means Finish takes effect rather than being dropped.
  private func waitUntilNotBusy() async {
    while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
  }

  private func handle(command: RecordingCommand) async {
    await waitUntilNotBusy()
    switch command {
    case .start: await startRecording()
    case .pause: await pauseRecording()
    case .resume: await resumeRecording()
    case .finish: await finishRecording()
    }
  }

  private func configure(_ capture: AudioCaptureService) {
    captureFeedback = .idle
    capture.onCaptureFeedback = { [weak self, weak capture] feedback in
      guard let self, let capture, self.capture === capture else { return }
      self.captureFeedback = feedback
    }
    capture.onCaptureError = { [weak self] error in
      Task { @MainActor in
        self?.errorMessage = String(
          format: AppLanguage.localized("Recording error: %@"),
          error.localizedDescription
        )
      }
    }
    capture.onInterruptionChanged = { [weak self] interrupted, resumed in
      Task { @MainActor in
        guard let self, let recordingID = self.currentRecording?.id,
          let capture = self.capture
        else { return }
        do {
          if interrupted {
            try await self.recordPause(recordingID: recordingID, duration: capture.duration)
          } else if resumed {
            try await self.recordResume(recordingID: recordingID, duration: capture.duration)
          }
        } catch {
          self.errorMessage = error.localizedDescription
        }
      }
    }
  }

  private static var debugAudioFixtureURL: URL? {
    #if DEBUG
      guard
        let fileName = ProcessInfo.processInfo.environment[
          "WAKEONCUE_TEST_AUDIO_FIXTURE_FILENAME"
        ],
        !fileName.isEmpty,
        fileName == URL(filePath: fileName).lastPathComponent,
        let documents = FileManager.default.urls(
          for: .documentDirectory,
          in: .userDomainMask
        ).first
      else { return nil }
      let url = documents.appending(path: fileName)
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    #else
      return nil
    #endif
  }

  /// A recording's summary, reading from a cache that `summaries(for:)` fills off the main
  /// thread. A call for an uncached recording starts the background load and returns nil; the
  /// view should reload once `summaryCacheVersion` changes.
  func summary(for recordingID: String) -> RecordingSummary? {
    if let cached = summaryCache[recordingID] { return cached }
    loadSummaries(for: [recordingID])
    return nil
  }

  /// Loads the summaries of these recordings off the main thread, once per recording, and bumps
  /// `summaryCacheVersion` so views that showed "no summary yet" can refresh. Cheap to call often:
  /// recordings already cached or already loading are skipped.
  func loadSummaries(for recordingIDs: [String]) {
    let missing = recordingIDs.filter {
      summaryCache[$0] == nil && !loadingSummaries.contains($0)
    }
    guard !missing.isEmpty else { return }
    loadingSummaries.formUnion(missing)
    var urls: [String: URL] = [:]
    for id in missing {
      if let url = try? fileLayout.summaryURL(recordingID: id) { urls[id] = url }
    }
    let decoder = JSONDecoder()
    Task.detached(priority: .utility) { [weak self] in
      var loaded: [String: RecordingSummary?] = [:]
      for (id, url) in urls {
        if let data = try? Data(contentsOf: url),
          let summary = try? decoder.decode(RecordingSummary.self, from: data)
        {
          loaded[id] = summary
        } else {
          loaded[id] = nil
        }
      }
      guard let self else { return }
      await MainActor.run {
        for (id, summary) in loaded {
          self.summaryCache[id] = summary
          self.loadingSummaries.remove(id)
        }
        self.summaryCacheVersion += 1
      }
    }
  }

  /// Whether a summary file exists for the recording, ignoring the cache. Used where a decision
  /// must reflect what is really on disk, e.g. whether to generate a summary.
  private func summaryExistsOnDisk(recordingID: String) -> Bool {
    guard let url = try? fileLayout.summaryURL(recordingID: recordingID) else { return false }
    return FileManager.default.fileExists(atPath: url.path)
  }

  /// A summary whose file is being read now, or nil when it is not.
  func isSummaryLoading(_ recordingID: String) -> Bool {
    loadingSummaries.contains(recordingID)
  }

  /// Forgets cached summaries of these recordings, e.g. after a delete or restore.
  func invalidateSummaryCache(_ recordingIDs: [String]) {
    guard !recordingIDs.isEmpty else { return }
    for id in recordingIDs {
      summaryCache[id] = nil
      loadingSummaries.remove(id)
    }
    summaryCacheVersion += 1
  }

  /// Transcribes when no transcript exists, then writes a summary. Uses the services the
  /// user configured in Settings, otherwise Apple's on-device frameworks.
  /// `regenerateSummary` replaces an existing summary.
  func processOnDevice(
    recording: RecordingRecord,
    audioURL: URL? = nil,
    regenerateSummary: Bool = false
  ) async {
    guard !onDeviceProcessingRecordingIDs.contains(recording.id) else { return }
    onDeviceProcessingRecordingIDs.insert(recording.id)
    defer { onDeviceProcessingRecordingIDs.remove(recording.id) }
    do {
      try await runStoppableByDeletion(recordingID: recording.id) { [self] in
        try await stopIfDeleted(recordingID: recording.id)
        // A transcript that exists but cannot be read now must not be replaced.
        var segments = try await transcript(for: recording.id)
        if segments.isEmpty, canTranscribeRecordings {
          let file: URL
          if let audioURL {
            file = audioURL
          } else {
            file = try await audioFile(for: recording)
          }
          try await stopIfDeleted(recordingID: recording.id)
          segments = try await processingServices.transcribe(file, recording.id)
          try await stopIfDeleted(recordingID: recording.id)
          guard !segments.isEmpty else { return }
          try writeTranscript(segments, recordingID: recording.id)
          transcriptVersion += 1
        }
        guard !segments.isEmpty, canSummarizeRecordings,
          regenerateSummary || summaryExistsOnDisk(recordingID: recording.id) == false
        else { return }
        try await stopIfDeleted(recordingID: recording.id)
        let summary = try await processingServices.summarize(segments, recording.title)
        try await stopIfDeleted(recordingID: recording.id)
        let summaryURL = try fileLayout.summaryURL(recordingID: recording.id)
        try JSONEncoder().encode(summary).write(to: summaryURL, options: [.atomic])
        try RecordingFileLayout.protect(summaryURL)
        // The cache holds the old value (or a miss); replace it so the UI shows the new one.
        summaryCache[recording.id] = summary
        loadingSummaries.remove(recording.id)
        summaryCacheVersion += 1
        try await library.saveSummaryDetails(summary, recordingID: recording.id)
        await refresh()
        libraryVersion += 1
        transcriptVersion += 1
      }
    } catch {
      guard await !wasStoppedByDeletion(error, recordingID: recording.id) else { return }
      errorMessage = String(
        format: AppLanguage.localized("Could not process this recording: %@"),
        error.localizedDescription
      )
    }
  }

  private func consumeChunks(from capture: AudioCaptureService, recordingID: String) {
    chunkConsumer = Task { [weak self] in
      for await captured in capture.chunks {
        guard let self else { return }
        do {
          try await self.store.insertChunk(
            ChunkRecord(
              id: "\(recordingID)_\(String(format: "%06d", captured.index))",
              recordingID: recordingID,
              index: captured.index,
              localPath: captured.url.path,
              checksum: captured.checksum,
              size: captured.size,
              startedAt: captured.startedAt,
              duration: captured.duration
            ),
            enqueueUpload: false
          )
          await self.refresh()
        } catch {
          self.errorMessage =
            "Unable to queue chunk \(captured.index): \(error.localizedDescription)"
        }
      }
    }
  }

  private func recordPause(recordingID: String, duration: TimeInterval) async throws {
    try await store.transition(recordingID: recordingID, to: .paused, duration: duration)
    publishSharedState(isRecording: true, isPaused: true, recordingID: recordingID)
    await refresh()
  }

  private func recordResume(recordingID: String, duration: TimeInterval) async throws {
    try await store.transition(recordingID: recordingID, to: .recording, duration: duration)
    publishSharedState(isRecording: true, isPaused: false, recordingID: recordingID)
    await refresh()
  }

  private func prepareM4A(recordingID: String) async throws -> URL {
    let chunks = try await store.chunks(recordingID: recordingID)
    let url = try await RecordingAudioAssembler(fileLayout: fileLayout).assemble(
      recordingID: recordingID,
      chunks: chunks
    )
    // Opening the player reads the file, which is noticeable on the main thread.
    try await Task.detached(priority: .userInitiated) {
      let playbackProbe = try AVAudioPlayer(contentsOf: url)
      guard playbackProbe.prepareToPlay(), playbackProbe.duration > 0 else {
        throw RecordingUIError.playbackFailed
      }
    }.value
    return url
  }

  /// Uploads ended, but stops an older version's system-managed transfers still in flight.
  private static func cancelRetiredBackgroundUploads() async {
    let key = "recording-storage.background-uploads-retired"
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    let session = URLSession(
      configuration: .background(withIdentifier: "com.deoooo.WakeOnCue.recording-uploads"))
    for task in await session.allTasks { task.cancel() }
    session.invalidateAndCancel()
    UserDefaults.standard.set(true, forKey: key)
  }

  private func startTimer() {
    timerTask?.cancel()
    timerTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self else { return }
        if let capture = self.capture {
          self.elapsed = capture.duration
          self.currentSyncProgress = self.currentSyncProgress.includingUnindexedDuration(
            capture.duration
          )
          if var recording = self.currentRecording {
            recording.duration = capture.duration
            self.currentRecording = recording
          }
        }
        self.tickCount += 1
        if self.tickCount.isMultiple(of: 5) { await self.refresh() }
      }
    }
  }

  private func publishSharedState(
    isRecording: Bool,
    isPaused: Bool,
    recordingID: String?
  ) {
    PhoneWatchBridge.shared.publish(watchSnapshot())
    let snapshot = SharedRecordingState.snapshot()
    guard
      snapshot.isRecording != isRecording || snapshot.isPaused != isPaused
        || snapshot.recordingID != recordingID
    else { return }
    SharedRecordingState.update(
      isRecording: isRecording,
      isPaused: isPaused,
      recordingID: recordingID
    )
    ControlCenter.shared.reloadControls(ofKind: SharedRecordingState.controlKind)
  }
}

// MARK: - Apple Watch

extension AppModel {
  static let watchRecentMarkLimit: TimeInterval = 10 * 60

  func watchSnapshot(now: Date = Date()) -> WatchRecordingSnapshot {
    let phase: WatchRecordingPhase
    switch currentRecording?.status {
    case .recording: phase = .recording
    case .paused: phase = .paused
    case .finishing: phase = .finishing
    default: phase = .idle
    }
    let calendar = Calendar.current
    let todayCompleted = recentRecordings
      .filter { $0.id != currentRecording?.id && calendar.isDate($0.startedAt, inSameDayAs: now) }
      .reduce(0) { $0 + $1.duration }
    return WatchRecordingSnapshot(
      phase: phase,
      recordingID: phase == .idle ? nil : currentRecording?.id,
      elapsed: phase == .idle ? 0 : elapsed,
      capturedAt: now,
      todayCompletedDuration: todayCompleted
    )
  }

  func handle(watchRequest request: WatchBridgeRequest) async -> WatchBridgeReply {
    await start()
    await waitUntilNotBusy()
    var reply = WatchBridgeReply()
    switch request {
    case .snapshot:
      break
    case .start:
      errorMessage = nil
      await startRecording()
      if currentRecording == nil {
        reply.failure = .failed(errorMessage ?? AppLanguage.localized("Open WakeOnCue on iPhone to start recording."))
      }
    case .pause:
      await pauseRecording()
    case .resume:
      await resumeRecording()
    case .finish:
      await finishRecording()
    case .bookmark:
      reply = markWatchRange(seconds: 0)
    case .markRecent(let seconds):
      reply = markWatchRange(seconds: min(max(0, seconds), Self.watchRecentMarkLimit))
    case .tagBookmark(let recordingID, let bookmarkID, let tag):
      do {
        try RecordingAnnotationsService.shared.setBookmarkTag(
          recordingID: recordingID, bookmarkID: bookmarkID, tag: tag)
      } catch {
        reply.failure = .failed(error.localizedDescription)
      }
    }
    let snapshot = watchSnapshot()
    reply.snapshot = snapshot
    PhoneWatchBridge.shared.publish(snapshot)
    return reply
  }

  /// Imports audio files as local recordings, then transcribes and summarizes them on device.
  func importAudioFiles(_ urls: [URL]) async {
    for url in urls {
      do {
        let recording = try await AudioFileImporter(store: store, fileLayout: fileLayout)
          .importFile(at: url)
        await refresh()
        Task { await self.processOnDevice(recording: recording) }
      } catch {
        errorMessage = String(
          format: AppLanguage.localized("Could not import %@: %@"),
          url.lastPathComponent,
          error.localizedDescription
        )
      }
    }
  }

  func importWatchRecordings() async {
    let imported = await WatchRecordingImporter(
      store: store, fileLayout: fileLayout, annotations: .shared
    ).importPendingSessions()
    if !imported.isEmpty { await refresh() }
    await macUploader.sync()
  }

  /// `seconds == 0` drops a point bookmark at "now"; otherwise the span ending now is marked.
  private func markWatchRange(seconds: TimeInterval) -> WatchBridgeReply {
    guard let recording = currentRecording,
      [.recording, .paused].contains(recording.status)
    else { return WatchBridgeReply(failure: .notRecording) }
    let end = elapsed
    let start = max(0, end - seconds)
    do {
      let bookmark = try RecordingAnnotationsService.shared.addBookmark(
        recordingID: recording.id,
        position: start,
        duration: seconds > 0 ? end - start : nil
      )
      return WatchBridgeReply(
        mark: WatchMarkResult(
          recordingID: recording.id, bookmarkID: bookmark.id, savedSeconds: end - start))
    } catch {
      return WatchBridgeReply(failure: .failed(error.localizedDescription))
    }
  }
}

enum AppTab: Hashable {
  case review
  case record
  case search
}

enum RecordingUIError: Error, LocalizedError {
  case microphoneDenied
  case playbackFailed

  var errorDescription: String? {
    switch self {
    case .microphoneDenied:
      AppLanguage.localized(
        "Microphone access is required. You can enable it in iOS Settings."
      )
    case .playbackFailed:
      AppLanguage.localized("The audio player could not start.")
    }
  }
}

struct RecordingShareItem: Identifiable {
  let id = UUID()
  let url: URL
}

enum DeviceInformation {
  static var modelIdentifier: String {
    var systemInfo = utsname()
    uname(&systemInfo)
    let mirror = Mirror(reflecting: systemInfo.machine)
    return mirror.children.reduce(into: "") { identifier, element in
      guard let value = element.value as? Int8, value != 0 else { return }
      identifier.append(Character(UnicodeScalar(UInt8(value))))
    }
  }
}


struct SpeakerSuggestion: Equatable, Identifiable, Sendable {
  let name: String
  let sampleURL: URL
  var id: String { name }
}

private enum SpeakerSampleError: LocalizedError {
  case labelSaved(String), recordingInProgress

  var errorDescription: String? {
    switch self {
    case .labelSaved(let reason):
      return String(format: AppLanguage.localized("Speaker label saved. Could not remember the voice: %@"), reason)
    case .recordingInProgress:
      return AppLanguage.localized("Finish the current recording before playing another one.")
    }
  }
}
