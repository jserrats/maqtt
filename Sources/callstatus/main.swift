import Foundation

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

// Debug mode: watch the mic/camera and print state, without touching MQTT.
if CommandLine.arguments.contains("--probe") {
    log("probe mode: watching mic/camera (Ctrl-C to stop)")
    DeviceMonitor.dumpDiagnostics()
    let probe = DeviceMonitor { status in
        log("state: \(status.inCall ? "IN CALL" : "free")  app: \(status.app)")
    }
    probe.start()
    RunLoop.main.run()
}

// 1. Load configuration.
let config: Config
do {
    config = try Config.load()
} catch {
    die("callstatus: failed to load config: \(error)")
}

// 2. Connect to Home Assistant over MQTT and announce the sensor.
let ha = HomeAssistant(config: config)
do {
    try ha.connectAndAnnounce()
} catch {
    die("callstatus: MQTT connect failed: \(error)")
}
ha.enableAutoReconnect()
log("callstatus started for \(ha.hostname)")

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

RunLoop.main.run()
