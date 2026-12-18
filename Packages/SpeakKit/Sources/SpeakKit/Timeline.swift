import Foundation

/// The subtitle settings that change what is on screen, passed in on every
/// question so a change applies at once.
public struct SubtitleOptions: Equatable, Sendable {
  /// Seconds; positive shows subtitles later (Bluetooth audio runs late).
  public var offset: Double
  /// Seconds the text stays after speech ends.
  public var linger: Double
  /// Words at a time; nil shows the whole segment.
  public var words: Int?

  public init(offset: Double = 0, linger: Double = 1.5, words: Int? = nil) {
    (self.offset, self.linger, self.words) = (offset, linger, words)
  }
}

public struct SubtitleFrame: Equatable, Sendable {
  public var text: String
  /// How many characters of `text`, from the start, have been spoken.
  public var spoken: Int
  public var source: String
}

/// What is on screen when, built from the daemon's events. Times are Unix
/// seconds on the daemon's clock, which is this Mac's clock too.
public struct SubtitleTimeline: Sendable {
  struct Line: Sendable {
    var job: Int, index: Int
    var text: String
    var at: Double
    /// `duration` once known, else the daemon's estimate.
    var length: Double
  }

  /// Sorted by `at`.
  private(set) var lines: [Line] = []
  private var sources: [Int: String] = [:]
  private var doneAt: [Int: Double] = [:]
  private var pausedAt: Double?

  public init() {}

  public mutating func feed(_ event: Event, now: Double) {
    switch event {
    case .job(let j):
      sources[j.job] = j.source
      // ponytail: keeps a minute of history; nothing reads further back.
      lines.removeAll { $0.at + $0.length < now - 60 }
      let live = Set(lines.map(\.job)).union([j.job])
      sources = sources.filter { live.contains($0.key) }
      doneAt = doneAt.filter { live.contains($0.key) }
    case .segment(let s):
      lines.removeAll { $0.job == s.job && $0.index == s.index }
      lines.append(Line(job: s.job, index: s.index, text: s.text, at: s.at, length: s.estimate))
      lines.sort { $0.at < $1.at }
    case .segmentDone(let job, let index, let duration):
      if let i = lines.firstIndex(where: { $0.job == job && $0.index == index }) { lines[i].length = duration }
    case .paused:
      if pausedAt == nil { pausedAt = now }
    case .resumed(let shift):
      // The daemon starts the interrupted line again and announces it and the ones to come
      // anew; until that arrives the current line carries on, and stale later lines are dropped.
      let p = pausedAt ?? now
      lines.removeAll { $0.at > p || $0.at + $0.length <= p }
      for i in lines.indices where lines[i].at + lines[i].length > p { lines[i].at += shift }
      pausedAt = nil
    case .done(let job):
      doneAt[job] = now
      lines.removeAll { $0.job == job && $0.at > now }   // the player ended early
    case .stopped:
      lines = []
      doneAt = [:]
      pausedAt = nil
    default:
      break
    }
  }

  /// What to show at `now`, or nil for nothing.
  public func frame(at now: Double, _ o: SubtitleOptions) -> SubtitleFrame? {
    let t = (pausedAt ?? now) - o.offset
    guard let i = lines.lastIndex(where: { $0.at <= t }) else { return nil }
    let line = lines[i]
    // A gap before the next line of the same job keeps this one up; otherwise it lingers.
    if !(i + 1 < lines.count && lines[i + 1].job == line.job) {
      let end = min(line.at + line.length, doneAt[line.job] ?? .infinity)
      if t > end + o.linger { return nil }
    }
    let progress = line.length > 0 ? min(1, (t - line.at) / line.length) : 1
    let (text, spoken) = Self.layout(line.text, progress: progress, words: o.words)
    return SubtitleFrame(text: text, spoken: spoken, source: sources[line.job] ?? "")
  }

  /// Nothing on screen will change until the next event: the display timer can stop.
  public func isIdle(at now: Double, _ o: SubtitleOptions) -> Bool {
    if pausedAt != nil { return true }
    let t = now - o.offset
    return frame(at: now, o) == nil && !lines.contains { $0.at > t }
  }

  /// The text to show and how much of it is spoken, `progress` (0...1) of the
  /// way through. Progress spreads over the words by their character counts,
  /// and the word being spoken counts as spoken. With `words`, a page of that
  /// many words: the page turns when speech reaches its end, so text does not jitter.
  static func layout(_ text: String, progress: Double, words n: Int?) -> (String, Int) {
    let words = text.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return ("", 0) }
    let reached = progress * Double(words.reduce(0) { $0 + $1.count })
    var current = words.count - 1, sum = 0
    for (k, w) in words.enumerated() {
      sum += w.count
      if Double(sum) > reached { current = k; break }
    }
    let page = max(1, n ?? words.count)
    let first = current / page * page
    let last = min(words.count, first + page) - 1
    let start = words[first].startIndex
    return (String(text[start..<words[last].endIndex]), text[start..<words[current].endIndex].count)
  }
}
