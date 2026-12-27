import AppKit
import SwiftUI

// MARK: - Desktops (macOS calls them Spaces)

/// One display's desktops, in Mission Control's order. Full-screen apps are Spaces of their own there.
struct Desktops: Equatable {
    struct Space: Equatable { let id: Int, fullScreen: Bool }
    let spaces: [Space]
    let current: Int

    /// The numbered ones.
    var ids: [Int] { spaces.filter { !$0.fullScreen }.map(\.id) }

    /// How far to the right the target is, full-screen apps included. nil when it's gone.
    func steps(to id: Int) -> Int? {
        guard let from = spaces.firstIndex(where: { $0.id == current }),
              let to = spaces.firstIndex(where: { $0.id == id }) else { return nil }
        return to - from
    }

    /// What's right next to the current one, full-screen apps included.
    func neighbor(_ step: Int) -> Int? {
        guard let i = spaces.firstIndex(where: { $0.id == current }), spaces.indices.contains(i + step) else { return nil }
        return spaces[i + step].id
    }

    /// The nearest desktop to the right (1) or left (-1), passing over full-screen apps.
    func next(_ step: Int, from id: Int) -> Int? {
        guard let i = spaces.firstIndex(where: { $0.id == id }) else { return nil }
        let ahead = step > 0 ? Array(spaces[(i + 1)...]) : spaces[..<i].reversed()
        return ahead.first { !$0.fullScreen }?.id
    }

    /// By display UUID, or all under "Main" when the displays share their Spaces.
    static func parse(_ raw: [[String: Any]]) -> [String: Desktops] {
        raw.reduce(into: [:]) { out, d in
            guard let display = d["Display Identifier"] as? String,
                  let current = (d["Current Space"] as? [String: Any])?["id64"] as? Int else { return }
            let spaces = (d["Spaces"] as? [[String: Any]] ?? []).compactMap { s in
                (s["id64"] as? Int).map { Space(id: $0, fullScreen: s["type"] as? Int != 0) }
            }
            out[display] = Desktops(spaces: spaces, current: current)
        }
    }
}

extension [String: Desktops] {
    func on(_ display: String) -> Desktops? { self[display] ?? self["Main"] }

    /// Desktops that no display is showing right now.
    var outOfSight: Set<Int> { Set(values.flatMap(\.ids)).subtracting(values.map(\.current)) }
}

/// Whether an app is open only on desktops that are out of sight. Apps without windows, and ones with
/// a full-screen window, which has no number to click, never count as such.
func isElsewhere(_ spaces: Set<Int>, outOfSight: Set<Int>) -> Bool {
    !spaces.isEmpty && spaces.isSubset(of: outOfSight)
}

/// Turns scrolling into steps: one per wheel notch, or one per trackpad swipe however long it is.
struct Wheel {
    private var sum = 0.0, done = false, last = -1.0

    /// Follows the content, so the system's scroll direction setting applies: 1 is the next desktop.
    mutating func step(_ dx: Double, _ dy: Double, precise: Bool, began: Bool, at time: Double) -> Int? {
        let d = abs(dx) > abs(dy) ? dx : dy
        guard precise else {
            guard d != 0, time - last > 0.2 else { return nil }  // fast wheels send bursts
            last = time
            return d < 0 ? 1 : -1
        }
        if began || time - last > 0.5 { sum = 0; done = false }
        last = time
        sum += d
        guard !done, abs(sum) >= 30 else { return nil }
        done = true
        return sum < 0 ? 1 : -1
    }
}

/// Spaces each app has ordinary windows on, minimized and hidden ones included. Needs no permission.
/// Empty when macOS no longer offers the private function behind it, which leaves every app on the bar.
func windowSpaces() -> [pid_t: Set<Int>] {
    typealias Copy = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopySpacesForWindows") else { return [:] }  // RTLD_DEFAULT
    let copy = unsafeBitCast(f, to: Copy.self)
    var windows: [pid_t: [Int]] = [:]
    for w in CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] {
        guard w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowAlpha as String] as? Double ?? 1 > 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t, let id = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
              r.width > 100, r.height > 60 else { continue }
        windows[pid, default: []].append(id)
    }
    return windows.mapValues { ids in
        Set(copy(cgsConnection(), 7, ids as CFArray)?.takeRetainedValue() as? [Int] ?? [])  // 7: every kind of Space
    }
}

/// Where a switch under way is heading, so the number lights up at once.
final class Trip: ObservableObject {
    static let shared = Trip()
    @Published var goal: Goal?
    struct Goal: Equatable { let id: Int, display: String }
}

/// macOS has no function for switching desktops. This swipes there at once, or presses the system's own
/// "Move left/right a space" shortcut where that fails. Both act on the display the pointer is on.
enum Spaces {
    private static var goal: Trip.Goal? {
        get { Trip.shared.goal }
        set { if Trip.shared.goal != newValue { Trip.shared.goal = newValue } }
    }
    private static var landing: (id: Int, display: String, time: Double)?
    private static var misses = 0  // swipes in a row that macOS ignored
    private static var canSwipe: Bool {
        Swipe.supported && misses < 2 && !UserDefaults.standard.bool(forKey: "slideDesktops")
    }
    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func read() -> [String: Desktops] {
        Desktops.parse(cgsDisplaySpaces(cgsConnection())?.takeRetainedValue() as? [[String: Any]] ?? [])
    }

    /// Scrolled: one desktop over. Counts from where a switch under way is heading.
    static func move(_ step: Int, on display: String) {
        guard AXIsProcessTrusted(), canSwipe || shortcut(right: step > 0) != nil, let d = read().on(display),
              let id = d.next(step, from: goal?.display == display ? goal!.id : d.current) else { return }
        go(to: id, on: display)
    }

