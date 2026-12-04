#if canImport(AppKit)
import AppKit
#endif
import Foundation
import IndieCrumbCore

/// The daily usage ping: one `POST /ic/v1/ping` per UTC day with the uses and counters since the last
/// ping. Counts live in a small file, so the core's off switch deletes them with everything else.
public final class Usage: @unchecked Sendable {
    static let route = "/ic/v1/ping"

    struct Counts: Codable {
        var lastDay: Int?
        var lastMonth: Int?
        var lastVersion: String?
        var uses = 0
        var counters: [String: Int] = [:]
    }

    let core: IndieCrumb
    let lock = NSLock()
    let queue = DispatchQueue(label: "IndieCrumbUsage", qos: .utility)
    var timer: DispatchSourceTimer?
    var proProvider: @Sendable () -> Bool = { false }
    var observer: NSObjectProtocol?
    var file: URL { core.directory.appendingPathComponent("usage.json") }

    /// The release channel the ping reports. The server keeps each channel's totals apart.
    public enum Channel: String, Sendable { case production, beta, `internal` }

    /// Set at init; `nil` picks `.beta` for a TestFlight build (sandbox receipt), else `.production`.
    public let channel: Channel

    public init(_ core: IndieCrumb, channel: Channel? = nil) {
        self.core = core
        self.channel = channel ?? (Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? .beta : .production)
    }

    /// Counts one use of the app's main action. Cheap; safe from any thread.
    public func recordUse() { change { $0.uses += 1 } }

    #if canImport(AppKit)
    /// Counts each time the app comes to the front as one use. For window apps without their own `recordUse()` calls.
    public func countActivations() {
        lock.withLock {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                              queue: nil) { [weak self] _ in self?.recordUse() }
        }
    }
    #endif

    /// Adds to a named counter. The project defines the names on the dashboard; the server drops others.
    /// At most 16 names are kept.
    public func add(_ name: String, _ n: Int = 1) {
        change { c in
            guard n > 0, c.counters[name] != nil || c.counters.count < 16 else { return }
            c.counters[name, default: 0] += n
        }
    }

    /// Pings after `delay` when due, then checks every hour while the app runs. `pro` is read at each ping.
    /// Pass a short `delay` (such as 90 s) on an unlicensed launch so a buyer who activates right away is counted as Pro on day one.
    public func start(pro: @escaping @Sendable () -> Bool = { false }, delay: TimeInterval = 0) {
        lock.withLock {
            proProvider = pro
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + max(0, delay), repeating: 3600, leeway: .seconds(delay > 0 ? 5 : 60))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                let isPro = self.lock.withLock { self.proProvider }
                self.pingIfDue(pro: isPro())
            }
            t.resume()
            timer = t
        }
    }

    /// Sends today's ping right away on the background queue if none went today. Call right after license
    /// activation so a delayed unlicensed launch reports `pro: true` on day one.
    public func pingNow() {
        queue.async { [weak self] in
            guard let self else { return }
            let isPro = self.lock.withLock { self.proProvider }
            self.pingIfDue(pro: isPro())
        }
    }

    /// Sends the ping when none went today (UTC), or a move ping (`prev`) when the app updated since today's
    /// ping. Nil when not due. Blocking. A failed ping keeps its counts for the next try; it is never queued,
    /// so a late ping can't count for the wrong day.
    @discardableResult public func pingIfDue(pro: Bool) -> Delivery? {
        guard core.isEnabled, !core.isDevBuild else { return .off }
        let t = core.now()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = Int(t.timeIntervalSince1970 / 86400)
        let ym = cal.dateComponents([.year, .month], from: t)
        let month = ym.year! * 12 + ym.month! - 1
        let c = lock.withLock { load() }
        let prev = c.lastDay == day ? c.lastVersion : nil
        if c.lastDay == day && (prev == nil || prev == core.version) { return nil }
        var body: [String: Any] = [
            "version": core.version, "build": core.build, "os": Platform.os, "os_major": Platform.osMajor,
            "arch": Platform.arch, "d": 1, "m": c.lastMonth == month ? 0 : 1, "uses": min(c.uses, 1023),
            "pro": pro, "counters": c.counters, "channel": channel.rawValue,
        ]
        if let prev { body["prev"] = prev; body["m"] = 0 }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        let res = core.sendNow(route: Self.route, body: data, install: true)
        switch res {
        case .sent, .rejected:
            change { now in
                now.lastDay = day
                now.lastMonth = month
                now.lastVersion = core.version
                now.uses = max(0, now.uses - c.uses)
                for (k, v) in c.counters {
                    let left = (now.counters[k] ?? 0) - v
                    now.counters[k] = left > 0 ? left : nil
                }
            }
        default: break
        }
        return res
    }

    /// Caller holds `lock`.
    func load() -> Counts {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Counts.self, from: $0) } ?? Counts()
    }

    func change(_ f: (inout Counts) -> Void) {
        guard core.isEnabled else { return }
        lock.withLock {
            var c = load()
            f(&c)
            if let d = try? JSONEncoder().encode(c) { try? writePrivate(d, to: file) }
        }
    }
}
