import AppKit
import SpeakKit

/// The subtitle settings, read from `UserDefaults` (the Subtitles tab writes them).
struct SubtitleStyle {
  static let defaults: [String: Any] = [
    "subtitles": true, "karaoke": true, "showSource": true, "screen": "main",
    "position": Position.topRight.rawValue, "margin": 12.0,
    "fontFamily": "", "fontSize": 22.0, "fontWeight": "Medium",
    "textColor": "#FFFFFF", "highlightColor": "#FFD60A", "backgroundColor": "#000000",
    "backgroundOpacity": 0.72, "cornerRadius": 12.0, "maxWidth": 560.0,
    "wordMode": false, "wordCount": 8, "linger": 1.5, "syncOffsetMs": 0.0,
  ]

  enum Position: String, CaseIterable {
    case topRight, topLeft, topCentre, bottomRight, bottomLeft, bottomCentre
    var title: String {
      switch self {
      case .topRight: "Top right"
      case .topLeft: "Top left"
      case .topCentre: "Top centre"
      case .bottomRight: "Bottom right"
      case .bottomLeft: "Bottom left"
      case .bottomCentre: "Bottom centre"
      }
    }
  }

  static let weights: [(name: String, weight: NSFont.Weight, manager: Int)] = [
    ("Regular", .regular, 5), ("Medium", .medium, 6), ("Semibold", .semibold, 8), ("Bold", .bold, 9), ("Heavy", .heavy, 11),
  ]

  var enabled, karaoke, showSource: Bool
  /// `main`, `mouse`, `all`, or `display:<id>` for one screen.
  var screen: String
  var position: Position
  var margin, maxWidth, cornerRadius: CGFloat
  var font: NSFont
  var text, highlight, background: NSColor
  var options: SubtitleOptions

  static var current: SubtitleStyle {
    let d = UserDefaults.standard
    let size = CGFloat(d.double(forKey: "fontSize"))
    let w = weights.first { $0.name == d.string(forKey: "fontWeight") } ?? weights[1]
    let family = d.string(forKey: "fontFamily") ?? ""
    let font = family.isEmpty ? nil : NSFontManager.shared.font(withFamily: family, traits: [], weight: w.manager, size: size)
    return SubtitleStyle(
      enabled: d.bool(forKey: "subtitles"), karaoke: d.bool(forKey: "karaoke"), showSource: d.bool(forKey: "showSource"),
      screen: d.string(forKey: "screen") ?? "main",
      position: Position(rawValue: d.string(forKey: "position") ?? "") ?? .topRight,
      margin: d.double(forKey: "margin"), maxWidth: max(120, d.double(forKey: "maxWidth")),
      cornerRadius: d.double(forKey: "cornerRadius"),
      font: font ?? .systemFont(ofSize: size, weight: w.weight),
      text: NSColor(hex: d.string(forKey: "textColor")) ?? .white,
      highlight: NSColor(hex: d.string(forKey: "highlightColor")) ?? .systemYellow,
      background: (NSColor(hex: d.string(forKey: "backgroundColor")) ?? .black)
        .withAlphaComponent(d.double(forKey: "backgroundOpacity")),
      options: SubtitleOptions(offset: d.double(forKey: "syncOffsetMs") / 1000, linger: d.double(forKey: "linger"),
                               words: d.bool(forKey: "wordMode") ? max(1, d.integer(forKey: "wordCount")) : nil))
  }
}

extension NSScreen {
  /// Stays the same when screens are rearranged or one of the others is unplugged, unlike its place in `screens`.
  var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
}

/// Shows the timeline's text in a click-through panel at the edge of each chosen
/// screen, redrawn at display rate while there is something to show.
@MainActor
final class Overlay: NSObject {
  private var timeline = SubtitleTimeline()
  private var style: SubtitleStyle
  private var panels: [NSPanel] = []   // one per screen showing text; made when first needed
  private var link: CADisplayLink?
  private var shown: SubtitleFrame?
  private var shownOn: [CGDirectDisplayID] = []

