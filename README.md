# IndieCrumb (Swift)

The IndieCrumb client for Mac and iPhone apps: in-app feedback, a daily usage ping, and crash reports.
macOS 14+ and iOS 17+, MIT licensed, no dependencies beyond the system frameworks. Small on purpose, so you can
read all of it before you ship it.

## One product per module

| Product | What it adds | Frameworks |
|---|---|---|
| `IndieCrumbCore` | `IndieCrumb`: transport, ingest key, install id, on/off switch, offline queue | Foundation |
| `IndieCrumbFeedback` | `sendFeedback(kind:text:email:screenshot:pro:)` | ImageIO |
| `IndieCrumbUsage` | `Usage`: `recordUse()`, `add(_:_:)`, `start(pro:)`, `pingIfDue(pro:)` | Foundation |
| `IndieCrumbCrash` | `CrashReporter`: `start()`, `pending`, `send(_:)`, `discard(_:)`, `sendAll()` | MetricKit |
| `IndieCrumbUI` | `ReportProblemView` sheet, `PrivacySection` (one Settings row), `PrivacySummary` | SwiftUI |
| `IndieCrumbCrashUI` | `CrashAsk.start(reporter, core:)`: the after-crash prompt (macOS); `CrashAsk.report(reporter, core:)`: the Problem Report window alone, after the app asked in its own words; `ReportCrash.latest(reporter)`: offers the last crash in the sheet | SwiftUI, MetricKit |

```swift
.package(url: "https://github.com/samhqapp/indiecrumb-swift", from: "0.3.0")
```

Link only the products you use; the others never enter your binary. Check:
`Samples/FeedbackOnly` links only `IndieCrumbFeedback`; its release binary has no `IndieCrumbUsage`
or `IndieCrumbCrash` symbol and does not load MetricKit.

## Use

```swift
import IndieCrumbCore
import IndieCrumbFeedback
import IndieCrumbUsage

let ic = IndieCrumb(endpoint: URL(string: "https://crumb.samhq.app")!,
                    key: "ic_pub_...",                         // public, ships in the app, can only submit
                    enabled: Settings.shareReports)            // the Settings switch
let usage = Usage(ic)
usage.start(pro: { License.isPro })                            // at launch: pings when due, checks hourly
usage.recordUse()
try await ic.sendFeedback(kind: .bug, text: text, screenshot: png)
ic.isEnabled = false                                           // turned off: queue, crashes, counts deleted
```

Version and build default to `CFBundleShortVersionString` and `CFBundleVersion`. Data lives in
`Application Support/<bundle id>/IndieCrumb` unless you pass `directory`.

Crash reports: create one `CrashReporter(ic)` and call `start()` early at launch. macOS delivers the
last run's crash through MetricKit in the next run; the reporter writes it to disk. Then either ask
the user (`pending`, `send(id)`, `discard(id)`) or call `sendAll()` off the main thread.

Ask on macOS in one line, early at launch, instead of `start()`:

```swift
CrashAsk.start(CrashReporter(ic), core: ic, pro: License.isPro)   // IndieCrumbCrashUI
```

After a crash, the next launch shows the macOS alert "<App> quit unexpectedly." with "Report…" and
"Ignore". Ignore deletes the crash. Report… opens the Problem Report window: an optional comment, the
exact text that is sent, and "Send to Developer" or "Don't Send". Send sends the crash (and the comment,
when there is one) without the install id. Every other way out deletes the crash, so it asks once.
Nothing activates the app.

On macOS, `start()` also catches fatal signals (SEGV, BUS, ILL, FPE, TRAP, ABRT), saves the crash file
itself and ends with `_exit`, so macOS shows no "quit unexpectedly" alert of its own. Crashes no handler
can catch, such as a kill by the OS, still go to Apple and arrive through MetricKit.

UI: `IndieCrumbUI` never links MetricKit; add `IndieCrumbCrashUI` only when the app reports crashes.

```swift
.sheet(isPresented: $reporting) {
    ReportProblemView(model: ReportProblemModel(core: ic, pro: License.isPro,
                                                crash: .latest(crashReporter))) { reporting = false }   // IndieCrumbCrashUI
}
Form { ...; PrivacySection(isOn: $shareReports, shares: [.usage, .crash]) }   // last row of Settings
```

The sheet is a stock grouped `Form` (on iOS inside a `NavigationStack` with Cancel and Send in the bar),
so it follows Light, Dark and text size by itself. The privacy row is one switch; the small "1" after
its label shows what is shared on hover (macOS) or tap (iOS). The sheet shows the exact JSON in "What gets sent" and the exact crash report text. Only `CrashAsk`
opens by itself after a crash. "Report a problem" works with the switch off too, because the user
pressed Send; then "Include the last crash report" starts off.

## When anything is sent

| What | When |
|---|---|
| Usage ping | at most once per UTC day: at `start` and then on its hourly check. A failed ping keeps its counts for the next try and is never queued. |
| Feedback | only when the user submits it, even with the switch off. Offline, it waits in the queue and goes with the next `flush()`. |
| Crash report | never from the crashing process. MetricKit hands it over at the next launch; it is written to disk and sent only by `send(_:)` or `sendAll()`. |

