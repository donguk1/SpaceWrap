import AppKit
import CoreGraphics
import Foundation

// MARK: - Value types

/// A single space (desktop or fullscreen app) on a display.
struct SpaceInfo {
    let spaceID: UInt64
    /// 0 = normal user desktop. Non-zero (typically 4) = fullscreen-app space.
    let type: Int
    var isUserSpace: Bool { type == 0 }
}

/// One display and its ordered list of spaces, plus the currently active one.
struct DisplayInfo {
    /// CGS display identifier: a UUID string, or "Main" when
    /// "Displays have separate Spaces" is OFF.
    let uuid: String
    let index: Int
    let allSpaces: [SpaceInfo]
    let currentSpaceID: UInt64

    /// Only the standard desktop spaces (type == 0), in order. Fullscreen-app
    /// spaces are excluded so wrap targets are always real desktops.
    var userSpaces: [SpaceInfo] { allSpaces.filter { $0.isUserSpace } }
}

// MARK: - Space manager

/// Queries live space state via CGS/SkyLight and performs the wrap switch.
///
/// Query/parse follows sailorseashell/spaceswitcher (MIT).
///
/// SWITCH MECHANISM (important): `SLSManagedDisplaySetCurrentSpace` ALONE only
/// updates the WindowServer's bookkeeping on macOS 26 — the visible desktop does
/// NOT change (verified by screenshot: the logical current-space index moved but
/// the composited screen stayed identical). The working sequence is the yabai
/// method:
///
///   1. SLSShowSpaces(conn, [target])        // composite the target space in
///   2. SLSManagedDisplaySetCurrentSpace(conn, displayUUID, target)  // make it current
///   3. SLSHideSpaces(conn, [current])       // hide the space we left
///
/// This produces a real, instant visual switch (verified by before/after
/// screenshots showing genuinely different desktops). It is an *absolute* jump to
/// a specific space id — the right primitive for a wrap (last→first is a jump of
/// N-1 spaces, which the relative native swipe cannot do). Keyboard focus is
/// nudged to the target display by warping the mouse cursor there first
/// (technique from spaceswitcher's HotkeyManager cursor-warp path).
final class SpaceManager {
    enum Direction { case next, previous }

    private let api: PrivateAPIs

    // — Self-healing retry (verify + re-fire) —
    // After a switch we re-check that the target actually stuck. The native
    // end-of-gesture rubber-band transaction can outlive our switch and re-assert
    // the old current space when it finally settles — reverting us both visually
    // AND logically. So we verify a bit later and re-fire if reverted.
    /// Delay after a switch before verifying it stuck. Must exceed the native
    /// slide animation time (≈0.2s per hop) so we don't misread a mid-animation
    /// stale snapshot as a revert and re-fire prematurely.
    private let retryDelaySeconds: TimeInterval = 0.7
    /// Max number of RE-fires after the initial switch (so up to 3 attempts).
    private let maxRetries = 2
    /// Gap between successive Ctrl+Arrow presses when wrapping N-1 spaces. macOS
    /// coalesces rapid repeats into one smooth slide; too small can drop presses.
    private let keyRepeatGapSeconds: TimeInterval = 0.05
    /// The in-flight verify/retry work item, so a new gesture can cancel it.
    private var pendingRetryWork: DispatchWorkItem?

    /// Fails to initialise when the private APIs are unavailable on this OS.
    init?() {
        guard let api = PrivateAPIs.shared else { return nil }
        self.api = api
    }

    /// Cancel any scheduled verify/retry. Called when a NEW gesture commits, so a
    /// stale retry doesn't jump the user somewhere after they've moved on.
    func cancelPendingRetries() {
        if pendingRetryWork != nil {
            Debug.log("cancelPendingRetries: cancelling in-flight verify/retry (new gesture)")
        }
        pendingRetryWork?.cancel()
        pendingRetryWork = nil
    }

    // MARK: Querying (always fresh — never cached)

    /// Snapshot every display's spaces and current space. Queried fresh on each
    /// gesture so runtime add/remove of desktops is always reflected.
    func snapshot() -> [DisplayInfo] {
        let conn = api.connectionID
        guard let rawArray = api.copyManagedDisplaySpaces(conn) as? [[String: Any]] else {
            NSLog("[SpaceWrap] SLSCopyManagedDisplaySpaces returned nil")
            return []
        }

        var displays: [DisplayInfo] = []
        for (index, entry) in rawArray.enumerated() {
            guard
                let displayUUID = entry["Display Identifier"] as? String,
                let spaceDicts = entry["Spaces"] as? [[String: Any]]
            else { continue }

            let spaces: [SpaceInfo] = spaceDicts.compactMap { sd in
                guard let id = Self.uint64(sd["id64"]) ?? Self.uint64(sd["ManagedSpaceID"]) else {
                    return nil
                }
                let type = sd["type"] as? Int ?? 0
                return SpaceInfo(spaceID: id, type: type)
            }

            let currentDict = entry["Current Space"] as? [String: Any]
            let currentSpaceID = Self.uint64(currentDict?["id64"])
                ?? Self.uint64(currentDict?["ManagedSpaceID"])
                ?? api.getActiveSpace(conn)

            displays.append(DisplayInfo(
                uuid: displayUUID,
                index: index,
                allSpaces: spaces,
                currentSpaceID: currentSpaceID
            ))
        }
        return displays
    }

