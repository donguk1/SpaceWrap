import AppKit

// Entry point. SpaceWrap is a menu-bar-only utility: `.accessory` activation
// policy keeps it out of the Dock and the app switcher while still allowing an
// NSStatusItem and event handling.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
