import SwiftUI
import WakeOnCueCore

/// Historical transcripts may have no speaker clusters, or one catch-all "other" cluster.
/// Anchor edits to the selected audio times, keeping a tap on the transcript for playback.
struct RecordingSpeakerMarking: View {
  @Environment(AppModel.self) private var model
  let recording: RecordingRecord
  let transcript: [RealtimeTranscriptEvent]
  let hasAudio: Bool
  let duration: TimeInterval
  @Binding var requestedPlayhead: TimeInterval?
  @Binding var editingAudioRange: Bool
  let activeID: String?
  let onSeek: (TimeInterval) -> Void
  let onBeginEditing: () -> Void

  @State private var expandedParagraphs: Set<String> = []
  @State private var editor: SpeakerDraft?
  @State private var suggestions: [SpeakerTimeRange: SpeakerSuggestion] = [:]
  @State private var errorMessage: String?
  @State private var isSaving = false
  @State private var revision = 0
  @State private var rangeStart = 0.0
  @State private var rangeEnd = 0.0
  @State private var hasSelectedRange = false
  @State private var sample: SpeakerSuggestion?
  @FocusState private var nameFocused: Bool

  private struct SpeakerDraft {
    let anchor: String?
    var ranges: [SpeakerTimeRange]
    var originalRange: SpeakerTimeRange?
    var name: String
    var remember = false
  }

  private var annotations: RecordingAnnotations {
    RecordingAnnotationsService.shared.annotations(for: recording.id)
  }

