import Foundation

// The daemon's JSON, per AGENTS.md "HTTP API" and "Events". Every field is
// lenient: a missing or odd value takes its default, unknown keys are ignored,
// so an older or newer daemon still decodes.

public struct Loaded: Decodable, Equatable, Sendable {
  public var en = false, no = false
  public init(en: Bool = false, no: Bool = false) { (self.en, self.no) = (en, no) }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    en = c.flag(.en) ?? false
    no = c.flag(.no) ?? false
  }
  enum CodingKeys: String, CodingKey { case en, no }
}

/// The job `/status` says is playing.
public struct NowPlaying: Decodable, Equatable, Sendable {
  public var job: Int?
  public var source = "", lang = "", voice = "", text = ""
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    job = c.lenient(Int.self, .job)
    source = c.lenient(String.self, .source) ?? ""
    lang = c.lenient(String.self, .lang) ?? ""
    voice = c.lenient(String.self, .voice) ?? ""
    text = c.lenient(String.self, .text) ?? ""
  }
  enum CodingKeys: String, CodingKey { case job, source, lang, voice, text }
}

public struct Status: Decodable, Equatable, Sendable {
  public var enabled = true, speaking = false, paused = false
  public var queued = 0
  /// Nil from a daemon that sends something else here (the old one sends a Bool).
  public var loaded: Loaded?
  public var job: NowPlaying?

  public init() {}
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    enabled = c.flag(.enabled) ?? true
    speaking = c.flag(.speaking) ?? false
    paused = c.flag(.paused) ?? false
    queued = c.lenient(Int.self, .queued) ?? 0
    loaded = c.lenient(Loaded.self, .loaded)
    job = c.lenient(NowPlaying.self, .job)
  }
  enum CodingKeys: String, CodingKey { case enabled, speaking, paused, queued, loaded, job }
}

public struct Settings: Decodable, Equatable, Sendable {
  public var enabled = true, replies = false
  public var autoplay = "all", language = "auto", voice = "f"
  public var speed = 1.0
  public var volume = 100.0

  public init() {}
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    enabled = c.flag(.enabled) ?? true
    replies = c.flag(.replies) ?? false
    autoplay = c.lenient(String.self, .autoplay) ?? "all"
    language = c.lenient(String.self, .language) ?? "auto"
    voice = c.lenient(String.self, .voice) ?? "f"
    speed = c.lenient(Double.self, .speed) ?? 1.0
    volume = c.lenient(Double.self, .volume) ?? 100
  }
  enum CodingKeys: String, CodingKey { case enabled, replies, autoplay, language, voice, speed, volume }
}

public struct Job: Decodable, Equatable, Sendable {
  public var job: Int
  public var source = "", lang = "", voice = ""
  public var segments: [String] = []

  public init(job: Int, source: String, lang: String = "", voice: String = "", segments: [String]) {
    (self.job, self.source, self.lang, self.voice, self.segments) = (job, source, lang, voice, segments)
  }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    job = try c.decode(Int.self, forKey: .job)
    source = c.lenient(String.self, .source) ?? ""
    lang = c.lenient(String.self, .lang) ?? ""
    voice = c.lenient(String.self, .voice) ?? ""
    segments = c.lenient([String].self, .segments) ?? []
  }
  enum CodingKeys: String, CodingKey { case job, source, lang, voice, segments }
}

public struct Segment: Decodable, Equatable, Sendable {
  public var job: Int, index: Int
  public var text: String
  public var at: Double, estimate: Double
  public init(job: Int, index: Int, text: String, at: Double, estimate: Double) {
    (self.job, self.index, self.text, self.at, self.estimate) = (job, index, text, at, estimate)
  }
}

public enum Event: Decodable, Equatable, Sendable {
  case hello(Status?, Settings?)
  case status(Status)
  case settings(Settings)
  case job(Job)
  case segment(Segment)
  case segmentDone(job: Int, index: Int, duration: Double)
  case paused
  case resumed(shift: Double)
  case done(job: Int)
  case stopped
  /// A type this app does not know yet.
  case unknown(String)

  enum Key: String, CodingKey { case type, status, settings, job, index, duration, shift }

  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: Key.self)
    let type = try c.decode(String.self, forKey: .type)
    switch type {
    case "hello": self = .hello(c.lenient(Status.self, .status), c.lenient(Settings.self, .settings))
    case "status": self = .status(try c.decode(Status.self, forKey: .status))
    case "settings": self = .settings(try c.decode(Settings.self, forKey: .settings))
    case "job": self = .job(try Job(from: d))
    case "segment": self = .segment(try Segment(from: d))
    case "segment_done":
      self = .segmentDone(job: try c.decode(Int.self, forKey: .job), index: try c.decode(Int.self, forKey: .index),
                          duration: try c.decode(Double.self, forKey: .duration))
    case "paused": self = .paused
    case "resumed": self = .resumed(shift: c.lenient(Double.self, .shift) ?? 0)
    case "done": self = .done(job: try c.decode(Int.self, forKey: .job))
    case "stopped": self = .stopped
    default: self = .unknown(type)
    }
  }

  /// One `data:` payload; nil when it is not a JSON object with a `type`.
  public static func parse(_ json: String) -> Event? {
    try? JSONDecoder().decode(Event.self, from: Data(json.utf8))
  }
}

extension KeyedDecodingContainer {
  func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
    (try? decodeIfPresent(T.self, forKey: key)) ?? nil
  }

  /// A JSON bool, or the settings file's `on`/`off`.
  func flag(_ key: Key) -> Bool? {
    if let b = lenient(Bool.self, key) { return b }
    switch lenient(String.self, key) {
    case "on": return true
    case "off": return false
    default: return nil
    }
  }
}

/// Server-sent events: bytes in, one string per dispatched event out (the
/// `data:` lines joined by newlines). Comments and other fields are dropped.
public struct SSEParser: Sendable {
  private var line: [UInt8] = []
  private var data: [String] = []
  private var lastWasCR = false

  public init() {}

  public mutating func push(_ byte: UInt8) -> String? {
    // A line ends at LF, CR or CRLF.
    if byte == 0x0A && lastWasCR { lastWasCR = false; return nil }
    lastWasCR = byte == 0x0D
    guard byte == 0x0A || byte == 0x0D else { line.append(byte); return nil }
    let text = String(decoding: line, as: UTF8.self)
    line.removeAll(keepingCapacity: true)
    if text.isEmpty {
      defer { data = [] }
      return data.isEmpty ? nil : data.joined(separator: "\n")
    }
    if text.hasPrefix("data:") {
      var value = text.dropFirst(5)
      if value.first == " " { value = value.dropFirst() }
      data.append(String(value))
    }
    return nil
  }

  public mutating func feed<S: Sequence>(_ bytes: S) -> [String] where S.Element == UInt8 {
    bytes.compactMap { push($0) }
  }
}
