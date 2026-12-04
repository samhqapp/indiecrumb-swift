import Foundation
@testable import IndieCrumbCore
@testable import IndieCrumbCrash
@testable import IndieCrumbFeedback
@testable import IndieCrumbUsage
@testable import IndieCrumbUI
@testable import IndieCrumbCrashUI
import AppKit
import XCTest

/// Answers from a list (default 202) and records every request.
final class Mock: @unchecked Sendable {
    var replies: [(Int, TimeInterval?)?] = []
    var sent: [URLRequest] = []
    let lock = NSLock()

    var transport: IndieCrumb.Transport {
        { req in
            self.lock.withLock {
                self.sent.append(req)
                return self.replies.isEmpty ? (202, nil) : self.replies.removeFirst()
            }
        }
    }

    func json(_ i: Int) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: sent[i].httpBody!) as! [String: Any]
    }
}

final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 20_415 * 86400 + 3600) } // 2025-11-23

func tempDir(_ name: String) -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("indiecrumb-\(name)-\(randomHex(4))")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func core(_ dir: URL, _ m: Mock, _ clock: Clock = Clock()) -> IndieCrumb {
    IndieCrumb(endpoint: URL(string: "https://x.test/")!, key: "ic_pub_test", enabled: true, version: "1.2.3",
               build: "45", directory: dir, transport: m.transport, now: { clock.t })
}

final class CoreTests: XCTestCase {
    func testInstallIDIs32HexAndStable() {
        let d = tempDir("install")
        let a = core(d, Mock()).installID
        XCTAssertEqual(a.count, 32)
        XCTAssertTrue(a.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertEqual(a, core(d, Mock()).installID)
    }

    func testQueueKeepsItemOnFailureAndSendsLater() {
        let m = Mock()
        m.replies = [nil]
        let c = core(tempDir("queue"), m)
        XCTAssertEqual(c.enqueueAndFlush(route: "/ic/v1/x", body: Data("{}".utf8), install: false), .queued)
        XCTAssertEqual(c.flush(), 0) // backoff
        c.setRetryAt(.distantPast)
        XCTAssertEqual(c.flush(), 1)
        XCTAssertEqual(c.queuedCount, 0)
        XCTAssertEqual(m.sent[1].url?.absoluteString, "https://x.test/ic/v1/x")
        XCTAssertNil(m.sent[1].value(forHTTPHeaderField: "X-IC-Install"))
        XCTAssertEqual(m.sent[1].value(forHTTPHeaderField: "X-IC-Key"), "ic_pub_test")
    }

    func testQueueCaps() {
        let c = core(tempDir("caps"), Mock())
        c.setRetryAt(.distantFuture)
        for _ in 0..<15 { _ = c.enqueueAndFlush(route: "/ic/v1/x", body: Data(count: 1000), install: false) }
        XCTAssertEqual(c.queuedCount, 10)
        for _ in 0..<4 { _ = c.enqueueAndFlush(route: "/ic/v1/x", body: Data(count: 300 << 10), install: false) }
        XCTAssertLessThanOrEqual(c.queueItems().reduce(0) { $0 + $1.1 }, 1 << 20)
    }

    func testRejectedDroppedAndRevokedPauses() {
        let m = Mock()
        m.replies = [(400, nil), (410, nil)]
        let c = core(tempDir("drop"), m)
        XCTAssertEqual(c.sendNow(route: "/ic/v1/x", body: Data(), install: true), .rejected(400))
        XCTAssertEqual(c.sendNow(route: "/ic/v1/x", body: Data(), install: true), .rejected(410))
        XCTAssertEqual(c.sendNow(route: "/ic/v1/x", body: Data(), install: true), .queued)
        XCTAssertEqual(m.sent.count, 2)
    }

    func testOffClearsAndSendsNothing() {
        let m = Mock()
        m.replies = [nil]
        let d = tempDir("off")
        let c = core(d, m)
        _ = c.enqueueAndFlush(route: "/ic/v1/x", body: Data("{}".utf8), install: false)
        try! Data("{}".utf8).write(to: d.appendingPathComponent("usage.json"))
        c.isEnabled = false
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.path), ["state.json"])
        XCTAssertEqual(c.enqueueAndFlush(route: "/ic/v1/x", body: Data(), install: false), .off)
        XCTAssertEqual(Usage(c).pingIfDue(pro: false), .off)
        XCTAssertEqual(m.sent.count, 1)
    }

    /// Launching with the switch off clears the queue but keeps crash files for the crash prompt.
    func testLaunchWithSwitchOffKeepsCrashes() throws {
        let d = tempDir("offlaunch")
        let c = core(d, Mock())
        c.setRetryAt(.distantFuture)
        _ = c.enqueueAndFlush(route: "/ic/v1/x", body: Data("{}".utf8), install: false)
        let crashes = d.appendingPathComponent("crashes")
        try FileManager.default.createDirectory(at: crashes, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: crashes.appendingPathComponent("1.json"))
        let off = IndieCrumb(endpoint: URL(string: "https://x.test/")!, key: "ic_pub_test", enabled: false, directory: d,
                             transport: Mock().transport)
        XCTAssertFalse(off.isEnabled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0 != "state.json" }, ["crashes"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: crashes.path), ["1.json"])
    }

    /// An auto item that landed in the queue just as the switch went off is deleted unsent; a user-sent one still goes.
    func testFlushWithSwitchOffDropsAutoItemsAndKeepsUserSent() throws {
        let m = Mock()
        let c = core(tempDir("off-race"), m)
        c.isEnabled = false
        try FileManager.default.createDirectory(at: c.queueDir, withIntermediateDirectories: true)
        try Data("/ic/v1/ping 1 0\n{}".utf8).write(to: c.queueDir.appendingPathComponent("0000000001-aaaa"))
        try Data("/ic/v1/feedback 1 1\n{}".utf8).write(to: c.queueDir.appendingPathComponent("0000000002-bbbb"))
        XCTAssertEqual(c.flush(), 1)
        XCTAssertEqual(m.sent.map { $0.url?.path }, ["/ic/v1/feedback"])
        XCTAssertNil(m.sent[0].value(forHTTPHeaderField: "X-IC-Install"))   // stripped at send time while off
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: c.queueDir.path), [])
    }

    func testScrub() {
        XCTAssertEqual(scrub("open /Users/alice/Library/x.txt failed"), "open ~/Library/x.txt failed")
        XCTAssertEqual(scrub(NSHomeDirectory() + "/a"), "~/a")
        XCTAssertEqual(scrub("abcdef", max: 3), "abc")
    }
}