  override init() {
    UserDefaults.standard.register(defaults: SubtitleStyle.defaults)
    style = .current
    super.init()
    NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.restyle() }
    }
    // A display link dies with its screen: start over when the screens change.
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.link?.invalidate()
        self?.link = nil
        self?.restyle()
      }
    }
  }

  func feed(_ event: Event) {
    timeline.feed(event, now: Date().timeIntervalSince1970)
    start()
  }

  /// A made-up job, timed as if spoken: shows the overlay without any audio.
  /// In the language the voice will speak: `auto` detects per job, and these have to match the model.
  static func sampleLines(_ lang: String) -> [String] {
    lang == "no"
      ? ["Slik ser undertekstene ut mens Speakd snakker.",
         "Kari ba Ola lese hele rapporten høyt, og det gjorde han, hvert eneste ord."]
      : ["This is how subtitles look while Speakd talks.",
         "Alice asked Bob to read the report out loud, and he did, every last word of it."]
  }

  func sample(_ lang: String) {
    let lines = Self.sampleLines(lang)
    feed(.job(Job(job: -1, source: "sample", segments: lines)))
    var at = Date().timeIntervalSince1970 + 0.2
    for (i, line) in lines.enumerated() {
      let length = Double(line.count) * 0.065
      feed(.segment(Segment(job: -1, index: i, text: line, at: at, estimate: length)))
      at += length + 0.4
    }
  }

  private func makePanel() -> NSPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.level = .statusBar
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    // Click-through, unlike Tailmouse's picker: the text never gets in the way.
    panel.ignoresMouseEvents = true
    // An LSUIElement app is hardly ever active; a panel would hide with it.
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.contentView = SubtitleView()
    return panel
  }

  /// The screens `style.screen` names. Main is the one the Dock takes room on; with the Dock hidden
  /// it is the one with the menu bar, which `screens` lists first. (`NSScreen.main` is the key
  /// window's screen, and this app rarely has a key window.)
  private func targets() -> [NSScreen] {
    let all = NSScreen.screens
    guard let primary = all.first else { return [] }
    let main = all.first { $0.visibleFrame.minY > $0.frame.minY || $0.visibleFrame.width < $0.frame.width } ?? primary
    switch style.screen {
    case "all": return all
    case "mouse":
      let p = NSEvent.mouseLocation
      return [all.first { NSMouseInRect(p, $0.frame, false) } ?? main]
    case let s where s.hasPrefix("display:"):
      return [all.first { "display:\($0.displayID)" == s } ?? main]   // unplugged: main until it is back
    default: return [main]
    }
  }

  private func restyle() {
    style = .current
    shown = nil   // forces a new layout
    tick()
    start()
  }

  private func start() {
    guard link == nil, style.enabled, let screen = NSScreen.screens.first else { return }
    link = screen.displayLink(target: self, selector: #selector(step))
    link?.add(to: .main, forMode: .common)
  }

  @objc private func step(_ link: CADisplayLink) { tick() }

  private func tick() {
    let now = Date().timeIntervalSince1970
    let frame = style.enabled ? timeline.frame(at: now, style.options) : nil
    let screens = frame == nil ? [] : targets()   // asked every tick: the mouse may have changed screen
    if frame != shown || screens.map(\.displayID) != shownOn { show(frame, on: screens) }
    if !style.enabled || timeline.isIdle(at: now, style.options) {
      link?.invalidate()
      link = nil
    }
  }

  private func show(_ frame: SubtitleFrame?, on screens: [NSScreen]) {
    let ids = screens.map(\.displayID)
    defer { (shown, shownOn) = (frame, ids) }
    while panels.count < screens.count { panels.append(makePanel()) }
    for panel in panels.dropFirst(screens.count) { panel.orderOut(nil) }
    guard let frame else { return }
    let relayout = frame.text != shown?.text || frame.source != shown?.source || ids != shownOn
    let text = attributed(frame)
    for (panel, screen) in zip(panels, screens) {
      guard let view = panel.contentView as? SubtitleView else { continue }
      view.text = text
      view.fill = style.background
      view.radius = style.cornerRadius
      view.needsDisplay = true
      guard relayout else { continue }
      let area = screen.visibleFrame, m = style.margin
      let pad = SubtitleView.pad
      let width = max(120, min(style.maxWidth, area.width - 2 * m))
      let bounds = text.boundingRect(with: CGSize(width: width - 2 * pad.width, height: .greatestFiniteMagnitude),
                                     options: SubtitleView.drawing)
      let size = CGSize(width: ceil(bounds.width) + 2 * pad.width + 1, height: ceil(bounds.height) + 2 * pad.height)
      let p = style.position
      let x = switch p {
      case .topLeft, .bottomLeft: area.minX + m
      case .topRight, .bottomRight: area.maxX - m - size.width
      case .topCentre, .bottomCentre: area.midX - size.width / 2
      }
      let y = [.topLeft, .topRight, .topCentre].contains(p) ? area.maxY - m - size.height : area.minY + m
      panel.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: true)
      panel.orderFrontRegardless()
    }
  }

  /// One string for label and text, so wrapping does not move as the highlight does.
  private func attributed(_ frame: SubtitleFrame) -> NSAttributedString {
    let out = NSMutableAttributedString()
    if style.showSource && !frame.source.isEmpty {
      out.append(NSAttributedString(string: frame.source + "\n", attributes: [
        .font: NSFont.systemFont(ofSize: max(10, style.font.pointSize * 0.55), weight: .semibold),
        .foregroundColor: style.text.withAlphaComponent(0.6),
      ]))
    }
    let body = NSMutableAttributedString(string: frame.text, attributes: [.font: style.font, .foregroundColor: style.text])
    if style.karaoke {
      let spoken = String(frame.text.prefix(frame.spoken)).utf16.count
      body.addAttribute(.foregroundColor, value: style.highlight, range: NSRange(location: 0, length: spoken))
    }
    out.append(body)
    return NSAttributedString(attributedString: out)
  }
}

final class SubtitleView: NSView {
  static let pad = CGSize(width: 14, height: 9)
  static let drawing: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
  var text = NSAttributedString()
  var fill = NSColor.black
  var radius: CGFloat = 12

  override var isFlipped: Bool { true }

  override func draw(_ dirty: CGRect) {
    fill.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    text.draw(with: bounds.insetBy(dx: Self.pad.width, dy: Self.pad.height), options: Self.drawing)
  }
}

extension NSColor {
  convenience init?(hex: String?) {
    guard let hex, hex.hasPrefix("#"), hex.count == 7, let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
    self.init(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
  }

  var hex: String {
    let c = usingColorSpace(.sRGB) ?? .white
    return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
  }
}
