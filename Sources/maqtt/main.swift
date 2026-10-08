import Foundation
import AppKit

/// Timestamped log line to stdout (launchd redirects this to the log file).
func log(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

private func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Runs the AppKit event loop as a background (no Dock icon) app, so notification clicks
/// are delivered to the `Notifier`.
private func runApp() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}

let args = CommandLine.arguments

// Debug mode: watch the mic/camera and print state, without touching MQTT.
if args.contains("--probe") {
    log("probe mode: watching mic/camera (Ctrl-C to stop)")
    DeviceMonitor.dumpDiagnostics()
    let probe = DeviceMonitor { status in
        log("state: \(status.inCall ? "IN CALL" : "free")  app: \(status.app)")
    }
    probe.start()
    RunLoop.main.run()
}

// Debug mode: show a notification from a JSON payload, without touching MQTT. The config
// is optional (only used to fetch HA-relative images). Stays running so clicks on the
// notification can be handled.
if let i = args.firstIndex(of: "--notify") {
    guard args.indices.contains(i + 1),
          let n = DesktopNotification.parse(Data(args[i + 1].utf8)) else {
        die("usage: maqtt --notify '<json payload or message>'")
    }
    let api = (try? Config.load())?.homeassistant ?? Config.HomeAssistantAPI(url: nil, token: nil)
    let testNotifier = Notifier(api: api)
    testNotifier.start()
    log("posting test notification (Ctrl-C to stop)")
    testNotifier.post(n)
    runApp()
}

// 1. Load configuration.
let config: Config
do {
    config = try Config.load()
} catch {
    die("maqtt: failed to load config: \(error)")
}

let notifier = Notifier(api: config.homeassistant)
notifier.start()

// 2. Connect to Home Assistant over MQTT, announce the entities and listen for
//    notifications.
let ha = HomeAssistant(config: config) { payload in
    guard let n = DesktopNotification.parse(payload) else { return }
    log("notification: \(n.title ?? "-"): \(n.message)")
    notifier.post(n)
}
do {
    try ha.connectAndAnnounce()
} catch {
    die("maqtt: MQTT connect failed: \(error)")
}
ha.enableAutoReconnect()
log("maqtt started for \(ha.hostname)")

// 3. Start watching the mic/camera; publish on every transition.
let monitor = DeviceMonitor { status in
    ha.publishStatus(status)
    log("state: \(status.inCall ? "IN CALL" : "free")  app: \(status.app)")
}
monitor.start()

// 4. Clean shutdown on SIGTERM (launchd sends this on stop/logout).
signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler {
    log("shutting down")
    ha.shutdown()
    exit(0)
}
termSource.resume()

runApp()
