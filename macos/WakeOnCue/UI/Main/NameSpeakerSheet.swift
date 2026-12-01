import SwiftUI

/// A confirmation belongs to the chosen sentence(s); remembering the anchor's voice is a separate action.
struct NameSpeakerSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let sentence: Sentence
  let context: [Sentence]
  @State private var name = ""
  @State private var selected = Set<Int64>()
  @State private var choosing = false
  @State private var remember = false
  @State private var working = false
  @State private var message: String?

  private var excerpt: VoiceExcerpt { VoiceExcerpt(sentence) }
  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var saveTitle: String {
    if working { return "正在保存…" }
    if let person = model.voices.candidate(for: sentence), person.name == trimmed { return "确认是" + person.name }
    return "保存"
  }
  private var group: [Sentence] {
    guard let index = context.firstIndex(where: { $0.id == sentence.id }) else { return [sentence] }
    var low = index, high = index
    while low > 0, context[low].start.timeIntervalSince(context[low - 1].end) < ConversationRules.gap { low -= 1 }
    while high + 1 < context.count, context[high + 1].start.timeIntervalSince(context[high].end) < ConversationRules.gap { high += 1 }
    return Array(context[low...high])
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("标记说话人").font(.headline)
      Text(sentence.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
      HStack {
        ExcerptPreview(excerpt: excerpt, title: "试听这句")
        if let person = model.voices.candidate(for: sentence) {
          Text("可能是" + person.name).foregroundStyle(.secondary)
          if let sample = person.sampleExcerpt { ExcerptPreview(excerpt: sample, title: "听原样本") }
          Button("不是此人") {
            model.store.rejectSpeaker(id: sentence.id, personID: person.id)
            dismiss()
          }
        }
      }.font(.caption)
      TextField("输入姓名", text: $name).textFieldStyle(.roundedBorder)
      SpeakerChoices(name: $name)
      if group.count > 1 {
        HStack {
          Text(selected.count <= 1 ? "仅当前这句" : "已选 \(selected.count) 句").font(.caption)
          Button(choosing ? "收起范围" : "选择其他句子") { choosing.toggle() }
          if let anon = sentence.anonymousGroup {
            let same = group.filter { $0.anonymousGroup == anon && $0.channel == sentence.channel && $0.source == sentence.source && (!$0.manuallyLabeled || $0.id == sentence.id) }
            if same.count > 1 {
              Button("本段同组（\(same.count) 句）") { selected = Set(same.map(\.id)); choosing = true }
            }
          }
        }.buttonStyle(.link).font(.caption)
      }
      if choosing {
        ScrollView {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(group) { line in
              Toggle(isOn: Binding(get: { selected.contains(line.id) }, set: { value in
                if value { selected.insert(line.id) } else { selected.remove(line.id) }
              })) {
                Text(TimeText.seconds(line.start) + "  " + line.speakerLabel + " · " + line.text).lineLimit(2)
              }.disabled(line.id == sentence.id)
            }
          }
        }.frame(maxHeight: 140).font(.caption)
      }
      RememberVoiceToggle(excerpt: excerpt, remember: $remember)
      if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
      HStack {
        if sentence.manuallyLabeled {
          Button("清除此句标记") {
            do { try model.voices.label([sentence], name: nil); dismiss() }
            catch { message = error.localizedDescription }
          }
        }
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(saveTitle, action: save).keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty)
      }
    }
    .disabled(working)
    .padding(16).frame(width: 405)
    .onAppear {
      selected = [sentence.id]
      name = sentence.manuallyLabeled ? sentence.speakerLabel : model.voices.candidate(for: sentence)?.name ?? ""
    }
    .onDisappear { model.voices.stopPreview() }
  }

  private func save() {
    let value = trimmed
    guard !value.isEmpty else { return }
    do { try model.voices.label(group.filter { selected.contains($0.id) }, name: value) }
    catch { message = error.localizedDescription; return }
    guard remember else { dismiss(); return }
    working = true
    Task {
      if !model.preferences.rememberVoices { model.voices.setRemembering(true) }
      message = await model.voices.remember(excerpt, as: value)
      working = false
      if message == nil { dismiss() } else { remember = false }
    }
  }
}

private struct SpeakerChoices: View {
  @Environment(AppModel.self) private var model
  @Binding var name: String
  @State private var choices: [String] = []
  var body: some View {
    ScrollView(.horizontal) {
      HStack {
        ForEach(choices, id: \.self) { person in
          Button(person) { name = person }.controlSize(.small)
        }
      }
    }
    .scrollIndicators(.hidden)
    .onAppear {
      let all = ["我"] + model.voices.people.map(\.name) + model.store.namedSpeakers()
      var seen = Set<String>()
      choices = all.filter { seen.insert($0).inserted }
    }
  }
}

private struct ExcerptPreview: View {
  @Environment(AppModel.self) private var model
  let excerpt: VoiceExcerpt
  let title: String
  var body: some View {
    if model.voices.available(excerpt) {
      Button(model.voices.previewing == excerpt ? "停止试听" : title) {
        model.player.pause()
        model.voices.preview(excerpt)
      }.buttonStyle(.link)
    } else {
      Text(title == "听原样本" ? "原样本音频已清理" : "原音不可用").foregroundStyle(.secondary)
    }
  }
}