final class FeedbackTests: XCTestCase {
    func testChecksFields() async {
        let c = core(tempDir("fbcheck"), Mock())
        for (text, email, shot, err) in [("  ", nil, nil, FeedbackError.emptyText),
                                         (String(repeating: "a", count: 4001), nil, nil, .textTooLong),
                                         ("hi", "nope", nil, .badEmail),
                                         ("hi", nil, Data("GIF".utf8), .badScreenshot)] as [(String, String?, Data?, FeedbackError)] {
            do {
                _ = try await c.sendFeedback(kind: .bug, text: text, email: email, screenshot: shot)
                XCTFail("expected \(err)")
            } catch { XCTAssertEqual(error as? FeedbackError, err) }
        }
    }

    func testSendsTheDocumentedBody() async throws {
        let m = Mock()
        let c = core(tempDir("fbsend"), m)
        let png = try Data(contentsOf: Bundle.module.url(forResource: "Fixtures/screenshot", withExtension: "png")!)
        let r = try await c.sendFeedback(kind: .idea, text: " Dark mode please ", email: "a@b.co", screenshot: png, pro: true)
        XCTAssertEqual(r, .sent)
        XCTAssertEqual(m.sent[0].url?.absoluteString, "https://x.test/ic/v1/feedback")
        XCTAssertEqual(m.sent[0].value(forHTTPHeaderField: "X-IC-Install")?.count, 32)
        let v = m.json(0)
        XCTAssertEqual(Set(v.keys), ["build", "device", "email", "kind", "os", "pro", "screenshot", "text", "version"])
        XCTAssertEqual(v["text"] as? String, "Dark mode please")
        let sent = try XCTUnwrap(Data(base64Encoded: v["screenshot"] as! String))
        XCTAssertTrue(sent.starts(with: [0x89, 0x50, 0x4E, 0x47])) // fits: still a PNG, but re-encoded
        XCTAssertEqual(sent, fitScreenshot(png))
    }

