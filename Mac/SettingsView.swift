import AppKit
import SwiftUI

struct SettingsView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    TabView(selection: $model.settingsTab) {
      Tab("Speech", systemImage: "speaker.wave.2", value: "speech") { SpeechTab(model: model) }
      Tab("Vocabulary", systemImage: "character.book.closed", value: "vocabulary") { VocabularyTab(model: model) }
      Tab("Subtitles", systemImage: "captions.bubble", value: "subtitles") { SubtitlesTab(model: model) }
      Tab("About", systemImage: "info.circle", value: "about") { AboutTab(model: model) }
    }
    .frame(width: 560)
  }
}

/// Which screen shows subtitles. "Off" is the Subtitles switch, so the last screen comes back with it.
struct ScreenPicker: View {
  @AppStorage("subtitles") private var subtitles = true
  @AppStorage("screen") private var screen = "main"
  @State private var changes = 0   // counts screens coming and going, so they are listed again

  var body: some View {
    let _ = changes
    let screens = NSScreen.screens
    Picker("Subtitle Screen", selection: Binding(
      get: { subtitles ? screen : "off" },
      set: { if $0 == "off" { subtitles = false } else { (screen, subtitles) = ($0, true) } })) {
      Text("Main").tag("main")
      Text("Where the mouse is").tag("mouse")
      Text("All").tag("all")
      Divider()
      ForEach(Array(screens.enumerated()), id: \.offset) { i, s in
        Text("Screen \(i + 1) (\(s.localizedName))").tag("display:\(s.displayID)")
      }
      if screen.hasPrefix("display:"), !screens.contains(where: { "display:\($0.displayID)" == screen }) {
        Text("A screen that is not connected (uses Main)").tag(screen)
      }
      Divider()
      Text("Off").tag("off")
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in changes += 1 }
  }
}

struct ModelRow: View {
  @ObservedObject var model: AppModel
  let lang: String

  var body: some View {
    let m = model.status.model(lang), error = model.modelError(lang)
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Text(model.modelLine(lang))
        Spacer()
        if m.busy {
          ProgressView().controlSize(.small)
        } else if m.loaded {
          Button("Unload") { model.modelRequest("unload", lang) }
        } else {
          Button("Load") { model.modelRequest("load", lang) }
        }
        Menu("Choose Model") { ModelChoices(model: model, lang: lang) }.fixedSize().disabled(m.busy)
      }
      if !error.isEmpty {
        Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }
    }
  }
}

private func note(_ s: String) -> some View {
  Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}

struct SpeechTab: View {
  @ObservedObject var model: AppModel
  /// The slider's value while it is being dragged.
  @State private var volume: Double?
  @State private var speed: Double?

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
        VStack(alignment: .leading, spacing: 6) {
          ModelRow(model: model, lang: "en")
          ModelRow(model: model, lang: "no")
          note("English takes Caramel-2 weights and Norwegian a Phonon model, from a folder or a Hugging Face repo. Other kinds of model do not load.")
        }
      }
      .padding(.top, 12)
      .disabled(!model.reachable)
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
          HStack {
            Slider(value: Binding(get: { speed ?? model.settings.speed }, set: { speed = $0 }), in: 0.5...2, step: 0.05) { editing in
              guard !editing, let v = speed else { return }
              model.post("settings", ["speed": (v * 20).rounded() / 20])
              speed = nil
            }
            .frame(width: 300)
            Text(String(format: "%.2f×", speed ?? model.settings.speed)).monospacedDigit()
          }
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

/// How to say what is written, one list per language. Every change is saved; the daemon applies it to the next job.
struct VocabularyTab: View {
  @ObservedObject var model: AppModel

