import AppKit
import IOKit.ps
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Stats

/// Kernel counters are 32-bit and wrap, so subtract with overflow.
func delta(_ now: UInt32, _ before: UInt32) -> Double { Double(now &- before) }

func rate(_ bytesPerSecond: Double) -> String {
    let kb = bytesPerSecond / 1000
    return kb < 1000 ? String(format: "%.0f KB/s", kb) : String(format: "%.1f MB/s", kb / 1000)
}

final class Stats: ObservableObject {
    @Published var cpu = 0.0
    @Published var history = [Double](repeating: 0, count: 30)
    @Published var memory = 0.0
    @Published var down = 0.0
    @Published var up = 0.0
    @Published var downHistory = [Double](repeating: 0, count: 30)
    @Published var upHistory = [Double](repeating: 0, count: 30)
    @Published var memoryCritical = false
    @Published var battery: (percent: Int, charging: Bool)?

    private var lastTicks: [UInt32]?
    private var lastNet: [String: (UInt32, UInt32)] = [:]
    private var lastTime = ProcessInfo.processInfo.systemUptime

    func refresh() {
        readCPU(); readMemory(); readNetwork(); readBattery()
    }

    private func readCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard ok == KERN_SUCCESS else { return }
        let t = info.cpu_ticks  // user, system, idle, nice
        let ticks = [t.0, t.1, t.2, t.3]
        defer { lastTicks = ticks }
        guard let last = lastTicks else { return }
        let d = zip(ticks, last).map(delta)
        let total = d.reduce(0, +)
        guard total > 0 else { return }
        cpu = 1 - d[2] / total
        history = history.dropFirst() + [cpu]
    }

    private func readMemory() {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard ok == KERN_SUCCESS else { return }
        // Same recipe as Activity Monitor: app memory + wired + compressed.
        let pages = Double(info.internal_page_count) - Double(info.purgeable_count)
            + Double(info.wire_count) + Double(info.compressor_page_count)
        memory = pages * Double(getpagesize()) / Double(ProcessInfo.processInfo.physicalMemory)
        // macOS fills memory on purpose, so a high percentage isn't a problem; its own verdict is.
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        memoryCritical = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 4
    }

    /// One busy moment is normal; ten seconds near the limit is worth a warning.
    var cpuCritical: Bool { history.suffix(5).allSatisfy { $0 > 0.9 } }
    var batteryLow: Bool { battery.map { $0.percent < 20 && !$0.charging } ?? false }

    /// Scaled to the recent peak, with a floor so background chatter doesn't look like a download.
    static func scaled(_ v: [Double]) -> [Double] {
        let peak = max(v.max() ?? 0, 100_000)
        return v.map { $0 / peak }
    }

    private func readNetwork() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return }
        defer { freeifaddrs(list) }
        var net: [String: (UInt32, UInt32)] = [:]
        for p in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let i = p?.pointee, i.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  let data = i.ifa_data else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") else { continue }  // Wi-Fi/Ethernet; skips VPN double counting
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            net[name] = (d.ifi_ibytes, d.ifi_obytes)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = max(now - lastTime, 0.1)
        var rx = 0.0, tx = 0.0
        for (name, n) in net {
            guard let l = lastNet[name] else { continue }
            rx += delta(n.0, l.0); tx += delta(n.1, l.1)
        }
        down = rx / seconds; up = tx / seconds
        downHistory = downHistory.dropFirst() + [down]
        upHistory = upHistory.dropFirst() + [up]
        lastNet = net; lastTime = now
    }

    private func readBattery() {
        let blob = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(blob).takeRetainedValue() as [CFTypeRef]
        battery = sources.lazy.compactMap {
            IOPSGetPowerSourceDescription(blob, $0)?.takeUnretainedValue() as? [String: Any]
        }.first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }.map {
            ($0[kIOPSCurrentCapacityKey] as? Int ?? 0,
             $0[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
    }
}

// MARK: - Now playing

/// Spotify and Music broadcast every change, so nothing polls. AppleScript is only used for the
/// song already playing at launch and for the buttons; macOS asks the user once per player.
final class Player: NSObject, ObservableObject {
    struct Track: Equatable { var app: String, title: String, artist: String, playing: Bool }
    @Published var track: Track?

    static let broadcasts = ["com.spotify.client.PlaybackStateChanged": "com.spotify.client",
                             "com.apple.Music.playerInfo": "com.apple.Music"]

    func start() {
        for (name, app) in Self.broadcasts {
            // Without deliverImmediately, macOS holds these back while we aren't the active app.
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(changed), name: .init(name), object: nil,
                suspensionBehavior: .deliverImmediately)
            guard Self.isRunning(app) else { continue }
            Self.tell(app, "return (player state as text) & linefeed & (name of current track) & linefeed & (artist of current track)") { out, _ in
                let l = out.components(separatedBy: "\n")
                if l.count >= 3 { self.update(app, state: l[0], title: l[1], artist: l[2]) }
            }
        }
    }

    static func isRunning(_ app: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty
    }

    @objc private func changed(_ n: Notification) {
        guard let app = Self.broadcasts[n.name.rawValue] else { return }
        let i = n.userInfo ?? [:]
        update(app, state: i["Player State"] as? String ?? "", title: i["Name"] as? String ?? "",
               artist: i["Artist"] as? String ?? "")
    }

    func update(_ app: String, state: String, title: String, artist: String) {
        let playing = state.lowercased() == "playing"
        if !playing, let t = track, t.app != app { return }  // the other player is the one in use
        track = (playing || state.lowercased() == "paused") && !title.isEmpty
            ? Track(app: app, title: title, artist: artist, playing: playing) : nil
    }

    func closeIfQuit() {
        if let t = track, !Self.isRunning(t.app) { track = nil }
    }

    func send(_ command: String) {
        guard let app = track?.app, Self.isRunning(app) else { return }  // a tell would launch it
        Self.tell(app, command) { _, error in Self.showSettings(ifDenied: error) }
    }

    /// The user declined to let us control an app: show where to change that.
    @discardableResult static func showSettings(ifDenied error: String) -> Bool {
        guard error.contains("-1743") else { return false }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
        return true
    }

    /// Runs outside our process so a permission prompt or a busy player can't freeze the bar.
    static func tell(_ app: String, _ command: String, done: @escaping (String, String) -> Void) {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application id \"\(app)\"", "-e", command, "-e", "end tell"]
        p.standardOutput = out
        p.standardError = err
        p.terminationHandler = { _ in
            let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            DispatchQueue.main.async { done(o.trimmingCharacters(in: .newlines), e) }
        }
        try? p.run()
    }
}

// MARK: - Widgets

struct Widget<Content: View>: View {
    let label: String
    var padding: CGFloat = 10
    let action: (CGRect) -> Void  // receives the widget's place in the bar
    @ViewBuilder let content: Content
    @State private var frame = CGRect.zero

    var body: some View {
        Button { action(frame) } label: {
            content
                .padding(.horizontal, padding)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .help(label)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
    }
}

struct TwoLine: View {
    let top: String, bottom: String
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(top).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            Text(bottom).font(.system(size: 10)).opacity(0.75).monospacedDigit()
        }
        .lineLimit(1).fixedSize()
    }
}

/// Activity over the last minute, for readings that jump around.
struct Sparkline: View {
    let values: [Double]  // 0...1
    var body: some View {
        GeometryReader { g in
            Path { p in
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: g.size.width * Double(i) / Double(values.count - 1),
                                     y: g.size.height * (1 - v))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            }
            .stroke(style: .init(lineWidth: 1.5, lineJoin: .round))
        }
        .frame(height: 18)
    }
}

/// How full something is, for readings that change slowly.
struct LevelBar: View {
    let value: Double  // 0...1
    var body: some View {
        GeometryReader { g in
            Rectangle().opacity(0.25)
            Rectangle().frame(width: g.size.width * min(max(value, 0), 1))
        }
        .frame(height: 4)
    }
}

/// The system widgets. All share one layout: visual, value over label, fixed width.
enum Kind: String, CaseIterable, Identifiable {
    case battery, memory, cpu, network
    var id: String { rawValue }
    var title: String { self == .cpu ? "CPU" : rawValue.capitalized }
    var showKey: String { "show" + title }

    static let visual: CGFloat = 28, padding: CGFloat = 8, gap: CGFloat = 6
    var textWidth: CGFloat { self == .network ? 58 : 44 }
    func width(textOnly: Bool) -> CGFloat { 2 * Self.padding + textWidth + (textOnly ? 0 : Self.visual + Self.gap) }

    /// Saved order; anything missing from it goes last.
    static func order(_ saved: String) -> [Kind] {
        let known = saved.split(separator: ",").compactMap { Kind(rawValue: String($0)) }
        return known + allCases.filter { !known.contains($0) }
    }
}

/// Space for the two ends of the bar. Equal sides center the apps; when that would shrink the
/// icons, each side takes only what it needs and the apps move over instead.
func sides(left: CGFloat, right: CGFloat, bar: CGFloat, apps: CGFloat) -> (CGFloat, CGFloat) {
    let both = max(left, right)
    return bar - 2 * both >= apps ? (both, both) : (left, right)
}

// MARK: - Apple's Dock

struct Item: Identifiable, Equatable, Codable {
    let id: String  // bundle identifier, or path when there is none
    let name: String
    let url: URL
    var running = false
    var badge: String?
}

