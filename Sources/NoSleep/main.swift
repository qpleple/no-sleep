import Cocoa
import IOKit.pwr_mgt
import LocalAuthentication

/// The three states, cycled by a left click on the menu bar icon.
enum Mode: Int, CaseIterable {
    case off        // white  – normal behaviour, Mac may sleep
    case awake      // yellow – no idle sleep while the lid is open
    case lidClosed  // red    – no sleep at all, even with the lid closed

    var next: Mode { Mode(rawValue: (rawValue + 1) % Mode.allCases.count)! }

    var title: String {
        switch self {
        case .off:       return "Off – sleep allowed"
        case .awake:     return "Awake – no sleep while lid open"
        case .lidClosed: return "Insomniac – no sleep even with lid closed"
        }
    }

    var color: NSColor? {
        switch self {
        case .off:       return nil               // template image: adapts to the menu bar
        case .awake:     return .systemYellow
        case .lidClosed: return .systemRed
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let symbolName = "cup.and.saucer.fill"
    private var statusItem: NSStatusItem!
    private var mode: Mode = .off
    private var assertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
    private var sleepDisabled = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(clicked)
            // Act on mouse-down and skip the press highlight, so a click just recolors the icon
            // without the menu bar entering its tracking/highlight mode.
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            (button.cell as? NSButtonCell)?.highlightsBy = []
        }
        // If a previous run left system sleep disabled, reflect that instead of hiding it.
        if isSleepDisabledSystemWide() {
            sleepDisabled = true
            mode = .lidClosed
            acquireAssertion()
            acquireDisplayAssertion()
        }
        render()
        startLidWatch()
    }

    // MARK: - Lock on lid close (red only)

    // In red the display stays awake, so the idle lock never fires. Lock the session ourselves when
    // the lid closes: apps keep running, Claude in Chrome and per-window screenshots still work,
    // only full-screen captures and remote desktop show the lock screen.
    private var lidWasClosed = false
    private var notifyPort: IONotificationPortRef?
    private var lidNotifier: io_object_t = 0
    private var noNapActivity: NSObjectProtocol?

