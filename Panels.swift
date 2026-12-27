import AppKit
import EventKit
import ScreenCaptureKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Popup: the one flat panel that opens above the bar

func popupFrame(size: CGSize, anchor: NSRect, screen: NSRect) -> NSRect {
    let x = min(max(anchor.midX - size.width / 2, screen.minX), screen.maxX - size.width)
    return NSRect(x: x, y: anchor.maxY, width: size.width, height: size.height)
}

final class PopupHost: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

func flatBlur() -> NSVisualEffectView {
    let blur = NSVisualEffectView()
    blur.material = .menu
    blur.blendingMode = .behindWindow
    blur.state = .active  // our panels are never key, so don't dim as "inactive"
    return blur
}

func flatPanel() -> NSPanel {
    let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.level = .init(Int(CGWindowLevelForKey(.dockWindow)))
    p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    p.backgroundColor = .clear
    p.isOpaque = false
    p.hasShadow = false
    p.hidesOnDeactivate = false
    p.isReleasedWhenClosed = false
    return p
}

final class Popup {
    static let shared = Popup()
    let panel = flatPanel()
    private(set) var id: String?
    private var sticky = false
    private var anchor = NSRect.zero
    private var request = 0  // bumping it cancels a pending hover
    private var watch: Timer?

    private init() {
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.hide() }
        NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] e in self?.hide(); return e }
    }

    /// Opened by a click: stays until another click.
    func toggle(_ id: String, at anchor: NSRect, _ view: some View) {
        if self.id == id, sticky { return hide() }
        show(id, at: anchor, AnyView(view), sticky: true)
    }

    /// Opened by resting on an icon: closes when the pointer leaves both icon and panel.
    func hover(_ id: String, at anchor: NSRect, prepare: @escaping (@escaping (AnyView?) -> Void) -> Void) {
        guard !sticky, self.id != id else { return }
        request += 1
        let mine = request
        DispatchQueue.main.asyncAfter(deadline: .now() + (self.id == nil ? 0.4 : 0.1)) {
            guard mine == self.request else { return }
            prepare { view in
                guard mine == self.request else { return }
                if let view { self.show(id, at: anchor, view, sticky: false) } else { self.hide() }
            }
        }
    }

    func cancelHover() { request += 1 }

    func hide() {
        request += 1
        watch?.invalidate()
        id = nil
        sticky = false
        panel.orderOut(nil)
        panel.contentView = nil  // also stops the content's refresh tasks
    }

    private func show(_ id: String, at anchor: NSRect, _ view: AnyView, sticky: Bool) {
        let moving = self.id != nil  // sliding between icons: no repeated entrance
        hide()
        Tag.shared.hide()
        self.id = id
        self.sticky = sticky
        self.anchor = anchor
        let host = PopupHost(rootView: view)
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }?.frame ?? anchor
        let frame = popupFrame(size: host.fittingSize, anchor: anchor, screen: screen)
        let blur = flatBlur()
        blur.frame.size = frame.size
        host.frame = blur.bounds
        host.autoresizingMask = [.width, .height]
        blur.addSubview(host)
        panel.contentView = blur
        if moving || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
        } else {  // rises out of the bar
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: 0, dy: -10), display: true)
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup {
                $0.duration = 0.18
                $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        }
        guard !sticky else { return }
        var misses = 0
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            let mouse = NSEvent.mouseLocation
            let inside = self.panel.frame.insetBy(dx: -4, dy: -4).contains(mouse) || self.anchor.insetBy(dx: -4, dy: -4).contains(mouse)
            misses = inside ? 0 : misses + 1
            if misses >= 2 { self.hide() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }
}

/// The small label above an icon: its name while hovering, "Remove" while dragging it away.
final class Tag {
    static let shared = Tag()
    let panel = flatPanel()

    private init() { panel.ignoresMouseEvents = true }