/// Reads the real Dock's contents, hides it while we run and puts it back afterwards.
enum Dock {
    static let domain = "com.apple.dock" as CFString
    static let hidden: [String: Any] = ["autohide": true, "autohide-delay": 1000.0]

    static func pref(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, domain) }

    static func pins(_ key: String) -> [Item] {
        (pref(key) as? [[String: Any]] ?? []).compactMap { tile in  // spacers have no file-data
            guard let data = tile["tile-data"] as? [String: Any],
                  let file = data["file-data"] as? [String: Any],
                  let string = file["_CFURLString"] as? String else { return nil }
            let url = string.hasPrefix("file:") ? URL(string: string) : URL(fileURLWithPath: string)
            guard let url else { return nil }
            return Item(id: data["bundle-identifier"] as? String ?? url.path,
                        name: data["file-label"] as? String ?? url.deletingPathExtension().lastPathComponent,
                        url: url)
        }
    }

    static func hide() {
        // An existing backup means we crashed last time: keep it, it holds the user's real values.
        if UserDefaults.standard.dictionary(forKey: "dockBackup") == nil {
            UserDefaults.standard.set(hidden.keys.reduce(into: [String: Any]()) { $0[$1] = pref($1) },
                                      forKey: "dockBackup")
            UserDefaults.standard.synchronize()
        }
        apply(hidden)
    }

    static func restore() {
        guard let backup = UserDefaults.standard.dictionary(forKey: "dockBackup") else { return }
        apply(backup)
        UserDefaults.standard.removeObject(forKey: "dockBackup")
        UserDefaults.standard.synchronize()
    }

    private static func apply(_ values: [String: Any]) {
        for key in hidden.keys {  // a missing value removes the key, back to Apple's default
            CFPreferencesSetAppValue(key as CFString, values[key] as CFPropertyList?, domain)
        }
        CFPreferencesAppSynchronize(domain)
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        kill.arguments = ["Dock"]
        try? kill.run()
        kill.waitUntilExit()
    }
}

// MARK: - Accessibility (optional: badges, window lists, keeping windows off the bar)

/// Private but long-stable: the only way to match an accessibility window to its picture.
@_silgen_name("_AXUIElementGetWindow")
private func axWindowID(_ e: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Something open on a nearby device that can be continued here.
struct Handoff: Equatable {
    let app: String
    let device: String  // a type such as "com.apple.iphone-16-e-1"

    var name: String { "\(app) from \(UTType(device)?.localizedDescription ?? "another device")" }
    var symbol: String {
        for (type, symbol) in [("com.apple.iphone", "iphone"), ("com.apple.ipad", "ipad"),
                               ("com.apple.watch", "applewatch"), ("com.apple.mac", "laptopcomputer")]
        where UTType(type).map({ UTType(device)?.conforms(to: $0) == true }) == true { return symbol }
        return "iphone"
    }
}

enum AX {
    static func get(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
    }

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, 0.2)  // a hung app must not freeze the bar
        return e
    }

    private static func dockItems() -> [(kind: String, item: AXUIElement)] {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return [] }
        return (get(app(dock.processIdentifier), "AXChildren") as? [AXUIElement] ?? [])
            .flatMap { get($0, "AXChildren") as? [AXUIElement] ?? [] }
            .map { (get($0, "AXSubrole") as? String ?? "", $0) }
    }

    /// Unread counts by app name, and what a nearby device is offering, read from Apple's hidden Dock.
    static func dock() -> (badges: [String: String], handoff: Handoff?) {
        var badges: [String: String] = [:], handoff: Handoff?
        for (kind, item) in dockItems() {
            guard let status = get(item, "AXStatusLabel") as? String, !status.isEmpty,
                  let name = get(item, "AXTitle") as? String else { continue }
            // A Handoff item shares its app's name, and its "badge" is a device model.
            if kind == "AXHandoffDockItem" { handoff = Handoff(app: name, device: status) }
            if kind == "AXApplicationDockItem" { badges[name] = status }
        }
        return (badges, handoff)
    }

    /// Only Apple's Dock can accept the offer, so press its (hidden) icon.
    static func openHandoff() {
        guard let item = dockItems().first(where: { $0.kind == "AXHandoffDockItem" })?.item else { return NSSound.beep() }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        if result != .success { NSLog("DockBar: Handoff press returned \(result.rawValue)") }
    }

    struct Window: Identifiable {
        let id: Int
        let title: String
        let minimized: Bool
        let pid: pid_t
        let element: AXUIElement
        let cgID: CGWindowID
    }

    static func windows(_ bundleID: String) -> [Window] {
        guard AXIsProcessTrusted() else { return [] }
        let all = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).flatMap { r in
            (get(app(r.processIdentifier), "AXWindows") as? [AXUIElement] ?? []).map { (r.processIdentifier, $0) }
        }
        return all.enumerated().compactMap { i, w in
            let minimized = get(w.1, "AXMinimized") as? Bool == true
            // Skips palettes and invisible helper windows.
            guard minimized || get(w.1, "AXSubrole") as? String == "AXStandardWindow" else { return nil }
            let title = get(w.1, "AXTitle") as? String ?? ""
            var cg: CGWindowID = 0
            _ = axWindowID(w.1, &cg)
            return Window(id: i, title: title.isEmpty ? "Untitled" : title, minimized: minimized, pid: w.0, element: w.1, cgID: cg)
        }
    }

    /// An app's windows that can be minimized right now. Leaves out full-screen ones, and any whose
    /// minimize button is missing or off, such as dialogs.
    static func minimizable(_ pid: pid_t) -> [(id: CGWindowID, element: AXUIElement)] {
        (get(app(pid), "AXWindows") as? [AXUIElement] ?? []).compactMap { w in
            AXUIElementSetMessagingTimeout(w, 2)  // an app may answer only once its animation ends
            var id: CGWindowID = 0
            guard get(w, "AXMinimized") as? Bool == false, get(w, "AXFullScreen") as? Bool != true,
                  let button = get(w, "AXMinimizeButton"), CFGetTypeID(button) == AXUIElementGetTypeID(),
                  get(button as! AXUIElement, "AXEnabled") as? Bool != false,
                  axWindowID(w, &id) == .success else { return nil }
            return (id, w)
        }
    }

    /// Whether the app took the request. One that is slow to answer usually still acts on it.
    @discardableResult static func minimize(_ w: AXUIElement, _ on: Bool) -> Bool {
        let result = AXUIElementSetAttributeValue(w, "AXMinimized" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
        return result == .success || result == .cannotComplete
    }

    static func show(_ w: Window) {
        guard AXIsProcessTrusted() else {
            if let url = NSRunningApplication(processIdentifier: w.pid)?.bundleURL {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
            return
        }
        AXUIElementSetAttributeValue(w.element, "AXMinimized" as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(w.element, "AXRaise" as CFString)
        AXUIElementSetAttributeValue(app(w.pid), "AXFrontmost" as CFString, kCFBooleanTrue)
    }

    /// macOS reserves no space for third-party bars, so shorten a maximized front window.
    static func fitFrontWindow(bars: [(screen: CGRect, height: CGFloat)]) {
        guard AXIsProcessTrusted(), NSEvent.pressedMouseButtons == 0,
              let front = NSWorkspace.shared.frontmostApplication,
              let raw = get(app(front.processIdentifier), "AXFocusedWindow"),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return }
        let window = raw as! AXUIElement
        // Borderless windows covering the screen are games and players: never resize those.
        guard get(window, "AXFullScreen") as? Bool != true, get(window, "AXCloseButton") != nil,
              let p = get(window, "AXPosition"), let s = get(window, "AXSize") else { return }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        let frame = CGRect(origin: origin, size: size)
        guard let height = bars.lazy.compactMap({ fittedHeight(frame, screen: $0.screen, bar: $0.height) }).first
        else { return }
        size.height = height
        if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, "AXSize" as CFString, v) }
    }
}

/// New height for a window resting on the screen's bottom edge; nil leaves it alone, including
/// windows the user parked partly off-screen. Top-left origin.
func fittedHeight(_ w: CGRect, screen: CGRect, bar: CGFloat) -> CGFloat? {
    guard screen.contains(CGPoint(x: w.midX, y: w.midY)), abs(w.maxY - screen.maxY) < 3,
          w.height > bar + 100 else { return nil }
    return screen.maxY - bar - w.minY
}

/// Pins `item` at `index`, moving it if already pinned. Finder always stays first.
func placed(_ item: Item, in list: [Item], at index: Int) -> [Item] {
    var out = list.filter { $0.id != item.id }
    out.insert(item, at: min(max(index, 1), out.count))
    return out
}

// MARK: - Bar

final class Items: ObservableObject {
    @Published var apps: [Item] = []
    @Published var extras: [Item] = []  // running but not pinned
    @Published var folders: [Item] = []
    @Published var bars: [String] = []  // displays with a bar, main first
    /// Where each app's windows are, or last were: hiding or minimizing must not drop it from a bar.
    @Published var places: [String: Set<String>] = [:]
    @Published var windows: [String: [AX.Window]] = [:]
    @Published var launching: Set<String> = []
    @Published var trashFull = false
    @Published var handoff: Handoff?
    @Published var desktops: [String: Desktops] = [:]
    @Published var elsewhere: Set<String> = []  // apps open only on desktops that aren't showing
    @Published var maximized: Set<String> = []  // displays where the front app fills the space above the bar