    /// The display whose spaces should wrap: the one under the mouse cursor.
    ///
    /// With "Displays have separate Spaces" OFF there is a single logical
    /// display ("Main"); with it ON we match the cursor's CGDirectDisplay UUID
    /// against each display's CGS identifier.
    func displayUnderCursor(from displays: [DisplayInfo]) -> DisplayInfo? {
        guard !displays.isEmpty else { return nil }
        if displays.count == 1 { return displays.first }

        // NSEvent.mouseLocation is in bottom-left screen coordinates; find the
        // NSScreen containing it, then its CGDirectDisplayID → UUID string, and
        // match that against the CGS "Display Identifier".
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main,
            let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else {
            return displays.first
        }

        if let cfUUID = CGDisplayCreateUUIDFromDisplayID(screenNumber) {
            let uuidString = (CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String).uppercased()
            if let match = displays.first(where: { $0.uuid.uppercased() == uuidString }) {
                return match
            }
        }

        // Fallback: "Main" identifier maps to the main display; else index 0.
        if CGDisplayIsMain(screenNumber) != 0,
           let main = displays.first(where: { $0.uuid == "Main" }) {
            return main
        }
        return displays.first
    }

    // MARK: Wrap decision + switch

    /// If the current space is at the edge of `display` in `direction`, switch to
    /// the opposite edge (wrap) and return true. Otherwise do nothing and return
    /// false — the native swipe already handled (or will handle) the move.
    @discardableResult
    func wrapIfAtEdge(display: DisplayInfo, direction: Direction) -> Bool {
        let spaces = display.userSpaces
        let idx = spaces.firstIndex(where: { $0.spaceID == display.currentSpaceID })

        if Debug.enabled {
            let idxDesc = idx.map(String.init) ?? "not-in-userSpaces"
            Debug.log(String(
                format: "wrapIfAtEdge dir=%@ display=%@ userSpaces=%d currentIdx=%@ currentSpaceID=%llu",
                direction == .next ? "next" : "previous",
                String(display.uuid.prefix(8)), spaces.count, idxDesc, display.currentSpaceID
            ))
        }

        // Need at least two spaces for a wrap to be meaningful.
        guard spaces.count > 1 else {
            Debug.log("  → no wrap: fewer than 2 user spaces")
            return false
        }

        // Locate current space among *user* spaces. If the active space is a
        // fullscreen-app space (not in userSpaces), we are not on a desktop
        // edge in the usual sense — let the native gesture handle it.
        guard let idx else {
            Debug.log("  → no wrap: current space is not a user desktop (fullscreen app?)")
            return false
        }

        // Wrap = jump to the opposite EDGE user-space. Only decide the target
        // here; the actual hop count / direction is computed from allSpaces
        // indices (below) because Ctrl+Arrow traverses fullscreen-app spaces too,
        // so "N-1 user spaces" is the wrong step count when fullscreen spaces
        // exist. The move is delta-based and re-derived on each (re)fire so it
        // never overshoots into a fullscreen space.
        let target: SpaceInfo
        switch direction {
        case .next:
            guard idx == spaces.count - 1 else {
                Debug.log("  → no wrap: not at last edge (native handles it)")
                return false
            }
            target = spaces[0]                 // wrap to first user space
        case .previous:
            guard idx == 0 else {
                Debug.log("  → no wrap: not at first edge (native handles it)")
                return false
            }
            target = spaces[spaces.count - 1]  // wrap to last user space
        }

        Debug.log(String(format: "  → WRAP: %llu → %llu", display.currentSpaceID, target.spaceID))
        switchTo(targetSpaceID: target.spaceID, displayUUID: display.uuid)
        return true
    }

    /// Which native "move one space" keystroke to send.
    enum KeyMove {
        case left   // Ctrl+Left  = key code 123 = move to the previous (left) space
        case right  // Ctrl+Right = key code 124 = move to the next (right) space
        var keyCode: Int { self == .left ? 123 : 124 }
        var label: String { self == .left ? "Ctrl+Left" : "Ctrl+Right" }
    }

