# moblog for iOS

Send logs and errors from an iOS app to [moblog](https://moblog.dev). An event is on the phone's disk milliseconds after it is logged, so what happens offline or just before a crash arrives later, once. iOS 16 and later, Xcode 16 and later (Swift 6; apps in Swift 5 mode too). No dependencies.

It is a Swift package. In Xcode, **File › Add Package Dependencies…** with `https://github.com/moblogdev/moblog-swift`, or in a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/moblogdev/moblog-swift", from: "0.1.0"),
],
targets: [
    .target(name: "Shop", dependencies: [.product(name: "Moblog", package: "moblog-swift")]),
]
```

```swift
import Moblog

@main
struct ShopApp: App {
    init() {
        Moblog.start(key: "mob_ingest_...") { $0.environment = "production" }
    }
}
```

```swift
Moblog.info("checkout opened", ["cart": ["items": 3]])
Moblog.setUser("user-48213") // nil when they sign out

do {
    try await pay()
} catch {
    Moblog.captureError(error, ["provider": "stripe"])
}
```

Use an **ingest key** (`mob_ingest_...`): it can only send events, so it is safe in an app, where anyone can read it. The SDK refuses a secret key.

## What it does

- **A call only queues.** It never waits for the disk or the network. Any thread can call it. Before `start` it does nothing. The message and the attributes of a level that isn't sent aren't even made.
- **It keeps what it can't send:** up to 10 MB (about 50,000 events) and 7 days, across restarts. When full, the oldest events go. The files are in the app's private storage and not in its backups.
- **It sends** every 10 seconds while there is something to send, a second after an error, at launch, when the network is back, and as the app leaves the screen, gzipped. An event that was sent twice is stored once.
- **It sends nothing with the app closed.** iOS stops an app about a second after it is left. The SDK asks for the time to send what it has, and what doesn't go by then goes when the app is opened again.
- **It corrects the time.** A phone's clock can be wrong, or set while events wait. The SDK measures it against moblog's, so events are stored at the time they really happened.
- **It limits a flood:** 1,000 events a minute, and 300 errors, counted apart. A `warn` event says how many were dropped (`moblog: dropped 1,234 events`). The same captured error is sent once in 5 seconds, and at most 30 are a minute.
- **When moblog refuses events:** over the quota, only errors are sent until it resets. With a revoked key or a disabled organization, events wait on the phone and the SDK tries once an hour. Its warnings are in the system's log, with the subsystem `dev.moblog`.

## Errors

`captureError` logs an `error` event with:

- **its message:** what a `LocalizedError` says, or the error's own text, such as `outOfStock(item: 3)`. For Cocoa's errors (`NSError`, `URLError`), their localized description, and nothing else of what they hold.
- **`error.type`:** its type, such as `Shop.CartError`. For Cocoa's, the domain (`NSURLErrorDomain`), with the number in `error.code`.
- **`error.stack`:** where `captureError` was called. Swift errors don't know where they were thrown, so call it close to there. The frames are addresses, with the UUIDs that find their dSYM: moblog doesn't turn them into names yet.

## Crashes

A crash is a `fatal` event, the last one of the session that crashed, with the version of the app that crashed.

- **iOS reports it when the app is opened again** ([MetricKit](https://developer.apple.com/documentation/metrickit)), and the SDK sends it then: an index out of range, a `nil` behind a `!`, a `fatalError`, a bad memory access, or an app that stopped responding until iOS closed it. So the crash of a person who never opens the app again is never counted.
- **An uncaught Objective-C exception** (`NSException`) is written as it happens, with its name and reason. It is sent at the next launch too.
- **Not seen:** an app closed for using too much memory, one that the person closed, and the crashes of an app extension, but for uncaught exceptions.
- **What it says:** iOS tells the kind of crash and where, such as `EXC_BREAKPOINT (SIGTRAP) in Shop`, but not the text of a `fatalError`. moblog groups events by their message, so all crashes of one kind are one issue: a new one among them isn't told as new, and `error.stack` tells them apart. Its frames are addresses, as [above](#errors).
- **`error.reason` and `error.memory`** are iOS's own words on why it ended the app, and on the memory that was touched, when it has them.
- **With another crash reporter in the app,** both see every crash. The SDK uses no signal handlers, and calls the exception handler that was there before it. `captureCrashes = false` leaves crashes to the other one.
- **To try it, use an iPhone,** and open the app from its home screen, not from Xcode. A simulator reports only the uncaught exceptions.

## Sessions

Every event has the ID of a session, one visit to the app, and its place in it. A session ends 30 minutes after the app left the screen, after 24 hours, or when the app ends on screen, such as with a crash. iOS closing the app in the background doesn't end it: opened again within the 30 minutes, it goes on.

- Each session begins with an event of its own, `session started`, sent whatever the `level`. Without it, a session where nothing else was logged isn't seen, and the share of sessions without a crash looks smaller than it is. It counts as an event of your plan; `trackSessions = false` turns it off.
- moblog counts a session with a `fatal` event as crashed. `Moblog.log(.fatal, …)` does that too, so use `.error` for what the app survives.
- iOS starts an app in the background and then shows it, so what you log before its first window, such as in the `App`'s `init`, has `app_state: background`.
- `Moblog.sessionId` is the current one, for anything else that should carry it.

## One request, app to server

`Moblog.newTrace()` gives a request to your own API a W3C trace context ([traceparent](https://www.w3.org/TR/trace-context/)). A server that reads its headers (`@moblog/node`'s `log.fromHeaders(request.headers)`, or any OpenTelemetry server) logs in the same trace and session, and moblog shows both sides together.

```swift
let trace = Moblog.newTrace() // or newTrace(traceId): a retry keeps its trace, with a new span
Moblog.info("order sent", ["trace_id": trace.traceId, "span_id": trace.spanId])
for (name, value) in trace.headers { request.setValue(value, forHTTPHeaderField: name) }
```

Send the headers to your own API only: other hosts would see the session's ID.

## Options

| | Default | |
|---|---|---|
| `environment` | none | Such as `production` |
| `level` | `.info` | The least severe level sent |
| `beforeSend` | none | Changes an event, or drops it by returning nil, before it is written to disk. One that throws drops the event. One that crashes, such as with `!`, ends the app: Swift can't stop that |
| `captureCrashes` | `true` | |
| `trackSessions` | `true` | One `session started` event for each session |
| `maskSensitiveNames` | `true` | `false` only for a project that does something else with them on the server: keeps them, or hashes them to tell them apart |
| `enabled` | `true` | `false`: nothing is kept or sent until `Moblog.setEnabled(true)` |
| `maxQueueBytes` | 10,000,000 | From 1 MB to 50 MB |
| `endpoint` | `https://ingest.moblog.dev` | |