  var body: some View {
    let lang = model.vocabularyLang
    let rows = Binding(get: { model.terms[lang] ?? [] }, set: { model.terms[lang] = $0; model.saveVocabulary(lang) })
    VStack(alignment: .leading, spacing: 12) {
      Picker("Language", selection: $model.vocabularyLang) {
        Text("English").tag("en")
        Text("Norwegian").tag("no")
      }
      .labelsHidden().pickerStyle(.segmented).frame(width: 220)
      VStack(alignment: .leading, spacing: 3) {
        note("How the \(languageName(lang)) voice says what is written. Subtitles keep the written text.")
        note("MB → megabytes: plain text matches whole words, also right after a number (89 MB, 89MB). Capitals must match when the term has any; lower case matches either.")
        note("A space at the start or end of Written means a space must be there.")
        note("kube* → cube: * stands for the rest of a word.")
        note("/v(\\d+)/ → version \\1: between slashes it is a regular expression, and Say as may use its groups. An i after the last slash ignores case.")
        note("Terms apply from the top, before numbers and acronyms are spelled out.")
      }
      HStack {
        Text("Written").frame(width: 200, alignment: .leading)
        Text("Say as")
      }
      .font(.callout.weight(.medium))
      ScrollView {
        VStack(spacing: 6) {
          ForEach(rows) { $term in
            HStack {
              TextField("MB", text: $term.match).frame(width: 200)
              TextField("megabytes", text: $term.say)
              Button { model.post("say", ["lines": [["text": term.say]], "lang": lang, "source": "vocabulary"]) } label: {
                Image(systemName: "speaker.wave.2")
              }
              .help("Hear it").disabled(term.say.isEmpty)
              Button { rows.wrappedValue.removeAll { $0.id == term.id } } label: { Image(systemName: "xmark") }
                .help("Remove")
            }
            .buttonStyle(.borderless)
          }
        }
        .font(.body.monospaced())   // a space at an edge has a width you can see
        .padding(1)
      }
      .frame(height: 200)
      if !model.vocabularyError.isEmpty {
        Text(model.vocabularyError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Button("Add Term") { model.terms[lang, default: []].append(Term()) }
        Spacer()
        Button("Reload") { model.loadVocabulary() }.help("Read the file again, after editing it by hand")
        Button("Open File") {
          if let path = model.vocabularyFiles[lang] { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
      }
    }
    .padding(24)
    .disabled(!model.reachable)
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
    // Not a Form: the columns style centred each row by itself, so the labels did not line up.
    VStack(alignment: .leading, spacing: 18) {
      row("Show:") {
        VStack(alignment: .leading, spacing: 6) {
          Toggle("Subtitles", isOn: $subtitles)
          HStack {
            Text("On screen")
            ScreenPicker().labelsHidden().frame(width: 260)
          }
          Toggle("Karaoke-style highlighting", isOn: $karaoke)
          Toggle("Source label", isOn: $showSource)
        }
      }
      row("Position:") {
        VStack(alignment: .leading, spacing: 6) {
          Picker("Position", selection: $position) {
            ForEach(SubtitleStyle.Position.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
          }
          .labelsHidden().frame(width: 150, alignment: .leading)
          slider("Margin", $margin, 0...120, "\(Int(margin)) pt")
        }
      }
      row("Font:") {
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
      row("Colours:") {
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
      row("Width:") {
        slider("Maximum", $maxWidth, 200...1400, "\(Int(maxWidth)) pt")
      }
      row("Text:") {
        HStack {
          Picker("Text", selection: $wordMode) {
            Text("Whole sentence").tag(false)
            Text("Words at a time").tag(true)
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 260, alignment: .leading)
          if wordMode {
            Stepper("\(wordCount) words", value: $wordCount, in: 2...40)
          }
        }
      }
      row("Timing:") {
        VStack(alignment: .leading, spacing: 6) {
          slider("Linger", $linger, 0...6, String(format: "%.1f s", linger))
          slider("Sync", $syncOffsetMs, -500...1000, "\(Int(syncOffsetMs)) ms", step: 10)
          note("Positive shows subtitles later. Bluetooth headphones play 150–250 ms late.")
        }
      }
      row("") {
        HStack {
          Button("Show Sample") { model.overlay.sample(model.settings.language) }
            .disabled(!subtitles)
          Button("Play Sample") {
            // The language goes along, so the text and the model that reads it cannot differ.
            let lang = model.settings.language == "no" ? "no" : "en"
            model.post("say", ["lines": Overlay.sampleLines(lang).map { ["text": $0] }, "lang": lang, "source": "sample"])
          }
          .disabled(!model.reachable)
        }
      }
    }
    .padding(24)
  }

  private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(label).frame(width: 64, alignment: .trailing)
      content()
    }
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
