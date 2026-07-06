import CoreGraphics
import Foundation

// MARK: - Private SkyLight / CGS API bindings
//
// These are undocumented Apple-private APIs used by the Dock, Mission Control,
// and window managers such as yabai. They are resolved dynamically via
// dlopen/dlsym so the project builds without any private framework headers and
// can degrade gracefully (log + disable) if a symbol is missing on a future OS
// version instead of crashing.
//
// Binding style and symbol name list follow sailorseashell/spaceswitcher's
// PrivateAPIs.swift (MIT). Verified present on macOS 13–26 at time of writing.

final class PrivateAPIs {
    // Function-pointer types --------------------------------------------------

    /// `() -> CGSConnectionID` — the WindowServer connection for this session.
    typealias MainConnectionFn = @convention(c) () -> Int32
    /// `(conn) -> CFArray?` — array of per-display space dictionaries.
    typealias CopyManagedDisplaySpacesFn = @convention(c) (Int32) -> CFArray?
    /// `(conn, displayUUID, spaceID)` — switch a display to a specific space.
    typealias SetCurrentSpaceFn = @convention(c) (Int32, CFString, UInt64) -> Void
    /// `(conn) -> spaceID` — the globally active space id (menu-bar display).
    typealias GetActiveSpaceFn = @convention(c) (Int32) -> UInt64
    /// `(conn, spaces)` — reveal / composite the given spaces on screen.
    typealias ShowSpacesFn = @convention(c) (Int32, CFArray) -> Void
    /// `(conn, spaces)` — hide the given spaces from screen.
    typealias HideSpacesFn = @convention(c) (Int32, CFArray) -> Void
    /// `(conn, displayUUID, displayUUID)` — make a display the active menu-bar
    /// display. Both args are the SAME target UUID (yabai passes it twice).
    typealias SetActiveDisplayFn = @convention(c) (Int32, CFString, CFString) -> Int32

    // Resolved function pointers ---------------------------------------------

    let mainConnectionID: MainConnectionFn
    let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFn
    let setCurrentSpace: SetCurrentSpaceFn
    let getActiveSpace: GetActiveSpaceFn
    let showSpaces: ShowSpacesFn
    let hideSpaces: HideSpacesFn
    /// Optional: absent on some OS versions. When present, called before the
    /// switch so the target display becomes active first — this suppresses the
    /// Mission Control overview that would otherwise flash when switching a
    /// non-active display ("Displays have separate Spaces" ON). yabai technique.
    let setActiveDisplay: SetActiveDisplayFn?

    /// Nil when any required symbol could not be resolved. Callers must treat a
    /// nil `PrivateAPIs.shared` as "space switching unavailable" and disable.
    static let shared: PrivateAPIs? = PrivateAPIs()

    private init?() {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY
        ) else {
            NSLog("[SpaceWrap] Failed to dlopen SkyLight.framework — space switching disabled.")
            return nil
        }

        // Resolve a symbol, trying the modern SLS* name first and falling back
        // to the legacy CGS* alias. Returns nil (→ failable init fails) if none
        // of the candidate names exist.
        func resolve<T>(_ names: [String]) -> T? {
            for name in names {
                if let sym = dlsym(handle, name) {
                    return unsafeBitCast(sym, to: T.self)
                }
            }
            NSLog("[SpaceWrap] Could not resolve any of: \(names) — this macOS may have renamed the symbol.")
            return nil
        }

        // Optional resolver: no warning when absent (symbol is not required).
        func resolveOptional<T>(_ names: [String]) -> T? {
            for name in names {
                if let sym = dlsym(handle, name) {
                    return unsafeBitCast(sym, to: T.self)
                }
            }
            return nil
        }

        guard
            let conn: MainConnectionFn = resolve(["SLSMainConnectionID", "CGSMainConnectionID"]),
            let copy: CopyManagedDisplaySpacesFn = resolve(["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"]),
            let set: SetCurrentSpaceFn = resolve(["SLSManagedDisplaySetCurrentSpace", "CGSManagedDisplaySetCurrentSpace"]),
            let active: GetActiveSpaceFn = resolve(["SLSGetActiveSpace", "CGSGetActiveSpace"]),
            let show: ShowSpacesFn = resolve(["SLSShowSpaces", "CGSShowSpaces"]),
            let hide: HideSpacesFn = resolve(["SLSHideSpaces", "CGSHideSpaces"])
        else {
            return nil
        }

        mainConnectionID = conn
        copyManagedDisplaySpaces = copy
        setCurrentSpace = set
        getActiveSpace = active
        showSpaces = show
        hideSpaces = hide
        setActiveDisplay = resolveOptional(["SLSSetActiveMenuBarDisplayIdentifier", "CGSSetActiveMenuBarDisplayIdentifier"])
    }

    /// The main WindowServer connection id for this login session.
    var connectionID: Int32 { mainConnectionID() }
}