    /// `point` is the middle of the label's bottom edge.
    func show(_ text: String, icon: NSImage? = nil, at point: NSPoint) {
        let host = NSHostingView(rootView: VStack(spacing: 4) {
            Text(text).font(.system(size: 12, weight: .medium)).fixedSize()
            if let icon { Image(nsImage: icon).resizable().frame(width: 40, height: 40) }
        }.padding(.horizontal, 10).padding(.vertical, 5))
        let size = host.fittingSize
        let screen = NSScreen.screens.first { $0.frame.insetBy(dx: -1, dy: -1).contains(point) }?.frame ?? .infinite
        let blur = flatBlur()
        blur.frame.size = size
        host.frame = blur.bounds
        blur.addSubview(host)
        panel.contentView = blur
        panel.setFrame(popupFrame(size: size, anchor: NSRect(origin: point, size: .zero), screen: screen), display: true)
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
}

// MARK: - Window previews

final class PreviewModel: ObservableObject {
    let windows: [AX.Window]
    @Published var thumbs: [CGWindowID: NSImage] = [:]
    static let size = CGSize(width: 176, height: 110)

    init(_ windows: [AX.Window]) { self.windows = windows }

    @MainActor func load() async {
        // Without Screen Recording access the cards simply keep showing the app icon.
        guard CGPreflightScreenCaptureAccess() else { return NSLog("DockBar: previews: no Screen Recording access") }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            for w in windows {
                guard !Task.isCancelled else { return }
                guard let source = content.windows.first(where: { $0.windowID == w.cgID }),
                      source.frame.width > 1, source.frame.height > 1 else {
                    NSLog("DockBar: previews: window \(w.cgID) isn't capturable")
                    continue
                }
                let scale = min(Self.size.width / source.frame.width, Self.size.height / source.frame.height) * 2
                let config = SCStreamConfiguration()
                config.width = max(1, Int(source.frame.width * scale))
                config.height = max(1, Int(source.frame.height * scale))
                config.showsCursor = false
                do {
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config)
                    thumbs[w.cgID] = NSImage(cgImage: image, size: .zero)
                } catch { NSLog("DockBar: previews: window \(w.cgID): \(error)") }
            }
        } catch { NSLog("DockBar: previews: \(error)") }
    }

    /// Accessibility knows about minimized windows and can raise a specific one. Without it,
    /// Screen Recording access alone still finds the windows; clicking then just opens the app.
    static func find(_ bundleID: String) async -> [AX.Window] {
        if AXIsProcessTrusted() { return AX.windows(bundleID) }
        guard CGPreflightScreenCaptureAccess() else { return [] }
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) } catch {
            NSLog("DockBar: previews: listing windows: \(error)")
            return []
        }
        return content.windows.filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0
                && $0.frame.width > 100 && $0.frame.height > 60 && !($0.title ?? "").isEmpty
        }.enumerated().map { i, w in
            let pid = w.owningApplication!.processID
            return AX.Window(id: i, title: w.title!, minimized: false, pid: pid,
                             element: AXUIElementCreateApplication(pid), cgID: w.windowID)
        }
    }

    /// `open -n DockBar.app --args --diagnose`: must go through `open` to use DockBar's own permissions.
    @MainActor static func diagnose() async {
        print("accessibility:", AXIsProcessTrusted(), " screen recording:", CGPreflightScreenCaptureAccess())
        do {
            let all = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false).windows
            print("capturable windows:", all.count, " titled:", all.filter { !($0.title ?? "").isEmpty }.count,
                  " normal level:", all.filter { $0.windowLayer == 0 }.count)
        } catch { print("listing windows failed:", error) }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier else { continue }
            let model = PreviewModel(await find(id))
            if model.windows.isEmpty { continue }
            await model.load()
            print("\(id): \(model.windows.count) windows, \(model.thumbs.count) pictures, without ID: \(model.windows.filter { $0.cgID == 0 }.count), minimized: \(model.windows.filter(\.minimized).count)")
        }
    }
}

