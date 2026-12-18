import Foundation
import Testing
@testable import SpeakKit

// MARK: - SSE parser

@Test func sseDispatchesOnBlankLineAndSkipsComments() {
  var p = SSEParser()
  let out = p.feed(Array(": ping\n\ndata: {\"a\":1}\n\ndata:{\"b\":2}\r\n\r\n".utf8))
  #expect(out == ["{\"a\":1}", "{\"b\":2}"])
}

@Test func sseJoinsDataLinesAndSurvivesPartialChunks() {
  var p = SSEParser()
  #expect(p.feed(Array("data: one\nda".utf8)).isEmpty)
  #expect(p.feed(Array("ta: two\nevent: x\n".utf8)).isEmpty)
  #expect(p.feed(Array("\n".utf8)) == ["one\ntwo"])
  // Multibyte characters split across chunks.
  let bytes = Array("data: blåbær\n\n".utf8)
  #expect(p.feed(bytes[..<10]).isEmpty)
  #expect(p.feed(bytes[10...]) == ["blåbær"])
}

// MARK: - Decoding

@Test func decodesEveryEventType() {
  #expect(Event.parse(#"{"type":"paused"}"#) == .paused)
  #expect(Event.parse(#"{"type":"stopped"}"#) == .stopped)
  #expect(Event.parse(#"{"type":"resumed","shift":2.5}"#) == .resumed(shift: 2.5))
  #expect(Event.parse(#"{"type":"done","job":3}"#) == .done(job: 3))
  #expect(Event.parse(#"{"type":"segment_done","job":3,"index":1,"duration":2.25}"#) == .segmentDone(job: 3, index: 1, duration: 2.25))
  #expect(Event.parse(#"{"type":"segment","job":3,"index":0,"text":"Hi Bob.","at":100.5,"estimate":1.2,"extra":true}"#)
          == .segment(Segment(job: 3, index: 0, text: "Hi Bob.", at: 100.5, estimate: 1.2)))
  #expect(Event.parse(#"{"type":"job","job":3,"source":"claude · demo","lang":"no","voice":"m","segments":["Hei.","Hallo."]}"#)
          == .job(Job(job: 3, source: "claude · demo", lang: "no", voice: "m", segments: ["Hei.", "Hallo."])))
}

