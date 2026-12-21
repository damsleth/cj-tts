import ServiceManagement
import SpeakKit
import SwiftUI

@main
struct SpeakdApp: App {
  @StateObject private var model = AppModel()

  var body: some Scene {
    MenuBarExtra {
      MenuContent(model: model)
    } label: {
      Image(systemName: model.symbol)
    }
    SwiftUI.Settings {
      SettingsView(model: model)
    }
  }
}

/// A client of the daemon: state arrives as events on one `/events`
/// connection, controls are POSTs whose effect comes back as an event.
@MainActor
final class AppModel: ObservableObject {
  @Published private(set) var reachable = false
  /// Why the daemon is unreachable, beyond "not running"; empty when nothing to add.
  @Published private var httpProblem = ""
  /// Why the daemon inside the app is not running; empty while it is.
  @Published private var engineProblem = ""
  var problem: String { engineProblem.isEmpty ? httpProblem : engineProblem }
  /// `SPEAKD_URL` names a daemon someone else runs: the app is only its client.
  let external = ProcessInfo.processInfo.environment["SPEAKD_URL"] != nil
  private var activity: NSObjectProtocol?
  @Published private(set) var status = Status()
  @Published private(set) var settings = SpeakKit.Settings()
  /// The last ten jobs, newest first.
  @Published private(set) var recent: [Job] = []
  @Published private(set) var lastLang = ""
  /// Why the daemon turned the last model request down at once, by language.
  @Published private(set) var refused: [String: String] = [:]

  /// How to say what is written, by language; the Vocabulary tab and menu edit it, the daemon keeps it.
  @Published var terms: [String: [Term]] = [:]
  @Published var vocabularyLang = "en"
  @Published private(set) var vocabularyError = ""
  @Published var settingsTab = "speech"
  private(set) var vocabularyFiles: [String: String] = [:]
  private var saving: [String: Task<Void, Never>] = [:]

  let base: URL
  let overlay = Overlay()
  private let session: URLSession