Queue: one file per request in `<directory>/queue/`, at most 10 files, 1 MB and 7 days (oldest goes first).
Crash files: `<directory>/crashes/`, at most 10, deleted after 7 days.
Backoff: `429`, `5xx` and network errors wait `Retry-After` or 1 minute doubling to 6 hours. `410`
(key revoked) stops all sends for 7 days. Any other `4xx` deletes the item.

Off switch: `enabled: false` or `isEnabled = false` stops everything the app sends by itself (the
ping, the counts, `sendAll()`) and deletes the queue, the crash files and the usage counts. Only
`state.json` (the install id and the backoff time) stays. What the user sends still goes:
`sendFeedback` and `send(id)`, without the install id. New crashes are still written to disk (never
sent by themselves), so "Report a problem" can offer the last one.

## Every field sent

Headers on every request: `Content-Type: application/json`, `X-IC-Key: <ingest key>`.
`X-IC-Install: <32 hex>`: a random id made on the device (not from hardware, user or account), renewed
every 90 days. It is sent with the ping, feedback (only while the switch is on) and `sendAll()` crash reports, never with a crash
report the user sent with `send(_:)`. The server keeps it in memory only, for per-install limits, and
never stores it. The default transport is an ephemeral `URLSession`: no cookies, no cache.

Nothing sends an IP address on purpose (the server sees the connection's address and keeps it in
memory only), a hostname, a user name, or a file path. Crash text has the home folder and
`/Users/<name>` parts replaced with `~`.

### `POST /ic/v1/ping` (`IndieCrumbUsage`), at most 2 KB

| Field | Value |
|---|---|
| `version` | the app version, digits and dots (`1.4.2`) |
| `build` | the build number, digits only; checked, not stored |
| `os` | `macos` or `ios` |
| `os_major` | the system major version (`15`) |
| `arch` | `arm64` or `x86_64` |
| `d` | `1`: the first ping of a UTC day (one ping a day) |
| `m` | `1` on the first ping of a UTC month, else `0` |
| `uses` | uses counted with `recordUse()` since the last ping, capped at 1023 |
| `pro` | the paid tier, `true` or `false` |
| `counters` | `{name: n}` from `add(_:_:)` since the last ping, at most 16 names; the server drops names the project did not define |
| `prev` | only when the app updated since today's ping: the version of that ping. The app pings again right away, so the server moves today's count from `prev` to `version` (same `d`, `m` is `0`); at most once per version change |
| `channel` | `production`, `beta` or `internal`. Default: `beta` for a TestFlight build (sandbox receipt), else `production`. Override with `Usage(ic, channel: .internal)`. The server stores anything else as `production`. |

The server stores only daily totals per app, version, OS, arch and channel.

### `POST /ic/v1/feedback` (`IndieCrumbFeedback`)

| Field | Value |
|---|---|
| `kind` | `bug`, `idea` or `question` |
| `text` | what the user typed, 1 to 4,000 characters |
| `email` | only when the user typed one |
| `screenshot` | only when the user attached one: base64 PNG or JPEG, at most 300 KB and 2,000 x 2,000 pixels (every image is encoded again from its pixels, so no EXIF, GPS or TIFF metadata is sent; larger images are scaled down to a JPEG) |
| `version`, `build` | as above |
| `os` | such as `macOS 15.1` or `iOS 18.1` |
| `device` | the model id, such as `Mac15,3` or `iPhone16,1` |
| `pro` | the paid tier |

### `POST /ic/v1/crash` (`IndieCrumbCrash`)

At most 64 KB, 200 frames, strings at most 256 characters; the server refuses unknown fields.

| Field | Value |
|---|---|
| `kind` | `crash` |
| `message` | exception and signal names plus the termination or exception reason, home paths replaced with `~`; an Objective-C exception (also one AppKit catches and then traps on) adds `Name: reason`, at most 220 characters |
| `file`, `line` | empty and `0` (for Rust panics only) |
| `time` | Unix seconds of the crash |
| `version`, `build` | the crashed run's version and build, from MetricKit |
| `os`, `os_major`, `arch` | as in the ping |
| `frames` | up to 200 `{image, offset, debug_id}` of the crashed thread (for an exception, the throw's stack from `objc_exception_throw`): the binary's name only, the hex offset into its text segment, and its UUID |
| `context` | only on crashes caught in the app (macOS): `commit` (from `start(commit:)`), `model` (`hw.model`), `tool` (the key window's identifier, or `CrashContext.setTool(_:)`), `uptime` seconds, `memory` MB, and `crumbs`, the last 30 names from window key and close events plus `CrashContext.crumb(_:)`. Names keep only `A-Z a-z 0-9 . _ : -`, at most 64 characters |

## Tests

```sh
swift test
IC_E2E_URL=http://127.0.0.1:18480 IC_KEY=ic_pub_... EDGE_SECRET=... swift test --filter E2ETests
```