    func testFitScreenshotShrinksLargeImages() throws {
        let png = try Data(contentsOf: Bundle.module.url(forResource: "Fixtures/screenshot", withExtension: "png")!)
        let small = try XCTUnwrap(fitScreenshot(png, maxBytes: 8000, maxSide: 300))
        XCTAssertLessThanOrEqual(small.count, 8000)
        XCTAssertTrue(small.starts(with: [0xFF, 0xD8, 0xFF]))
    }

    /// A small photo that already fits is still re-encoded: its GPS, EXIF and TIFF metadata never go out.
    func testFitScreenshotStripsMetadata() throws {
        let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let jpeg = NSMutableData()
        let dst = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)!
        let meta: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.97, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 77.59, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestCam"],
        ]
        CGImageDestinationAddImage(dst, ctx.makeImage()!, meta as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        func props(_ d: Data) -> [CFString: Any] {
            CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(d as CFData, nil)!, 0, nil) as! [CFString: Any]
        }
        XCTAssertNotNil(props(jpeg as Data)[kCGImagePropertyGPSDictionary])   // the fixture really has a location
        let out = try XCTUnwrap(fitScreenshot(jpeg as Data))
        let p = props(out)
        XCTAssertNil(p[kCGImagePropertyGPSDictionary])
        XCTAssertNil(p[kCGImagePropertyExifDictionary])
        XCTAssertNil(p[kCGImagePropertyTIFFDictionary])
    }
}

final class UsageTests: XCTestCase {
    func testOnePingADayWithDocumentedBody() {
        let m = Mock()
        let clock = Clock()
        let u = Usage(core(tempDir("ping"), m, clock))
        for _ in 0..<3 { u.recordUse() }
        u.add("processes_ended", 2)
        XCTAssertEqual(u.pingIfDue(pro: true), .sent)
        clock.t += 3600
        XCTAssertNil(u.pingIfDue(pro: true))
        XCTAssertEqual(m.sent.count, 1)
        XCTAssertEqual(m.sent[0].url?.absoluteString, "https://x.test/ic/v1/ping")
        XCTAssertEqual(m.sent[0].value(forHTTPHeaderField: "X-IC-Install")?.count, 32)
        let v = m.json(0)
        XCTAssertEqual(Set(v.keys), ["arch", "build", "channel", "counters", "d", "m", "os", "os_major", "pro", "uses", "version"])
        XCTAssertEqual(v["channel"] as? String, "production")
        XCTAssertEqual(v["d"] as? Int, 1)
        XCTAssertEqual(v["m"] as? Int, 1)
        XCTAssertEqual(v["uses"] as? Int, 3)
        XCTAssertEqual((v["counters"] as? [String: Int])?["processes_ended"], 2)
        clock.t += 86400
        XCTAssertEqual(u.pingIfDue(pro: false), .sent)
        XCTAssertEqual(m.json(1)["m"] as? Int, 0)
        XCTAssertEqual(m.json(1)["uses"] as? Int, 0)
    }