  init() {
    base = ProcessInfo.processInfo.environment["SPEAKD_URL"].flatMap(URL.init(string:))
      ?? URL(string: "http://127.0.0.1:7861")!
    let config = URLSessionConfiguration.ephemeral
    // The daemon pings every 15 s: a minute of silence is a dead connection.
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = .greatestFiniteMagnitude   // /events is one response for as long as the app runs
    session = URLSession(configuration: config)
    if !external {
      // The daemon is this process: a napping menu bar app would stutter mid-sentence.
      activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Speech")
      engineProblem = Engine.start { [weak self] in
        Task { @MainActor in self?.engineProblem = Engine.lastLogLine() }
      } ?? ""
      if !engineProblem.isEmpty { FileHandle.standardError.write(Data("speakd: \(engineProblem)\n".utf8)) }
      NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
        // The player is a child that would talk on until its buffer is empty.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-P", "\(getpid())", "ffplay"]
        try? p.run()
        p.waitUntilExit()
      }
    }
    Task { await listen() }
  }

  var playing: Bool { reachable && (status.speaking || status.paused) }

  /// A waveform, not a speaker: the system's volume icon sits in the same menu bar.
  var symbol: String {
    if !reachable { return "waveform.badge.exclamationmark" }
    if !status.enabled { return "waveform.slash" }
    if status.paused { return "pause.circle" }
    return status.speaking ? "waveform.circle.fill" : "waveform"
  }

  private func listen() async {
    var delay = 1.0
    while true {
      httpProblem = ""
      do {
        let (bytes, response) = try await session.bytes(from: base.appending(path: "events"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
          httpProblem = "It answers, but has no /events: an older speakd?"
          throw URLError(.badServerResponse)
        }
        var parser = SSEParser()
        for try await byte in bytes {
          guard let payload = parser.push(byte), let event = Event.parse(payload) else { continue }
          if case .hello = event { reachable = true; delay = 1 }
          handle(event)
        }
      } catch {}
      if reachable {
        reachable = false
        status = Status()
        overlay.feed(.stopped)   // whatever was on screen is not being said any more
      }
      try? await Task.sleep(for: .seconds(delay))
      delay = min(delay * 2, 10)
    }
  }

  private func handle(_ event: Event) {
    switch event {
    case .hello(let s, let st):
      refused = [:]
      loadVocabulary()
      if let s { status = s }
      if let st { settings = st }
    case .status(let s):
      // News about a model outdates what the daemon said when it turned a request down.
      for lang in refused.keys where s.model(lang) != status.model(lang) { refused[lang] = nil }
      status = s
    case .settings(let s): settings = s
    case .job(let j):
      recent.remember(j)
      lastLang = j.lang
    default: break
    }
    overlay.feed(event)
  }

  private func request(_ path: String, _ body: [String: Any]) -> URLRequest {
    var r = URLRequest(url: base.appending(path: path))
    r.httpMethod = "POST"
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    r.httpBody = try? JSONSerialization.data(withJSONObject: body)
    return r
  }

  func post(_ path: String, _ body: [String: Any] = [:]) {
    let r = request(path, body)
    Task { _ = try? await session.data(for: r) }
  }

  /// `load`, `unload` or `model` for one language. The daemon answers at once and reports the
  /// outcome in its status; only a request it will not even try comes back as an error here.
  func modelRequest(_ path: String, _ lang: String, model spec: String? = nil) {
    var body: [String: Any] = ["lang": lang]
    if let spec { body["model"] = spec }
    refused[lang] = nil
    let r = request(path, body)
    Task {
      guard let (data, response) = try? await session.data(for: r),
            let code = (response as? HTTPURLResponse)?.statusCode, code >= 400 else { return }
      let said = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
      refused[lang] = said ?? "The daemon answered \(code)."
    }
  }

  /// Takes the daemon's terms; rows being typed are replaced, so only at a connect or on request.
  func loadVocabulary() {
    Task {
      guard let (data, _) = try? await session.data(from: base.appending(path: "vocabulary")),
            let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
      for lang in ["en", "no"] {
        terms[lang] = (state[lang] as? [[String: String]] ?? []).map { Term(match: $0["match"] ?? "", say: $0["say"] ?? "") }
      }
      vocabularyFiles = state["files"] as? [String: String] ?? [:]
      vocabularyError = ""
    }
  }

  /// Sends one language's terms a moment after the last keystroke. The daemon refuses a list with
  /// a term it cannot use and keeps the old one; its reason shows under the rows.
  func saveVocabulary(_ lang: String) {
    saving[lang]?.cancel()
    let rows = (terms[lang] ?? []).filter { !$0.match.isEmpty }.map { ["match": $0.match, "say": $0.say] }
    let r = request("vocabulary", ["lang": lang, "terms": rows])
    saving[lang] = Task {
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, let (data, response) = try? await session.data(for: r) else { return }
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      let said = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
      vocabularyError = code == 200 ? "" : said ?? "The daemon answered \(code)."
    }
  }

  func addTerm() {
    settingsTab = "vocabulary"
    terms[vocabularyLang, default: []].append(Term())
  }

  func modelError(_ lang: String) -> String { refused[lang] ?? status.model(lang).error }

  func modelLine(_ lang: String) -> String {
    let m = status.model(lang)
    let state = switch m.state {
    case "loaded": "loaded"
    case "unloaded": "not loaded"
    default: m.state + "…"
    }
    return "\(languageName(lang)): \(m.name(default: defaultModel(lang))) · \(state)"
  }

  func askModelURL(_ lang: String) {
    NSApp.activate()
    let alert = NSAlert()
    alert.messageText = "\(languageName(lang)) model from Hugging Face"
    alert.informativeText = lang == "en"
      ? "A repo with Caramel-2 weights. It is downloaded, tried, and used only if it speaks."
      : "A repo with a Norwegian Phonon model. It is downloaded, tried, and used only if it speaks."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
    field.placeholderString = "huggingface.co/owner/name"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: "Download and Load")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let spec = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if !spec.isEmpty { modelRequest("model", lang, model: spec) }
  }

  func chooseModelFile(_ lang: String) {
    NSApp.activate()
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Use Model"
    panel.message = lang == "en"
      ? "The folder with Caramel-2 weights (model.safetensors, vocoder.safetensors, voices.safetensors, …), or a file in it."
      : "A Norwegian Phonon model: its folder, or the config.json in it."
    if panel.runModal() == .OK, let url = panel.url { modelRequest("model", lang, model: url.path) }
  }

  /// A daemon setting; setting it POSTs, and the `settings` event updates it.
  func setting<T>(_ key: WritableKeyPath<SpeakKit.Settings, T>, _ name: String) -> Binding<T> {
    Binding(get: { self.settings[keyPath: key] }, set: { self.post("settings", [name: $0]) })
  }

  /// Says a recent job again. The segments go back as a few long lines, which the daemon cuts
  /// the same way again; one line per segment could pass its 200-line limit.
  func replay(_ job: Job) {
    var texts: [String] = []
    for s in job.segments {
      if let last = texts.last, last.count + s.count < 1900 { texts[texts.count - 1] = last + " " + s } else { texts.append(s) }
    }
    var body: [String: Any] = [
      "lines": texts.map { job.voice.isEmpty ? ["text": $0] : ["text": $0, "voice": job.voice] },
      "source": job.source,
    ]
    if !job.lang.isEmpty { body["lang"] = job.lang }
    post("say", body)
  }

  /// The daemon is the app, so restarting it is starting the app again.
  func restartDaemon() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.1; done; open \"$0\"", Bundle.main.bundlePath]
    try? p.run()
    NSApp.terminate(nil)
  }

  var launchAtLogin: Bool {
    get { SMAppService.mainApp.status == .enabled }
    set {
      try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
      objectWillChange.send()
    }
  }
}

