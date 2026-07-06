import AppKit
import CoreGraphics
import Foundation

// MARK: - Swipe listener
//
// Detects horizontal multi-finger trackpad swipes by tapping the CGEvent stream
// for gesture events and reading NSTouch data. Both reference implementations —
// acsandmann/aerospace-swipe (event_tap.m) and MediosZ/SwipeAeroSpace
// (SwipeManager.swift) — use exactly this mechanism rather than the private
// MultitouchSupport.framework, because:
//   * it needs only Accessibility permission (no Input Monitoring, no private
//     MT framework symbols that vary across OS releases), and
//   * NSTouch.normalizedPosition gives clean per-finger deltas.
// This file is named MultitouchListener per the project spec, but the transport
// is the (more robust) NSEventTypeGesture event tap. See README "How swipes are
// detected" for the rationale.
//
// The listener does NOT consume events (listen-only tap): native swipes keep
// working. It only *observes* to decide when to fire a wrap at an edge.

/// Which way the fingers are travelling, translated to space direction.
enum SwipeDirection {
    /// Fingers moved left → macOS "next" space (right neighbour). Confirmed
    /// against both reference impls (natural scrolling): accDisX < 0 = next.
    case next
    /// Fingers moved right → macOS "previous" space (left neighbour).
    case previous
}

final class MultitouchListener {
    /// Called on the main thread when a completed horizontal swipe is detected.
    /// The listener has already decided direction; the handler decides whether
    /// it is an edge that should wrap.
    var onSwipe: ((SwipeDirection) -> Void)?

    /// Number of fingers that counts as a space swipe (3 or 4). Read fresh on
    /// each gesture frame so a menu change takes effect immediately.
    var fingerCount: Int = 3

    /// Whether detection is active. When false the tap stays installed but all
    /// frames are ignored (cheap enable/disable toggle for the menu).
    var isEnabled: Bool = true

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Whether the gesture tap is currently installed.
    var eventTapInstalled: Bool { eventTap != nil }

    /// CGEventType for gesture events. There is no Swift `CGEventType.gesture`
    /// case; the raw value is 29 (matches NSEvent.EventType.gesture and the
    /// kCGSEventGesture constant used by the reference C implementations).
    private static let gestureEventType = CGEventType(rawValue: 29)!

    // — Per-gesture accumulation state (main-thread only) —
    private var tracking = false
    /// True once this gesture has committed to a wrap direction. Prevents the
    /// gesture from committing more than once. NOTE: committing does NOT fire the
    /// wrap immediately — see `pendingDirection` and `endGesture()`.
    private var committed = false
    private var axisLocked = false
    private var isHorizontal = false
    private var accX: Float = 0
    private var accY: Float = 0
    private var prevPositions: [String: NSPoint] = [:]
    /// The direction this gesture committed to, fired only AFTER all fingers lift
    /// (see `endGesture()`). Deferring is essential: if we fire while fingers are
    /// still on the trackpad, the WindowServer's end-of-gesture rubber-band
    /// snap-back composites over our space switch and visually reverts it — the
    /// switch "sticks" logically but the screen never changes. Firing after
    /// lift-off (plus a short settle delay) lets the snap-back finish first.
    private var pendingDirection: SwipeDirection?
    /// Cooldown deadline; a new gesture cannot commit before this time. Guarantees
    /// at most one wrap per physical gesture.
    private var cooldownUntil: TimeInterval = 0

    // — Debug diagnostics (only used when SPACEWRAP_DEBUG=1) —
    /// Set false until the very first gesture event reaches the callback, so we
    /// can log "first gesture event received" exactly once.
    private var loggedFirstGesture = false
    /// Monotonic frame counter for throttled per-frame summaries.
    private var debugFrameCounter = 0