struct Previews: View {
    @ObservedObject var model: PreviewModel
    let icon: NSImage
    let maxWidth: CGFloat

    var body: some View {
        let card = PreviewModel.size.width + 16
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(model.windows) { w in
                    Button { Popup.shared.hide(); AX.show(w) } label: {
                        VStack(spacing: 6) {
                            Group {
                                if let t = model.thumbs[w.cgID] {
                                    Image(nsImage: t).resizable().scaledToFit()
                                } else {
                                    Image(nsImage: icon).resizable().frame(width: 48, height: 48)
                                }
                            }
                            .frame(width: PreviewModel.size.width, height: PreviewModel.size.height)
                            Text(w.minimized ? "\(w.title) (minimized)" : w.title)
                                .font(.system(size: 11)).lineLimit(1).frame(width: PreviewModel.size.width)
                        }
                        .padding(8)
                    }
                    .buttonStyle(RowStyle())
                }
            }
        }
        .frame(width: min(card * CGFloat(model.windows.count), maxWidth))
        .task { await model.load() }
    }
}

/// Flat highlight on hover, no rounding.
struct RowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(.rect)
            .background(.primary.opacity(configuration.isPressed ? 0.18 : hover ? 0.1 : 0))
            .onHover { hover = $0 }
    }
}

// MARK: - Folders

/// Newest first, by when things arrived, like the Dock's "Date Added".
func recentFiles(in folder: URL, limit: Int = 16) throws -> [URL] {
    let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .contentModificationDateKey]
    func date(_ u: URL) -> Date {
        let v = try? u.resourceValues(forKeys: keys)
        return v?.addedToDirectoryDate ?? v?.contentModificationDate ?? .distantPast
    }
    return try FileManager.default
        .contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        .map { ($0, date($0)) }.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
}

struct FolderPanel: View {
    let folder: Item
    let files: [URL]
    let failed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(folder.name).font(.system(size: 12, weight: .semibold)).padding(10)
            if files.isEmpty {
                Text(failed ? "DockBar can’t read this folder. Allow it in System Settings, Files & Folders." : "Empty")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(96), spacing: 0), count: 4), spacing: 0) {
                ForEach(files, id: \.self) { f in
                    Button { Popup.shared.hide(); NSWorkspace.shared.open(f) } label: {
                        VStack(spacing: 4) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: f.path)).resizable().frame(width: 40, height: 40)
                            Text(f.lastPathComponent).font(.system(size: 10)).lineLimit(2, reservesSpace: true)
                                .multilineTextAlignment(.center).truncationMode(.middle)
                        }
                        .padding(6).frame(width: 96)
                    }
                    .buttonStyle(RowStyle()).help(f.lastPathComponent)
                }
            }
            FooterButton(title: "Open in Finder") { NSWorkspace.shared.open(folder.url) }
        }
        .frame(width: 384)
    }
}

struct FooterButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button { Popup.shared.hide(); action() } label: {
            Text(title).font(.system(size: 11)).padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(RowStyle())
        .overlay(alignment: .top) { Rectangle().fill(.primary.opacity(0.15)).frame(height: 1) }
    }
}

// MARK: - Busiest apps

/// `ps` lines of "pid cpu memory path"; paths may contain spaces.
func parsePS(_ text: String) -> [(pid: pid_t, cpu: Double, kb: Double, path: String)] {
    text.split(separator: "\n").compactMap { line in
        let c = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard c.count == 4, let pid = pid_t(c[0]), let cpu = Double(c[1].replacingOccurrences(of: ",", with: ".")),
              let kb = Double(c[2]) else { return nil }
        return (pid, cpu, kb, c[3].trimmingCharacters(in: .whitespaces))
    }
}

/// The outermost app a program lives in: helpers are nested inside the app they belong to.
func appPath(_ path: String) -> String? {
    path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" }
}

