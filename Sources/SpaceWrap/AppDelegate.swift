import AppKit
import ServiceManagement

// MARK: - App delegate
//
// Owns the menu bar item, the swipe listener, and the space manager, and wires
// a detected edge swipe to a wrap switch. Settings persist in UserDefaults.

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let listener = MultitouchListener()
    private let spaceManager = SpaceManager()   // nil if private APIs unavailable

    // UserDefaults-backed settings ------------------------------------------
    private enum Keys {
        static let enabled = "enabled"
        static let fingers = "fingers"
    }

    private var isEnabled: Bool {
        get {
            // Default ON. `object(forKey:)` distinguishes "unset" from "false".
            defaults.object(forKey: Keys.enabled) as? Bool ?? true
        }
        set { defaults.set(newValue, forKey: Keys.enabled); applyEnabledState() }
    }

    private var fingerCount: Int {
        get {
            let v = defaults.integer(forKey: Keys.fingers)
            return (v == 3 || v == 4) ? v : 3   // default 3
        }
        set { defaults.set(newValue, forKey: Keys.fingers); listener.fingerCount = newValue }
    }

    private let defaults = UserDefaults.standard

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()

        // Wire swipe → wrap. The listener has already filtered to horizontal
        // multi-finger swipes; we only act when the current space is at an edge.
        listener.fingerCount = fingerCount
        listener.onSwipe = { [weak self] direction in
            self?.handleSwipe(direction)
        }

        // Prompt for Accessibility on first launch (needed for the event tap).
        let trusted = ensureAccessibilityPermission(prompt: true)

        // Install the tap. If it fails now (permission not yet granted) we retry
        // shortly — users typically grant it in System Settings then return.
        let tapInstalled = listener.start()
        if !tapInstalled {
            scheduleTapRetry()
        }
        applyEnabledState()

        // Startup diagnostics (SPACEWRAP_DEBUG=1). Note: a listen-only tap can be
        // created even without Accessibility, so `tapInstalled` alone does NOT
        // prove permission — watch for "first gesture event received" to confirm
        // events actually flow.
        Debug.log("=== SpaceWrap launch ===")
        Debug.log("AXIsProcessTrusted=\(trusted)  tapInstalled=\(tapInstalled)  privateAPIs=\(spaceManager != nil ? "resolved" : "MISSING")")
        Debug.log("settings: enabled=\(isEnabled) fingers=\(fingerCount) bundled=\(isBundledApp)")
        if spaceManager == nil {
            Debug.log("WARNING: SkyLight private APIs unavailable — wrap switching disabled on this OS")
        }
        if !trusted {
            Debug.log("WARNING: Accessibility not granted yet — grant it, then the tap auto-installs within ~2s")
        }

        rebuildMenu()

        // Self-test hook: with SPACEWRAP_SELFTEST=next|previous, simulate one
        // swipe of that direction ~1.5s after launch. Lets us drive the real
        // wrap→switch code path (and verify the visible switch) without a
        // physical trackpad. Debug-only; ignored unless the env var is set.
        if let dir = ProcessInfo.processInfo.environment["SPACEWRAP_SELFTEST"] {
            let direction: SwipeDirection = (dir == "next") ? .next : .previous
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                Debug.log("SELFTEST: simulating \(dir) swipe")
                self?.handleSwipe(direction)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        listener.stop()
    }

    // MARK: Swipe → wrap

    private func handleSwipe(_ direction: SwipeDirection) {
        guard isEnabled, let spaceManager else {
            Debug.log("handleSwipe ignored (enabled=\(isEnabled), spaceManager=\(spaceManager != nil))")
            return
        }

        // A new committed gesture supersedes any in-flight verify/retry from a
        // previous wrap — the user has moved on, so don't let a stale retry jump
        // them somewhere. (Covers the "reverted vs user-moved-away" ambiguity:
        // if they swiped away we've cancelled; if it reverted the retry re-fires.)
        spaceManager.cancelPendingRetries()

        // Query FRESH state every gesture (handles runtime add/remove of spaces
        // and multi-monitor). Pick the display under the cursor.
        let displays = spaceManager.snapshot()
        guard let display = spaceManager.displayUnderCursor(from: displays) else {
            Debug.log("handleSwipe: no display under cursor (snapshot had \(displays.count) displays)")
            return
        }
        Debug.log("handleSwipe dir=\(direction == .next ? "next" : "previous") displays=\(displays.count) cursorDisplay=\(display.uuid.prefix(8))")

        let dir: SpaceManager.Direction = (direction == .next) ? .next : .previous
        // wrapIfAtEdge returns false when we're not at an edge — in that case we
        // do nothing and the native swipe (already in flight) handles the move.
        spaceManager.wrapIfAtEdge(display: display, direction: dir)
    }

    // MARK: Status item + menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let image = NSImage(
                systemSymbolName: "arrow.triangle.2.circlepath",
                accessibilityDescription: "SpaceWrap"
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = "SpaceWrap"
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        // Title / status line.
        let statusLine: String
        if spaceManager == nil {
            statusLine = "Space switching unavailable (unsupported macOS)"
        } else if !ensureAccessibilityPermission(prompt: false) {
            statusLine = "Accessibility permission required"
        } else {
            statusLine = isEnabled ? "SpaceWrap: on" : "SpaceWrap: off"
        }
        let header = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // Enabled toggle.
        let enabledItem = NSMenuItem(
            title: "Enabled",
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        enabledItem.target = self
        enabledItem.state = isEnabled ? .on : .off
        menu.addItem(enabledItem)

        // Finger count radio group.
        let fingersHeader = NSMenuItem(title: "Fingers", action: nil, keyEquivalent: "")
        fingersHeader.isEnabled = false
        menu.addItem(fingersHeader)
        for n in [3, 4] {
            let item = NSMenuItem(
                title: "  \(n) fingers",
                action: #selector(setFingers(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = n
            item.state = (fingerCount == n) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // Accessibility settings shortcut (only when permission is missing).
        if !ensureAccessibilityPermission(prompt: false) {
            let ax = NSMenuItem(
                title: "Open Accessibility Settings…",
                action: #selector(openAccessibilitySettings),
                keyEquivalent: ""
            )
            ax.target = self
            menu.addItem(ax)
            menu.addItem(.separator())
        }

        // Launch at Login — only meaningful from a real .app bundle.
        if isBundledApp {
            let login = NSMenuItem(
                title: "Launch at Login",
                action: #selector(toggleLaunchAtLogin),
                keyEquivalent: ""
            )
            login.target = self
            login.state = (launchAtLoginEnabled ? .on : .off)
            menu.addItem(login)
            menu.addItem(.separator())
        }

        let quit = NSMenuItem(title: "Quit SpaceWrap", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    // MARK: Actions

    @objc private func toggleEnabled() {
        isEnabled.toggle()
        rebuildMenu()
    }

    @objc private func setFingers(_ sender: NSMenuItem) {
        fingerCount = sender.tag
        rebuildMenu()
    }

    @objc private func openAccessibilitySettings() {
        // Re-prompt (adds the app to the list) and open the pane.
        _ = ensureAccessibilityPermission(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(!launchAtLoginEnabled)
        rebuildMenu()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: Enable state

    private func applyEnabledState() {
        listener.isEnabled = isEnabled
    }

    // MARK: Accessibility permission

    /// Returns whether the process is trusted for Accessibility. When `prompt`
    /// is true, macOS shows the system prompt / adds the app to the list.
    @discardableResult
    private func ensureAccessibilityPermission(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Retry installing the tap until permission is granted (poll every 2s).
    private func scheduleTapRetry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            if self.listener.eventTapInstalled {
                self.rebuildMenu()
                return
            }
            if self.listener.start() {
                self.applyEnabledState()
                self.rebuildMenu()
            } else {
                self.scheduleTapRetry()
            }
        }
    }

    // MARK: Launch at Login (SMAppService, macOS 13+)

    /// True only when running from a real .app bundle. SMAppService.mainApp
    /// requires a bundled, code-signed app; from a bare SwiftPM binary it throws.
    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private var launchAtLoginEnabled: Bool {
        guard isBundledApp else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard isBundledApp else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("[SpaceWrap] Launch at Login change failed: \(error)")
        }
    }
}