    func testUpdateSameDaySendsOneMovePing() throws {
        let m = Mock()
        let clock = Clock()
        let dir = tempDir("pingmove")
        XCTAssertEqual(Usage(core(dir, m, clock)).pingIfDue(pro: false), .sent)
        let new = IndieCrumb(endpoint: URL(string: "https://x.test/")!, key: "ic_pub_test", enabled: true, version: "1.2.4",
                             build: "46", directory: dir, transport: m.transport, now: { clock.t })
        let u = Usage(new)
        u.recordUse()
        XCTAssertEqual(u.pingIfDue(pro: false), .sent)
        XCTAssertNil(u.pingIfDue(pro: false))
        XCTAssertEqual(m.sent.count, 2)
        let v = m.json(1)
        XCTAssertEqual(v["prev"] as? String, "1.2.3")
        XCTAssertEqual(v["version"] as? String, "1.2.4")
        XCTAssertEqual(v["d"] as? Int, 1)
        XCTAssertEqual(v["m"] as? Int, 0)
        XCTAssertEqual(v["uses"] as? Int, 1)
        // State from an older SDK (no lastVersion) on the same day: nothing until tomorrow.
        try Data(#"{"lastDay":\#(Int(clock.t.timeIntervalSince1970 / 86400)),"lastMonth":1,"uses":0,"counters":{}}"#.utf8)
            .write(to: u.file)
        XCTAssertNil(u.pingIfDue(pro: false))
        XCTAssertEqual(m.sent.count, 2)
        XCTAssertNil(m.json(0)["prev"])
    }

    func testFailedPingKeepsCounts() {
        let m = Mock()
        m.replies = [nil]
        let u = Usage(core(tempDir("pingfail"), m))
        u.recordUse()
        XCTAssertEqual(u.pingIfDue(pro: false), .queued)
        XCTAssertEqual(u.lock.withLock { u.load() }.uses, 1)
        XCTAssertNil(u.lock.withLock { u.load() }.lastDay)
    }

    func testDevBuildSkipsLivePing() {
        let c = IndieCrumb(endpoint: URL(string: "https://x.test/")!, key: "ic_pub_test", enabled: true,
                           directory: tempDir("devskip"))
        XCTAssertTrue(c.isDevBuild)
        XCTAssertEqual(Usage(c).pingIfDue(pro: false), .off)
    }

    func testDelayedStartCanPingNowAfterUnlock() {
        let m = Mock()
        let clock = Clock()
        let u = Usage(core(tempDir("delay"), m, clock))
        let proLock = NSLock()
        nonisolated(unsafe) var isPro = false
        u.start(pro: { proLock.withLock { isPro } }, delay: 300)
        XCTAssertTrue(m.sent.isEmpty)
        proLock.withLock { isPro = true }
        u.pingNow()
        u.queue.sync {}
        XCTAssertEqual(m.sent.count, 1)
        XCTAssertEqual(m.json(0)["pro"] as? Bool, true)
    }
}

final class CrashTests: XCTestCase {
    static let tree = """
    {"callStackPerThread":true,"callStacks":[
      {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":1,"binaryUUID":"A"}]},
      {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"Task Manager Pro","offsetIntoBinaryTextSegment":4660,
        "binaryUUID":"B1","address":99,"subFrames":[{"binaryName":"AppKit","offsetIntoBinaryTextSegment":255,"binaryUUID":"C2"}]}]}]}
    """

    func testReportFromMetricKitValues() {
        let r = CrashReporter.report(version: "2.0", build: "200", time: Date(timeIntervalSince1970: 1000), exceptionType: 1,
                                     signal: 11, reason: "bad file /Users/alice/x", callStackTree: Data(Self.tree.utf8))
        XCTAssertEqual(r.message, "EXC_BAD_ACCESS / SIGSEGV / bad file ~/x")
        XCTAssertEqual(r.frames, [CrashFrame(image: "Task Manager Pro", offset: "0x1234", debug_id: "B1"),
                                  CrashFrame(image: "AppKit", offset: "0xff", debug_id: "C2")])
    }

    func testSpoolAskAndAuto() throws {
        let m = Mock()
        let clock = Clock()
        let c = core(tempDir("crash"), m, clock)
        let cr = CrashReporter(c)
        for _ in 0..<2 {
            cr.write(CrashReporter.report(version: "1.2.3", build: "45", time: clock.t, exceptionType: 10, signal: 6,
                                          reason: nil, callStackTree: Data(Self.tree.utf8)))
        }
        XCTAssertTrue(m.sent.isEmpty)
        let p = cr.pending
        XCTAssertEqual(p.count, 2)
        XCTAssertEqual(cr.send("../state.json"), .rejected(404))
        XCTAssertEqual(cr.send(p[0].id), .sent)
        XCTAssertNil(m.sent[0].value(forHTTPHeaderField: "X-IC-Install"), "Ask mode sends no install id")
        XCTAssertEqual(m.sent[0].url?.absoluteString, "https://x.test/ic/v1/crash")
        XCTAssertEqual(Set(m.json(0).keys), ["arch", "build", "file", "frames", "kind", "line", "message", "os", "os_major", "time", "version"])
        XCTAssertEqual(cr.sendAll(), [.sent])
        XCTAssertNotNil(m.sent[1].value(forHTTPHeaderField: "X-IC-Install"))
        XCTAssertTrue(cr.pending.isEmpty)
    }
}

/// Live run against a local stack. Skipped unless IC_E2E_URL is set (with IC_KEY and EDGE_SECRET).
final class E2ETests: XCTestCase {
    func testPingAndFeedbackReachTheServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["IC_E2E_URL"].flatMap(URL.init(string:)), let key = env["IC_KEY"], let edge = env["EDGE_SECRET"] else {
            throw XCTSkip("IC_E2E_URL not set")
        }
        let transport: IndieCrumb.Transport = { req in
            var req = req
            req.setValue(edge, forHTTPHeaderField: "X-Edge-Secret") // Cloudflare adds it in production
            return IndieCrumb.urlSession(req)
        }
        let dir = tempDir("e2e")
        let c = IndieCrumb(endpoint: url, key: key, enabled: true, version: "0.9.2", build: "92", directory: dir, transport: transport)
        let u = Usage(c)
        u.recordUse()
        XCTAssertEqual(u.pingIfDue(pro: true), .sent)
        let png = try Data(contentsOf: Bundle.module.url(forResource: "Fixtures/screenshot", withExtension: "png")!)
        let r = try await c.sendFeedback(kind: .bug, text: "e2e from indiecrumb-swift: the CPU column sorts wrong", screenshot: png, pro: true)
        XCTAssertEqual(r, .sent)
        try FileManager.default.removeItem(at: dir)
    }
}