    /// The app's icon, or a picture of the device when the app isn't on this Mac.
    func icon(_ h: Handoff) -> NSImage {
        if let app = (apps + extras).first(where: { $0.name == h.app }) { return icon(app) }
        for dir in ["/Applications/", "/System/Applications/", "/System/Applications/Utilities/"]
        where FileManager.default.fileExists(atPath: dir + h.app + ".app") {
            return NSWorkspace.shared.icon(forFile: dir + h.app + ".app")
        }
        return NSWorkspace.shared.icon(for: UTType(h.device) ?? .data)
    }

    func open(_ item: Item) {
        if !item.running {
            launching.insert(item.id)
            // Some apps never report back; don't hop forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self.launching.remove(item.id) }
        }
        // Also brings a running app forward and reopens its window, like a Dock click.
        NSWorkspace.shared.openApplication(at: item.url, configuration: .init()) { _, error in
            if error != nil { DispatchQueue.main.async { self.launching.remove(item.id) } }
        }
    }

    /// Something dropped on the bar: apps are pinned, folders are added.
    @discardableResult func add(_ urls: [URL], at index: Int) -> Bool {
        var added = false
        for url in urls.reversed() {
            if url.pathExtension == "app" {
                pin(Item(id: Bundle(url: url)?.bundleIdentifier ?? url.path,
                         name: url.deletingPathExtension().lastPathComponent, url: url), at: index)
                added = true
            } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if !folders.contains(where: { $0.url.path == url.path }) { folderPins = folders + [Self.folder(url)] }
                added = true
            }
        }
        return added
    }

    /// Listing the Trash needs Full Disk Access, but its entry count is visible from outside.
    static func hasItems(_ dir: String) -> Bool {
        var s = stat(), ds = stat()
        guard stat(dir, &s) == 0 else { return false }
        return Int(s.st_nlink) - 2 - (stat(dir + "/.DS_Store", &ds) == 0 ? 1 : 0) > 0
    }
    private var icons: [String: NSImage] = [:]

    /// Fetches off the main thread: a hung app may take a while to answer.
    func preview(_ item: Item, maxWidth: CGFloat, done: @escaping (AnyView?) -> Void) {
        guard item.running else { return done(nil) }
        let icon = icon(item)
        Task.detached(priority: .userInitiated) {
            let found = await PreviewModel.find(item.id)
            await MainActor.run {
                done(found.isEmpty ? nil : AnyView(Previews(model: PreviewModel(found), icon: icon, maxWidth: maxWidth)))
            }
        }
    }

    /// Our own folder list. nil: Apple's Dock's folders, or Downloads when it has none.
    var folderPins: [Item]? {
        get { UserDefaults.standard.data(forKey: "folders").flatMap { try? JSONDecoder().decode([Item].self, from: $0) } }
        set {
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "folders")
            refresh()
        }
    }

    private static func folder(_ url: URL) -> Item {
        Item(id: url.path, name: FileManager.default.displayName(atPath: url.path), url: url)
    }

    private var defaultFolders: [Item] {
        let apple = Dock.pins("persistent-others")
        return apple.isEmpty ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).map(Self.folder) : apple
    }

    func addFolder() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.prompt = "Add to Bar"
        NSApp.activate()
        guard open.runModal() == .OK, let url = open.url, !folders.contains(where: { $0.id == url.path }) else { return }
        folderPins = folders + [Self.folder(url)]
    }

    /// Called on hover, which always precedes a right-click, so the menu has its windows ready.
    func loadWindows(_ item: Item) {
        guard item.running else { return windows[item.id] = nil }
        DispatchQueue.global(qos: .userInitiated).async {  // a hung app may take a while to answer
            let found = AX.windows(item.id)
            DispatchQueue.main.async { self.windows[item.id] = found }
        }
    }

    /// Our own layout, Finder excluded. nil until the user changes something: follow Apple's Dock.
    var pins: [Item]? {
        get { UserDefaults.standard.data(forKey: "pins").flatMap { try? JSONDecoder().decode([Item].self, from: $0) } }
        set {
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "pins")
            refresh()
        }
    }

    func pin(_ item: Item, at index: Int) { pins = Array(placed(item, in: apps, at: index).dropFirst()) }
    func unpin(_ item: Item) { pins = apps.dropFirst().filter { $0.id != item.id } }

    func icon(_ item: Item) -> NSImage {
        if let hit = icons[item.id] { return hit }
        let image = NSWorkspace.shared.icon(forFile: item.url.path)
        icons[item.id] = image
        return image
    }

    func readDesktops() {
        let now = Spaces.read()
        guard now != desktops else { return }
        desktops = now
        readElsewhere()  // not a full refresh: that asks Apple's Dock, which is busy while desktops change
    }

    private static let background = DispatchQueue(label: "elsewhere", qos: .userInitiated)

    /// Off the main thread, as it looks at every window there is.
    func readElsewhere() {
        let outOfSight = desktops.outOfSight
        guard !outOfSight.isEmpty, UserDefaults.standard.bool(forKey: "desktopOnly") else {
            if !elsewhere.isEmpty { elsewhere = [] }
            return
        }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .compactMap { r in (r.bundleIdentifier ?? r.bundleURL?.path).map { (id: $0, pid: r.processIdentifier) } }
        Self.background.async {
            let byPid = windowSpaces()
            var spaces: [String: Set<Int>] = [:]
            for r in running { spaces[r.id, default: []].formUnion(byPid[r.pid] ?? []) }
            let found = Set(spaces.filter { isElsewhere($0.value, outOfSight: outOfSight) }.keys)
            DispatchQueue.main.async {
                if self.desktops.outOfSight == outOfSight, self.elsewhere != found { self.elsewhere = found }
            }
        }
    }

    func refresh() {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let ids = Set(running.compactMap { $0.bundleIdentifier ?? $0.bundleURL?.path })
        let (badges, newHandoff) = AX.dock()
        var seen = Set<String>()
        func finish(_ list: [Item]) -> [Item] {
            list.filter { seen.insert($0.id).inserted }.map {
                var i = $0
                i.running = ids.contains(i.id)
                i.badge = badges[i.name]
                return i
            }
        }
        let finder = Item(id: "com.apple.finder", name: "Finder",
                          url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        let newApps = finish([finder] + (pins ?? Dock.pins("persistent-apps")))
        let newExtras = finish(running.compactMap { r in
            r.bundleURL.map { Item(id: r.bundleIdentifier ?? $0.path, name: r.localizedName ?? "App", url: $0) }
        })
        let newFolders = finish(folderPins ?? defaultFolders)
        if newApps != apps { apps = newApps }  // publish only real changes
        if newExtras != extras { extras = newExtras }
        if newFolders != folders { folders = newFolders }
        if newHandoff != handoff { handoff = newHandoff }
        let full = Self.hasItems(Bar.trash.path)
        if full != trashFull { trashFull = full }
        let ready = Set(running.filter(\.isFinishedLaunching).compactMap { $0.bundleIdentifier ?? $0.bundleURL?.path })
        if !launching.isDisjoint(with: ready) { launching.subtract(ready) }

        readElsewhere()

        guard bars.contains(where: Settings.onlyOwnApps) else { return }
        var newPlaces = places.filter { ids.contains($0.key) }
        var now: [String: Set<String>] = [:]
        let byPid = windowPlaces()
        for r in running {
            guard let id = r.bundleIdentifier ?? r.bundleURL?.path, let p = byPid[r.processIdentifier] else { continue }
            now[id, default: []].formUnion(p)
        }
        newPlaces.merge(now) { $1 }
        if newPlaces != places { places = newPlaces }
    }
}

/// The one timing used everywhere, so motion feels like it belongs together.
let snappy = Animation.snappy(duration: 0.25)

/// Darkens while pressed, like Apple's Dock.
struct PressStyle: ButtonStyle {
    var highlighted = false  // also when something is dragged over it
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            if configuration.isPressed || highlighted {
                Color.black.opacity(0.35).mask { configuration.label }.allowsHitTesting(false)
            }
        }
    }
}

/// A gentle hop while an app opens; fades instead when Reduce Motion is on.
struct Bounce: ViewModifier {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    func body(content: Content) -> some View {
        if on {
            content.phaseAnimator([false, true]) { v, up in
                v.offset(y: up && !still ? -7 : 0).opacity(up && still ? 0.5 : 1)
            } animation: { $0 ? .easeOut(duration: 0.28) : .easeIn(duration: 0.28) }
        } else {
            content
        }
    }
}