    /// Kernel notification on clamshell changes (no polling: a background menu bar app gets
    /// App Napped and its timers are delayed far beyond a lid close).
    private func startLidWatch() {
        noNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "Lock the session when the lid closes")
        lidWasClosed = isLidClosed()
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { refcon, _, messageType, _ in
            guard let refcon, messageType == 0xE003_4100 /* kIOPMMessageClamshellStateChange */ else { return }
            Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue().lidChanged()
        }, refcon, &lidNotifier)
        IOObjectRelease(root)
    }

    private func lidChanged() {
        let closed = isLidClosed()
        NSLog("NoSleep: lid %@ (mode %d)", closed ? "closed" : "open", mode.rawValue)
        if closed && !lidWasClosed && mode == .lidClosed {
            NSLog("NoSleep: locking session")
            lockScreen()
        }
        lidWasClosed = closed
    }

    private func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    func applicationWillTerminate(_ notification: Notification) {
        apply(.off)
    }

    // MARK: - Interaction

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseDown {
            showMenu()
        } else {
            apply(mode.next)
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        for m in Mode.allCases {
            let item = NSMenuItem(title: m.title, action: #selector(menuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = m.rawValue
            item.state = (m == mode) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit NoSleep", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil   // so the next left click cycles instead of opening the menu
    }

    @objc private func menuPicked(_ sender: NSMenuItem) {
        if let m = Mode(rawValue: sender.tag) { apply(m) }
    }

    // MARK: - State machine

    private func apply(_ requested: Mode) {
        // Entering red: confirm with Touch ID (or the login password) once the sudoers rule is in
        // place. Without the rule, the admin prompt is the confirmation, so skip Touch ID.
        if requested == .lidClosed && !sleepDisabled {
            let enterRed = { [weak self] in
                guard let self else { return }
                if self.setSystemSleepDisabled(true) {
                    self.sleepDisabled = true
                    self.commit(.lidClosed)
                } else {
                    self.commit(.awake)   // prompt cancelled: fall back to yellow
                }
            }
            if hasSudoRule {
                authenticate { [weak self] ok in ok ? enterRed() : self?.commit(.awake) }
            } else {
                enterRed()
            }
            return
        }

        var new = requested
        // Leaving red: re-enabling sleep is harmless, so no confirmation.
        if new != .lidClosed && sleepDisabled {
            if setSystemSleepDisabled(false) {
                sleepDisabled = false
            } else {
                new = .lidClosed  // couldn't re-enable sleep, stay honest about it
            }
        }
        commit(new)
    }

    private func commit(_ new: Mode) {
        // Yellow and red: hold a power assertion against idle sleep.
        if new == .off { releaseAssertion() } else { acquireAssertion() }
        // Red: also keep the display awake. With the lid closed the screen is not cut by the lid
        // but by the display idle timer; once it is off, nothing can wake it remotely, so screen
        // capture and remote desktop only see black.
        if new == .lidClosed { acquireDisplayAssertion() } else { releaseDisplayAssertion() }
        mode = new
        render()
    }

    /// Touch ID, Apple Watch or the login password, whichever the Mac offers.
    private func authenticate(_ completion: @escaping (Bool) -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            completion(true)   // no local authentication available: don't lock the user out of red
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "turn on Insomniac mode (no sleep, even with the lid closed)") { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private func acquireAssertion() {
        guard assertionID == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "NoSleep menu bar app" as CFString,
            &assertionID)
    }

    private func acquireDisplayAssertion() {
        guard displayAssertionID == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "NoSleep menu bar app (display)" as CFString,
            &displayAssertionID)
    }

    private func releaseDisplayAssertion() {
        guard displayAssertionID != 0 else { return }
        IOPMAssertionRelease(displayAssertionID)
        displayAssertionID = 0
    }

    private func releaseAssertion() {
        guard assertionID != 0 else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }

    // MARK: - pmset (needs root)

    private static let sudoRulePath = "/etc/sudoers.d/nosleep"

    /// Whether the sudoers rule installed by NoSleep exists. It only allows `pmset -a disablesleep 0|1`.
    private var hasSudoRule: Bool { FileManager.default.fileExists(atPath: Self.sudoRulePath) }

    /// Runs pmset through the NoSleep sudoers rule (no prompt). If the rule is missing or broken,
    /// shows the macOS administrator prompt once: it runs pmset and installs the rule.
    private func setSystemSleepDisabled(_ disabled: Bool) -> Bool {
        let value = disabled ? "1" : "0"
        if run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]).status == 0 {
            return true
        }
        return runAsAdminInstallingRule("/usr/bin/pmset -a disablesleep \(value)")
    }

    private func runAsAdminInstallingRule(_ command: String) -> Bool {
        let rule = "\(NSUserName()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        let tmp = NSTemporaryDirectory() + "nosleep-sudoers-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        var script = command
        if (try? rule.write(toFile: tmp, atomically: true, encoding: .utf8)) != nil {
            // Install only if visudo validates it; a failed install must not fail the pmset call.
            script += " && { /usr/sbin/visudo -cf '\(tmp)' >/dev/null && /usr/bin/install -m 0440 -o root -g wheel '\(tmp)' \(Self.sudoRulePath) || true; }"
        }
        let source = "do shell script \"\(script)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    private func isSleepDisabledSystemWide() -> Bool {
        let out = run("/usr/bin/pmset", ["-g"]).output
        return out.contains("SleepDisabled") && out.range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
    }

    private func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: - Icon

    private func render() {
        guard let button = statusItem.button else { return }
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: mode.title) else {
            // Symbol unavailable: never leave the item blank.
            button.image = nil
            button.title = "☕"
            button.contentTintColor = mode.color
            button.toolTip = mode.title
            return
        }
        var config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        if let color = mode.color {
            config = config.applying(.init(paletteColors: [color]))
            button.image = base.withSymbolConfiguration(config)
            button.image?.isTemplate = false
        } else {
            button.image = base.withSymbolConfiguration(config)
            button.image?.isTemplate = true
        }
        button.toolTip = mode.title
    }
}

/// Locks the session like Ctrl-Cmd-Q, through the private login framework.
private func lockScreen() {
    typealias LockFn = @convention(c) () -> Int32
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW),
          let sym = dlsym(handle, "SACLockScreenImmediate") else { NSLog("NoSleep: lock API missing"); return }
    NSLog("NoSleep: lock rc %d", unsafeBitCast(sym, to: LockFn.self)())
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