    /// Switch to `targetSpaceID` by sending native Ctrl+Arrow keystrokes, then
    /// self-heal: verify it landed and re-fire the REMAINING delta if not.
    ///
    /// Every fire (initial and retry) recomputes the hop count from a fresh
    /// snapshot as the SIGNED index distance from the current space to the target
    /// in `allSpaces` (fullscreen-app spaces included, because Ctrl+Arrow
    /// traverses them). This is self-correcting: if a fire overshoots — e.g. into
    /// a fullscreen space beyond the last desktop — the next delta is negative and
    /// pulls it right back, instead of the old blind "re-send N-1 again" which
    /// pushed the user further out.
    private func switchTo(targetSpaceID: UInt64, displayUUID: String) {
        // A new switch supersedes any pending retry from a previous one.
        cancelPendingRetries()
        fireDeltaMove(targetSpaceID: targetSpaceID, displayUUID: displayUUID)
        scheduleVerify(targetSpaceID: targetSpaceID, displayUUID: displayUUID, attemptsLeft: maxRetries)
    }

    /// Compute (current → target) signed hop distance in allSpaces and send that
    /// many Ctrl+Arrow presses in the right direction. Returns the delta used
    /// (0 = already there / couldn't resolve → no keys sent).
    ///
    /// WHY KEYS, not the CGS show/set/hide sequence: on macOS 26 the direct CGS
    /// calls only change the WindowServer's *bookkeeping* right after a real
    /// gesture — the composited screen does not repaint (verified by screenshot).
    /// Driving the keystroke through Apple Events (System Events) DOES trigger the
    /// native Mission Control "move a space" path, producing the real visible
    /// switch with animation (confirmed on the user's screen). A raw CGEventPost
    /// of the same keystroke does NOT work — it must be the System Events path.
    /// The keys act on the KEYBOARD-FOCUSED display, so we warp the cursor and set
    /// the active menu-bar display to the target first; in real use the swiped
    /// display is already focused.
    @discardableResult
    private func fireDeltaMove(targetSpaceID: UInt64, displayUUID: String) -> Int {
        guard let (current, delta) = signedHop(targetSpaceID: targetSpaceID, displayUUID: displayUUID) else {
            Debug.log("keys: could not resolve current/target index — skip")
            return 0
        }
        guard delta != 0 else {
            Debug.log(String(format: "keys: delta=0 (current=%llu already at target) — nothing to send", current))
            return 0
        }

        // Ensure the wrap acts on the intended display.
        warpCursorOntoDisplay(uuid: displayUUID)
        if let setActive = api.setActiveDisplay {
            _ = setActive(api.connectionID, displayUUID as CFString, displayUUID as CFString)
        }

        // delta > 0 → target is to the RIGHT → Ctrl+Right; delta < 0 → Ctrl+Left.
        let keyMove: KeyMove = delta > 0 ? .right : .left
        let steps = abs(delta)
        Debug.log(String(format: "keys: %@ ×%d on display=%@ (current=%llu→target=%llu, delta=%d) — sending",
                         keyMove.label, steps, String(displayUUID.prefix(8)), current, targetSpaceID, delta))
        for _ in 0..<steps {
            sendCtrlArrow(keyCode: keyMove.keyCode)
            // Small gap so macOS registers distinct presses; it coalesces rapid
            // repeats into one smooth multi-space slide.
            usleep(useconds_t(keyRepeatGapSeconds * 1_000_000))
        }
        Debug.log("keys sent")
        return delta
    }

    /// Fresh-snapshot the display and return (currentSpaceID, signed index delta
    /// current→target in allSpaces). Nil if the display or either space isn't
    /// found in the current snapshot.
    private func signedHop(targetSpaceID: UInt64, displayUUID: String) -> (current: UInt64, delta: Int)? {
        guard let display = snapshot().first(where: { $0.uuid == displayUUID }) else { return nil }
        let all = display.allSpaces
        guard
            let curIdx = all.firstIndex(where: { $0.spaceID == display.currentSpaceID }),
            let tgtIdx = all.firstIndex(where: { $0.spaceID == targetSpaceID })
        else { return nil }
        return (display.currentSpaceID, tgtIdx - curIdx)
    }

    /// Post one Ctrl+Arrow via System Events (Apple Events). This path — unlike a
    /// raw CGEventPost — is honored by the Mission Control "move a space" handler.
    private func sendCtrlArrow(keyCode: Int) {
        let source = "tell application \"System Events\" to key code \(keyCode) using control down"
        guard let script = NSAppleScript(source: source) else { return }
        var err: NSDictionary?
        script.executeAndReturnError(&err)
        if let err { Debug.log("sendCtrlArrow error: \(err)") }
    }