    // Tunables (normalized-position units; 1.0 spans the whole trackpad).
    private let axisLockThreshold: Float = 0.03   // movement before axis is decided
    private let fireThreshold: Float = 0.12       // horizontal travel to trigger a wrap
    private let cooldownSeconds: TimeInterval = 0.4
    /// Delay between all-fingers-lifted and firing the deferred wrap. Gives the
    /// native rubber-band snap-back time to finish so it doesn't composite over
    /// our switch. The switch is additionally verified + retried afterwards (see
    /// SpaceManager) so this need not fully outlast the transaction. Tunable.
    private let settleDelaySeconds: TimeInterval = 0.30

    // MARK: Lifecycle

    /// Install the gesture event tap. Returns false if the tap couldn't be
    /// created (almost always missing Accessibility permission).
    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask = CGEventMask(1 << Self.gestureEventType.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            // Listen-only: we never modify or drop events, so native swipes are
            // untouched. This also means macOS won't kill the tap for slowness.
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                let listener = Unmanaged<MultitouchListener>.fromOpaque(refcon!).takeUnretainedValue()
                return listener.handle(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            NSLog("[SpaceWrap] Failed to create gesture event tap (Accessibility permission missing?)")
            return false
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    // MARK: Event handling

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Re-arm the tap if the system disabled it (timeout / user input).
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        if type.rawValue == Self.gestureEventType.rawValue {
            // Log receipt of the very first gesture event regardless of the
            // enabled toggle — this proves the tap is actually receiving events
            // (i.e. Accessibility permission is truly granted).
            if Debug.enabled, !loggedFirstGesture {
                loggedFirstGesture = true
                Debug.log("first gesture event received — tap is live and Accessibility is granted")
            }
            if isEnabled, let nsEvent = NSEvent(cgEvent: event) {
                process(nsEvent)
            }
        }
        // Always pass the event through unchanged.
        return Unmanaged.passUnretained(event)
    }

    private func process(_ nsEvent: NSEvent) {
        let touches = nsEvent.allTouches()
        if touches.isEmpty { return }

        // Count only non-ended touches. macOS includes `.ended` touches in the
        // same frame as moving fingers, which can briefly inflate the count and
        // falsely latch a gesture (noted in SwipeAeroSpace). If every finger has
        // lifted, the gesture is over → reset.
        let active: [NSTouch] = touches.filter { $0.phase != .ended }
        if active.isEmpty {
            endGesture()
            return
        }

        let wanted = fingerCount

        // Begin tracking only when the exact configured finger count is present.
        if !tracking, active.count == wanted {
            tracking = true
            committed = false
            pendingDirection = nil
            axisLocked = false
            isHorizontal = false
            accX = 0
            accY = 0
            prevPositions.removeAll()
            debugFrameCounter = 0
        }

        guard tracking else { return }

        // If the count drifts off the target before we've committed to an axis,
        // cancel — this was probably a different gesture (e.g. pinch, or a
        // 3-finger drag reported as 4 for a frame). Do not cancel after firing.
        if !axisLocked, active.count != wanted {
            resetTracking()
            return
        }

        // Accumulate averaged per-finger deltas, requiring all fingers to agree
        // on horizontal sign (SwipeAeroSpace's swipeDistance approach) so a
        // pinch/rotate doesn't register as a swipe.
        let (dx, dy, counted) = averagedDelta(active)
        accX += dx
        accY += dy

        if !axisLocked {
            if abs(accX) > axisLockThreshold || abs(accY) > axisLockThreshold {
                axisLocked = true
                isHorizontal = abs(accX) > abs(accY)
            }
        }

        // Per-frame summary. `counted` is the number of fingers whose previous
        // position was found this frame: it is 0 on the first tracked frame (no
        // baseline yet), but if it stays 0 on later frames while active.count>0,
        // the identity-key lookup is failing and deltas can never accumulate
        // (the exact failure mode we are hunting for). Log the first few frames
        // of every gesture in full, then throttle to keep the log readable.
        if Debug.enabled {
            debugFrameCounter += 1
            if debugFrameCounter <= 5 || debugFrameCounter % 30 == 0 {
                Debug.log(String(
                    format: "frame#%d active=%d counted=%d accX=%.4f accY=%.4f axisLocked=%@ horizontal=%@ committed=%@",
                    debugFrameCounter, active.count, counted, accX, accY,
                    axisLocked ? "Y" : "N", isHorizontal ? "Y" : "N", committed ? "Y" : "N"
                ))
            }
        }

        guard axisLocked, isHorizontal, !committed else { return }
        guard abs(accX) >= fireThreshold else { return }

        // Cooldown guarantees one wrap per physical gesture even if fingers stay
        // down and keep sliding.
        let now = ProcessInfo.processInfo.systemUptime
        if now < cooldownUntil { return }

        committed = true
        cooldownUntil = now + cooldownSeconds

        // Natural-scroll semantics (both reference impls): fingers moving LEFT
        // (accX < 0) → next space; moving RIGHT (accX > 0) → previous space.
        // We only COMMIT here — the actual wrap fires after all fingers lift (see
        // endGesture / pendingDirection) so the native rubber-band snap-back
        // doesn't composite over our switch.
        let direction: SwipeDirection = accX < 0 ? .next : .previous
        pendingDirection = direction
        Debug.log(String(format: "COMMIT direction=%@ accX=%.4f (deferred until fingers lift)",
                         direction == .next ? "next" : "previous", accX))
    }

    /// All fingers lifted: fire the committed wrap (if any) after a short settle
    /// delay so the native end-of-gesture snap-back finishes first, then reset.
    private func endGesture() {
        if let direction = pendingDirection {
            Debug.log(String(format: "END: firing deferred %@ after %.0fms settle",
                             direction == .next ? "next" : "previous", settleDelaySeconds * 1000))
            // Fire on the main queue after the settle delay. The listener already
            // runs on the main run loop, but asyncAfter guarantees we're clear of
            // the current event frame and gives the rubber-band time to settle.
            DispatchQueue.main.asyncAfter(deadline: .now() + settleDelaySeconds) { [weak self] in
                self?.onSwipe?(direction)
            }
        }
        resetTracking()
    }

    private func resetTracking() {
        tracking = false
        committed = false
        pendingDirection = nil
        axisLocked = false
        isHorizontal = false
        accX = 0
        accY = 0
        prevPositions.removeAll()
        // Reset the per-gesture debug frame counter so each new gesture logs its
        // opening frames in full (see the summary block in process()).
        debugFrameCounter = 0
    }

    /// Average horizontal/vertical movement across the active fingers since the
    /// last frame. Zeroes an axis unless every finger moved the same way on it,
    /// which rejects pinch/rotate/zoom. Returns the averaged (dx, dy) plus
    /// `counted` — how many fingers had a previous position this frame (used by
    /// the debug summary to detect identity-key lookup failures).
    private func averagedDelta(_ touches: [NSTouch]) -> (Float, Float, Int) {
        var sumX: Float = 0
        var sumY: Float = 0
        var allRight = true, allLeft = true, allUp = true, allDown = true
        var counted = 0

        for touch in touches {
            // Key by the touch's identity description. NSTouch.identity is an
            // opaque object that is *equal* (and whose description is stable)
            // for the life of a single physical finger touch, so the same finger
            // resolves to the same key across frames. This matches the verified
            // reference (MediosZ/SwipeAeroSpace SwipeManager.swift), which uses
            // the identical `"\(touch.identity)"` key. If the debug summary shows
            // counted==0 with active>0, revisit this line.
            let key = "\(touch.identity)"
            let pos = touch.normalizedPosition
            defer { prevPositions[key] = pos }
            guard let prev = prevPositions[key] else { continue }

            let dx = Float(pos.x - prev.x)
            let dy = Float(pos.y - prev.y)
            allRight = allRight && dx >= 0
            allLeft = allLeft && dx <= 0
            allUp = allUp && dy >= 0
            allDown = allDown && dy <= 0
            sumX += dx
            sumY += dy
            counted += 1
        }

        let n = Float(max(counted, 1))
        var resX = sumX / n
        var resY = sumY / n
        if !allRight && !allLeft { resX = 0 }
        if !allUp && !allDown { resY = 0 }
        return (resX, resY, counted)
    }
}