@Test func decodesHelloWithStatusAndSettings() throws {
  let json = #"""
  {"type":"hello","status":{"enabled":true,"speaking":true,"paused":false,"queued":2,"loaded":{"en":true,"no":false},
   "job":{"job":7,"source":"speak","lang":"en","voice":"f","text":"Hello Alice."}},
   "settings":{"enabled":true,"replies":"on","autoplay":"headphones","language":"no","voice":"m","speed":1.25,"future":1}}
  """#
  guard case .hello(let status?, let settings?) = Event.parse(json) else { Issue.record("not hello"); return }
  #expect(status.speaking && status.queued == 2 && status.loaded == Loaded(en: true, no: false))
  #expect(status.job?.text == "Hello Alice.")
  #expect(settings.replies && settings.autoplay == "headphones" && settings.speed == 1.25 && settings.voice == "m")
}

@Test func unknownTypeAndOldDaemonStatusStillDecode() throws {
  #expect(Event.parse(#"{"type":"karaoke_v2","words":[1,2]}"#) == .unknown("karaoke_v2"))
  #expect(Event.parse("not json") == nil)
  // The old daemon's /status: `loaded` is a Bool there.
  let s = try JSONDecoder().decode(Status.self, from: Data(#"{"loaded": true, "speaking": false, "queued": 0}"#.utf8))
  #expect(s.loaded == nil && s.enabled && !s.speaking)
}

// MARK: - Timeline

private func segment(_ job: Int, _ index: Int, _ text: String, at: Double, estimate: Double) -> Event {
  .segment(Segment(job: job, index: index, text: text, at: at, estimate: estimate))
}

/// "Alice and Bob" is 5 + 3 + 3 = 11 characters of words over 11 seconds.
private func aliceJob() -> SubtitleTimeline {
  var t = SubtitleTimeline()
  t.feed(.job(Job(job: 1, source: "test", segments: ["Alice and Bob"])), now: 0)
  t.feed(segment(1, 0, "Alice and Bob", at: 10, estimate: 11), now: 0)
  return t
}

@Test func karaokeSpreadsOverWordsByCharacters() {
  let t = aliceJob(), o = SubtitleOptions()
  #expect(t.frame(at: 9.9, o) == nil)
  #expect(t.frame(at: 10, o) == SubtitleFrame(text: "Alice and Bob", spoken: 5, source: "test"))
  #expect(t.frame(at: 14.9, o)?.spoken == 5)     // 4.9 of 11 characters: still "Alice"
  #expect(t.frame(at: 15.5, o)?.spoken == 9)     // into "and"
  #expect(t.frame(at: 18.5, o)?.spoken == 13)    // into "Bob"
  #expect(t.frame(at: 21, o)?.spoken == 13)
}

@Test func durationReplacesEstimateAndOffsetDelays() {
  var t = aliceJob()
  t.feed(.segmentDone(job: 1, index: 0, duration: 5.5), now: 1)
  #expect(t.frame(at: 13, SubtitleOptions())?.spoken == 9)   // halfway in 5.5 s
  #expect(t.frame(at: 10.5, SubtitleOptions(offset: 1)) == nil)
  #expect(t.frame(at: 11, SubtitleOptions(offset: 1))?.spoken == 5)
}

@Test func wordWindowTurnsPages() {
  var t = SubtitleTimeline()
  // Eight words of four characters: each takes 1 s.
  t.feed(segment(1, 0, "aaaa bbbb cccc dddd eeee ffff gggg hhhh", at: 0, estimate: 8), now: 0)
  let o = SubtitleOptions(words: 3)
  #expect(t.frame(at: 0.5, o) == SubtitleFrame(text: "aaaa bbbb cccc", spoken: 4, source: ""))
  #expect(t.frame(at: 2.5, o) == SubtitleFrame(text: "aaaa bbbb cccc", spoken: 14, source: ""))
  #expect(t.frame(at: 3.5, o) == SubtitleFrame(text: "dddd eeee ffff", spoken: 4, source: ""))
  #expect(t.frame(at: 7.5, o) == SubtitleFrame(text: "gggg hhhh", spoken: 9, source: ""))
}

@Test func pauseFreezesAndResumeRestartsTheLine() {
  var t = aliceJob()
  t.feed(segment(1, 1, "Next line.", at: 21, estimate: 2), now: 0)
  t.feed(.paused, now: 12)
  #expect(t.frame(at: 100, SubtitleOptions())?.spoken == 5)
  t.feed(.resumed(shift: 30), now: 42)
  #expect(t.frame(at: 42, SubtitleOptions())?.spoken == 5)   // picks up where it stopped
  #expect(t.frame(at: 51, SubtitleOptions())?.text == "Alice and Bob")   // the stale next line is gone
  // The daemon says the interrupted line again from its start, then announces the next.
  t.feed(segment(1, 0, "Alice and Bob", at: 42.6, estimate: 11), now: 42.6)
  #expect(t.frame(at: 43, SubtitleOptions())?.spoken == 5)
  t.feed(segment(1, 1, "Next line.", at: 54, estimate: 2), now: 50)
  #expect(t.frame(at: 53, SubtitleOptions())?.text == "Alice and Bob")
  #expect(t.frame(at: 54.5, SubtitleOptions())?.text == "Next line.")
}

@Test func stopClearsAtOnce() {
  var t = aliceJob()
  t.feed(.stopped, now: 12)
  #expect(t.frame(at: 12, SubtitleOptions()) == nil)
  #expect(t.isIdle(at: 12, SubtitleOptions()))
}

@Test func lingersAfterTheEndThenGoes() {
  var t = aliceJob()
  t.feed(segment(1, 1, "Then Bob.", at: 22, estimate: 3), now: 0)
  let o = SubtitleOptions(linger: 2)
  #expect(t.frame(at: 21.5, o)?.text == "Alice and Bob")   // gap inside a job: held
  #expect(t.frame(at: 26.5, o)?.text == "Then Bob.")       // ended at 25, lingering
  #expect(t.frame(at: 27.5, o) == nil)
  #expect(t.isIdle(at: 27.5, o))
  t.feed(.done(job: 1), now: 24)                            // done cuts the estimate short
  #expect(t.frame(at: 26.5, o) == nil)
}

@Test func nextJobReplacesWhenItsFirstLineStarts() {
  var t = aliceJob()
  t.feed(.job(Job(job: 2, source: "other", segments: ["Hello."])), now: 1)
  t.feed(segment(2, 0, "Hello.", at: 30, estimate: 1), now: 1)
  let o = SubtitleOptions(linger: 60)
  #expect(t.frame(at: 25, o)?.source == "test")
  #expect(t.frame(at: 30, o) == SubtitleFrame(text: "Hello.", spoken: 6, source: "other"))
  #expect(!t.isIdle(at: 25, SubtitleOptions(linger: 0)))
}

@Test func pausedIsIdleAndAnEarlyDoneDropsWhatWasNotSaid() {
  var t = aliceJob()
  t.feed(segment(1, 1, "Next line.", at: 21, estimate: 2), now: 0)
  t.feed(.paused, now: 12)
  #expect(t.isIdle(at: 500, SubtitleOptions()))            // frozen: no timer needed
  t.feed(.resumed(shift: 1), now: 13)
  t.feed(segment(1, 1, "Next line.", at: 30, estimate: 2), now: 13)
  t.feed(.done(job: 1), now: 14)                           // the player died during the first line
  #expect(t.frame(at: 31, SubtitleOptions()) == nil)
}

// MARK: - Recent jobs and models

@Test func aReplayMovesItsRecentEntryToTheTop() {
  var recent: [Job] = []
  recent.remember(Job(job: 1, source: "claude · demo", segments: ["Alice asked Bob.", "He said yes."]))
  recent.remember(Job(job: 2, source: "codex · demo", segments: ["Something else."]))
  // The replay: a new id, and the daemon cut the same words into one segment.
  recent.remember(Job(job: 3, source: "claude · demo", segments: ["Alice asked Bob. He said yes."]))
  #expect(recent.map(\.job) == [3, 2])
  // The same words from another source are another entry.
  recent.remember(Job(job: 4, source: "codex · demo", segments: ["Alice asked Bob. He said yes."]))
  #expect(recent.map(\.job) == [4, 3, 2])
  for n in 5...20 { recent.remember(Job(job: n, source: "", segments: ["line \(n)"])) }
  #expect(recent.count == 10 && recent.first?.job == 20)
}

@Test func statusCarriesModelStatesAndFallsBackToLoaded() {
  guard case .status(let s) = Event.parse(#"{"type":"status","status":{"loaded":{"en":true,"no":false},"models":{"en":{"model":"hf://example/caramel-fork","state":"loaded","error":""},"no":{"model":"/models/My Phonon","state":"downloading","error":"x"}}}}"#) else {
    Issue.record("no status"); return
  }
  #expect(s.model("en").loaded && s.model("en").name(default: "Caramel-2") == "example/caramel-fork")
  #expect(s.model("no").busy && s.model("no").name(default: "Phonon") == "My Phonon" && s.model("no").error == "x")
  // A daemon from before /model sends only `loaded`.
  guard case .status(let old) = Event.parse(#"{"type":"status","status":{"loaded":{"en":true,"no":false}}}"#) else {
    Issue.record("no status"); return
  }
  #expect(old.model("en").loaded && !old.model("no").loaded && old.model("no").name(default: "Phonon") == "Phonon")
}
