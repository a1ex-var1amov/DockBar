import AppKit

/// Switches desktops at once, without macOS's slide, by posting a trackpad swipe too fast to animate.
/// The event fields are undocumented. Technique and layout from noswoosh and InstantSpaceSwitcher,
/// see NOTICES.md. The numbers were found by experiment there, so don't tidy them.
enum Swipe {
    /// Before 26.6, macOS can leave windows blank after such a swipe.
    static let supported = ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 6, patchVersion: 0))
    /// macOS 27 checks each swipe against the raw trackpad data a real one carries.
    private static let needsPayload = ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 27, minorVersion: 0, patchVersion: 0))

    /// False when nothing was posted. An unfinished swipe would leave macOS stuck in between, so it's all or nothing.
    static func post(right: Bool, times: Int) -> Bool {
        var events: [CGEvent] = []
        for _ in 0..<times {
            for phase in [1, 2, 4] {  // began, changed, ended
                guard let swipe = needsPayload ? checked(phase, right: right) : plain(phase, right: right, times: times) else { return false }
                events.append(swipe)
                guard needsPayload else { continue }
                guard let companion = CGEvent(source: nil) else { return false }
                companion.setIntegerValueField(field(55), value: 29)
                events.append(companion)
            }
        }
        events.forEach { $0.post(tap: .cgSessionEventTap) }
        return true
    }

    private static func field(_ n: UInt32) -> CGEventField { unsafeBitCast(n, to: CGEventField.self) }

    private static func dockSwipe(_ phase: Int, progress: Double) -> CGEvent? {
        guard let e = CGEvent(source: nil) else { return nil }
        e.setIntegerValueField(field(55), value: 30)  // event type: Dock control
        e.setIntegerValueField(field(110), value: 23)  // Dock swipe
        e.setIntegerValueField(field(132), value: Int64(phase))
        e.setIntegerValueField(field(123), value: 1)  // horizontal
        e.setDoubleValueField(field(124), value: progress)
        return e
    }

    private static func plain(_ phase: Int, right: Bool, times: Int) -> CGEvent? {
        let sign = right ? 1.0 : -1.0
        let e = dockSwipe(phase, progress: 1e-4 * sign)
        e?.setDoubleValueField(field(129), value: 2000 * Double(times) * sign)  // velocity
        e?.setDoubleValueField(field(130), value: 2000 * Double(times) * sign)
        return e
    }

    private static func checked(_ phase: Int, right: Bool) -> CGEvent? {
        // Here a posted swipe follows the content, and the scroll direction setting reverses it.
        let natural = CFPreferencesCopyAppValue("com.apple.swipescrolldirection" as CFString, kCFPreferencesAnyApplication) as? Bool ?? true
        let sign = right == natural ? -1.0 : 1.0
        guard let e = dockSwipe(phase, progress: 0.1 * sign) else { return nil }  // much less can land on a black screen
        e.setDoubleValueField(field(125), value: 0.1)  // position
        let velocity = phase == 4 ? 9999 * sign : 0
        e.setDoubleValueField(field(129), value: velocity)
        // Only the serialized form of an event can hold the raw data, as field 4205.
        guard let data = e.data as Data?, data.starts(with: [0, 0, 0, 2]) else { return nil }
        let time = e.timestamp != 0 ? e.timestamp : mach_absolute_time()
        let raw = swipePayload(time: time, phase: phase, progress: 0.1 * sign, position: 0.1, velocity: velocity)
        let header = [UInt8(raw.count >> 8), UInt8(raw.count & 0xFF), UInt8(4205 >> 8), UInt8(4205 & 0xFF)]
        return CGEvent(withDataAllocator: nil, data: (data + header + raw) as CFData)
    }
}

/// What a trackpad driver reports for a swipe: a header, the gesture and, at the end, its speed.
/// macOS ignores the swipe if a single byte is off.
func swipePayload(time: UInt64, phase: Int, progress: Double, position: Double, velocity: Double) -> [UInt8] {
    var out: [UInt8] = []
    func add<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
    func fixed(_ v: Double) -> Int32 { Int32(v * 65536) }
    let ended = phase == 4
    add(time); add(UInt64(0)); add(UInt32(0)); add(UInt32(0)); add(UInt32(ended ? 2 : 1))
    add(UInt32(40)); add(UInt32(23)); add(UInt32(phase) << 24); add(UInt32(0))
    add(fixed(position)); add(Int32(0)); add(Int32(0)); add(UInt32(0))
    add(UInt16(1)); add(UInt16(3)); add(fixed(progress))
    if ended {
        add(UInt32(28)); add(UInt32(9)); add(UInt32(0)); add(UInt32(1))
        add(fixed(velocity)); add(Int32(0)); add(Int32(0))
    }
    return out
}
