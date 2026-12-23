import Cocoa
import ServiceManagement

// iPhone & Claude — a menu-bar app showing the iPhone's battery next to a live pixel "bloom"
// loader whose color reflects Claude Code's state, plus the current status text.
//
//   GET http://127.0.0.1:4770/battery -> { phone: { level, charging, present, stale, source } }
//   GET http://127.0.0.1:4770/agents  -> { primary: session, sessions: [session], hold }
//     session = { agent, client, state, label, tool, project, startedAt }
//
// No Mac battery (macOS shows that natively). The creature is drawn procedurally — no GIFs.

let SERVER = "http://127.0.0.1:4770"
let POLL_SECONDS = 2.0
let ANIM_FPS = 30.0

// State -> bloom color (RGB 0-255), matching the pixloader variants the user supplied.
let COL_CODING = (CGFloat(222), CGFloat(115), CGFloat(86))   // #DE7356  working / thinking
let COL_CODEX  = (CGFloat(59), CGFloat(130), CGFloat(246))   // #3B82F6  Codex working / thinking
let COL_ALERT  = (CGFloat(242), CGFloat(242), CGFloat(4))    // #F2F204  waiting / permission
let COL_DONE   = (CGFloat(4),   CGFloat(242), CGFloat(11))   // #04F20B  finished turn
let COL_IDLE   = (CGFloat(110), CGFloat(110), CGFloat(122))  // calm gray for idle / offline

// ── Pixel "bloom" loader, ported from the supplied canvas script ──────────────────────────────
// A fixed ring of pixels pulses outward: each cell's alpha = a distance-based floor plus a
// sin² ripple driven by time and radius, giving the breathing bloom.
enum Bloom {
    static let offsets: [(Int, Int)] = [
        (-1,-1),(0,-1),(1,-1),(-2,-1),(2,-1),(-2,0),(-1,0),(0,0),(1,0),(2,0),
        (-2,1),(-1,1),(0,1),(1,1),(2,1),(-1,-2),(0,-2),(1,-2),(2,-2),(-2,-2),
        (-1,2),(0,2),(1,2),(2,2),(-2,2),(0,-3),(1,-3),(-1,-3),(2,-3),(-2,-3),
        (3,-2),(3,-1),(3,0),(3,1),(3,2),(2,3),(1,3),(0,3),(-1,3),(-2,3),
        (-3,2),(-3,1),(-3,0),(-3,-1),(-3,-2),(0,-4),(1,-4),(-1,-4),(2,-4),(-2,-4),
        (3,-3),(4,-2),(4,-1),(4,0),(4,1),(4,2),(3,3),(2,4),(1,4),(0,4),
        (-1,4),(-2,4),(-3,3),(-4,2),(-4,1),(-4,0),(-4,-1),(-4,-2),(-3,-3),
    ]

    static func image(time: Double, rgb: (CGFloat, CGFloat, CGFloat), height: CGFloat) -> NSImage {
        let cell = max(1, (height / 9).rounded(.down))
        let box = cell * 9
        let center = box / 2
        let img = NSImage(size: NSSize(width: box, height: box))
        img.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .none
        for (c, i) in offsets {
            let u = (Double(c * c + i * i)).squareRoot()
            let base: Double = u < 2.5 ? 0.4 : (u < 3.5 ? 0.2 : 0.06)
            let s = max(0.0, sin(0.0016 * time - 0.28 * u))
            let alpha = min(1.0, base + 0.65 * s * s)
            NSColor(srgbRed: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: CGFloat(alpha)).setFill()
            let x = (center + CGFloat(c) * cell).rounded()
            let y = (center + CGFloat(i) * cell).rounded()
            NSBezierPath(rect: NSRect(x: x, y: y, width: cell, height: cell)).fill()
        }
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}

// ── WanderingEyes loader — the idle animation ─────────────────────────────────────────────────
// Port of the supplied React <WanderingEyes>: two eyes whose pupils glance left, right and down on
// a 10s loop, with quick blinks (the eyes squash vertically). Rendered as a template (white masked
// by alpha) so the menu bar tints it to the foreground color — black on light bars, white on dark.
enum WanderingEyes {
    // Pupil offset in units of `travel`, as fractions in [-1, 1]: (x: +right, y: +down).
    static func offset(_ t: Double) -> (Double, Double) {
        func lerp(_ a: (Double, Double), _ b: (Double, Double), _ f: Double) -> (Double, Double) {
            (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f)
        }
        let c = (0.0, 0.0), l = (-1.0, 0.0), r = (1.0, 0.0), d = (0.0, 1.0)
        switch t {
        case ..<0.10: return c
        case ..<0.13: return lerp(c, l, (t - 0.10) / 0.03)
        case ..<0.40: return l
        case ..<0.43: return lerp(l, r, (t - 0.40) / 0.03)
        case ..<0.70: return r
        case ..<0.73: return lerp(r, d, (t - 0.70) / 0.03)
        case ..<0.90: return d
        case ..<0.93: return lerp(d, c, (t - 0.90) / 0.03)
        default: return c
        }
    }