@MainActor
final class ReportProblemTests: XCTestCase {
    /// "What gets sent" is the real feedback body, with the screenshot shown as a size, never as base64.
    func testPayloadMatchesBodyAndHidesScreenshotBytes() throws {
        let m = ReportProblemModel(core: core(tempDir("report"), Mock()), appName: "Test")
        m.text = "List jumps"
        m.email = "a@b.co"
        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!.representation(using: .png, properties: [:])!
        XCTAssertTrue(m.attach(data: png, name: "shot.png"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(m.payload.utf8)) as? [String: Any])
        XCTAssertEqual(json["text"] as? String, "List jumps")
        XCTAssertEqual(json["email"] as? String, "a@b.co")
        XCTAssertTrue((json["screenshot"] as? String)?.hasPrefix("<PNG, ") == true)
    }

    /// Switch off: the app sends nothing by itself, but a report the user sends still goes, without the install id.
    func testReportSendsWithSwitchOff() async throws {
        let mock = Mock()
        let c = core(tempDir("report-off"), mock)
        c.isEnabled = false
        let crash = ReportCrash(time: Date(), version: "1.2.3", text: "{}", send: { .sent })
        let m = ReportProblemModel(core: c, crash: crash, appName: "Test")
        XCTAssertFalse(m.includeCrash)   // off by default when the switch is off; the user may turn it on
        m.text = "List jumps"
        XCTAssertTrue(m.canSend)
        await m.send()
        XCTAssertEqual(m.phase, .sent(queued: false))
        XCTAssertEqual(mock.sent.count, 1)
        XCTAssertEqual(mock.sent[0].url?.path, "/ic/v1/feedback")
        XCTAssertNil(mock.sent[0].value(forHTTPHeaderField: "X-IC-Install"))
        XCTAssertEqual(Usage(c).pingIfDue(pro: false), .off)
    }

    /// The after-crash prompt: the crash is on even with the switch off, Send works with no message and
    /// sends only the crash.
    func testAskSendsTheCrashAlone() async {
        let mock = Mock()
        let c = core(tempDir("ask"), mock)
        c.isEnabled = false
        let sent = Box()
        let crash = ReportCrash(time: Date(), version: "1.2.3", text: "{}", send: { sent.n += 1; return .sent })
        let m = ReportProblemModel(core: c, crash: crash, appName: "Test", asking: true)
        XCTAssertTrue(m.includeCrash)
        XCTAssertTrue(m.canSend)
        await m.send()
        XCTAssertEqual(m.phase, .sent(queued: false))
        XCTAssertEqual(sent.n, 1)
        XCTAssertTrue(mock.sent.isEmpty)   // no feedback item without a message
        m.includeCrash = false
        XCTAssertFalse(m.canSend)
    }

    /// Ignore in the alert and "Don't Send" in the report window both delete the crash and send nothing.
    func testIgnoreAndDontSendDeleteTheCrash() throws {
        let mock = Mock()
        let clock = Clock()
        let c = core(tempDir("ignore"), mock, clock)
        let cr = CrashReporter(c)
        func spool() -> ReportProblemModel {
            cr.write(CrashReporter.report(version: "1.2.3", build: "45", time: clock.t, exceptionType: 1, signal: 11,
                                          reason: nil, callStackTree: Data(CrashTests.tree.utf8)))
            XCTAssertEqual(cr.pending.count, 1)
            return ReportProblemModel(core: c, crash: .latest(cr), appName: "Test", asking: true)
        }
        CrashAsk.answer(.alertSecondButtonReturn, spool())
        XCTAssertTrue(cr.pending.isEmpty)
        CrashAsk.answer(.alertFirstButtonReturn, spool())
        let w = try XCTUnwrap(CrashAsk.window)
        XCTAssertEqual(cr.pending.count, 1, "the window keeps it until a button is pressed")
        w.dontPressed()
        XCTAssertNil(CrashAsk.window)
        XCTAssertTrue(cr.pending.isEmpty)
        XCTAssertTrue(mock.sent.isEmpty)
    }