  private var allNames: [String] {
    let me = model.settings.language.localized("Me")
    var names = Set(model.speakerNames)
    names.formUnion(annotations.speakerMarks.map(\.name))
    names.formUnion(annotations.speakerAliases.values)
    names.formUnion(model.settings.personNames.values)
    for segment in transcript {
      if let speaker = segment.speaker, speaker.clusterID.hasPrefix("mac-"),
        !["mac-me", "mac-other"].contains(speaker.clusterID) { names.insert(speaker.displayName) }
    }
    return [me] + names.filter { !$0.isEmpty && $0 != me }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private var timeRange: SpeakerTimeRange {
    SpeakerTimeRange(startMS: Int((rangeStart * 1000).rounded()), endMS: Int((rangeEnd * 1000).rounded()))
  }

  private struct Lookup: Equatable {
    let hasAudio: Bool
    let revision: Int
    let samplesRevision: Int
    let recordingID: String
    let names: [String]
    let transcript: [RealtimeTranscriptEvent]
    let selection: SpeakerTimeRange?
  }

  private var lookup: Lookup {
    Lookup(hasAudio: hasAudio, revision: revision, samplesRevision: model.voiceSamplesRevision, recordingID: recording.id,
      names: model.speakerNames, transcript: transcript,
      selection: transcript.isEmpty && hasSelectedRange ? timeRange : nil)
  }

  private func rangesToRecognize(_ selection: SpeakerTimeRange?) -> [SpeakerTimeRange] {
    if transcript.isEmpty {
      guard let selection, annotations.speakerMark(for: selection) == nil else { return [] }
      return [selection]
    }
    return individualPassages.compactMap { segment in
      let range = SpeakerTimeRange(segment)
      guard range.endMS > range.startMS, annotations.speakerMark(for: range) == nil else { return nil }
      if let speaker = segment.speaker,
        speaker.personID != nil || annotations.speakerAliases[speaker.clusterID] != nil
          || (speaker.clusterID.hasPrefix("mac-") && speaker.clusterID != "mac-other") { return nil }
      return range
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if transcript.isEmpty {
        audioOnly
      } else {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(transcript) { paragraph in
            let sentences = paragraph.individualSentences
            if sentences.count > 1 {
              let marked = sentences.contains { annotations.speakerMark(for: SpeakerTimeRange($0)) != nil }
              VStack(alignment: .leading, spacing: 4) {
                if expandedParagraphs.contains(paragraph.id) || marked {
                  ForEach(sentences) { segment in editableRow(segment) }
                } else {
                  row(paragraph, isParagraph: true)
                }
              }
              .id(paragraph.id)
            } else {
              editableRow(sentences.first ?? paragraph).id(paragraph.id)
            }
          }
        }
      }
    }
    .task { await model.refreshSpeakerNames() }
    .task(id: lookup) {
      let request = lookup
      suggestions = [:]
      guard request.hasAudio, !request.names.isEmpty else { return }
      let ranges = rangesToRecognize(request.selection)
      guard !ranges.isEmpty else { return }
      do {
        if transcript.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
        for offset in stride(from: 0, to: ranges.count, by: 12) {
          try Task.checkCancellation()
          let end = min(offset + 12, ranges.count)
          let found = try await model.suggestSpeakers(recording: recording, ranges: Array(ranges[offset..<end]))
          try Task.checkCancellation()
          suggestions.merge(found) { _, updated in updated }
        }
      } catch {
        // A recognition failure leaves every passage available for manual labeling.
      }
    }
    .task(id: editor?.name.trimmingCharacters(in: .whitespacesAndNewlines)) {
      sample = nil
      guard let name = editor?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
      let reference = await model.savedSpeakerSample(named: name)
      if !Task.isCancelled { sample = reference }
    }
    .onChange(of: requestedPlayhead, initial: true) {
      guard let position = requestedPlayhead else { return }
      requestedPlayhead = nil
      guard !isSaving else { return }
      let end = max(0, duration)
      rangeStart = min(max(0, position), max(0, end - min(1, end)))
      rangeEnd = min(end, rangeStart + 5)
      hasSelectedRange = true
      begin(anchor: nil, range: timeRange, name: nil)
    }
    .onChange(of: editor != nil && editor?.anchor == nil) { _, isEditing in
      editingAudioRange = isEditing
    }
    .onDisappear {
      editingAudioRange = false
      model.stopSpeakerPreview()
    }
    .alert("Could not update speaker", isPresented: Binding(
      get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
    )) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "") }
  }

  private var individualPassages: [RealtimeTranscriptEvent] {
    transcript.flatMap(\.individualSentences)
  }

  @ViewBuilder private func editableRow(_ segment: RealtimeTranscriptEvent) -> some View {
    row(segment)
    if editor?.anchor == segment.id { editorView }
  }

  private func row(_ segment: RealtimeTranscriptEvent, isParagraph: Bool = false) -> some View {
    let range = SpeakerTimeRange(segment)
    let marked = annotations.speakerMark(for: range)
    let candidate = suggestions[range]
    let original = segment.speaker.map {
      effectiveSpeakerName($0, aliases: annotations.speakerAliases,
        personNames: model.settings.personNames, unknownSpeakerName: localizedSpeakerName(nil, language: model.settings.language))
    }
    let name = marked?.name ?? candidate.map { suggestedName($0.name) }
      ?? original ?? model.settings.language.localized("Mark speaker")
    let label: String
    if isParagraph {
      let hasSuggestion = segment.individualSentences.contains { suggestions[SpeakerTimeRange($0)] != nil }
      let action = hasSuggestion ? model.settings.language.localized("Review suggested speakers")
        : model.settings.language.localized("Label individual passages")
      label = original.map { "\($0) · \(action)" } ?? action
    } else {
      label = name
    }
    return HStack(alignment: .top, spacing: 8) {
      Text(range.endMS > range.startMS ? RecordingTranscriptExporter.playbackTimestamp(range.start) : "—")
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.top, 9).frame(minWidth: 40, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) {
        Button {
          if isParagraph {
            expandedParagraphs.insert(segment.id)
            onBeginEditing()
          } else {
            begin(anchor: segment.id, range: range, name: marked?.name ?? candidate?.name ?? knownName(segment))
          }
        } label: {
          Label(label, systemImage: candidate != nil && marked == nil ? "waveform.badge.magnifyingglass" : "person.crop.circle")
            .font(.caption.weight(.semibold)).padding(.vertical, 7)
        }
        .disabled(isSaving)
        .accessibilityIdentifier("mark-speaker-\(segment.id)")
        let text = Text(segment.text).font(.body).foregroundStyle(.primary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        if hasAudio && range.endMS > range.startMS {
          text.onTapGesture {
            model.stopSpeakerPreview()
            onSeek(Double(range.startMS) / 1000)
          }
          .accessibilityAddTraits(.isButton)
          .accessibilityAction {
            model.stopSpeakerPreview()
            onSeek(Double(range.startMS) / 1000)
          }
          .accessibilityHint(model.settings.language.localized("Play from this transcript position"))
          .accessibilityIdentifier("recording-transcript-segment-\(segment.id)")
        } else {
          text.accessibilityIdentifier("recording-transcript-segment-\(segment.id)")
        }
      }
    }
    .buttonStyle(.plain)
    .padding(.horizontal, 6).padding(.vertical, 4)
    .background(activeID == segment.id || editor?.ranges.contains(range) == true ? Color.accentColor.opacity(0.12) : Color.clear,
      in: RoundedRectangle(cornerRadius: 10))
  }

  private func knownName(_ segment: RealtimeTranscriptEvent) -> String? {
    guard let speaker = segment.speaker else { return nil }
    if let alias = annotations.speakerAliases[speaker.clusterID] { return alias }
    if let id = speaker.personID { return model.settings.personNames[id] }
    return allNames.contains(speaker.displayName) ? speaker.displayName : nil
  }

  private func suggestedName(_ name: String) -> String {
    String(format: model.settings.language.localized("Sounds like %@"), name)
  }

  private func begin(anchor: String?, range: SpeakerTimeRange, name: String?, original: SpeakerTimeRange? = nil) {
    model.stopSpeakerPreview()
    onBeginEditing()
    sample = nil
    editor = SpeakerDraft(anchor: anchor, ranges: [range], originalRange: original, name: name ?? "")
  }

  private func closeEditor() {
    model.stopSpeakerPreview()
    editor = nil
    sample = nil
  }

  @ViewBuilder private var audioOnly: some View {
    if editor?.anchor == nil, editor != nil { editorView }
    let timedMarks = annotations.speakerMarks.filter { $0.range.endMS > $0.range.startMS }
    if !timedMarks.isEmpty {
      if model.isSpeakerPreviewPlaying, editor == nil {
        Button { model.stopSpeakerPreview() } label: { Label("Stop preview", systemImage: "stop.fill") }
      }
      ForEach(timedMarks) { mark in
        HStack {
          if hasAudio {
            Button { preview(mark.range) } label: { Image(systemName: "play.circle") }
              .accessibilityLabel(Text("Play \(mark.name), \(rangeDescription(mark.range))"))
          }
          Button {
            let end = max(0, duration)
            let minimum = min(0.1, end)
            rangeStart = min(mark.range.start, end - minimum)
            rangeEnd = min(end, max(rangeStart + minimum, mark.range.end))
            hasSelectedRange = true
            begin(anchor: nil, range: mark.range, name: mark.name, original: mark.range)
          } label: {
            HStack {
              Text(rangeDescription(mark.range)).font(.caption.monospacedDigit())
              Text(mark.name)
              Spacer()
              Image(systemName: "pencil").accessibilityHidden(true)
            }
          }
          .disabled(isSaving)
          .accessibilityIdentifier("saved-speaker-range-\(mark.range.startMS)-\(mark.range.endMS)")
        }
        .buttonStyle(.borderless)
      }
    }
  }

  private func rangeDescription(_ range: SpeakerTimeRange) -> String {
    let time = { (ms: Int) in
      let deciseconds = max(0, ms) / 100
      return String(format: "%d:%02d.%d", deciseconds / 600, deciseconds / 10 % 60, deciseconds % 10)
    }
    return "\(time(range.startMS)) – \(time(range.endMS))"
  }

  @ViewBuilder private var editorView: some View {
    if let draft = editor, let anchorRange = draft.ranges.first {
      let selected = draft.anchor == nil && hasAudio ? timeRange : anchorRange
      // An inherited sentence label can be cleared on just that sentence. A new audio
      // selection overlapping an older mark must not delete the older, wider selection.
      let removableRange: SpeakerTimeRange? = {
        if let original = draft.originalRange { return original }
        if draft.anchor != nil { return annotations.speakerMark(for: anchorRange) == nil ? nil : anchorRange }
        return annotations.speakerMarks.contains { $0.range == selected } ? selected : nil
      }()
      let candidate = suggestions[selected]
      let canPreview = hasAudio && selected.endMS > selected.startMS
      let canRemember = canPreview && selected.endMS - selected.startMS >= 2_000
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          if candidate != nil {
            Text("Confirm speaker").font(.headline)
          } else if removableRange != nil {
            Text("Edit speaker label").font(.headline)
          } else {
            Text("Mark speaker").font(.headline)
          }
          Spacer()
          Button("Cancel") { closeEditor() }
        }
        if draft.anchor == nil && hasAudio {
          rangeControls
        } else if draft.anchor != nil {
          selectionControls(draft)
        }
        if canPreview {
          ViewThatFits(in: .horizontal) {
            HStack { previewButtons(selected, candidate: candidate) }
            VStack(alignment: .leading) { previewButtons(selected, candidate: candidate) }
          }
        }
        if let candidate {
          HStack {
            Button(suggestedName(candidate.name)) { editor?.name = candidate.name }
            Spacer()
            Button("Not this person") {
              do {
                try model.rejectSpeaker(candidate, recording: recording, range: selected)
                suggestions.removeValue(forKey: selected)
                if editor?.name == candidate.name { editor?.name = "" }
              } catch { errorMessage = error.localizedDescription }
            }
          }
          .font(.subheadline)
        }
        TextField("Speaker name", text: Binding(get: { editor?.name ?? "" }, set: { editor?.name = $0 }))
          .textFieldStyle(.roundedBorder).textInputAutocapitalization(.words)
          .focused($nameFocused).submitLabel(.done).onSubmit { nameFocused = false }
          .accessibilityIdentifier("speaker-mark-name")
        ScrollView(.horizontal) {
          HStack {
            ForEach(allNames, id: \.self) { name in
              Button(name) { editor?.name = name; nameFocused = false }.buttonStyle(.bordered)
                .accessibilityIdentifier("speaker-choice-\(name)")
            }
          }
        }
        .scrollIndicators(.hidden)
        if canPreview {
          Toggle("Remember this voice", isOn: Binding(get: { canRemember && editor?.remember == true }, set: { editor?.remember = $0 }))
            .disabled(!canRemember)
            .accessibilityIdentifier("remember-speaker-voice")
          if !canRemember {
            Text("Choose at least 2 seconds to remember a voice.").font(.caption).foregroundStyle(.secondary)
          } else if draft.remember {
            Text("Use at least 2 seconds of clear speech. Up to 12 seconds from the first selected passage are saved on this iPhone. First use downloads a 28 MB model.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        HStack {
          if draft.ranges.count == 1, let removableRange {
            Button("Remove label", role: .destructive) {
              isSaving = true
              Task {
                defer { isSaving = false }
                do {
                  try await model.removeSpeaker(recording: recording, range: removableRange)
                  closeEditor()
                  revision += 1
                } catch { errorMessage = error.localizedDescription }
              }
            }
          }
          Spacer()
          Button {
            let ranges = draft.anchor == nil ? [selected] : draft.ranges
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            isSaving = true
            Task {
              defer { isSaving = false }
              do {
                try await model.saveSpeaker(name, recording: recording, ranges: ranges,
                  remember: hasAudio && canRemember && draft.remember, replacing: draft.originalRange)
                closeEditor()
                revision += 1
              } catch { errorMessage = error.localizedDescription }
            }
          } label: {
            if isSaving {
              ProgressView()
            } else if candidate?.name == draft.name {
              Text("Confirm speaker")
            } else {
              Text("Save")
            }
          }
          .buttonStyle(.borderedProminent)
          .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .accessibilityIdentifier("save-speaker-mark")
        }
      }
      .font(.subheadline)
      .padding(12)
      .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
      .disabled(isSaving)
    }
  }

  @ViewBuilder private var rangeControls: some View {
    let duration = max(0.001, self.duration)
    let minimum = min(0.1, duration)
    Text(rangeDescription(timeRange)).font(.subheadline.monospacedDigit())
    let start = Binding(get: { rangeStart }, set: { rangeStart = min($0, max(0, rangeEnd - minimum)) })
    let end = Binding(get: { rangeEnd }, set: { rangeEnd = max($0, min(duration, rangeStart + minimum)) })
    Stepper("Start of selection", value: start, in: 0...max(0, rangeEnd - minimum), step: 0.5)
      .font(.caption)
    Slider(value: start, in: 0...duration).accessibilityLabel("Start of selection")
    Stepper("End of selection", value: end, in: min(duration, rangeStart + minimum)...duration, step: 0.5)
      .font(.caption)
    Slider(value: end, in: 0...duration).accessibilityLabel("End of selection")
      .accessibilityIdentifier("speaker-range-end")
  }

  @ViewBuilder private func selectionControls(_ draft: SpeakerDraft) -> some View {
    let passages = individualPassages
    if let anchor = passages.firstIndex(where: { $0.id == draft.anchor }) {
      HStack {
        if draft.ranges.count == 1 {
          Text("This passage")
        } else {
          Text("Selected passages: \(draft.ranges.count)")
        }
        Spacer()
        if draft.ranges.count > 1 {
          Button { editor?.ranges.removeLast() } label: { Image(systemName: "minus.circle") }
            .accessibilityLabel("Remove last passage")
        }
        if anchor + draft.ranges.count < passages.count {
          Button {
            editor?.ranges.append(SpeakerTimeRange(passages[anchor + draft.ranges.count]))
          } label: { Label("Add next passage", systemImage: "plus.circle") }
          .accessibilityIdentifier("speaker-add-next")
        }
      }
      if draft.ranges.count > 1, anchor + draft.ranges.count <= passages.count {
        Text(passages[anchor..<(anchor + draft.ranges.count)].map(\.text).joined(separator: " "))
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private func previewButtons(_ range: SpeakerTimeRange, candidate: SpeakerSuggestion?) -> some View {
    if model.isSpeakerPreviewPlaying {
      Button { model.stopSpeakerPreview() } label: { Label("Stop preview", systemImage: "stop.fill") }
    } else {
      Button { preview(range) } label: { Label("Play selection", systemImage: "play.fill") }
        .accessibilityIdentifier("speaker-preview-selection")
    }
    if let reference = sample ?? candidate {
      Button {
        do { try model.previewSpeakerSample(reference) } catch { errorMessage = error.localizedDescription }
      } label: {
        Label(String(format: model.settings.language.localized("Sample: %@"), reference.name), systemImage: "waveform")
      }
    }
  }

  private func preview(_ range: SpeakerTimeRange) {
    Task {
      do { try await model.previewSpeaker(recording: recording, range: range) }
      catch { errorMessage = error.localizedDescription }
    }
  }
}

struct SavedSpeakerVoices: View {
  @Environment(AppModel.self) private var model
  @State private var pendingRemoval: String?
  @State private var errorMessage: String?

  var body: some View {
    List {
      if model.speakerNames.isEmpty {
        Text("No saved voices").foregroundStyle(.secondary)
      } else {
        ForEach(model.speakerNames, id: \.self) { name in
          HStack {
            Text(name)
            Spacer()
            Button {
              Task {
                guard let sample = await model.savedSpeakerSample(named: name) else { return }
                do { try model.previewSpeakerSample(sample) } catch { errorMessage = error.localizedDescription }
              }
            } label: {
              Image(systemName: "play.circle")
            }
            .accessibilityLabel("Play saved sample")
            Button(role: .destructive) {
              pendingRemoval = name
            } label: {
              Image(systemName: "trash")
            }
            .accessibilityLabel("Forget voice")
          }
          .buttonStyle(.borderless)
        }
      }
    }
    .task { await model.refreshSpeakerNames() }
    .onDisappear { model.stopSpeakerPreview() }
    .navigationTitle("Saved voices")
    .toolbar {
      if model.isSpeakerPreviewPlaying {
        Button { model.stopSpeakerPreview() } label: { Label("Stop preview", systemImage: "stop.fill") }
      }
    }
    .confirmationDialog("Forget this voice?", isPresented: Binding(
      get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
    ), titleVisibility: .visible, presenting: pendingRemoval) { name in
      Button("Forget voice", role: .destructive) {
        Task {
          do {
            model.stopSpeakerPreview()
            try await model.forgetSpeaker(named: name)
          } catch { errorMessage = error.localizedDescription }
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { name in
      Text("Future recordings will no longer suggest \(name). Existing labels stay in your recordings.")
    }
    .alert("Could not update saved voices", isPresented: Binding(
      get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
    )) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "") }
  }
}