    // Eye-height multiplier: dips to 0.375 at each blink instant, 1.0 otherwise.
    static func blink(_ t: Double) -> Double {
        let p = t * 100
        var f = 1.0
        for c in [11.0, 21, 41, 61, 71, 91, 99] where abs(p - c) < 1 {
            f = min(f, 0.375 + (1 - 0.375) * abs(p - c))
        }
        return f
    }

    static func image(time: Double, height: CGFloat) -> NSImage {
        let dur = 10000.0
        let t = time.truncatingRemainder(dividingBy: dur) / dur
        let eyeD = (height * 0.66).rounded()
        let gap = max(2, (height * 0.16).rounded())
        let pupilD = (eyeD * 0.5).rounded()
        let travel = eyeD * 0.22
        let boxW = eyeD * 2 + gap
        let (ox, oy) = offset(t)
        let bf = CGFloat(blink(t))
        let img = NSImage(size: NSSize(width: boxW, height: height))
        img.lockFocus()
        for i in 0..<2 {
            let cx = eyeD / 2 + CGFloat(i) * (eyeD + gap)
            let cy = height / 2
            let eh = eyeD * bf
            NSColor(white: 1, alpha: 0.40).setFill()    // eye white — dim ring (template-tinted)
            NSBezierPath(ovalIn: NSRect(x: cx - eyeD / 2, y: cy - eh / 2, width: eyeD, height: eh)).fill()
            let px = cx + CGFloat(ox) * travel
            let py = cy - CGFloat(oy) * travel          // +down -> lower y in AppKit
            let ph = pupilD * bf
            NSColor(white: 1, alpha: 1).setFill()       // solid pupil
            NSBezierPath(ovalIn: NSRect(x: px - pupilD / 2, y: py - ph / 2, width: pupilD, height: ph)).fill()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }
}

// ── Lucide "zap" (classic polygon), white template — the charging marker ──────────────────────
func lucideZap(height: CGFloat) -> NSImage {
    let pts: [(CGFloat, CGFloat)] = [(13,2),(3,14),(12,14),(11,22),(21,10),(12,10),(13,2)]
    let s = height / 24.0
    let img = NSImage(size: NSSize(width: (24 * s).rounded(), height: height))
    img.lockFocus()
    let p = NSBezierPath()
    for (i, pt) in pts.enumerated() {
        let q = NSPoint(x: pt.0 * s, y: (24 - pt.1) * s)
        if i == 0 { p.move(to: q) } else { p.line(to: q) }
    }
    p.close()
    NSColor.white.setFill(); p.fill()
    img.unlockFocus()
    img.isTemplate = true
    return img
}

// ── Sliding toggle switch for menu rows (ported from m1ckc3s/claude-status-bar) ───────────────
// NSSwitch can't show its accent inside a menu's vibrant window, so the track + knob are drawn as
// layers and the "on" color is filled explicitly; the knob slides on a spring.
final class ToggleView: NSView {
    static let w: CGFloat = 33, h: CGFloat = 16
    private let track = CALayer()
    private let knob = CALayer()
    private var lastToggle = Date.distantPast
    private var hovered = false
    var isOn: Bool { didSet { updateState(animated: true) } }
    var onToggle: ((Bool) -> Void)?

    init(isOn: Bool) {
        self.isOn = isOn
        super.init(frame: NSRect(x: 0, y: 0, width: ToggleView.w, height: ToggleView.h))
        layer = CALayer(); wantsLayer = true
        track.frame = bounds; track.cornerRadius = bounds.height / 2
        layer?.addSublayer(track)
        let kh = bounds.height - 4, kw = kh + 3
        knob.bounds = CGRect(x: 0, y: 0, width: kw, height: kh)
        knob.cornerRadius = kh / 2
        knob.backgroundColor = NSColor.white.cgColor
        layer?.addSublayer(knob)
        updateState(animated: false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: ToggleView.w, height: ToggleView.h) }