private struct RememberVoiceToggle: View {
  @Environment(AppModel.self) private var model
  let excerpt: VoiceExcerpt
  @Binding var remember: Bool
  var body: some View {
    if model.voices.available(excerpt) {
      Toggle("记住这个声音，之后提示相似说话人", isOn: $remember)
        .disabled(excerpt.interval.duration < SpeakerEmbedder.minimumSeconds)
      if excerpt.interval.duration < SpeakerEmbedder.minimumSeconds {
        Text("这段声音太短，可以先标名，或改选较长的片段。").font(.caption).foregroundStyle(.secondary)
      } else if remember {
        Text("征得本人同意后，保存此片段的声纹到这台 Mac 的钥匙串。可在设置 › 声音删除。").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

/// An hour with no transcript still has playable segments. Keep these labels as time ranges,
/// separate from the speech recognizer's sentences.
struct AudioRangeMarks: View {
  @Environment(AppModel.self) private var model
  let hour: DayData.Hour
  let segments: [AudioSegment]
  let marks: [TimeMark]
  @State private var editing: VoiceRangeLabel?

  private var excerpts: [VoiceExcerpt] {
    segments.flatMap { segment -> [VoiceExcerpt] in
      let start = max(segment.start, hour.interval.start)
      let end = min(segment.end, hour.interval.end)
      guard end > start else { return [] }
      var free: [DateInterval] = []
      var cursor = start
      for mark in marks.sorted(by: { $0.start < $1.start }) where mark.start < end && mark.end > cursor {
        if cursor < mark.start { free.append(DateInterval(start: cursor, end: mark.start)) }
        cursor = max(cursor, mark.end)
      }
      if cursor < end { free.append(DateInterval(start: cursor, end: end)) }
      return free.map { VoiceExcerpt(interval: $0, channel: segment.channel, source: segment.source) }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if hour.state == .quiet || !hour.voiceLabels.isEmpty {
        ForEach(hour.voiceLabels) { label in
          Button {
            editing = label
          } label: {
            Label("\(TimeText.seconds(label.excerpt.interval.start))–\(TimeText.seconds(label.excerpt.interval.end)) · \(label.name)", systemImage: "person.wave.2")
          }.buttonStyle(.link)
        }
      }
      if !excerpts.isEmpty {
        Menu(hour.state == .quiet ? "选择录音片段并标记说话人" : "按时间段标记…") {
          ForEach(excerpts, id: \.self) { excerpt in
            Button("\(TimeText.seconds(excerpt.interval.start))–\(TimeText.seconds(excerpt.interval.end)) · \(excerpt.source)") {
              let start = excerpt.interval.start
              let range = DateInterval(start: start, end: min(excerpt.interval.end, start.addingTimeInterval(5)))
              editing = VoiceRangeLabel(id: UUID(), excerpt: VoiceExcerpt(interval: range, channel: excerpt.channel, source: excerpt.source), name: "")
            }
          }
        }.menuStyle(.borderlessButton).fixedSize()
      }
    }
    .font(.caption)
    .popover(item: $editing) { target in
      let bounds = excerpts.first { $0.channel == target.excerpt.channel && $0.source == target.excerpt.source && $0.interval.start <= target.excerpt.interval.start && $0.interval.end >= target.excerpt.interval.end }
      AudioRangeEditor(label: target, bounds: bounds?.interval ?? target.excerpt.interval)
    }
  }
}

private struct AudioRangeEditor: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let label: VoiceRangeLabel
  let bounds: DateInterval
  @State private var start: Double
  @State private var end: Double
  @State private var name: String
  @State private var remember = false
  @State private var working = false
  @State private var message: String?

  init(label: VoiceRangeLabel, bounds: DateInterval) {
    self.label = label
    self.bounds = bounds
    _start = State(initialValue: label.excerpt.interval.start.timeIntervalSince(bounds.start))
    _end = State(initialValue: label.excerpt.interval.end.timeIntervalSince(bounds.start))
    _name = State(initialValue: label.name)
  }

  var body: some View {
    let excerpt = VoiceExcerpt(interval: DateInterval(start: bounds.start.addingTimeInterval(start), end: bounds.start.addingTimeInterval(end)),
                               channel: label.excerpt.channel, source: label.excerpt.source)
    VStack(alignment: .leading, spacing: 10) {
      Text("标记录音片段").font(.headline)
      Text("\(TimeText.seconds(excerpt.interval.start)) – \(TimeText.seconds(excerpt.interval.end)) · \(excerpt.source)").monospacedDigit()
      if model.voices.available(excerpt), bounds.duration > 0.5 {
        Slider(value: Binding(get: { start }, set: { start = min($0, end - 0.25) }), in: 0...bounds.duration) { Text("开始") }
        Slider(value: Binding(get: { end }, set: { end = max($0, start + 0.25) }), in: 0...bounds.duration) { Text("结束") }
      }
      ExcerptPreview(excerpt: excerpt, title: excerpt.interval.duration > 30 ? "试听前 30 秒" : "试听所选片段")
      TextField("输入姓名", text: $name)
      SpeakerChoices(name: $name)
      RememberVoiceToggle(excerpt: excerpt, remember: $remember)
      if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
      HStack {
        if !label.name.isEmpty { Button("删除标记") { model.store.removeVoiceRange(id: label.id); dismiss() } }
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(working ? "正在保存…" : "保存") {
          let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
          do { try model.store.saveVoiceRange(VoiceRangeLabel(id: label.id, excerpt: excerpt, name: value)) }
          catch { message = error.localizedDescription; return }
          guard remember else { dismiss(); return }
          working = true
          Task {
            if !model.preferences.rememberVoices { model.voices.setRemembering(true) }
            message = await model.voices.remember(excerpt, as: value)
            working = false
            if message == nil { dismiss() } else { remember = false }
          }
        }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.disabled(working).padding(16).frame(width: 380)
      .onChange(of: excerpt) { model.voices.stopPreview() }
      .onDisappear { model.voices.stopPreview() }
  }
}