/// Adds up everything with the same name, biggest first.
func combine(_ rows: [(name: String, value: Double)], limit: Int) -> [(name: String, value: Double)] {
    Dictionary(rows.map { ($0.name, $0.value) }, uniquingKeysWith: +)
        .map { (name: $0.key, value: $0.value) }
        .sorted { ($0.value, $1.name) > ($1.value, $0.name) }.prefix(limit).map { $0 }
}

/// Private but long-stable: which app macOS holds responsible for a helper, as Activity Monitor shows.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsiblePID(_ pid: pid_t) -> pid_t

struct BusyPanel: View {
    let memory: Bool
    struct Row: Identifiable {
        let name: String, value: Double, icon: NSImage
        var id: String { name }
    }
    @State private var rows: [Row] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(memory ? "Using the most memory" : "Using the most CPU")
                .font(.system(size: 12, weight: .semibold)).padding(10)
            VStack(spacing: 6) {
                ForEach(rows) { r in
                    HStack(spacing: 6) {
                        Image(nsImage: r.icon).resizable().frame(width: 16, height: 16)
                        Text(r.name).lineLimit(1)
                        Spacer()
                        Text(memory ? Int64(r.value).formatted(.byteCount(style: .memory))
                                    : r.value < 1 ? "<1%" : String(format: "%.0f%%", r.value))
                            .opacity(0.75).monospacedDigit()
                    }
                    .font(.system(size: 11))
                    .accessibilityElement(children: .combine)
                }
            }
            .animation(snappy, value: rows.map(\.id))
            .padding(.horizontal, 10).padding(.bottom, 10)
            .frame(height: 180, alignment: .top)
            FooterButton(title: "Open Activity Monitor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }
        }
        .frame(width: 240)
        .task {
            while !Task.isCancelled {
                rows = await Self.top(memory: memory)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    static func top(memory: Bool) async -> [Row] {
        await Task.detached {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-Ao", "pid=,pcpu=,rss=,comm="]
            p.standardOutput = out
            guard (try? p.run()) != nil else { return [] }
            let all = parsePS(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            let paths = Dictionary(all.map { ($0.pid, $0.path) }, uniquingKeysWith: { a, _ in a })
            let cores = Double(ProcessInfo.processInfo.activeProcessorCount)  // so the list adds up to the widget
            var icons: [String: NSImage] = [:]
            let named = all.map { x -> (name: String, value: Double) in
                let owner = responsiblePID(x.pid)
                let app = appPath(paths[owner] ?? "") ?? appPath(x.path)
                let name: String
                if let app {
                    name = FileManager.default.displayName(atPath: app).replacingOccurrences(of: ".app", with: "")
                    if icons[name] == nil { icons[name] = NSWorkspace.shared.icon(forFile: app) }
                } else if ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains(where: x.path.hasPrefix) {
                    name = "macOS"
                } else {
                    name = URL(fileURLWithPath: x.path).lastPathComponent
                }
                return (name, memory ? footprint(x.pid) ?? x.kb * 1024 : x.cpu / cores)
            }
            return combine(named, limit: 8).map { r in
                Row(name: r.name, value: r.value, icon: icons[r.name]
                    ?? (r.name == "macOS" ? NSImage(named: NSImage.computerName)! : NSWorkspace.shared.icon(for: .unixExecutable)))
            }
        }.value
    }

    /// What Activity Monitor calls Memory. Only readable for the user's own programs.
    private nonisolated static func footprint(_ pid: pid_t) -> Double? {
        var u = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &u) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return ok == 0 ? Double(u.ri_phys_footprint) : nil
    }
}

// MARK: - Network

struct NetworkPanel: View {
    @ObservedObject var stats: Stats

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Network speed").font(.system(size: 12, weight: .semibold)).padding(10)
            row("Download", stats.down, stats.downHistory)
            row("Upload", stats.up, stats.upHistory)
            FooterButton(title: "Network Settings") {
                openURL("x-apple.systempreferences:com.apple.Network-Settings.extension")
            }
        }
        .frame(width: 240)
    }