    private func knobCenter() -> CGPoint {
        let kw = knob.bounds.width
        return CGPoint(x: isOn ? bounds.width - kw / 2 - 2 : kw / 2 + 2, y: bounds.height / 2)
    }
    private func trackColor() -> CGColor {
        if isOn {
            let accent = NSColor.controlAccentColor
            return (hovered ? (accent.blended(withFraction: 0.10, of: .white) ?? accent) : accent).cgColor
        }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let base: CGFloat = dark ? 1.0 : 0.0
        let alpha: CGFloat = (dark ? 0.30 : 0.34) + (hovered ? 0.10 : 0)
        return NSColor(white: base, alpha: alpha).cgColor
    }
    private func updateState(animated: Bool) {
        let toColor = trackColor(), toPos = knobCenter()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if animated {
            let spring = CASpringAnimation(keyPath: "position")
            spring.fromValue = NSValue(point: knob.presentation()?.position ?? knob.position)
            spring.toValue = NSValue(point: toPos)
            spring.damping = 16; spring.stiffness = 260; spring.mass = 1; spring.initialVelocity = 0
            spring.duration = spring.settlingDuration
            knob.add(spring, forKey: "position")
            let col = CABasicAnimation(keyPath: "backgroundColor")
            col.fromValue = track.presentation()?.backgroundColor ?? track.backgroundColor
            col.toValue = toColor; col.duration = 0.2
            track.add(col, forKey: "backgroundColor")
        }
        knob.position = toPos; track.backgroundColor = toColor
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateState(animated: false) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updateState(animated: false) }
    override func mouseExited(with event: NSEvent) { hovered = false; updateState(animated: false) }
    override func mouseDown(with event: NSEvent) {
        guard Date().timeIntervalSince(lastToggle) > 0.1 else { return }
        lastToggle = Date(); isOn.toggle(); onToggle?(isOn)
    }
}

// ── Parsed state ──────────────────────────────────────────────────────────────────────────────
struct Phone { var level: Int; var charging: Bool; var present: Bool; var stale: Bool; var source: String? }
struct Airpods { var earbuds: Int?; var caseLevel: Int?; var connected: Bool }
struct Session {
    var state: String, label: String?, tool: String?, project: String?, startedAt: Double, agent: String?, client: String?