struct Tile: View {
    let name: String
    let image: NSImage
    let size: CGFloat
    var running = false
    var away = false  // open, but on another desktop
    var badge: String?
    var launching = false
    var highlighted = false
    var hovered: (Bool, CGRect) -> Void = { _, _ in }
    let action: (CGRect) -> Void
    @State private var hover = false
    @State private var frame = CGRect.zero
    @AppStorage("grow") private var grow = true
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Button { action(frame) } label: {
            Image(nsImage: image).resizable().frame(width: size, height: size)
                .scaleEffect(hover && grow && !still ? 1.15 : 1, anchor: .bottom)
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(badge).font(.system(size: 9, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                            .background(.red, in: .capsule).fixedSize().offset(x: 4, y: -3)
                            .transition(.scale)
                    }
                }
                .modifier(Bounce(on: launching))
                .padding(.horizontal, 2)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    if running {
                        Circle().fill(.primary.opacity(away ? 0.3 : 0.7)).frame(width: 3, height: 3).padding(.bottom, 2)
                            .transition(.opacity)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(PressStyle(highlighted: highlighted))
        .onHover { hover = $0; hovered($0, frame) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(snappy, value: running)
        .animation(snappy, value: away)
        .animation(snappy, value: badge)
        .accessibilityLabel(name)
        .accessibilityValue([launching ? "Opening" : running ? away ? "Running on another desktop" : "Running" : nil, badge.map { "\($0) notifications" }]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

struct Bar: View {
    @ObservedObject var stats: Stats
    @ObservedObject var items: Items
    @ObservedObject var player: Player
    let display: String
    let barFrame: () -> NSRect  // on screen; each display has its own bar
    @AppStorage("tile") private var tileSetting = 0.0  // both observed so the bar redraws; read via Settings.tile
    @AppStorage private var ownTile: Double
    @AppStorage private var widgets: Bool
    @AppStorage private var ownApps: Bool
    @AppStorage("tint") private var tint = ""
    @AppStorage("previews") private var previews = true
    @AppStorage("focus") private var focus = true
    @AppStorage("showBattery") private var showBattery = true
    @AppStorage("widgetOrder") private var widgetOrder = ""
    @AppStorage("widgetTextOnly") private var textOnly = false
    @AppStorage("showPlayer") private var showPlayer = true
    @AppStorage("showNetwork") private var showNetwork = true
    @AppStorage("showMemory") private var showMemory = true
    @AppStorage("showCPU") private var showCPU = true
    @AppStorage("showDesktops") private var showDesktops = true
    @State private var drag: (id: String, x: CGFloat, off: Bool)?  // off: pulled out of the bar
    @State private var over: String?  // tile a file is being dragged over
    @State private var pointed = false  // the pointer is on the bar
    @State private var dropping = false  // a file is being dragged over the bar

    init(stats: Stats, items: Items, player: Player, display: String, barFrame: @escaping () -> NSRect) {
        self.stats = stats
        self.items = items
        self.player = player
        self.display = display
        self.barFrame = barFrame
        _ownTile = AppStorage(wrappedValue: 0, "tile." + display)
        _widgets = AppStorage(wrappedValue: true, "widgets." + display)
        _ownApps = AppStorage(wrappedValue: false, "ownApps." + display)
    }

    func here(_ i: Item) -> Bool {
        !ownApps || i.id == "com.apple.finder"
            || i.running && belongs(seen: items.places[i.id] ?? [], on: display, bars: items.bars)
    }

    /// Unpinned apps come and go with the desktop; pinned ones stay put.
    var shownExtras: [Item] { items.extras.filter { here($0) && !items.elsewhere.contains($0.id) } }

    /// nil with a single desktop: nothing to switch to.
    var desktops: Desktops? { showDesktops ? items.desktops.on(display).flatMap { $0.ids.count > 1 ? $0 : nil } : nil }

    func anchor(_ r: CGRect) -> NSRect {
        let bar = barFrame()
        return NSRect(x: bar.minX + r.minX, y: bar.minY, width: r.width, height: bar.height)
    }
    var kinds: [Kind] {
        guard widgets else { return [] }
        return Kind.order(widgetOrder).filter {
            switch $0 {
            case .battery: showBattery && stats.battery != nil
            case .memory: showMemory
            case .cpu: showCPU
            case .network: showNetwork
            }
        }
    }
    var leftWidth: CGFloat {
        let switcher = desktops.map { CGFloat($0.ids.count) * DesktopSwitcher.slot + 13 } ?? 0  // with its line
        return switcher + (!widgets ? 0 : player.track == nil || !showPlayer ? 150 : 330)
    }
    static let buttonWidth: CGFloat = 32  // the eye and minimize all
    var rightWidth: CGFloat { kinds.reduce(2 * Self.buttonWidth) { $0 + $1.width(textOnly: textOnly) + 1 } }
    /// Focus mode: out of sight while a maximized window has your attention, sharp as soon as you need it.
    var blurred: Bool {
        focus && items.maximized.contains(display) && !pointed && !dropping && over == nil && drag == nil
    }
    static let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")

    var body: some View {
        GeometryReader { g in
            let apps = items.apps.filter(here), extras = shownExtras
            let count = CGFloat(apps.count + extras.count + items.folders.count + 1 + (items.handoff == nil ? 0 : 1))
            // Like the real Dock, icons shrink when there are too many.
            let _ = (tileSetting, ownTile)
            let tile = Settings.tile(display)
            let ends = sides(left: leftWidth, right: rightWidth, bar: g.size.width, apps: count * (tile + 4) + 30)
            let size = max(12, min(tile, (g.size.width - ends.0 - ends.1 - 30) / count - 4))
            HStack(spacing: 0) {
                left.frame(width: ends.0, alignment: .leading)
                Spacer(minLength: 0)
                ForEach(apps) { app($0, size) }
                if !extras.isEmpty || items.handoff != nil { line }
                ForEach(extras) { app($0, size) }
                if let h = items.handoff {
                    Tile(name: h.name, image: items.icon(h), size: size, hovered: { nameTag(h.name, $0, $1) }) { _ in
                        Popup.shared.hide()
                        Tag.shared.hide()
                        AX.openHandoff()
                    }
                    .overlay {  // the device it comes from, in the icon's corner
                        Image(systemName: h.symbol).font(.system(size: max(8, size * 0.32), weight: .semibold))
                            .foregroundStyle(.white).padding(2).background(.black)
                            .frame(width: size + 4, height: size, alignment: .bottomTrailing)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
                line
                ForEach(items.folders) { f in
                    Tile(name: f.name, image: items.icon(f), size: size, hovered: { nameTag(f.name, $0, $1) }) { openFolder(f, $0) }
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                        .contextMenu {
                            Button("Open in Finder") { NSWorkspace.shared.open(f.url) }
                            Button("Remove from Bar") { items.folderPins = items.folders.filter { $0 != f } }
                        }
                }
                Tile(name: "Trash", image: NSImage(named: items.trashFull ? NSImage.trashFullName : NSImage.trashEmptyName)!, size: size,
                     highlighted: over == "trash", hovered: { nameTag("Trash", $0, $1) }) { _ in
                    Popup.shared.hide()
                    Tag.shared.hide()
                    NSWorkspace.shared.open(Self.trash)
                }
                .dropDestination(for: URL.self) { urls, _ in
                    let files = urls.filter(\.isFileURL)
                    NSWorkspace.shared.recycle(files)
                    return !files.isEmpty
                } isTargeted: { over = $0 ? "trash" : over == "trash" ? nil : over }
                .contextMenu {
                    Button("Open") { NSWorkspace.shared.open(Self.trash) }
                    // Always available: trashFull can't see the Trash of other disks, which this empties too.
                    Button("Empty Trash…") { emptyTrash() }
                }
                Spacer(minLength: 0)
                right.frame(width: ends.1, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(drag == nil ? snappy : nil, value: apps.map(\.id) + extras.map(\.id) + items.folders.map(\.id) + (items.handoff.map { [$0.name] } ?? []))
        }
        .padding(.horizontal, 11)
        .blur(radius: blurred ? 6 : 0)
        .opacity(blurred ? 0.6 : 1)
        .animation(.easeInOut(duration: 0.25), value: blurred)
        .background(Settings.color(tint))
        .contentShape(.rect)
        .onHover { pointed = $0 }
        .dropDestination(for: URL.self) { urls, _ in items.add(urls, at: items.apps.count) } isTargeted: { dropping = $0 }
        .contextMenu {
            if !AXIsProcessTrusted() {
                Button("Allow Badges and Window Features…") {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }
            }
            Button("Settings…") { Settings.open() }
            Button("Add Folder…") { items.addFolder() }
            Toggle("Focus Mode", isOn: $focus)
            Toggle("Start at Login", isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { Login.set($0) }))
            if items.pins != nil {
                Button("Reset to Apple’s Dock Layout") { items.pins = nil }
            }
            Button("Quit and Restore Apple’s Dock") { NSApp.terminate(nil) }
        }
    }

    var line: some View {
        Rectangle().fill(.primary.opacity(0.2)).frame(width: 1).padding(.vertical, 9).padding(.horizontal, 6)
    }

    /// Names appear at once, like Apple's Dock; the system tooltip takes over a second.
    func nameTag(_ name: String, _ inside: Bool, _ r: CGRect) {
        guard inside, drag == nil, Popup.shared.id == nil else {
            if drag == nil { Tag.shared.hide() }
            return
        }
        let a = anchor(r)
        Tag.shared.show(name, at: NSPoint(x: a.midX, y: a.maxY))
    }

    /// Finder does the emptying, as it covers every disk and needs no Full Disk Access. Whether it asks
    /// first depends on its settings, so we always ask, and turn its own question off meanwhile.
    func emptyTrash() {
        let alert = NSAlert()
        alert.messageText = "Are you sure you want to permanently erase the items in the Trash?"
        alert.informativeText = "You can’t undo this action."
        alert.addButton(withTitle: "Empty Trash").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Player.tell("com.apple.finder", """
            set asks to warns before emptying of trash
            set warns before emptying of trash to false
            try
                with timeout of 3600 seconds
                    empty trash
                end timeout
            on error message number code
                set warns before emptying of trash to asks
                error message number code
            end try
            set warns before emptying of trash to asks
            """) { _, error in
            if !error.isEmpty, !Player.showSettings(ifDenied: error) {
                NSLog("DockBar: could not empty the Trash: %@", error)
                NSSound.beep()
            }
            items.refresh()
        }
    }

    func openFolder(_ f: Item, _ r: CGRect) {
        Tag.shared.hide()
        guard f.url.hasDirectoryPath || (try? f.url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            Popup.shared.hide()
            NSWorkspace.shared.open(f.url)
            return
        }
        let anchor = anchor(r)
        DispatchQueue.global(qos: .userInitiated).async {  // may wait on macOS's folder permission prompt
            let files = try? recentFiles(in: f.url)
            DispatchQueue.main.async {
                Popup.shared.toggle(f.id, at: anchor, FolderPanel(folder: f, files: files ?? [], failed: files == nil))
            }
        }
    }

    /// Where a dragged icon would land; nil if it isn't being dragged or would stay unpinned.
    func target(_ slot: CGFloat) -> (from: Int, to: Int)? {
        guard let drag, let from = (items.apps + shownExtras).firstIndex(where: { $0.id == drag.id }) else { return nil }
        let to = max(1, from + Int((drag.x / slot).rounded()))
        if from < items.apps.count { return (from, drag.off ? items.apps.count - 1 : min(to, items.apps.count - 1)) }
        return to < items.apps.count ? (from, to) : nil
    }

    /// Dragged icon follows the pointer; the ones it passes make room.
    func shift(_ item: Item, _ slot: CGFloat) -> CGFloat {
        if let drag, drag.id == item.id { return drag.x }
        guard let t = target(slot), let i = (items.apps + shownExtras).firstIndex(of: item) else { return 0 }
        if t.from < i, i <= t.to { return -slot }
        if t.to <= i, i < t.from { return slot }
        return 0
    }

    func app(_ item: Item, _ size: CGFloat) -> some View {
        let slot = size + 4
        let index = items.apps.firstIndex(of: item)
        let isFinder = item.id == "com.apple.finder"
        return Tile(name: item.name, image: items.icon(item), size: size, running: item.running, away: items.elsewhere.contains(item.id), badge: item.badge,
             launching: items.launching.contains(item.id), highlighted: over == item.id, hovered: { inside, r in
            nameTag(item.name, inside, r)
            guard inside else { return Popup.shared.cancelHover() }
            items.loadWindows(item)
            if previews, drag == nil {
                Popup.shared.hover(item.id, at: anchor(r)) { items.preview(item, maxWidth: barFrame().width, done: $0) }
            }
        }) { _ in
            Popup.shared.hide()
            Tag.shared.hide()
            items.open(item)
        }
        .offset(x: shift(item, slot))
        .animation(drag?.id == item.id ? nil : snappy, value: shift(item, slot))
        .opacity(drag?.id == item.id && drag?.off == true ? 0 : 1)
        .transition(.scale(scale: 0.4).combined(with: .opacity))
        .zIndex(drag?.id == item.id ? 1 : 0)
        // A plain gesture, not system drag and drop: dropping an icon on the desktop or Trash
        // must never move the actual app.
        .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged {
                if drag == nil { Popup.shared.hide() }
                let off = index != nil && $0.translation.height < -50
                if off { Tag.shared.show("Remove", icon: items.icon(item), at: NSEvent.mouseLocation) } else { Tag.shared.hide() }
                drag = (item.id, $0.translation.width, off)
            }
            .onEnded {
                Tag.shared.hide()
                let off = index != nil && $0.translation.height < -50
                drag = (item.id, $0.translation.width, off)
                let t = target(slot)
                withAnimation(snappy) {
                    drag = nil
                    if off { items.unpin(item) } else if let t, t.from != t.to { items.pin(item, at: t.to) }
                }
            }, including: isFinder || ownApps ? .subviews : .all)  // a partial list has no meaningful order
        .accessibilityActions {
            if let index, !isFinder {
                Button("Move Left") { items.pin(item, at: index - 1) }
                Button("Move Right") { items.pin(item, at: index + 1) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            if urls.allSatisfy({ $0.pathExtension == "app" }) { return items.add(urls, at: index ?? items.apps.count) }
            NSWorkspace.shared.open(urls, withApplicationAt: item.url, configuration: NSWorkspace.OpenConfiguration())
            return true
        } isTargeted: { over = $0 ? item.id : over == item.id ? nil : over }
        .contextMenu {
            let windows = item.running ? items.windows[item.id] ?? [] : []
            ForEach(windows) { w in
                Button(w.minimized ? "\(w.title) (minimized)" : w.title) { AX.show(w) }
            }
            if !windows.isEmpty { Divider() }
            let live = NSRunningApplication.runningApplications(withBundleIdentifier: item.id)
            Button(item.running ? "Show" : "Open") { items.open(item) }
            if index == nil {
                Button("Keep in Dock") { items.pin(item, at: items.apps.count) }
            } else if !isFinder {
                Button("Remove from Dock") { items.unpin(item) }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            if item.running {
                Button("Hide") { live.forEach { $0.hide() } }
                if !isFinder {
                    Divider()
                    Button("Quit \(item.name)") { live.forEach { $0.terminate() } }
                }
            }
        }
    }

    var left: some View {
        HStack(spacing: 0) {
            if let desktops {
                DesktopSwitcher(desktops: desktops, display: display)
                line
            }
            if widgets { TimelineView(.everyMinute) { t in
                Widget(label: "Calendar", action: { Popup.shared.toggle("calendar", at: anchor($0), CalendarPanel()) }) {
                    TwoLine(top: t.date.formatted(date: .omitted, time: .shortened),
                            bottom: Agenda.soon(t.date) ?? t.date.formatted(.dateTime.weekday().day().month()))
                }
            }
            }
            if widgets, showPlayer, let t = player.track {
                line
                Button { NSWorkspace.shared.openApplication(at: NSWorkspace.shared.urlForApplication(withBundleIdentifier: t.app)!, configuration: .init()) } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(t.title).font(.system(size: 12, weight: .semibold))
                        Text(t.artist).font(.system(size: 10)).opacity(0.75)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 10).frame(maxHeight: .infinity).contentShape(.rect)
                }
                .buttonStyle(.plain).help("\(t.title) – \(t.artist)")
                control("backward.fill", "Previous song", "previous track")
                control(t.playing ? "pause.fill" : "play.fill", t.playing ? "Pause" : "Play", "playpause")
                control("forward.fill", "Next song", "next track")
                Spacer(minLength: 0)  // short titles keep the buttons close; long ones truncate
            }
        }
    }

    func control(_ symbol: String, _ label: String, _ command: String) -> some View {
        Button { player.send(command) } label: {
            Image(systemName: symbol).font(.system(size: 12)).frame(width: 26).frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(PressStyle()).help(label).accessibilityLabel(label)
    }

    var right: some View {
        HStack(spacing: 0) {
            ForEach(kinds) { k in
                if k != kinds.first { Rectangle().fill(.primary.opacity(0.2)).frame(width: 1).padding(.vertical, 9) }
                system(k)
            }
            if !kinds.isEmpty { Rectangle().fill(.primary.opacity(0.2)).frame(width: 1).padding(.vertical, 9) }
            eye
            minimizeAll
        }
    }

    /// Switches focus mode. A crossed-out eye means the bar may blur.
    var eye: some View {
        Button { focus.toggle() } label: {
            Image(systemName: focus ? "eye.slash" : "eye").font(.system(size: 12))
                .frame(width: Self.buttonWidth).frame(maxHeight: .infinity).contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .help(focus ? "Focus mode is on: the bar blurs while a window is maximized" : "Focus mode is off: the bar is always sharp")
        .accessibilityLabel("Focus mode").accessibilityValue(focus ? "On" : "Off")
    }

    var minimizeAll: some View {
        Button {
            Popup.shared.hide()
            Tag.shared.hide()
            Desktop.toggle()
        } label: {
            Image(systemName: "dock.arrow.down.rectangle").font(.system(size: 12))
                .frame(width: Self.buttonWidth).frame(maxHeight: .infinity).contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .help("Minimize all windows, or bring them back")
        .accessibilityLabel("Minimize all windows")
    }

    @ViewBuilder func system(_ k: Kind) -> some View {
        switch k {
        case .battery:
            let b = stats.battery ?? (0, false)
            metric(k, "\(b.percent)%", label: b.charging ? "Charging" : "Battery", alert: stats.batteryLow,
                   help: b.charging ? "Battery, plugged in" : "Battery settings") { _ in
                openURL("x-apple.systempreferences:com.apple.Battery-Settings.extension")
            } visual: { LevelBar(value: Double(b.percent) / 100) }
        case .memory:
            metric(k, stats.memory.formatted(.percent.precision(.fractionLength(0))), alert: stats.memoryCritical,
                   help: "Apps using the most memory") {
                Popup.shared.toggle("memory", at: anchor($0), BusyPanel(memory: true))
            } visual: { LevelBar(value: stats.memory) }
        case .cpu:
            metric(k, stats.cpu.formatted(.percent.precision(.fractionLength(0))), alert: stats.cpuCritical,
                   help: "Apps using the most CPU") {
                Popup.shared.toggle("cpu", at: anchor($0), BusyPanel(memory: false))
            } visual: { Sparkline(values: stats.history) }
        case .network:
            metric(k, rate(stats.down + stats.up), alert: false, help: "Download and upload speed") {
                Popup.shared.toggle("network", at: anchor($0), NetworkPanel(stats: stats))
            } visual: { Sparkline(values: Stats.scaled(zip(stats.downHistory, stats.upHistory).map(+))) }
        }
    }

    func metric(_ k: Kind, _ value: String, label: String? = nil, alert: Bool, help: String,
                action: @escaping (CGRect) -> Void, @ViewBuilder visual: () -> some View) -> some View {
        let visual = visual()
        return Widget(label: help, padding: Kind.padding, action: action) {
            HStack(spacing: Kind.gap) {
                if !textOnly { visual.frame(width: Kind.visual).accessibilityHidden(true) }
                TwoLine(top: value, bottom: label ?? k.title).frame(width: k.textWidth, alignment: .leading)
            }
            .foregroundStyle(alert ? Color.red : Color.primary)  // color only ever means "look here"
        }
    }
}

enum Login {
    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("DockBar: start at login: \(error)")
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    /// On by default, once: turning it off later must stick.
    static func enableOnFirstRun() {
        guard !UserDefaults.standard.bool(forKey: "loginSetUp") else { return }
        UserDefaults.standard.set(true, forKey: "loginSetUp")
        set(true)
    }
}

// MARK: - Crash recovery

/// Too many crashes in a short time means restarting won't help.
func shouldRestart(crashes: [Double], now: Double) -> Bool { crashes.filter { now - $0 < 120 }.count < 3 }

/// A second copy of this program that only waits for the app to end. A normal quit puts Apple's
/// Dock back and clears the backup, so a leftover backup means the app crashed or was killed.
enum Watcher {
    static func start() {
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--watch", String(getpid())]
        p.terminationHandler = { _ in  // keep a watcher as long as the app runs
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { start() }
        }
        do { try p.run() } catch { NSLog("DockBar: crash recovery is off: \(error)") }
    }

    static func watch(_ pid: pid_t) -> Never {
        setsid()  // macOS may clean up the app's process group along with it
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { ended() }
        source.resume()
        if kill(pid, 0) != 0 { ended() }  // it ended before we started listening
        dispatchMain()
    }

    private static func ended() -> Never {
        let d = UserDefaults.standard
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        guard d.dictionary(forKey: "dockBackup") != nil else { exit(0) }
        let now = Date().timeIntervalSince1970
        let crashes = (d.array(forKey: "crashes") as? [Double] ?? []).filter { now - $0 < 120 } + [now]
        if shouldRestart(crashes: crashes, now: now) {
            d.set(crashes, forKey: "crashes")
            d.synchronize()
            NSLog("DockBar: ended unexpectedly, reopening")
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [Bundle.main.bundlePath]
            try? open.run()
            open.waitUntilExit()
            if open.terminationStatus == 0 { exit(0) }
        }
        d.removeObject(forKey: "crashes")
        Dock.restore()
        CFUserNotificationDisplayNotice(0, kCFUserNotificationCautionAlertLevel, nil, nil, nil,
            "DockBar stopped working" as CFString,
            "It kept crashing, so Apple’s Dock is back. Open DockBar again to retry." as CFString, nil)
        exit(0)
    }
}

// MARK: - Displays

/// Whether a bar limited to its own display lists an app. Apps on displays without a bar, or
/// never seen on any, go to the first bar so nothing running is ever missing.
func belongs(seen: Set<String>, on bar: String, bars: [String]) -> Bool {
    let shown = seen.intersection(bars)
    return shown.isEmpty ? bar == bars.first : shown.contains(bar)
}

/// Private but long-stable: the only way to ask which Spaces there are and which ones are showing.
@_silgen_name("CGSMainConnectionID") func cgsConnection() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") func cgsDisplaySpaces(_ c: Int32) -> Unmanaged<CFArray>?

func covers(_ w: CGRect, _ display: CGRect) -> Bool { w.insetBy(dx: -1, dy: -1).contains(display) }

/// Ordinary windows on screen, front to back, in top-left coordinates. Needs no permission.
func visibleWindows() -> [(pid: pid_t, frame: CGRect)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowAlpha as String] as? Double ?? 1 > 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
              r.width > 100, r.height > 60 else { return nil }
        return (pid, r)
    }
}

/// Whether a window takes up all the room between the menu bar and our bar. The slack allows for
/// the margins macOS can leave around tiled windows.
func fills(_ w: CGRect, _ display: CGRect, menuBar: CGFloat, bar: CGFloat) -> Bool {
    let room = CGRect(x: display.minX, y: display.minY + menuBar, width: display.width, height: display.height - menuBar - bar)
    return w.insetBy(dx: -10, dy: -10).contains(room)
}

/// Whether the front app on a display has a maximized window there. Looking at the app rather than
/// its top window keeps this steady while a dialog is open. `windows` is front to back.
func isMaximized(_ windows: [(pid: pid_t, frame: CGRect)], on display: CGRect, menuBar: CGFloat, bar: CGFloat) -> Bool {
    let here = windows.filter { display.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
    return here.contains { $0.pid == here[0].pid && fills($0.frame, display, menuBar: menuBar, bar: bar) }
}

/// Displays whose top window is full screen: either macOS's own mode, or a game that simply
/// stretches a window over everything, menu bar included. Needs no permission.
func fullScreenDisplays() -> Set<String> {
    var out = Set<String>()
    for d in cgsDisplaySpaces(cgsConnection())?.takeRetainedValue() as? [[String: Any]] ?? [] {
        if let space = d["Current Space"] as? [String: Any], space["type"] as? Int == 4,
           let id = d["Display Identifier"] as? String { out.insert(id) }
    }
    var open = NSScreen.screens.compactMap { s -> (String, CGRect)? in
        (s.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID).map { (s.uuid, CGDisplayBounds($0)) }
    }
    // Only the first real window on each display matters.
    for w in visibleWindows() {
        guard let i = open.firstIndex(where: { $0.1.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) else { continue }
        if covers(w.frame, open[i].1) { out.insert(open[i].0) }
        open.remove(at: i)
        if open.isEmpty { break }
    }
    return out
}

/// Displays each app has windows on. Needs no permission.
func windowPlaces() -> [pid_t: Set<String>] {
    let displays = NSScreen.screens.compactMap { s -> (String, CGRect)? in
        (s.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID).map { (s.uuid, CGDisplayBounds($0)) }
    }
    var out: [pid_t: Set<String>] = [:]
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard w[kCGWindowLayer as String] as? Int == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
              r.width > 100, r.height > 60,
              let home = displays.first(where: { $0.1.contains(CGPoint(x: r.midX, y: r.midY)) }) else { continue }
        out[pid, default: []].insert(home.0)
    }
    return out
}

/// Minimizes every window on the desktops now showing, then brings the same ones back.
enum Desktop {
    private struct Away {
        let pid: pid_t
        let element: AXUIElement
        let space: Int  // a minimized window reopens on the current desktop, so remember its own
    }
    private static var away: [Away] = []  // front to back
    private static var busy = false

    /// Any window still open gets minimized; with none left, the ones we minimized come back.
    static func toggle() {
        guard AXIsProcessTrusted() else {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return
        }
        guard !busy else { return }
        busy = true
        let spaces = currentSpaces(), open = openWindows(spaces), before = away
        DispatchQueue.global(qos: .userInitiated).async {  // a hung app may take a while to answer
            let after = minimize(open, before) ?? restore(before, on: Set(spaces.values))
            DispatchQueue.main.async { away = after; busy = false }
        }
    }

    /// nil when there was nothing to minimize.
    private static func minimize(_ open: [(id: CGWindowID, pid: pid_t, space: Int)], _ before: [Away]) -> [Away]? {
        let lock = NSLock()
        var done: [CGWindowID: AXUIElement] = [:]
        let ids = Set(open.map { $0.id })
        eachApp(open.map { $0.pid }) { pid in
            for w in AX.minimizable(pid) where ids.contains(w.id) && AX.minimize(w.element, true) {
                lock.withLock { done[w.id] = w.element }
            }
        }
        guard !done.isEmpty else { return nil }
        let added: [Away] = open.compactMap { w in
            guard let element = done[w.id] else { return nil }
            return Away(pid: w.pid, element: element, space: w.space)
        }
        return added + before.filter { old in isMinimized(old) && !added.contains { CFEqual($0.element, old.element) } }
    }

    /// Returns what is still away, on other desktops. Windows reopened by hand are left alone.
    private static func restore(_ before: [Away], on spaces: Set<Int>) -> [Away] {
        let still = before.filter(isMinimized)
        let back = still.filter { spaces.contains($0.space) }
        eachApp(back.map(\.pid)) { pid in
            for w in back.reversed() where w.pid == pid { AX.minimize(w.element, false) }
        }
        if let front = back.first {
            AXUIElementPerformAction(front.element, "AXRaise" as CFString)
            AXUIElementSetAttributeValue(AX.app(front.pid), "AXFrontmost" as CFString, kCFBooleanTrue)
        }
        return still.filter { !spaces.contains($0.space) }
    }

    private static func isMinimized(_ w: Away) -> Bool { AX.get(w.element, "AXMinimized") as? Bool == true }

    /// All apps at once, so a slow one doesn't hold up the rest.
    private static func eachApp(_ pids: [pid_t], _ work: (pid_t) -> Void) {
        let unique = Array(Set(pids))
        DispatchQueue.concurrentPerform(iterations: unique.count) { work(unique[$0]) }
    }

    /// The Space each display is showing. Displays that share Spaces are listed once, as "Main".
    private static func currentSpaces() -> [String: Int] {
        var out: [String: Int] = [:]
        for d in cgsDisplaySpaces(cgsConnection())?.takeRetainedValue() as? [[String: Any]] ?? [] {
            if let id = d["Display Identifier"] as? String, let space = d["Current Space"] as? [String: Any] {
                out[id] = space["ManagedSpaceID"] as? Int
            }
        }
        return out
    }

    /// Other apps' windows on the desktops now showing, front to back.
    private static func openWindows(_ spaces: [String: Int]) -> [(id: CGWindowID, pid: pid_t, space: Int)] {
        let displays = NSScreen.screens.compactMap { s -> (String, CGRect)? in
            (s.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID).map { (s.uuid, CGDisplayBounds($0)) }
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b)
            else { return nil }
            // The display holding most of it: a window can be parked with its middle off-screen.
            func shared(_ d: CGRect) -> CGFloat { let i = d.intersection(r); return i.isNull ? 0 : i.width * i.height }
            let home = displays.max { shared($0.1) < shared($1.1) }?.0 ?? ""
            guard let space = spaces[home] ?? spaces["Main"] else { return nil }
            return (id, pid, space)
        }
    }
}

extension NSScreen {
    /// Identifies the physical monitor. Unlike the display number, it survives unplugging and restarts.
    var uuid: String {
        guard let id = deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID,
              let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return localizedName }
        return CFUUIDCreateString(nil, u) as String
    }
}

/// Which connected displays get a bar. `connected` starts with the main display. If none of the
/// chosen ones is plugged in, the main display gets it, so there is always a bar somewhere.
func barDisplays(mode: String, connected: [String], chosen: String) -> [String] {
    let main = Array(connected.prefix(1))
    switch mode {
    case "main": return main
    case "chosen":
        let picked = chosen.split(separator: ",").map(String.init)
        let here = connected.filter(picked.contains)
        return here.isEmpty ? main : here
    default: return connected
    }
}

// MARK: - Window

final class BarHost: NSHostingView<Bar> {
    // The panel never becomes key, so the first click has to count.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var scrolled: (Int) -> Void = { _ in }
    private var wheel = Wheel()
    override func scrollWheel(with e: NSEvent) {
        guard e.momentumPhase.isEmpty,
              let step = wheel.step(e.scrollingDeltaX, e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas,
                                    began: e.phase.contains(.began), at: e.timestamp) else { return }
        scrolled(step)
    }
}

final class App: NSObject, NSApplicationDelegate {
    let stats = Stats()
    let items = Items()
    let player = Player()
    func height(_ s: NSScreen) -> CGFloat { Settings.tile(s.uuid) + 17 }
    var sigterm: DispatchSourceSignal?
    var panels: [String: NSPanel] = [:]  // by display UUID
    var fitting = false
    var fullScreen = Set<String>()
    var pendingFullScreen = Set<String>()

    func checkFullScreen() {
        let now = fullScreenDisplays()
        // Hide only once it lasts: a maximized window may cover everything until it's been fitted.
        let next = now.intersection(pendingFullScreen)
        pendingFullScreen = now
        guard next != fullScreen else { return }
        fullScreen = next
        Popup.shared.hide()
        Tag.shared.hide()
        layout()
    }

    /// Focus mode: which bars should blur. A bar with an open panel is in use, so it stays sharp.
    func checkMaximized() {
        var now = Set<String>()
        if UserDefaults.standard.bool(forKey: "focus") {
            let windows = visibleWindows()
            let popup = Popup.shared.id == nil ? nil : Popup.shared.panel.frame
            // The tallest one for all: a second display can report no menu bar while windows still stop below it.
            let menuBar = NSScreen.screens.map { $0.frame.maxY - $0.visibleFrame.maxY }.max() ?? 0
            for s in barScreens where popup?.intersects(s.frame) != true {
                guard let id = s.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID else { continue }
                if isMaximized(windows, on: CGDisplayBounds(id), menuBar: menuBar, bar: height(s)) {
                    now.insert(s.uuid)
                }
            }
        }
        if now != items.maximized { items.maximized = now }
    }

    func applicationDidFinishLaunching(_: Notification) {
        signal(SIGTERM, SIG_IGN)  // `killall DockBar` must restore the Dock too
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler { NSApp.terminate(nil) }
        sigterm?.resume()

        Dock.hide()
        Watcher.start()
        Login.enableOnFirstRun()
        player.start()
        items.readDesktops()
        tick()

        for name in [NSApplication.didChangeScreenParametersNotification, UserDefaults.didChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.layout() }
            }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.items.refresh(); self?.player.closeIfQuit() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { Spaces.landed(); self?.items.readDesktops() }
        }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        let fitTimer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fit(); self?.checkFullScreen(); self?.checkMaximized(); self?.items.readDesktops() }
        }
        fitTimer.tolerance = 0.1
        RunLoop.main.add(fitTimer, forMode: .common)
    }

    func applicationWillTerminate(_: Notification) { Dock.restore() }

    func tick() {
        stats.refresh()
        items.refresh()
        layout()
    }

    /// Off the main thread, one at a time: a hung app must not stall the bar.
    func fit() {
        guard !fitting, AXIsProcessTrusted(), let primary = NSScreen.screens.first?.frame else { return }
        let screens = barScreens.map {  // Accessibility measures from the top left
            (CGRect(x: $0.frame.minX, y: primary.maxY - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height), height($0))
        }
        fitting = true
        DispatchQueue.global(qos: .userInitiated).async {
            AX.fitFrontWindow(bars: screens)
            DispatchQueue.main.async { self.fitting = false }
        }
    }

    var barScreens: [NSScreen] {
        let screens = NSScreen.screens
        let d = UserDefaults.standard
        let wanted = barDisplays(mode: d.string(forKey: "displayMode") ?? "all", connected: screens.map(\.uuid),
                                 chosen: d.string(forKey: "chosenDisplays") ?? "")
        return screens.filter { wanted.contains($0.uuid) }
    }

    /// One bar per chosen display, fixed there: it never follows the pointer or the active window.
    func layout() {
        var gone = Set(panels.keys)
        for screen in barScreens {
            gone.remove(screen.uuid)
            let panel = panels[screen.uuid] ?? makePanel(screen.uuid)
            panels[screen.uuid] = panel
            let f = screen.frame
            let frame = NSRect(x: f.minX, y: f.minY, width: f.width, height: height(screen))
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            if fullScreen.contains(screen.uuid) { panel.orderOut(nil) } else if !panel.isVisible { panel.orderFrontRegardless() }
        }
        let bars = barScreens.map(\.uuid)
        if items.bars != bars { items.bars = bars }
        for id in gone { panels.removeValue(forKey: id)?.close() }
        Settings.rememberDisplays()
    }

    func makePanel(_ display: String) -> NSPanel {
        let panel = flatPanel()
        // The blur sits under the SwiftUI view, not in it, where it would swallow hit-testing.
        let blur = flatBlur()
        let host = BarHost(rootView: Bar(stats: stats, items: items, player: player, display: display,
                                         barFrame: { [weak panel] in panel?.frame ?? .zero }))
        host.autoresizingMask = [.width, .height]
        host.scrolled = { if UserDefaults.standard.bool(forKey: "showDesktops") { Spaces.move($0, on: display) } }
        blur.addSubview(host)
        panel.contentView = blur
        return panel
    }
}

UserDefaults.standard.register(defaults: Settings.defaults)

if let i = CommandLine.arguments.firstIndex(of: "--watch"), i + 1 < CommandLine.arguments.count,
   let pid = pid_t(CommandLine.arguments[i + 1]) {
    Watcher.watch(pid)
}

if CommandLine.arguments.contains("--restore") {  // rescue after a crash or force quit
    Dock.restore()
    exit(0)
}

if CommandLine.arguments.contains("--diagnose") {
    _ = NSApplication.shared  // capturing needs a window server connection
    Task { @MainActor in await PreviewModel.diagnose(); exit(0) }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--check") {
    precondition(delta(5, .max - 4) == 10, "counter wraparound")
    precondition(Kind.order("network,cpu,bogus") == [.network, .cpu, .battery, .memory], "widget order")
    precondition(sides(left: 330, right: 390, bar: 1778, apps: 900) == (390, 390), "centered when it fits")
    precondition(sides(left: 330, right: 390, bar: 1778, apps: 1050) == (330, 390), "shifts instead of shrinking")
    precondition(barDisplays(mode: "all", connected: ["A", "B"], chosen: "") == ["A", "B"], "all displays")
    precondition(barDisplays(mode: "main", connected: ["B", "A"], chosen: "A") == ["B"], "main display")
    precondition(barDisplays(mode: "chosen", connected: ["A", "B", "C"], chosen: "C,B") == ["B", "C"], "chosen displays")
    precondition(barDisplays(mode: "chosen", connected: ["A"], chosen: "C") == ["A"], "unplugged: fall back to main")
    precondition(barDisplays(mode: "chosen", connected: ["A", "C"], chosen: "C") == ["C"], "replugged: returns to it")
    precondition(belongs(seen: ["B"], on: "B", bars: ["A", "B"]) && !belongs(seen: ["B"], on: "A", bars: ["A", "B"]), "app stays on its display")
    precondition(belongs(seen: ["C"], on: "A", bars: ["A", "B"]) && !belongs(seen: ["C"], on: "B", bars: ["A", "B"]), "display without a bar")
    precondition(belongs(seen: [], on: "A", bars: ["A", "B"]), "app without windows")
    let spaces = Desktops.parse([["Display Identifier": "A", "Current Space": ["id64": 3], "Spaces": [
        ["id64": 3, "type": 0], ["id64": 9, "type": 4], ["id64": 5, "type": 0]]]])
    let desks = spaces.on("A")!
    precondition(desks.ids == [3, 5] && desks.current == 3 && spaces.on("B") == nil, "full-screen apps aren't desktops")
    precondition(["Main": desks].on("B") == desks, "displays sharing their desktops")
    precondition(desks.steps(to: 5) == 2 && desks.steps(to: 3) == 0 && desks.steps(to: 7) == nil, "way to a desktop")
    precondition(desks.neighbor(1) == 9 && desks.neighbor(-1) == nil, "next Space over")
    precondition(swipePayload(time: 1, phase: 1, progress: 0.1, position: 0.1, velocity: 0).count == 68, "swipe data")
    let ended = swipePayload(time: 1, phase: 4, progress: -0.1, position: 0.1, velocity: -9999)
    precondition(ended.count == 96 && ended[24] == 2 && ended[39] == 4 && ended[60] == 1 && ended[62] == 3 && Array(ended[84..<88]) == [0, 0, 0xF1, 0xD8], "swipe data with speed")
    precondition(desks.next(1, from: 3) == 5 && desks.next(-1, from: 5) == 3 && desks.next(1, from: 5) == nil && desks.next(-1, from: 3) == nil, "neighboring desktops")
    precondition(spaces.outOfSight == [5] && isElsewhere([5], outOfSight: [5]), "open on another desktop")
    precondition(!isElsewhere([3, 5], outOfSight: [5]) && !isElsewhere([], outOfSight: [5]) && !isElsewhere([5, 9], outOfSight: [5]), "stays on the bar")
    var wheel = Wheel()
    precondition(wheel.step(0, -1, precise: false, began: false, at: 1) == 1 && wheel.step(0, -1, precise: false, began: false, at: 1.1) == nil
        && wheel.step(0, 1, precise: false, began: false, at: 1.4) == -1, "a step per notch")
    precondition(wheel.step(-20, 0, precise: true, began: true, at: 5) == nil && wheel.step(-20, 0, precise: true, began: false, at: 5.1) == 1
        && wheel.step(-90, 0, precise: true, began: false, at: 5.2) == nil && wheel.step(40, 0, precise: true, began: true, at: 5.3) == -1, "a step per swipe")
    precondition(hotKey(nil, right: true)! == (124, 0x840000) && hotKey(["enabled": false], right: true) == nil, "default shortcut")
    precondition(hotKey(["enabled": true, "value": ["parameters": [104, 4, 0x180000]]], right: false)! == (4, 0x180000), "changed shortcut")
    precondition(shouldRestart(crashes: [100, 110], now: 110) && !shouldRestart(crashes: [90, 100, 110], now: 110), "gives up after three")
    precondition(shouldRestart(crashes: [0, 10, 500], now: 500), "old crashes don't count")
    let mac = CGRect(x: 0, y: 0, width: 1800, height: 1169)
    precondition(covers(mac, mac) && !covers(CGRect(x: 0, y: 40, width: 1800, height: 1129), mac), "full screen, not maximized")
    let filled = CGRect(x: 0, y: 39, width: 1800, height: 1081), small = CGRect(x: 600, y: 300, width: 500, height: 300)
    precondition(fills(filled, mac, menuBar: 39, bar: 49) && fills(mac, mac, menuBar: 39, bar: 49), "maximized, fitted or not")
    precondition(fills(filled.insetBy(dx: 8, dy: 8), mac, menuBar: 39, bar: 49), "tiled with margins")
    precondition(!fills(CGRect(x: 0, y: 39, width: 900, height: 1081), mac, menuBar: 39, bar: 49), "half of the screen")
    precondition(isMaximized([(1, small), (1, filled)], on: mac, menuBar: 39, bar: 49), "dialog over its maximized app")
    precondition(!isMaximized([(2, small), (1, filled)], on: mac, menuBar: 39, bar: 49), "another app in front")
    precondition(!isMaximized([(1, filled)], on: mac.offsetBy(dx: 1800, dy: 0), menuBar: 39, bar: 49), "each display on its own")
    let portrait = CGRect(x: 3072, y: -384, width: 1440, height: 2560), under = CGRect(x: 3072, y: -353, width: 1440, height: 2485)
    precondition(isMaximized([(1, under)], on: portrait, menuBar: 31, bar: 44), "second display, below its menu bar")
    precondition(!isMaximized([(1, CGRect(x: 3072, y: 912, width: 1440, height: 1220))], on: portrait, menuBar: 31, bar: 44), "lower half")
    let offer = Handoff(app: "Safari", device: "com.apple.iphone-16-e-1")
    precondition(offer.name == "Safari from iPhone 16e" && offer.symbol == "iphone", "device name")
    precondition(Handoff(app: "Mail", device: "com.apple.ipad").symbol == "ipad" && Handoff(app: "Mail", device: "?").name == "Mail from another device", "other devices")
    precondition(rate(999_000) == "999 KB/s" && rate(1_500_000) == "1.5 MB/s", "rate units")
    let scr = CGRect(x: 0, y: 0, width: 1800, height: 1169)
    precondition(fittedHeight(CGRect(x: 0, y: 39, width: 1800, height: 1130), screen: scr, bar: 49) == 1081, "maximized")
    precondition(fittedHeight(CGRect(x: 0, y: 39, width: 1800, height: 1081), screen: scr, bar: 49) == nil, "already fits")
    precondition(fittedHeight(CGRect(x: 0, y: 600, width: 900, height: 800), screen: scr, bar: 49) == nil, "parked off-screen")
    let abc = ["finder", "a", "b", "c"].map { Item(id: $0, name: $0, url: URL(fileURLWithPath: "/")) }
    precondition(placed(abc[1], in: abc, at: 3).map(\.id) == ["finder", "b", "c", "a"], "move right")
    precondition(placed(abc[3], in: abc, at: 0).map(\.id) == ["finder", "c", "a", "b"], "Finder stays first")
    precondition(placed(abc[3], in: Array(abc.prefix(3)), at: 9).map(\.id) == ["finder", "a", "b", "c"], "pin at end")
    precondition(parsePS("  12  3.5 2048 /Applications/A B.app/Contents/MacOS/A B\nbad").map(\.path) == ["/Applications/A B.app/Contents/MacOS/A B"], "ps parsing")
    precondition(appPath("/Applications/A.app/Contents/Frameworks/H.app/Contents/MacOS/H") == "/Applications/A.app" && appPath("/usr/bin/ps") == nil, "outermost app")
    let shares = combine([("A", 1), ("B", 5), ("A", 6)], limit: 1)
    precondition(shares.count == 1 && shares[0].name == "A" && shares[0].value == 7, "helpers add up")
    let bin = NSTemporaryDirectory() + "dockbar-check-\(getpid())"
    try! FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    precondition(!Items.hasItems(bin), "empty trash")
    FileManager.default.createFile(atPath: bin + "/.DS_Store", contents: nil)
    precondition(!Items.hasItems(bin), "Finder's own file doesn't count")
    FileManager.default.createFile(atPath: bin + "/a", contents: nil)
    precondition(Items.hasItems(bin), "full trash")
    try? FileManager.default.removeItem(atPath: bin)
    let edge = popupFrame(size: CGSize(width: 200, height: 100), anchor: NSRect(x: 1750, y: 0, width: 40, height: 44), screen: scr)
    precondition(edge == NSRect(x: 1600, y: 44, width: 200, height: 100), "popup stays on screen")
    precondition(Settings.string(Settings.color("0.200,0.400,0.600,0.500")) == "0.200,0.400,0.600,0.500", "tint round trip")
    let p = Player()
    p.update("spotify", state: "Playing", title: "Song", artist: "A")
    p.update("music", state: "Paused", title: "Other", artist: "B")
    precondition(p.track?.title == "Song", "a paused player doesn't replace the playing one")
    p.update("spotify", state: "Paused", title: "Song", artist: "A")
    precondition(p.track?.playing == false, "pause keeps the song")
    p.update("spotify", state: "Stopped", title: "", artist: "")
    precondition(p.track == nil, "stop clears it")
    let s = Stats()
    s.refresh(); usleep(300_000); s.refresh()
    precondition((0...1).contains(s.cpu) && s.memory > 0 && s.memory < 1, "live stats in range")
    let i = Items()
    i.refresh()
    print("ok, \(i.apps.count) apps, \(i.extras.count) unpinned, folders: \(i.folders.map(\.name)), login item: \(SMAppService.mainApp.status == .enabled)")
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