    func row(_ name: String, _ speed: Double, _ history: [Double]) -> some View {
        HStack {
            Text(name)
            Spacer()
            Sparkline(values: Stats.scaled(history)).frame(width: 70).accessibilityHidden(true)
            Text(rate(speed)).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        .font(.system(size: 11)).padding(.horizontal, 10).padding(.bottom, 10)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Calendar

enum Agenda {
    static let store = EKEventStore()
    static var allowed: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    static func events(on day: Date) -> [EKEvent] {
        guard allowed else { return [] }
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        return store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
            .sorted { $0.startDate < $1.startDate }
    }

    /// The next meeting starting within half an hour, for the clock.
    static func soon(_ now: Date) -> String? {
        guard allowed else { return nil }
        let found = store.events(matching: store.predicateForEvents(
            withStart: now, end: now.addingTimeInterval(1800), calendars: nil))
            .filter { !$0.isAllDay && $0.startDate > now }.min { $0.startDate < $1.startDate }
        return found.map { e in
            let title = e.title ?? "Event"  // kept short: the bar has little room
            return "\(title.count > 14 ? title.prefix(13) + "…" : title) in \(Int((e.startDate.timeIntervalSince(now) / 60).rounded(.up))) min"
        }
    }

    static func request(done: @escaping (Bool) -> Void) {
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            store.requestFullAccessToEvents { ok, _ in DispatchQueue.main.async { done(ok) } }
        } else {  // already answered once: macOS won't ask again
            openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
        }
    }
}

struct CalendarPanel: View {
    @State private var day = Date()
    @State private var allowed = Agenda.allowed

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DatePicker("Day", selection: $day, displayedComponents: .date)
                .datePickerStyle(.graphical).labelsHidden().padding(10).frame(maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !allowed {
                        Button("Show My Events…") { Agenda.request { allowed = $0 } }
                    } else {
                        let events = Agenda.events(on: day)
                        if events.isEmpty { Text("No events").foregroundStyle(.secondary) }
                        ForEach(Array(events.enumerated()), id: \.offset) { _, e in
                            HStack(spacing: 6) {
                                Rectangle().fill(Color(nsColor: e.calendar.color)).frame(width: 3, height: 14)
                                Text(e.isAllDay ? "All day" : e.startDate.formatted(date: .omitted, time: .shortened))
                                    .foregroundStyle(.secondary).monospacedDigit()
                                Text(e.title ?? "Event").lineLimit(1)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
            }
            .frame(height: 96)
            FooterButton(title: "Open Calendar") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
            }
        }
        .frame(width: 260).fixedSize()
    }
}

// MARK: - Settings

func openURL(_ s: String) { NSWorkspace.shared.open(URL(string: s)!) }

enum Settings {
    static let defaults: [String: Any] = [
        "tile": 0.0, "tint": "", "grow": true, "previews": true, "focus": true, "showDesktops": true, "desktopOnly": true, "slideDesktops": false, "displayMode": "all", "chosenDisplays": "",
        "widgetOrder": "", "widgetTextOnly": false, "showBattery": true, "showPlayer": true, "showNetwork": true, "showMemory": true, "showCPU": true,
    ]

    /// 0 means "same as Apple's Dock".
    static var tile: CGFloat {
        let own = UserDefaults.standard.double(forKey: "tile")
        return min(max(own > 0 ? own : (Dock.pref("tilesize") as? NSNumber)?.doubleValue ?? 48, 24), 80)
    }

    /// A display's own icon size, or the general one.
    static func tile(_ display: String) -> CGFloat {
        let own = UserDefaults.standard.double(forKey: "tile." + display)
        return own > 0 ? min(max(own, 24), 80) : tile
    }

    static func onlyOwnApps(_ display: String) -> Bool { UserDefaults.standard.bool(forKey: "ownApps." + display) }

    static func color(_ s: String) -> Color {
        let c = s.split(separator: ",").compactMap { Double($0) }
        return c.count == 4 ? Color(.sRGB, red: c[0], green: c[1], blue: c[2], opacity: c[3]) : .clear
    }

    static func string(_ c: Color) -> String {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return "" }
        return [n.redComponent, n.greenComponent, n.blueComponent, n.alphaComponent].map { String(format: "%.3f", $0) }.joined(separator: ",")
    }

    /// Names of every display seen, so chosen ones can still be listed while unplugged.
    static var displayNames: [String: String] {
        UserDefaults.standard.dictionary(forKey: "displayNames") as? [String: String] ?? [:]
    }

    static func rememberDisplays() {
        let known = displayNames
        let all = NSScreen.screens.reduce(into: known) { $0[$1.uuid] = $1.localizedName }
        if all != known { UserDefaults.standard.set(all, forKey: "displayNames") }
    }

    private static var window: NSWindow?
    static func open() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "DockBar Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

/// Drag to reorder; the menu does the same without dragging.
struct WidgetRow: View {
    let kind: Kind
    let move: (Int) -> Void
    @AppStorage private var on: Bool

    init(kind: Kind, move: @escaping (Int) -> Void) {
        self.kind = kind
        self.move = move
        _on = AppStorage(wrappedValue: true, kind.showKey)
    }

    var body: some View {
        HStack {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(kind.title)
            Spacer()
            Toggle(kind.title, isOn: $on).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .contextMenu {
            Button("Move Up") { move(-1) }
            Button("Move Down") { move(1) }
        }
        .accessibilityActions {
            Button("Move Up") { move(-1) }
            Button("Move Down") { move(1) }
        }
    }
}

/// One display's own setup. Anything left alone follows the general settings.
struct DisplaySetup: View {
    let id: String
    let name: String
    let connected: Bool
    let show: Binding<Bool>?  // only when the user picks displays one by one
    @State var open = false
    @AppStorage private var tile: Double
    @AppStorage private var widgets: Bool
    @AppStorage private var ownApps: Bool

    init(id: String, name: String, connected: Bool, show: Binding<Bool>?, open: Bool = false) {
        self.id = id
        self.name = name
        self.connected = connected
        self.show = show
        _open = State(initialValue: open)
        _tile = AppStorage(wrappedValue: 0, "tile." + id)
        _widgets = AppStorage(wrappedValue: true, "widgets." + id)
        _ownApps = AppStorage(wrappedValue: false, "ownApps." + id)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            if let show { Toggle("Show the bar here", isOn: show) }
            Picker("Apps", selection: $ownApps) {
                Text("All apps").tag(false)
                Text("Only apps on this display").tag(true)
            }
            Toggle("Show widgets", isOn: $widgets)
            Slider(value: Binding(get: { Double(Settings.tile(id)) }, set: { tile = $0.rounded() }), in: 24...80) { Text("Icon size") }
            if tile > 0 { Button("Use General Icon Size") { tile = 0 } }
        } label: {
            VStack(alignment: .leading) {
                Text(name)
                if !connected { Text("Not connected").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct SettingsView: View {
    @AppStorage("tile") private var tile = 0.0
    @AppStorage("tint") private var tint = ""
    @AppStorage("grow") private var grow = true
    @AppStorage("previews") private var previews = true
    @AppStorage("focus") private var focus = true
    @AppStorage("showDesktops") private var showDesktops = true
    @AppStorage("slideDesktops") private var slideDesktops = false
    @AppStorage("desktopOnly") private var desktopOnly = true
    @AppStorage("displayMode") private var displayMode = "all"
    @AppStorage("chosenDisplays") private var chosen = ""
    @State private var connected = NSScreen.screens.map(\.uuid)
    @AppStorage("showPlayer") private var player = true
    @AppStorage("widgetOrder") private var order = ""
    @AppStorage("widgetTextOnly") private var textOnly = false

    var body: some View {
        Form {
            Section("Bar") {
                Slider(value: Binding(get: { Double(Settings.tile) }, set: { tile = $0.rounded() }), in: 24...80) { Text("Icon size") }
                ColorPicker("Tint", selection: Binding(get: { Settings.color(tint) }, set: { tint = Settings.string($0) }))
                Button("Use Default Size and Color") { tile = 0; tint = "" }
                Toggle("Enlarge icons on hover", isOn: $grow)
                Toggle("Show window previews on hover", isOn: $previews)
                Toggle("Focus mode: blur the bar while a window is maximized", isOn: $focus)
                Toggle("Switch desktops from the bar, by number or by scrolling", isOn: $showDesktops)
                if showDesktops, Swipe.supported { Toggle("Slide between desktops (slower)", isOn: $slideDesktops) }
                Toggle("Hide unpinned apps that are open on other desktops", isOn: $desktopOnly)
                Toggle("Start at login", isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: { Login.set($0) }))
            }
            Section {
                Picker("Show the bar on", selection: $displayMode) {
                    Text("All displays").tag("all")
                    Text("Main display").tag("main")
                    Text("Chosen displays").tag("chosen")
                }
                let names = Settings.displayNames
                ForEach(names.keys.sorted { (names[$0]!, $0) < (names[$1]!, $1) }, id: \.self) { id in
                    DisplaySetup(id: id, name: names[id]!, connected: connected.contains(id),
                                 show: displayMode == "chosen" ? picked(id) : nil)
                }
            } header: { Text("Displays") } footer: {
                if displayMode == "chosen" {
                    Text("The bar stays on these displays. If none is connected, it uses the main one.")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                connected = NSScreen.screens.map(\.uuid)
            }
            Section("Widgets") {
                Toggle("Now playing", isOn: $player)
                Picker("System widgets", selection: $textOnly) {
                    Text("Visual and text").tag(false)
                    Text("Text only").tag(true)
                }
                List {
                    ForEach(Kind.order(order)) { k in
                        WidgetRow(kind: k) { move(k, by: $0) }
                    }
                    .onMove { from, to in
                        var kinds = Kind.order(order)
                        kinds.move(fromOffsets: from, toOffset: to)
                        order = kinds.map(\.rawValue).joined(separator: ",")
                    }
                }
                .frame(height: 132).scrollDisabled(true)
            }
            Section("Permissions") {
                TimelineView(.periodic(from: .now, by: 2)) { _ in  // reflects changes made in System Settings
                    VStack(spacing: 10) {
                        permission("Accessibility", "Badges, window lists, previews, switching desktops", AXIsProcessTrusted()) {
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        }
                        permission("Screen Recording", "Pictures in window previews", CGPreflightScreenCaptureAccess()) {
                            if !CGRequestScreenCaptureAccess() {
                                openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                            }
                        }
                        permission("Calendar", "Events and the next meeting", Agenda.allowed) { Agenda.request { _ in } }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 700)
    }

    func picked(_ id: String) -> Binding<Bool> {
        Binding {
            chosen.split(separator: ",").contains(Substring(id))
        } set: { on in
            var ids = chosen.split(separator: ",").map(String.init).filter { $0 != id }
            if on { ids.append(id) }
            chosen = ids.joined(separator: ",")
        }
    }

    func move(_ k: Kind, by step: Int) {
        var kinds = Kind.order(order)
        guard let i = kinds.firstIndex(of: k), kinds.indices.contains(i + step) else { return }
        kinds.swapAt(i, i + step)
        order = kinds.map(\.rawValue).joined(separator: ",")
    }

    func permission(_ name: String, _ why: String, _ on: Bool, ask: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(name)
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if on { Text("Allowed").foregroundStyle(.secondary) } else { Button("Allow…", action: ask) }
        }
    }
}