    init(_ obj: [String: Any]) {
        state = (obj["state"] as? String ?? "idle").lowercased()
        label = obj["label"] as? String
        tool = obj["tool"] as? String
        project = obj["project"] as? String
        startedAt = (obj["startedAt"] as? NSNumber)?.doubleValue ?? 0
        agent = obj["agent"] as? String
        client = obj["client"] as? String
    }
    var isWorking: Bool { state == "thinking" || state == "tool" }
}

// ── Controller ────────────────────────────────────────────────────────────────────────────────
final class Controller: NSObject, NSMenuDelegate {
    let phoneItem   = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let airpodsItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let claudeItem  = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    let barH = NSStatusBar.system.thickness
    lazy var zapIcon: NSImage = lucideZap(height: (barH * 0.62).rounded())
    lazy var phoneIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "iphone", accessibilityDescription: "iPhone")
        img?.isTemplate = true
        return img
    }()
    lazy var airpodsIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "airpods", accessibilityDescription: "AirPods")
        img?.isTemplate = true
        return img
    }()

    var bloomColor = COL_IDLE
    var idleMode = true                          // idle/offline -> brew loader; else -> bloom
    let started = Date()
    var pollTimer: Timer?
    var animTimer: Timer?

    var phone: Phone?
    var airpods: Airpods?
    var claude: Session?                         // the session the menu bar shows
    var sessions: [Session] = []
    var reachable = false
    let keepAwake = KeepAwake()
    var lastAgentsReply = Date.distantPast

    var lastState: String?                       // for one-shot sound on transition
    var soundOn = UserDefaults.standard.object(forKey: "soundOn") as? Bool ?? true
    var showTimer = UserDefaults.standard.object(forKey: "showTimer") as? Bool ?? true
    var showPhone = UserDefaults.standard.object(forKey: "showPhone") as? Bool ?? true
    var showAirpods = UserDefaults.standard.object(forKey: "showAirpods") as? Bool ?? true
    var showLabel = UserDefaults.standard.object(forKey: "showLabel") as? Bool ?? false

    var baseLabel = "—"                          // status text without the elapsed timer
    var claudeStartedAt = 0.0                    // unix start of the current busy run (0 = not busy)
    var lastTitleSec = -1

    func start() {
        phoneItem.menu = makeMenu()
        claudeItem.menu = makeMenu()
        phoneItem.button?.imagePosition = .imageLeft
        phoneItem.button?.image = phoneIcon
        phoneItem.button?.title = " …"
        phoneItem.isVisible = showPhone
        airpodsItem.menu = makeMenu()
        airpodsItem.button?.imagePosition = .imageLeft
        airpodsItem.button?.image = airpodsIcon
        airpodsItem.button?.title = " …"
        airpodsItem.isVisible = showAirpods
        claudeItem.button?.imagePosition = .imageLeft
        renderClaude()

        let p = Timer(timeInterval: POLL_SECONDS, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(p, forMode: .common); pollTimer = p; poll()
        let a = Timer(timeInterval: 1.0 / ANIM_FPS, repeats: true) { [weak self] _ in self?.animTick() }
        RunLoop.main.add(a, forMode: .common); animTimer = a
    }

    // ── networking ──
    func poll() {
        fetch("/battery") { [weak self] obj in
            guard let self = self else { return }
            if let obj = obj {
                self.reachable = true
                if let p = obj["phone"] as? [String: Any] {
                    self.phone = Phone(level: p["level"] as? Int ?? 0,
                                       charging: p["charging"] as? Bool ?? false,
                                       present: p["present"] as? Bool ?? false,
                                       stale: p["stale"] as? Bool ?? false,
                                       source: p["source"] as? String)
                } else { self.phone = nil }
                if let a = obj["airpods"] as? [String: Any] {
                    self.airpods = Airpods(earbuds: a["earbuds"] as? Int,
                                           caseLevel: a["case"] as? Int,
                                           connected: a["connected"] as? Bool ?? false)
                } else { self.airpods = nil }
            } else { self.reachable = false }
            DispatchQueue.main.async { self.renderPhone(); self.renderAirpods() }
        }
        fetch("/agents") { [weak self] obj in
            DispatchQueue.main.async { self?.applyAgents(obj) }
        }
    }

    func applyAgents(_ obj: [String: Any]?) {
        if let obj = obj, let primary = obj["primary"] as? [String: Any] {
            claude = Session(primary)
            sessions = (obj["sessions"] as? [[String: Any]] ?? []).map(Session.init)
            lastAgentsReply = Date()
            keepAwake.update(wanted: obj["hold"] as? Bool ?? false)
        } else if Date().timeIntervalSince(lastAgentsReply) > 60 {
            // A restarting server must not put a working Mac to sleep; a dead one must not keep it up.
            claude = nil; sessions = []
            keepAwake.update(wanted: false)
        }
        renderClaude()
    }

    func fetch(_ path: String, _ done: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: SERVER + path) else { return done(nil) }
        var req = URLRequest(url: url); req.timeoutInterval = 4
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return done(nil) }
            done(obj)
        }.resume()
    }

    // ── rendering ──
    func renderPhone() {
        guard let b = phoneItem.button else { return }
        if !reachable {
            b.image = phoneIcon; b.title = " 4770?"
        } else if let p = phone, p.present {
            b.image = p.charging ? zapIcon : phoneIcon   // charging glyph replaces the phone
            b.title = " \(p.level)%"
        } else {
            b.image = phoneIcon; b.title = " —"
        }
    }

    func renderAirpods() {
        guard let b = airpodsItem.button else { return }
        b.image = airpodsIcon
        if !reachable {
            b.title = " 4770?"
        } else if let a = airpods, a.connected, let e = a.earbuds {
            b.title = " \(e)%"
        } else {
            b.title = " —"
        }
    }

    func renderClaude() {
        let st = reachable ? (claude?.state ?? "idle") : "offline"
        switch st {
        case "thinking", "tool":      bloomColor = claude.map(color) ?? COL_CODING; idleMode = false
        case "waiting", "permission": bloomColor = COL_ALERT;  idleMode = false
        case "done":                  bloomColor = COL_DONE;   idleMode = false
        default:                      idleMode = true                 // idle / offline -> eyes
        }
        // One-shot sound when the state transitions into "done" or "needs you".
        if st != lastState {
            if st == "done" { play("Glass") }
            else if st == "waiting" || st == "permission" { play("Ping") }
            lastState = st
        }
        // Idle/offline shows just the eyes — no status word. Busy states keep their label.
        baseLabel = idleMode ? "" : (claude?.label ?? claude?.state.capitalized ?? "—")
        claudeStartedAt = reachable ? (claude?.startedAt ?? 0) : 0
        applyClaudeTitle()
    }

    func applyClaudeTitle() {
        var t = showLabel ? baseLabel : ""
        if showTimer, claudeStartedAt > 0 {
            let e = Int(Date().timeIntervalSince1970 - claudeStartedAt)
            if e >= 0 { t += "  " + fmtElapsed(e) }
        }
        claudeItem.button?.title = t.isEmpty ? "" : " " + t
    }

    func fmtElapsed(_ s: Int) -> String {
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        if s >= 60 { return String(format: "%d:%02d", s / 60, s % 60) }
        return "\(s)s"
    }

    func play(_ name: String) {
        guard soundOn else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    // Launch at login via SMAppService (macOS 13+). Registers this app bundle as a login item.
    var loginEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }
    func setLogin(_ on: Bool) {
        if #available(macOS 13.0, *) {
            do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { NSLog("login item error: \(error)") }
        }
    }

    func animTick() {
        let t = Date().timeIntervalSince(started) * 1000
        let h = (barH - 1).rounded()
        claudeItem.button?.image = idleMode
            ? WanderingEyes.image(time: t, height: h)
            : Bloom.image(time: t, rgb: bloomColor, height: h)

        // Advance the elapsed timer once per second while a run is active.
        if showTimer, claudeStartedAt > 0 {
            let sec = Int(Date().timeIntervalSince1970)
            if sec != lastTitleSec { lastTitleSec = sec; applyClaudeTitle() }
        }
    }

    // ── menu ──
    func makeMenu() -> NSMenu {
        let m = NSMenu(); m.delegate = self; m.autoenablesItems = false; return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(header("iPhone"))
        if !reachable { menu.addItem(info("Server unreachable")) }
        else if let p = phone, p.present {
            var s = "\(p.level)%"
            if p.charging { s += " · charging" }
            if p.stale { s += " · stale" }
            if let src = p.source { s += " · \(src)" }
            menu.addItem(info(s))
        } else { menu.addItem(info("Unreachable")) }

        menu.addItem(header("AirPods"))
        if !reachable { menu.addItem(info("Server unreachable")) }
        else if let a = airpods, a.connected {
            var s = a.earbuds.map { "\($0)%" } ?? "—"
            if let c = a.caseLevel { s += " · case \(c)%" }
            menu.addItem(info(s))
        } else { menu.addItem(info("Not connected")) }

        addSessions(to: menu)

        menu.addItem(header("Keep awake"))
        menu.addItem(info(keepAwakeText))
        if keepAwake.enabled && keepAwake.lidNeedsPermission {
            menu.addItem(action("Allow working with the lid closed…", #selector(allowLid)))
        }

        menu.addItem(header("Settings"))
        menu.addItem(toggleRow(title: "Keep awake while working", isOn: keepAwake.enabled) { [weak self] on in
            self?.keepAwake.enabled = on
        })
        menu.addItem(toggleRow(title: "Keep screen on while working", isOn: keepAwake.screenStaysOn) { [weak self] on in
            self?.keepAwake.screenStaysOn = on
        })
        menu.addItem(toggleRow(title: "Show phone battery", isOn: showPhone) { [weak self] on in
            self?.showPhone = on
            UserDefaults.standard.set(on, forKey: "showPhone")
            self?.phoneItem.isVisible = on
        })
        menu.addItem(toggleRow(title: "Show AirPods battery", isOn: showAirpods) { [weak self] on in
            self?.showAirpods = on
            UserDefaults.standard.set(on, forKey: "showAirpods")
            self?.airpodsItem.isVisible = on
        })
        menu.addItem(toggleRow(title: "Show status text", isOn: showLabel) { [weak self] on in
            self?.showLabel = on
            UserDefaults.standard.set(on, forKey: "showLabel")
            self?.applyClaudeTitle()
        })
        menu.addItem(toggleRow(title: "Show timer", isOn: showTimer) { [weak self] on in
            self?.showTimer = on
            UserDefaults.standard.set(on, forKey: "showTimer")
            self?.applyClaudeTitle()
        })
        menu.addItem(toggleRow(title: "Play sounds", isOn: soundOn) { [weak self] on in
            self?.soundOn = on
            UserDefaults.standard.set(on, forKey: "soundOn")
            if on { self?.play("Glass") }
        })
        if #available(macOS 13.0, *) {
            menu.addItem(toggleRow(title: "Start at login", isOn: loginEnabled) { [weak self] on in
                self?.setLogin(on)
            })
        }

        menu.addItem(.separator())
        menu.addItem(action("Open dashboard", #selector(openDashboard)))
        menu.addItem(action("Refresh now", #selector(refreshNow)))
        menu.addItem(.separator())
        let q = action("Quit", #selector(quit)); q.keyEquivalent = "q"; menu.addItem(q)
    }

    // Every session with something to say, grouped by agent; quiet ones collapse into one line.
    func addSessions(to menu: NSMenu) {
        for (agent, title) in [("claude", "Claude"), ("codex", "Codex")] {
            menu.addItem(header(title))
            guard reachable else { menu.addItem(info("Offline")); continue }
            let active = sessions.filter { $0.agent == agent && $0.state != "idle" }
            if active.isEmpty { menu.addItem(info("Idle")) }
            for s in active {
                var text = s.project.flatMap { $0.isEmpty ? nil : $0 } ?? title
                text += " · " + (s.label ?? s.state.capitalized)
                if s.startedAt > 0 {
                    text += " · " + fmtElapsed(max(0, Int(Date().timeIntervalSince1970 - s.startedAt)))
                }
                if s.client == "cli" { text += " · CLI" }
                let item = info(text)
                item.image = dot(color(of: s))
                menu.addItem(item)
            }
        }
    }

    func color(of s: Session) -> (CGFloat, CGFloat, CGFloat) {
        switch s.state {
        case "waiting", "permission": return COL_ALERT
        case "done": return COL_DONE
        default: return s.agent == "codex" ? COL_CODEX : COL_CODING
        }
    }

    func dot(_ rgb: (CGFloat, CGFloat, CGFloat)) -> NSImage {
        NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor(srgbRed: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: 1).setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }

    var keepAwakeText: String {
        switch keepAwake.status {
        case .off:               return "Off, the Mac sleeps as usual"
        case .ready:             return "Nothing running, the Mac can sleep"
        case .awake:             return "Awake, you can close the lid"
        case .awakeLidOpenOnly:  return "Awake while the lid stays open"
        case .lowBattery:        return "Battery at \(KeepAwake.lowBatteryPercent)% or less, the Mac can sleep"
        case .tooHot:            return "Mac is too hot, it can sleep"
        case .blockedByOtherApp: return "Nothing running, but another app is blocking sleep"
        }
    }

    func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: ""); it.isEnabled = false; return it
    }

    func toggleRow(title: String, isOn: Bool, onToggle: @escaping (Bool) -> Void) -> NSMenuItem {
        let width: CGFloat = 250, height: CGFloat = 24, leftInset: CGFloat = 14, rightInset: CGFloat = 12
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        row.autoresizingMask = [.width]
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.menuFont(ofSize: 0)
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: leftInset, y: (height - label.frame.height) / 2))
        label.autoresizingMask = [.maxXMargin]
        row.addSubview(label)
        let toggle = ToggleView(isOn: isOn)
        toggle.onToggle = onToggle
        toggle.setFrameOrigin(NSPoint(x: width - toggle.frame.width - rightInset, y: (height - toggle.frame.height) / 2))
        toggle.autoresizingMask = [.minXMargin]
        row.addSubview(toggle)
        let item = NSMenuItem(); item.view = row; return item
    }

    func info(_ t: String) -> NSMenuItem {
        let it = NSMenuItem(title: t, action: nil, keyEquivalent: ""); it.isEnabled = false; return it
    }
    func action(_ t: String, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: t, action: sel, keyEquivalent: ""); it.target = self; it.isEnabled = true; return it
    }

    @objc func openDashboard() { if let u = URL(string: SERVER + "/battery") { NSWorkspace.shared.open(u) } }
    @objc func refreshNow() { poll() }
    @objc func allowLid() { keepAwake.askForLidPermission() }
    @objc func quit() { NSApp.terminate(nil) }
}

// ── entry point ──
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
controller.start()
app.run()