struct Term: Identifiable, Equatable {
  let id = UUID()
  var match = ""
  var say = ""
}

func languageName(_ code: String) -> String {
  switch code {
  case "en": "English"
  case "no": "Norwegian"
  case "auto": "Auto"
  default: code
  }
}

func clip(_ s: String, _ n: Int) -> String {
  s.count > n ? s.prefix(n - 1).trimmingCharacters(in: .whitespaces) + "…" : s
}

func defaultModel(_ lang: String) -> String { lang == "en" ? "Caramel-2" : "Phonon" }

/// "Choose Model" for one language, in the menu and in Settings.
struct ModelChoices: View {
  @ObservedObject var model: AppModel
  let lang: String

  var body: some View {
    Button("Hugging Face URL…") { model.askModelURL(lang) }
    Button("Choose File…") { model.chooseModelFile(lang) }
    if !model.status.model(lang).model.isEmpty {
      Divider()
      Button("Default (\(defaultModel(lang)))") { model.modelRequest("model", lang, model: "") }
    }
  }
}

/// Status, the controls for what is playing, Recent and Models. Every setting is in the Settings window.
struct MenuContent: View {
  @ObservedObject var model: AppModel
  @Environment(\.openSettings) private var openSettings

  var body: some View {
    if !model.reachable {
      Text("Daemon not running")
      if !model.problem.isEmpty { Text(model.problem) }
      Button("Restart Speakd") { model.restartDaemon() }
    } else if model.playing, let job = model.status.job {
      Text(job.source.isEmpty ? (model.status.paused ? "Paused" : "Speaking") : job.source)
      Text(clip(job.text, 60))
    } else {
      Text(model.status.enabled ? "Idle" : "Speech is off")
    }
    Divider()
    Button(model.status.paused ? "Resume" : "Pause") { model.post(model.status.paused ? "resume" : "pause") }
      .disabled(!model.playing)
    Button("Stop") { model.post("stop") }.disabled(!model.playing)
    Divider()
    Group {
      Menu("Recent") {
        if model.recent.isEmpty { Text("Nothing yet") }
        ForEach(model.recent, id: \.job) { job in
          Button(clip("\(job.source.isEmpty ? "speak" : job.source): \(job.segments.joined(separator: " "))", 60)) {
            model.replay(job)
          }
        }
      }
      Menu("Models") {
        ForEach(["en", "no"], id: \.self) { lang in
          let m = model.status.model(lang), error = model.modelError(lang)
          Section(model.modelLine(lang)) {
            if m.loaded {
              Button("Unload") { model.modelRequest("unload", lang) }
            } else if !m.busy {
              Button("Load") { model.modelRequest("load", lang) }
            }
            Menu("Choose Model") { ModelChoices(model: model, lang: lang) }.disabled(m.busy)
            if !error.isEmpty { Text(clip(error, 90)) }
          }
        }
      }
      Menu("Vocabulary") {
        Button("Add Term…") {
          model.addTerm()
          openSettings()
          NSApp.activate()
        }
        ForEach(["en", "no"], id: \.self) { lang in
          let rows = (model.terms[lang] ?? []).filter { !$0.match.isEmpty }
          if !rows.isEmpty {
            Section(languageName(lang)) {
              ForEach(rows.prefix(12)) { Text("\($0.match) → \($0.say)") }
            }
          }
        }
        Divider()
        Button("Open Vocabulary…") {
          model.settingsTab = "vocabulary"
          openSettings()
          NSApp.activate()
        }
      }
    }
    .disabled(!model.reachable)
    Divider()
    Button("Settings…") {
      openSettings()
      NSApp.activate()
    }
    .keyboardShortcut(",")
    Button("Quit Speakd") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
  }
}
