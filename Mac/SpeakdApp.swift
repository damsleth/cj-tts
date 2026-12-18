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
  @Published private(set) var problem = ""
  @Published private(set) var status = Status()
  @Published private(set) var settings = SpeakKit.Settings()
  /// The last ten jobs, newest first.
  @Published private(set) var recent: [Job] = []
  @Published private(set) var lastLang = ""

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
    Task { await listen() }
  }

  var playing: Bool { reachable && (status.speaking || status.paused) }

  var symbol: String {
    if !reachable { return "speaker.badge.exclamationmark" }
    if !status.enabled { return "speaker.slash" }
    if status.paused { return "pause.circle" }
    return status.speaking ? "speaker.wave.3.fill" : "speaker.wave.1"
  }

  private func listen() async {
    var delay = 1.0
    while true {
      problem = ""
      do {
        let (bytes, response) = try await session.bytes(from: base.appending(path: "events"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
          problem = "It answers, but has no /events: an older speakd?"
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
      if let s { status = s }
      if let st { settings = st }
    case .status(let s): status = s
    case .settings(let s): settings = s
    case .job(let j):
      recent.removeAll { $0.job == j.job }
      recent.insert(j, at: 0)
      recent = Array(recent.prefix(10))
      lastLang = j.lang
    default: break
    }
    overlay.feed(event)
  }

  func post(_ path: String, _ body: [String: Any] = [:]) {
    var r = URLRequest(url: base.appending(path: path))
    r.httpMethod = "POST"
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    r.httpBody = try? JSONSerialization.data(withJSONObject: body)
    Task { _ = try? await session.data(for: r) }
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

  func restartDaemon() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart", "-k", "gui/\(getuid())/no.damsleth.speakd"]
    try? p.run()
  }

  var launchAtLogin: Bool {
    get { SMAppService.mainApp.status == .enabled }
    set {
      try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
      objectWillChange.send()
    }
  }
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

let speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

struct MenuContent: View {
  @ObservedObject var model: AppModel
  @Environment(\.openSettings) private var openSettings
  @AppStorage("subtitles") private var subtitles = true
  @AppStorage("karaoke") private var karaoke = true

  var body: some View {
    if !model.reachable {
      Text("Daemon not running")
      if !model.problem.isEmpty { Text(model.problem) }
    } else if model.playing, let job = model.status.job {
      Text(job.source.isEmpty ? (model.status.paused ? "Paused" : "Speaking") : job.source)
      Text(clip(job.text, 60))
    } else {
      Text("Idle")
    }
    Divider()
    Button(model.status.paused ? "Resume" : "Pause") { model.post(model.status.paused ? "resume" : "pause") }
      .disabled(!model.playing)
    Button("Stop") { model.post("stop") }.disabled(!model.playing)
    Divider()
    Group {
      Toggle("Speech", isOn: model.setting(\.enabled, "enabled"))
      Toggle("Spoken agent replies", isOn: model.setting(\.replies, "replies"))
    }
    .disabled(!model.reachable)
    Toggle("Subtitles", isOn: $subtitles)
    Toggle("Karaoke highlight", isOn: $karaoke)
    Divider()
    Group {
      Picker("Language", selection: model.setting(\.language, "language")) {
        ForEach(["auto", "en", "no"], id: \.self) { Text(languageName($0)).tag($0) }
      }
      if !model.lastLang.isEmpty { Text("Last job: \(languageName(model.lastLang))") }
      Picker("Voice", selection: model.setting(\.voice, "voice")) {
        Text("Female").tag("f")
        Text("Male").tag("m")
      }
      Picker("Speed", selection: model.setting(\.speed, "speed")) {
        ForEach(speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
      }
      Menu("Recent") {
        if model.recent.isEmpty { Text("Nothing yet") }
        ForEach(model.recent, id: \.job) { job in
          Button(clip("\(job.source.isEmpty ? "speak" : job.source): \(job.segments.joined(separator: " "))", 60)) {
            model.replay(job)
          }
        }
      }
    }
    .disabled(!model.reachable)
    Divider()
    Text("Models")
    Text("English: Caramel-2 · \(model.status.loaded?.en == true ? "loaded" : "not loaded")")
    Text("Norwegian: Phonon · \(model.status.loaded?.no == true ? "loaded" : "not loaded")")
    Divider()
    Button("Settings…") {
      openSettings()
      NSApp.activate()
    }
    .keyboardShortcut(",")
    Button("Restart Daemon") { model.restartDaemon() }
    Button("Quit Speakd") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
  }
}