    /// Schedule a verify `retryDelaySeconds` from now (long enough for the slide
    /// animation to commit, so we don't misread a mid-animation stale value as a
    /// revert). If the display's current space isn't `targetSpaceID`, re-fire the
    /// REMAINING delta (self-correcting — never overshoots) and schedule another
    /// verify until `attemptsLeft` runs out. Cancellable so a new gesture aborts.
    private func scheduleVerify(targetSpaceID: UInt64, displayUUID: String, attemptsLeft: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetryWork = nil

            let current = self.currentSpaceID(forDisplayUUID: displayUUID)
            if current == targetSpaceID {
                Debug.log(String(format: "VERIFY: ok (current=%llu == target)", targetSpaceID))
                return
            }

            guard attemptsLeft > 0 else {
                Debug.log(String(format: "VERIFY: off-target (current=%llu, target=%llu) — out of retries, giving up",
                                 current, targetSpaceID))
                return
            }

            let retryNo = self.maxRetries - attemptsLeft + 1
            Debug.log(String(format: "VERIFY: off-target (current=%llu, target=%llu), retry #%d (delta-corrected)",
                             current, targetSpaceID, retryNo))
            self.fireDeltaMove(targetSpaceID: targetSpaceID, displayUUID: displayUUID)
            self.scheduleVerify(targetSpaceID: targetSpaceID, displayUUID: displayUUID, attemptsLeft: attemptsLeft - 1)
        }
        pendingRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelaySeconds, execute: work)
    }

    /// UNUSED reference implementation: the yabai CGS show/set/hide sequence.
    /// Kept because it reliably changes the WindowServer's *logical* current
    /// space, but on macOS 26 it does NOT repaint the screen immediately after a
    /// real trackpad gesture (bookkeeping only). We switched to the System-Events
    /// keystroke path (`performSwitch`) which drives the real visible switch.
    @available(*, deprecated, message: "Does not produce a visible switch after a gesture on macOS 26; use performSwitch (keys).")
    private func performSwitchViaCGS(targetSpaceID: UInt64, currentSpaceID: UInt64, displayUUID: String) {
        warpCursorOntoDisplay(uuid: displayUUID)
        let conn = api.connectionID
        if let setActive = api.setActiveDisplay {
            _ = setActive(conn, displayUUID as CFString, displayUUID as CFString)
        }
        api.showSpaces(conn, [targetSpaceID] as CFArray)
        api.setCurrentSpace(conn, displayUUID as CFString, targetSpaceID)
        if currentSpaceID != targetSpaceID {
            api.hideSpaces(conn, [currentSpaceID] as CFArray)
        }
    }

    /// Re-query just the current space id of one display (fresh CGS snapshot).
    /// Returns 0 if the display can't be found.
    private func currentSpaceID(forDisplayUUID uuid: String) -> UInt64 {
        for display in snapshot() where display.uuid == uuid {
            return display.currentSpaceID
        }
        return 0
    }

    /// Move the mouse cursor to the centre of the display identified by `uuid`.
    /// No-op if the display can't be mapped to an NSScreen.
    private func warpCursorOntoDisplay(uuid: String) {
        guard let screen = screenForCGSDisplay(uuid: uuid) else { return }
        // NSScreen.frame is bottom-left origin; CGWarpMouseCursorPosition wants
        // top-left (global) coordinates. Convert via the primary display height.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let target = CGPoint(x: screen.frame.midX, y: primaryHeight - screen.frame.midY)
        CGWarpMouseCursorPosition(target)
        // Re-couple hardware mouse movement to the cursor immediately.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Map a CGS display UUID string back to its NSScreen.
    private func screenForCGSDisplay(uuid: String) -> NSScreen? {
        let target = uuid.uppercased()
        for screen in NSScreen.screens {
            guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { continue }
            if uuid == "Main", CGDisplayIsMain(screenNumber) != 0 { return screen }
            if let cfUUID = CGDisplayCreateUUIDFromDisplayID(screenNumber) {
                let uuidString = (CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String).uppercased()
                if uuidString == target { return screen }
            }
        }
        return NSScreen.main
    }

    // MARK: Helpers

    /// CGS dictionaries return numbers as Int or UInt64 depending on key/OS.
    private static func uint64(_ value: Any?) -> UInt64? {
        if let v = value as? UInt64 { return v }
        if let v = value as? Int, v >= 0 { return UInt64(v) }
        if let v = value as? NSNumber { return v.uint64Value }
        return nil
    }
}
