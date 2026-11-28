#if os(macOS)
import AppKit
import Darwin
import Foundation
import IndieCrumbCore

/// What the app was doing at a crash, sent as the report's `context`: the build commit, the Mac model,
/// the active window's id, uptime, memory and the last 30 events. Only codes and short names
/// (`[A-Za-z0-9._:-]`, at most 64 characters), never text the person typed.
public enum CrashContext {
    static let ringSize = 30
    static let liveCapacity = 4096
    nonisolated(unsafe) static var started: UInt64 = 0
    nonisolated(unsafe) static var fixed: [UInt8] = []   // `"commit":"…","model":"…",`
    // Two buffers: the writer fills the idle one, then flips `current`, so the handler never reads half a write.
    nonisolated(unsafe) static var live = [UnsafeMutablePointer<UInt8>.allocate(capacity: liveCapacity),
                                           UnsafeMutablePointer<UInt8>.allocate(capacity: liveCapacity)]
    nonisolated(unsafe) static var liveLen = [0, 0]
    nonisolated(unsafe) static var current = 0
    nonisolated(unsafe) static var crumbs: [String] = []
    nonisolated(unsafe) static var tool = ""
    static let lock = NSLock()

    /// Sets the `tool` a crash names, for a process whose windows rarely become key, such as a helper app.
    /// The next key window replaces it.
    public static func setTool(_ id: String) {
        lock.withLock {
            tool = clean(id)
            render()
        }
    }

    /// Adds one event name to the ring, such as `tool:ruler`. Other characters become `_`.
    public static func crumb(_ name: String) {
        lock.withLock {
            crumbs.append(clean(name))
            if crumbs.count > ringSize { crumbs.removeFirst(crumbs.count - ringSize) }
            render()
        }
    }

    static func install(commit: String?) {
        guard started == 0 else { return }
        started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var parts: [(String, String)] = []
        if let c = commit?.lowercased(), c.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) != nil {
            parts.append(("commit", c))
        }
        let m = model()
        if !m.isEmpty { parts.append(("model", m)) }
        fixed = Array(parts.map { "\"\($0.0)\":\"\($0.1)\"," }.joined().utf8)
        lock.withLock { render() }
        let nc = NotificationCenter.default
        // queue: .main, so the window is read on the main thread.
        nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { n in
            nonisolated(unsafe) let w = n.object
            let id = MainActor.assumeIsolated { windowName(w) }
            lock.withLock { tool = id }
            crumb("key:" + id)
        }
        nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            nonisolated(unsafe) let w = n.object
            crumb("close:" + MainActor.assumeIsolated { windowName(w) })
        }
    }

    @MainActor static func windowName(_ object: Any?) -> String {
        guard let w = object as? NSWindow else { return "window" }
        if let id = w.identifier?.rawValue, !id.isEmpty { return clean(id) }
        return clean(String(describing: type(of: w)))
    }

    static func clean(_ s: String) -> String {
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        let out = String(scrub(s, max: 64).map { ok.contains($0) ? $0 : "_" })
        return out.isEmpty ? "_" : out
    }

    /// `hw.model`, such as `Mac15,3`.
    static func model() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "" }
        let s = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return String(s.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ",") }.prefix(32))
    }

    /// Writes `"tool":"…","crumbs":[…],` into the idle buffer, then makes it current. Call under `lock`.
    static func render() {
        var s = tool.isEmpty ? "" : "\"tool\":\"\(tool)\","
        if !crumbs.isEmpty { s += "\"crumbs\":[" + crumbs.map { "\"\($0)\"" }.joined(separator: ",") + "]," }
        let next = 1 - current
        let bytes = Array(s.utf8.prefix(liveCapacity))
        bytes.withUnsafeBufferPointer { live[next].update(from: $0.baseAddress!, count: $0.count) }
        liveLen[next] = bytes.count
        current = next
    }

    /// Resident memory (the footprint Activity Monitor shows) in MB; 0 when the kernel does not answer.
    static func memoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
    }
}
#endif
