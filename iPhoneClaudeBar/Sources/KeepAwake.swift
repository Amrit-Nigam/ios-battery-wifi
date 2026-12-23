import Cocoa
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

// Keeps the Mac awake while an agent works, then lets it sleep again.
//
// Two separate things have to be held off:
//   - idle sleep: the same power assertion `caffeinate -i` takes. Dies with this process.
//   - lid-close sleep: caffeinate cannot stop this. Only `pmset disablesleep 1` can, and it needs
//     root and outlives the process, so it is handed to a helper that undoes it when we go away.
final class KeepAwake {
    enum Status: Equatable {
        case off, ready, awake, awakeLidOpenOnly, lowBattery, tooHot, blockedByOtherApp
    }

    static let lowBatteryPercent = 10
    private static let ownsLidKey = "keepAwakeOwnsDisableSleep"
    private static let pmset = "/usr/bin/pmset"

    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "keepAwake"); apply() }
    }
    /// Also hold off the screen saver, and with it the lock screen. Off unless asked for: it leaves
    /// an unattended Mac unlocked.
    var screenStaysOn = UserDefaults.standard.bool(forKey: "keepScreenOn") {
        didSet { UserDefaults.standard.set(screenStaysOn, forKey: "keepScreenOn"); apply() }
    }
    private(set) var status: Status = .ready
    private(set) var lidNeedsPermission = false

    private var wanted = false
    private var activity: NSObjectProtocol?
    private var screenActivity: NSObjectProtocol?
    private var lidHelper: Process?
    private var lidPipe: Pipe?
    private var retryLidAfter = Date.distantPast
    private var releases = 0

    init() {
        enabled = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true
        // A power cut or forced restart can skip the helper; undo what the last run left behind.
        if UserDefaults.standard.bool(forKey: Self.ownsLidKey) {
            Self.sudoPmset("0")
            UserDefaults.standard.set(false, forKey: Self.ownsLidKey)
        }
    }

    /// Called on every poll with whether any session still needs the Mac.
    func update(wanted: Bool) {
        self.wanted = wanted
        apply()
    }

    private func apply() {
        let battery = Self.battery()
        let low = battery.map { $0.onBattery && $0.percent <= Self.lowBatteryPercent } ?? false
        let hot = ProcessInfo.processInfo.thermalState == .critical
        if enabled && wanted && !low && !hot {
            hold()
            status = lidHelper != nil || Self.sleepDisabled ? .awake : .awakeLidOpenOnly
        } else {
            release()
            if !enabled { status = .off }
            else if wanted { status = low ? .lowBattery : .tooHot }
            else { status = Self.sleepDisabled ? .blockedByOtherApp : .ready }
        }
        holdScreen(screenStaysOn && activity != nil
                   && Self.screenInUse(lidClosed: Self.lidClosed, externalDisplay: Self.hasExternalDisplay))
    }

    private func holdScreen(_ on: Bool) {
        if on, screenActivity == nil {
            screenActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "Screen stays on while Claude or Codex is working")
        } else if !on, let a = screenActivity {
            ProcessInfo.processInfo.endActivity(a); screenActivity = nil
        }
    }

    /// With the lid shut nobody is looking, so the Mac should lock as usual.
    static func screenInUse(lidClosed: Bool, externalDisplay: Bool) -> Bool { !lidClosed || externalDisplay }

    private func hold() {
        if activity == nil {
            // .userInitiated also exempts us from App Nap, so polling carries on with the lid shut.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
                                                             reason: "Claude or Codex is working")
        }
        // Already disabled means either we hold it, or another app does and it is not ours to undo.
        if Self.sleepDisabled || Date() < retryLidAfter { return }
        dropLid()
        guard Self.sudoPmset("1"), Self.sleepDisabled else {
            lidNeedsPermission = true
            retryLidAfter = Date().addingTimeInterval(60)
            return
        }
        lidNeedsPermission = false
        UserDefaults.standard.set(true, forKey: Self.ownsLidKey)
        startLidHelper()
    }

    private func release() {
        let held = activity != nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        dropLid()
        guard held else { return }
        releases += 1
        let mine = releases
        // Closing the lid is what normally triggers sleep, and that moment has passed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, self.activity == nil, self.releases == mine else { return }
            if Self.shouldSleepNow(lidClosed: Self.lidClosed, externalDisplay: Self.hasExternalDisplay,
                                   sleepDisabled: Self.sleepDisabled) {
                let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
                IOPMSleepSystem(port)
                IOServiceClose(port)
            }
        }
    }

    static func shouldSleepNow(lidClosed: Bool, externalDisplay: Bool, sleepDisabled: Bool) -> Bool {
        lidClosed && !externalDisplay && !sleepDisabled
    }

    // ── lid helper ──
    // Waits for our end of the pipe to close, which happens on release, quit, crash and kill alike.
    private func startLidHelper() {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let forget = Bundle.main.bundleIdentifier.map { " && /usr/bin/defaults delete \($0) \(Self.ownsLidKey)" } ?? ""
        p.arguments = ["-c", "trap '' TERM HUP INT; cat >/dev/null; "
            + "/usr/bin/sudo -n \(Self.pmset) disablesleep 0\(forget)"]
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); lidHelper = p; lidPipe = pipe }
        catch { Self.sudoPmset("0"); UserDefaults.standard.set(false, forKey: Self.ownsLidKey) }
    }

    private func dropLid() {
        guard let helper = lidHelper else { return }
        try? lidPipe?.fileHandleForWriting.close()
        helper.waitUntilExit()
        lidHelper = nil; lidPipe = nil
        // Keep the marker if the undo failed, so the next launch tries again.
        if !Self.sleepDisabled { UserDefaults.standard.set(false, forKey: Self.ownsLidKey) }
    }

    @discardableResult
    private static func sudoPmset(_ value: String) -> Bool {
        run("/usr/bin/sudo", ["-n", pmset, "disablesleep", value])
    }

    @discardableResult
    private static func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// One-time setup: macOS asks for the password, and the rule allows these two commands only.
    func askForLidPermission() {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else { return }
        let rule = "\(user) ALL=(root) NOPASSWD: \(Self.pmset) disablesleep 1, \(Self.pmset) disablesleep 0"
        let shell = "t=$(mktemp) && echo '\(rule)' > $t && /usr/sbin/visudo -cf $t && "
            + "install -m 0440 -o root -g wheel $t /etc/sudoers.d/claudestatus-lid; s=$?; rm -f $t; exit $s"
        let prompt = "claudestatus wants to keep your Mac awake with the lid closed while Claude or Codex is working."
        let script = "do shell script \"\(shell)\" with prompt \"\(prompt)\" with administrator privileges"
        DispatchQueue.global().async {
            let ok = Self.run("/usr/bin/osascript", ["-e", script])
            DispatchQueue.main.async {
                guard ok else { return }
                self.lidNeedsPermission = false
                self.retryLidAfter = .distantPast
                self.apply()
            }
        }
    }

    // ── what the Mac says ──
    private static func rootDomainFlag(_ key: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }
    static var sleepDisabled: Bool { rootDomainFlag("SleepDisabled") }
    static var lidClosed: Bool { rootDomainFlag(kAppleClamshellStateKey) }

    static var hasExternalDisplay: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    static func battery() -> (percent: Int, onBattery: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let percent = d[kIOPSCurrentCapacityKey] as? Int else { continue }
            return (percent, d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue)
        }
        return nil
    }
}