```swift
Moblog.start(key: key) {
    $0.beforeSend = { event in
        if event.message.hasPrefix("noisy") { return nil }
        var event = event
        event.attributes["address"] = nil
        return event
    }
}
```

**If your app asks for consent,** start with `enabled = false` and call `Moblog.setEnabled(true)` when the person agrees. The last answer is kept for the next launches. `setEnabled(false)` stops the SDK and deletes what it had not sent. An answer that can't be read back counts as a no.

## Privacy

It sends what you log and, with each batch, the app's ID and version, a random ID made for this install of the app, the phone's model, iOS version, language and time zone; with each event, the kind of network (Wi-Fi, cellular…) and whether the app was on screen. No IP address, no hardware or advertising ID, no location, not the phone's name. It asks the person for no permission.

- **On the phone,** the value of an attribute with a name like `password`, `access_token` or `cookie` becomes `[redacted:sensitive_key]` before it is written to disk, at any level of a dictionary or array.
- **On moblog's servers,** emails, cards, phone numbers and tokens inside texts are masked before an event is stored. Until then they are in the app's private storage and in the request, which is encrypted: use `beforeSend` for what mustn't leave the phone.

### The App Store's privacy questions

The package has its own [privacy manifest](Sources/Moblog/PrivacyInfo.xcprivacy), which Xcode puts in your app's privacy report. It says that the SDK collects crashes and other diagnostics, doesn't track, and uses none of the APIs that Apple [asks a reason for](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api). It can't know what your app logs, so App Store Connect's questions are yours to answer. For the SDK alone, with moblog as your service provider:

| App Store Connect asks | Answer |
|---|---|
| Do you or your third-party partners collect data from this app? | Yes |
| **Diagnostics › Crash Data** | Collected, unless `captureCrashes` is `false` |
| **Diagnostics › Other Diagnostic Data** | Collected: your logs, the phone's model and version, the network, and the random ID of the install |
| **Identifiers › User ID** | Collected if you call `setUser` |
| **Usage Data › Product Interaction** | Collected if what you log says what people do in the app, such as screens or taps |
| What is it used for? | App Functionality (Apple counts finding and fixing faults there). Analytics too, if you use your logs to see how people use the app |
| Is it linked to the person's identity? | No, unless you call `setUser`, or log something that says who they are. Then yes, for all of it: moblog keeps them together |
| Is it used to track people? | No. moblog doesn't join it with other companies' data |

- **The install's ID:** Apple doesn't say where a random one goes. Firebase declares its own under Other Diagnostic Data, and so does this SDK. If you read Apple's "other device-level ID" more strictly, add **Identifiers › Device ID**.
- **If you log anything else about people,** such as an address, it goes in the answers too. You are the one who answers for them: Apple's [own page](https://developer.apple.com/app-store/app-privacy-details/) says what each word means.

## Questions and faults

Write to hello@moblog.dev, or open [an issue](https://github.com/moblogdev/moblog-swift/issues). Each version is one commit of that repository, copied from the one where moblog is made, so a pull request can't be merged there. What changed is in the [changelog](CHANGELOG.md). MIT license.