    /// The signal handler writes a file that reads back as a normal crash, with the frame's binary and UUID.
    func testSignalHandlerSavesACrashFile() throws {
        let clock = Clock()
        clock.t = Date()
        let c = core(tempDir("signal"), Mock(), clock)
        let cr = CrashReporter(c)
        CrashSignals.install(dir: cr.dir, version: "1.2.3", build: "45")
        let mc = UnsafeMutablePointer<__darwin_mcontext64>.allocate(capacity: 1)
        mc.initialize(to: __darwin_mcontext64())
        let malloc = UInt(bitPattern: dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc"))
        #if arch(arm64)
        mc.pointee.__ss.__pc = UInt64(malloc + 4)
        #else
        mc.pointee.__ss.__rip = UInt64(malloc + 4)
        #endif
        var ctx = ucontext_t()
        ctx.uc_mcontext = mc
        CrashSignals.save(SIGSEGV, &ctx)
        let r = try XCTUnwrap(cr.pending.first)
        XCTAssertEqual(r.message, "EXC_BAD_ACCESS / SIGSEGV")
        XCTAssertEqual(r.version, "1.2.3")
        XCTAssertEqual(r.frames.count, 1)
        XCTAssertEqual(r.frames[0].image, "libsystem_malloc.dylib")
        XCTAssertEqual(r.frames[0].debug_id?.count, 36)
        XCTAssertNil(r.context, "no context before CrashContext.install")
        cr.discard(r.id)

        // The context: commit, model, names only, uptime and memory.
        CrashContext.install(commit: "C676873842616A6CD5FA34952CC3053241EE3E52")
        for i in 0..<35 { CrashContext.crumb("tool:ruler \(i)") }
        CrashContext.crumb("note \"secret\" \(NSHomeDirectory())")
        CrashSignals.save(SIGSEGV, &ctx)
        let x = try XCTUnwrap(cr.pending.first?.context)
        XCTAssertEqual(x.commit, "c676873842616a6cd5fa34952cc3053241ee3e52")
        XCTAssertTrue(x.model?.hasPrefix("Mac") == true || x.model?.contains(",") == true, x.model ?? "")
        XCTAssertEqual(x.crumbs?.count, 30)
        XCTAssertEqual(x.crumbs?.first, "tool:ruler_6")
        XCTAssertFalse(x.crumbs?.last?.contains(NSUserName()) ?? true)
        XCTAssertTrue(x.crumbs?.allSatisfy { $0.range(of: "^[A-Za-z0-9._:-]{1,64}$", options: .regularExpression) != nil } == true)
        XCTAssertGreaterThan(x.memory, 0)
        cr.discard(try XCTUnwrap(cr.pending.first).id)

        // An exception thrown just before a trap names the crash; quotes, newlines and home paths survive the JSON safely.
        CrashSignals.remember(NSException(name: .genericException, reason: "bad \"pass\"\nfile \(NSHomeDirectory())/notes.txt"))
        CrashSignals.save(SIGTRAP, &ctx)
        let e = try XCTUnwrap(cr.pending.first)
        XCTAssertEqual(e.message, "EXC_BREAKPOINT / SIGTRAP / NSGenericException: bad \"pass\"\nfile ~/notes.txt")
        XCTAssertFalse(e.message.contains(NSUserName()))
        XCTAssertTrue(e.frames.contains { $0.image == "IndieCrumbTests" }, "the thrower's frames, not the signal's")
        cr.discard(e.id)

        // A memory fault never borrows the exception.
        CrashSignals.save(SIGSEGV, &ctx)
        XCTAssertEqual(try XCTUnwrap(cr.pending.first).message, "EXC_BAD_ACCESS / SIGSEGV")
    }
}

final class Box: @unchecked Sendable { var n = 0 }
