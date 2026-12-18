import AppKit
import SwiftUI

struct SettingsView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    TabView {
      Tab("Speech", systemImage: "speaker.wave.2") { SpeechTab(model: model) }
      Tab("Subtitles", systemImage: "captions.bubble") { SubtitlesTab(model: model) }
      Tab("About", systemImage: "info.circle") { AboutTab(model: model) }
    }
    .frame(width: 560)
  }
}

private func note(_ s: String) -> some View {
  Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}

struct SpeechTab: View {
  @ObservedObject var model: AppModel
  /// The slider's value while it is being dragged.
  @State private var volume: Double?

  var body: some View {
    Form {
      LabeledContent("Daemon:") {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Circle().fill(model.reachable ? Color.green : Color.orange).frame(width: 10, height: 10)
            Text(model.reachable ? (model.status.paused ? "Paused" : model.status.speaking ? "Speaking" : "Idle") : "Not running")
            if model.status.queued > 0 { Text("· \(model.status.queued) queued").foregroundStyle(.secondary) }
            Spacer()
            Button("Restart") { model.restartDaemon() }
          }
          note(model.problem.isEmpty ? model.base.absoluteString : "\(model.base.absoluteString): \(model.problem)")
        }
      }
      LabeledContent("Models:") {
        VStack(alignment: .leading, spacing: 4) {
          Text("English: Caramel-2 · \(model.status.loaded?.en == true ? "loaded" : "not loaded")")
          Text("Norwegian: Phonon · \(model.status.loaded?.no == true ? "loaded" : "not loaded")")
        }
      }
      .padding(.top, 12)
      Group {
        LabeledContent("Speech:") {
          VStack(alignment: .leading, spacing: 6) {
            Toggle("Speak", isOn: model.setting(\.enabled, "enabled"))
            Toggle("Speak agent replies", isOn: model.setting(\.replies, "replies"))
          }
        }
        LabeledContent("Autoplay:") {
          VStack(alignment: .leading, spacing: 4) {
            Picker("Autoplay", selection: model.setting(\.autoplay, "autoplay")) {
              Text("Always").tag("all")
              Text("Headphones only").tag("headphones")
              Text("Never").tag("none")
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 300)
            note("Where `speak` may start playing by itself.")
          }
        }
        LabeledContent("Language:") {
          VStack(alignment: .leading, spacing: 4) {
            Picker("Language", selection: model.setting(\.language, "language")) {
              ForEach(["auto", "en", "no"], id: \.self) { Text(languageName($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 300)
            if !model.lastLang.isEmpty { note("The last job was \(languageName(model.lastLang)).") }
          }
        }
        LabeledContent("Voice:") {
          Picker("Voice", selection: model.setting(\.voice, "voice")) {
            Text("Female").tag("f")
            Text("Male").tag("m")
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 200)
        }
        LabeledContent("Speed:") {
          Picker("Speed", selection: model.setting(\.speed, "speed")) {
            ForEach(speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 340)
        }
        LabeledContent("Volume:") {
          VStack(alignment: .leading, spacing: 4) {
            // Sent once, on release: a POST per drag step would race, and the daemon's echoes would pull the thumb back.
            Slider(value: Binding(get: { volume ?? model.settings.volume }, set: { volume = $0 }), in: 0...100, step: 5) { editing in
              guard !editing, let v = volume else { return }
              model.post("settings", ["volume": Int(v.rounded())])
              volume = nil
            }
            .frame(width: 300)
            note("Speed and volume apply from the next thing said.")
          }
        }
      }
      .padding(.top, 12)
      .disabled(!model.reachable)
    }
    .formStyle(.columns)
    .padding(24)
  }
}

struct SubtitlesTab: View {
  @ObservedObject var model: AppModel
  @AppStorage("subtitles") private var subtitles = true
  @AppStorage("karaoke") private var karaoke = true
  @AppStorage("showSource") private var showSource = true
  @AppStorage("position") private var position = SubtitleStyle.Position.topRight.rawValue
  @AppStorage("margin") private var margin = 12.0
  @AppStorage("fontFamily") private var fontFamily = ""
  @AppStorage("fontSize") private var fontSize = 22.0
  @AppStorage("fontWeight") private var fontWeight = "Medium"
  @AppStorage("textColor") private var textColor = "#FFFFFF"
  @AppStorage("highlightColor") private var highlightColor = "#FFD60A"
  @AppStorage("backgroundColor") private var backgroundColor = "#000000"
  @AppStorage("backgroundOpacity") private var backgroundOpacity = 0.72
  @AppStorage("cornerRadius") private var cornerRadius = 12.0
  @AppStorage("maxWidth") private var maxWidth = 560.0
  @AppStorage("wordMode") private var wordMode = false
  @AppStorage("wordCount") private var wordCount = 8
  @AppStorage("linger") private var linger = 1.5
  @AppStorage("syncOffsetMs") private var syncOffsetMs = 0.0

  private static let families = NSFontManager.shared.availableFontFamilies   // asked once: the tab is rebuilt on every daemon event

  var body: some View {
    Form {
      LabeledContent("Show:") {
        VStack(alignment: .leading, spacing: 6) {
          Toggle("Subtitles", isOn: $subtitles)
          Toggle("Karaoke highlight", isOn: $karaoke)
          Toggle("Source label", isOn: $showSource)
        }
      }
      LabeledContent("Position:") {
        HStack {
          Picker("Position", selection: $position) {
            ForEach(SubtitleStyle.Position.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
          }
          .labelsHidden().frame(width: 150)
          slider("Margin", $margin, 0...120, "\(Int(margin)) pt")
        }
      }
      .padding(.top, 12)
      LabeledContent("Font:") {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Picker("Family", selection: $fontFamily) {
              Text("System").tag("")
              Divider()
              ForEach(Self.families, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().frame(width: 180)
            Picker("Weight", selection: $fontWeight) {
              ForEach(SubtitleStyle.weights, id: \.name) { Text($0.name).tag($0.name) }
            }
            .labelsHidden().frame(width: 110)
          }
          slider("Size", $fontSize, 12...64, "\(Int(fontSize)) pt")
        }
      }
      .padding(.top, 12)
      LabeledContent("Colours:") {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 16) {
            ColorPicker("Text", selection: color($textColor), supportsOpacity: false)
            ColorPicker("Highlight", selection: color($highlightColor), supportsOpacity: false)
            ColorPicker("Background", selection: color($backgroundColor), supportsOpacity: false)
          }
          slider("Opacity", $backgroundOpacity, 0...1, "\(Int(backgroundOpacity * 100)) %")
          slider("Corners", $cornerRadius, 0...32, "\(Int(cornerRadius)) pt")
        }
      }
      .padding(.top, 12)
      LabeledContent("Width:") {
        slider("Maximum", $maxWidth, 200...1400, "\(Int(maxWidth)) pt")
      }
      .padding(.top, 12)
      LabeledContent("Text:") {
        HStack {
          Picker("Text", selection: $wordMode) {
            Text("Whole sentence").tag(false)
            Text("Words at a time").tag(true)
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 260)
          if wordMode {
            Stepper("\(wordCount) words", value: $wordCount, in: 2...40)
          }
        }
      }
      .padding(.top, 12)
      LabeledContent("Timing:") {
        VStack(alignment: .leading, spacing: 6) {
          slider("Linger", $linger, 0...6, String(format: "%.1f s", linger))
          slider("Sync", $syncOffsetMs, -500...1000, "\(Int(syncOffsetMs)) ms", step: 10)
          note("Positive shows subtitles later. Bluetooth headphones play 150–250 ms late.")
        }
      }
      .padding(.top, 12)
      LabeledContent("") {
        Button("Show Sample") { model.overlay.sample() }
          .disabled(!subtitles)
      }
      .padding(.top, 12)
    }
    .formStyle(.columns)
    .padding(24)
  }

  private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ shown: String,
                      step: Double? = nil) -> some View {
    HStack {
      Text(label).frame(width: 60, alignment: .leading)
      if let step { Slider(value: value, in: range, step: step) } else { Slider(value: value, in: range) }
      Text(shown).monospacedDigit().frame(width: 64, alignment: .trailing)
    }
    .frame(width: 330)
  }

  private func color(_ hex: Binding<String>) -> Binding<Color> {
    Binding(get: { Color(nsColor: NSColor(hex: hex.wrappedValue) ?? .white) },
            set: { hex.wrappedValue = NSColor($0).hex })
  }
}

struct AboutTab: View {
  @ObservedObject var model: AppModel
  private let info = Bundle.main.infoDictionary ?? [:]

  var body: some View {
    VStack(spacing: 10) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 96, height: 96)
      Text("Speakd").font(.title.bold())
      Text("Version \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))")
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      Text("Controls the local speakd text-to-speech daemon and shows what it says as subtitles.")
        .multilineTextAlignment(.center)
        .padding(.top, 4)
      Toggle("Launch Speakd at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
        .padding(.top, 4)
      // REPO_SLUG (owner/repo) comes from Config/Local.xcconfig; no link without it.
      if let slug = info["SpeakdRepo"] as? String, !slug.isEmpty,
         let url = URL(string: "https://github.com/\(slug)") {
        Link("github.com/\(slug)", destination: url)
      }
    }
    .padding(32)
    .frame(maxWidth: .infinity)
  }
}
