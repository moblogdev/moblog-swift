import Foundation
import Network

#if os(iOS)
import MetricKit
import UIKit
#endif

/// What the SDK needs of the phone.
enum AppleApp {
    static let version = "0.1.0"
    private static let name = "moblog-ios"

    /// Nil when the endpoint isn't a URL.
    static func client(key: String, options: Moblog.Options, say: @escaping @Sendable (String) -> Void) -> Client? {
        guard let transport = Http(options.endpoint, key: key, userAgent: "\(name)/\(version)") else { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let environment = options.environment
        let background = Queues()
        let client = Client(options, folder: support.appendingPathComponent("moblog", isDirectory: true), time: Clocks(), background: background, transport: transport, say: say) { install in
            // For each file: the language and the time zone can change while the app runs.
            let system = ProcessInfo.processInfo.operatingSystemVersion
            return Resource(
                appId: Bundle.main.bundleIdentifier ?? "",
                appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
                environment: environment,
                installId: install,
                osVersion: "\(system.majorVersion).\(system.minorVersion)" + (system.patchVersion > 0 ? ".\(system.patchVersion)" : ""),
                model: model,
                manufacturer: "Apple",
                locale: Locale.current.identifier(.bcp47).components(separatedBy: "-u-")[0], // not the calendar and the like
                timezone: TimeZone.current.identifier,
                sdkName: name,
                sdkVersion: version
            )
        }
        background.write { watchNetwork(client) } // before any event is written
        if options.captureCrashes { watchExceptions(client) }
        #if os(iOS)
        watchScreen(client)
        // Of the app only: an extension runs for a moment, and may not be there again to be told.
        if options.captureCrashes && !isExtension { background.write { watchCrashes(client) } }
        #endif
        return client
    }

    private static let isExtension = Bundle.main.bundlePath.hasSuffix(".appex")

    private static let exceptions = Locked<(client: Client?, before: (@convention(c) (NSException) -> Void)?)>((nil, nil))

    /// Objective-C's. The handler that was there, such as another crash reporter's, is called after.
    private static func watchExceptions(_ client: Client) {
        exceptions.value = (client, NSGetUncaughtExceptionHandler())
        NSSetUncaughtExceptionHandler { exception in
            let (client, before) = AppleApp.exceptions.value
            client?.crash(exception.name.rawValue, exception.reason ?? exception.name.rawValue, exception.callStackReturnAddresses.map(\.uintValue))
            before?(exception)
        }
    }

    /// Such as "iPhone17,1", as Apple's crash reports have it.
    private static let model: String = {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    private static func watchNetwork(_ client: Client) {
        let monitor = NWPathMonitor()
        let first = DispatchSemaphore(value: 0)
        let before = Locked<(kind: Network, routers: [NWEndpoint])?>(nil)
        monitor.pathUpdateHandler = { path in
            let now = kind(path)
            client.network(now)
            // Another one, or one that works again. A change of its signal comes here too, so what is compared is what
            // another Wi-Fi has different: its routers.
            let routers = path.gateways
            let old = before.with { before in
                defer { before = (now, routers) }
                return before
            }
            if now != .offline && (now != old?.kind || routers != old?.routers) { client.online() }
            first.signal()
        }
        monitor.start(queue: DispatchQueue(label: "dev.moblog.network", qos: .utility))
        // For the events of the launch, which the writer's queue has next. It comes in a few milliseconds.
        _ = first.wait(timeout: .now() + .milliseconds(200))
        self.monitor.value = monitor
    }

    private static func kind(_ path: NWPath) -> Network {
        if path.status != .satisfied { return .offline }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return path.usesInterfaceType(.wiredEthernet) ? .ethernet : .other
    }

    /// It stops when nothing holds it.
    private static let monitor = Locked<NWPathMonitor?>(nil)

    #if os(iOS)
    /// Every other crash. iOS tells of it as soon as someone listens, at a later launch, once.
    private static func watchCrashes(_ client: Client) {
        let reports = Reports(client)
        MXMetricManager.shared.add(reports)
        self.reports.value = reports
    }

    private static let reports = Locked<Reports?>(nil)

    private final class Reports: NSObject, MXMetricManagerSubscriber, Sendable {
        private let client: Client

        init(_ client: Client) { self.client = client }

        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            func millis(_ date: Date) -> Int64 { Int64(min(max(date.timeIntervalSince1970 * 1_000, 0), Double(mostMillis))) }
            for payload in payloads { client.crashes(payload.jsonRepresentation(), from: millis(payload.timeStampBegin), to: millis(payload.timeStampEnd)) }
        }
    }

    /// Says when the app comes on screen and leaves it: all of its windows, as an iPad app can have several.
    private static func watchScreen(_ client: Client) {
        let screen = Screen(client)
        let center = NotificationCenter.default
        for name in [UIScene.willEnterForegroundNotification, UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in screen.shown(true) }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in screen.shown(false) }
        // Started late, when nobody tells it any more. In the App's init there is no application yet.
        DispatchQueue.main.async {
            if application?.applicationState == .active { screen.shown(true) }
        }
    }

    /// Nil in an app extension, for which `UIApplication.shared` doesn't even compile.
    @MainActor private static var application: UIApplication? {
        isExtension ? nil : (UIApplication.self as AnyObject).value(forKey: "sharedApplication") as? UIApplication
    }

    private final class Screen: Sendable {
        private let client: Client
        private let on = Locked(false)

        init(_ client: Client) { self.client = client }

        func shown(_ now: Bool) {
            let before = on.with { on in
                defer { on = now }
                return on
            }
            if now == before { return }
            if now { return client.screen(true) }
            // iOS stops an app about a second after it is left. This asks for as long as the sending takes; when it
            // takes too long, iOS says that it is over.
            let sent = DispatchSemaphore(value: 0)
            client.screen(false) { sent.signal() }
            ProcessInfo.processInfo.performExpiringActivity(withReason: "moblog sends the app's logs") { over in
                if over { sent.signal() } else { sent.wait() }
            }
        }
    }
    #endif
}