    /// Clicked: also explains what's missing when it can't work.
    static func open(_ id: Int, on display: String) {
        guard AXIsProcessTrusted() else {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return
        }
        guard canSwipe || shortcut(right: true) != nil && shortcut(right: false) != nil else {
            let alert = NSAlert()
            alert.messageText = "Turn on the shortcuts for switching desktops"
            alert.informativeText = "DockBar uses macOS’s “Move left a space” and “Move right a space”. They’re off in Keyboard settings, under Keyboard Shortcuts > Mission Control."
            alert.addButton(withTitle: "Open Keyboard Settings")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { openURL("x-apple.systempreferences:com.apple.Keyboard-Settings.extension") }
            return
        }
        go(to: id, on: display)
    }

    private static func go(to id: Int, on display: String) {
        Popup.shared.hide()
        Tag.shared.hide()
        let moving = goal != nil
        goal = Trip.Goal(id: id, display: display)
        if !moving { step() }
    }

    private static func step(retries: Int = 2, swiping: Bool = canSwipe) {
        let all = read()
        guard let to = goal, let d = all.on(to.display), let steps = d.steps(to: to.id), steps != 0,
              all.count == 1 || pointerDisplay() == to.display else { return goal = nil }
        landing = (to.id, to.display, now)
        if swiping, Swipe.post(right: steps > 0, times: abs(steps)) {
            return wait(Leg(start: d, aim: to.id, swiped: true, retries: retries, last: d.current, changed: now))
        }
        guard press(right: steps > 0), let next = d.neighbor(steps > 0 ? 1 : -1) else { return goal = nil }
        wait(Leg(start: d, aim: next, swiped: false, retries: retries, last: d.current, changed: now))
    }

    /// One swipe or key press, until macOS has carried it out. Anything sent earlier may be dropped.
    private struct Leg {
        let start: Desktops, aim: Int, swiped: Bool, retries: Int
        var last: Int, changed: Double
    }

    private static func wait(_ leg: Leg) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            guard let to = goal, let d = read().on(to.display) else { return goal = nil }
            var leg = leg
            if d.current == leg.aim {
                if leg.swiped { misses = 0 }
                return step(swiping: leg.swiped && canSwipe)
            }
            if d.current != leg.last { leg.last = d.current; leg.changed = now }
            let moved = d.current != leg.start.current
            guard now - leg.changed > (moved ? 0.3 : leg.swiped ? 0.5 : 1.2) else { return wait(leg) }
            // It stopped short, went the wrong way or did nothing. Finish with the shortcut.
            if leg.swiped {
                misses += 1
                NSLog("DockBar: macOS ignored a desktop swipe")
                step(swiping: false)
            } else if moved || leg.retries > 0 {
                step(retries: leg.retries - 1, swiping: false)
            } else {
                NSLog("DockBar: macOS ignored the shortcut for switching desktops")
                goal = nil
            }
        }
    }

    /// On a desktop without windows, macOS activates some other app, which pulls the user straight to
    /// that app's desktop. Taking its place prevents that, as we have no window elsewhere.
    static func landed() {
        guard let l = landing, now - l.time < 3,
              read().on(l.display)?.current == l.id else { return }
        landing = nil
        if !windowSpaces().values.contains(where: { $0.contains(l.id) }) { NSApp.activate(ignoringOtherApps: true) }
    }

    private static func pointerDisplay() -> String? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }?.uuid
    }

    /// The user's own keys for it, or macOS's: Control and an arrow. nil when turned off.
    private static func shortcut(right: Bool) -> (key: CGKeyCode, flags: CGEventFlags)? {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain) as? [String: Any]
        return hotKey(all?[right ? "81" : "79"] as? [String: Any], right: right).map { ($0.key, CGEventFlags(rawValue: $0.flags)) }
    }

    /// macOS ignores made-up shortcuts unless they look like they come from a keyboard.
    private static func press(right: Bool) -> Bool {
        guard let k = shortcut(right: right), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: k.key, keyDown: down) else { return false }
            e.flags = k.flags
            e.post(tap: .cghidEventTap)
        }
        return true
    }
}

/// Reads one of the user's system shortcuts: [character, key, modifiers]. macOS stores only changed ones.
func hotKey(_ saved: [String: Any]?, right: Bool) -> (key: UInt16, flags: UInt64)? {
    if saved?["enabled"] as? Bool == false { return nil }
    let p = (saved?["value"] as? [String: Any])?["parameters"] as? [Int] ?? []
    guard p.count == 3 else { return (right ? 124 : 123, 0x840000) }  // Control + Fn
    return p[1] == 0xFFFF ? nil : (UInt16(truncatingIfNeeded: p[1]), UInt64(truncatingIfNeeded: p[2]))
}

/// A number per desktop, the current one highlighted.
struct DesktopSwitcher: View {
    let desktops: Desktops
    let display: String
    @ObservedObject var trip = Trip.shared
    static let slot: CGFloat = 24

    var body: some View {
        let current = trip.goal.flatMap { $0.display == display ? $0.id : nil } ?? desktops.current
        HStack(spacing: 0) {
            ForEach(Array(desktops.ids.enumerated()), id: \.element) { i, id in
                let here = id == current
                Button { Spaces.open(id, on: display) } label: {
                    Text("\(i + 1)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .opacity(here ? 1 : 0.6)
                        .frame(width: Self.slot).frame(maxHeight: .infinity)
                        .background(.primary.opacity(here ? 0.18 : 0)).contentShape(.rect)
                }
                .buttonStyle(PressStyle())
                .help("Desktop \(i + 1)")
                .accessibilityLabel("Desktop \(i + 1)")
                .accessibilityAddTraits(here ? .isSelected : [])
            }
        }
        .animation(.easeOut(duration: 0.1), value: current)
    }
}
