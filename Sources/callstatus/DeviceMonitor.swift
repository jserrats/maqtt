import Foundation
import CoreAudio
import CoreMediaIO
import AppKit

/// The current call state: whether any app is using the mic/camera, and which app.
struct CallStatus: Equatable {
    var inCall: Bool
    /// Human-facing app name(s). "None" when idle; "Camera" when the camera is in use by
    /// an app we can't name; "Unknown" when the mic is in use but the app can't be named.
    var app: String
}

/// Watches the microphone and camera and reports whether *any* app is using either one,
/// plus the name of the app responsible.
///
/// - **Microphone:** uses the per-process CoreAudio API
///   (`kAudioProcessPropertyIsRunningInput`) — it reports whether an actual process is
///   capturing input, which is immune to the "device always reports running" firmware
///   quirk of some USB audio gadgets. The process's PID/bundle id give us the app name.
/// - **Camera:** uses CoreMediaIO's `kCMIODevicePropertyDeviceIsRunningSomewhere`. There
///   is no public per-app camera API, so camera-only usage is reported as "Camera".
///
/// Both are property reads (never captures), so the service triggers no TCC permission
/// prompt. Detection is event-driven: listeners fire when a process/camera starts or
/// stops, and each callback recomputes the state, invoking `onChange` only on changes.
final class DeviceMonitor {
    /// Safety-net reconcile interval. Listeners give instant response; this guarantees the
    /// state converges even when a "stopped" notification is missed — as happens when
    /// Chrome releases the mic/camera via its helper processes.
    private static let reconcileInterval: TimeInterval = 2

    private let queue = DispatchQueue(label: "com.jserrats.callstatus.monitor")
    private var listenedProcesses = Set<AudioObjectID>()
    private var listenedCameras = Set<CMIOObjectID>()
    private var lastStatus: CallStatus?
    private var reconcileTimer: DispatchSourceTimer?
    private let onChange: (CallStatus) -> Void

    init(onChange: @escaping (CallStatus) -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            registerSystemListeners()
            refreshProcessListeners()
            refreshCameraListeners()
            recompute(force: true)
            startReconcileTimer()
        }
    }

    /// Periodically re-reads device state as a backstop against missed listener callbacks.
    private func startReconcileTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.reconcileInterval, repeating: Self.reconcileInterval)
        timer.setEventHandler { [weak self] in self?.recompute() }
        timer.resume()
        reconcileTimer = timer
    }

    // MARK: - Listener registration

    private func registerSystemListeners() {
        var procAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &procAddr, queue) { [self] _, _ in
                refreshProcessListeners()
                recompute()
            }

        var cameraAddr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectAddPropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject), &cameraAddr, queue) { [self] _, _ in
                refreshCameraListeners()
                recompute()
            }
    }

    /// Adds an is-running-input listener to any newly-seen audio process object.
    private func refreshProcessListeners() {
        for id in allAudioProcesses() where !listenedProcesses.contains(id) {
            listenedProcesses.insert(id)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(id, &addr, queue) { [self] _, _ in
                recompute()
            }
        }
    }

    /// Adds an is-running listener to any newly-seen camera device.
    private func refreshCameraListeners() {
        for id in allCameraDevices() where !listenedCameras.contains(id) {
            listenedCameras.insert(id)
            var addr = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            CMIOObjectAddPropertyListenerBlock(id, &addr, queue) { [self] _, _ in
                recompute()
            }
        }
    }

    // MARK: - State

    private func recompute(force: Bool = false) {
        let micProcs = allAudioProcesses().filter { processIsRunningInput($0) }
        let micActive = !micProcs.isEmpty
        let micApps = uniqueSorted(micProcs.compactMap { processAppName($0) })
        let cam = allCameraDevices().contains { cameraDeviceIsRunning($0) }

        let inCall = micActive || cam
        let app: String
        if !micApps.isEmpty {
            app = micApps.joined(separator: ", ")
        } else if micActive {
            app = "Unknown"
        } else if cam {
            app = "Camera"
        } else {
            app = "None"
        }

        let status = CallStatus(inCall: inCall, app: app)
        if force || status != lastStatus {
            lastStatus = status
            onChange(status)
        }
    }

    /// Prints processes currently capturing input (with app names) and every camera's
    /// running state, to help diagnose false positives. Used by `--probe`.
    static func dumpDiagnostics() {
        log("--- audio input (processes capturing mic) ---")
        let capturing = allAudioProcesses().filter { processIsRunningInput($0) }
        if capturing.isEmpty {
            log("  (none)")
        } else {
            for id in capturing {
                log("  [CAPTURING] \(processAppName(id) ?? "Unknown")  (\(processBundleID(id)))")
            }
        }
        log("--- camera devices ---")
        for id in allCameraDevices() {
            log("  [\(cameraDeviceIsRunning(id) ? "RUNNING" : "idle   ")] \(cameraDeviceName(id))")
        }
        log("---------------------------------------------")
    }
}

private func uniqueSorted(_ arr: [String]) -> [String] {
    Array(Set(arr)).sorted()
}

// MARK: - CoreAudio process helpers

private func allAudioProcesses() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    guard count > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

private func processIsRunningInput(_ id: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return false }
    return value != 0
}

private func processPID(_ id: AudioObjectID) -> pid_t {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyPID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &pid) == noErr else { return -1 }
    return pid
}

private func processBundleID(_ id: AudioObjectID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var name: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr else { return "?" }
    let s = name as String
    return s.isEmpty ? "(unknown)" : s
}

/// Best-effort friendly app name for an audio process: the running app's localized name,
/// else its bundle id, else nil.
private func processAppName(_ id: AudioObjectID) -> String? {
    let pid = processPID(id)
    if pid > 0, let app = NSRunningApplication(processIdentifier: pid) {
        if let name = app.localizedName, !name.isEmpty { return name }
        if let bundle = app.bundleIdentifier, !bundle.isEmpty { return bundle }
    }
    let bundle = processBundleID(id)
    return (bundle == "(unknown)" || bundle == "?") ? nil : bundle
}

// MARK: - CoreMediaIO helpers

private func allCameraDevices() -> [CMIOObjectID] {
    var addr = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(
        CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<CMIOObjectID>.size
    guard count > 0 else { return [] }
    var ids = [CMIOObjectID](repeating: 0, count: count)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(
        CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
    return ids
}

private func cameraDeviceIsRunning(_ id: CMIOObjectID) -> Bool {
    var addr = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var value: UInt32 = 0
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(
        id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == noErr else { return false }
    return value != 0
}

private func cameraDeviceName(_ id: CMIOObjectID) -> String {
    var addr = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var name: CFString = "" as CFString
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(
        id, &addr, 0, nil, UInt32(MemoryLayout<CFString>.size), &used, &name) == noErr else { return "?" }
    return name as String
}
