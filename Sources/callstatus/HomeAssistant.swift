import Foundation
import MQTTNIO
import NIOCore
import NIOPosix

/// Publishes call state to Home Assistant over MQTT using the discovery protocol.
///
/// Two entities are announced under one device (named after the Mac's hostname):
///  - a `binary_sensor` — whether you're in a call (mic/camera in use);
///  - a `sensor` — the name of the app using the mic/camera.
///
/// On connect it publishes retained discovery configs (so HA auto-creates the entities)
/// and marks itself available. A Last Will marks the device unavailable if the Mac sleeps
/// or the process dies.
final class HomeAssistant {
    private let config: Config
    private let client: MQTTClient
    let hostname: String
    private let slug: String
    private(set) var lastStatus: CallStatus?

    private var stateTopic: String { "\(config.topicPrefix)/\(slug)/callstatus/state" }
    private var appTopic: String { "\(config.topicPrefix)/\(slug)/callstatus/app" }
    private var availabilityTopic: String { "\(config.topicPrefix)/\(slug)/callstatus/availability" }
    private var stateDiscoveryTopic: String { "\(config.discoveryPrefix)/binary_sensor/\(slug)_call/config" }
    private var appDiscoveryTopic: String { "\(config.discoveryPrefix)/sensor/\(slug)_call_app/config" }

    init(config: Config) {
        self.config = config
        self.hostname = macHostname()
        self.slug = slugify(hostname)
        let identifier = config.mqtt.clientId ?? "callstatus-\(slug)"
        self.client = MQTTClient(
            host: config.mqtt.host,
            port: config.mqtt.port,
            identifier: identifier,
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
            configuration: .init(
                userName: config.mqtt.username,
                password: config.mqtt.password
            )
        )
    }

    /// Connects (with LWT), then publishes availability + discovery configs.
    func connectAndAnnounce() throws {
        let will: (topicName: String, payload: ByteBuffer, qos: MQTTQoS, retain: Bool) =
            (availabilityTopic, ByteBuffer(string: "offline"), .atLeastOnce, true)
        _ = try client.connect(will: will).wait()
        publish(availabilityTopic, "online", retain: true)
        publish(stateDiscoveryTopic, stateDiscoveryPayload(), retain: true)
        publish(appDiscoveryTopic, appDiscoveryPayload(), retain: true)
    }

    /// Reconnects automatically if the broker connection drops.
    func enableAutoReconnect() {
        client.addCloseListener(named: "reconnect") { [weak self] _ in
            guard let self else { return }
            log("MQTT connection closed; reconnecting in 5s")
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                self.reconnect()
            }
        }
    }

    private func reconnect() {
        do {
            try connectAndAnnounce()
            if let status = lastStatus { publishStatus(status) }
            log("MQTT reconnected")
        } catch {
            log("MQTT reconnect failed: \(error); retrying in 5s")
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { self.reconnect() }
        }
    }

    func publishStatus(_ status: CallStatus) {
        lastStatus = status
        publish(stateTopic, status.inCall ? "ON" : "OFF", retain: true)
        publish(appTopic, status.app, retain: true)
    }

    /// Marks the device unavailable and tears down the connection.
    func shutdown() {
        publish(availabilityTopic, "offline", retain: true)
        try? client.disconnect().wait()
        try? client.syncShutdownGracefully()
    }

    // MARK: - Private

    private func publish(_ topic: String, _ payload: String, retain: Bool) {
        _ = client.publish(
            to: topic,
            payload: ByteBuffer(string: payload),
            qos: .atLeastOnce,
            retain: retain)
    }

    private var deviceDict: [String: Any] {
        [
            "identifiers": ["\(slug)_callstatus"],
            "name": hostname,
            "manufacturer": "Apple",
            "model": "Mac call status",
        ]
    }

    private func stateDiscoveryPayload() -> String {
        encode([
            "name": config.sensorName,
            "unique_id": "\(slug)_call",
            "device_class": config.deviceClass,
            "state_topic": stateTopic,
            "availability_topic": availabilityTopic,
            "payload_on": "ON",
            "payload_off": "OFF",
            "payload_available": "online",
            "payload_not_available": "offline",
            "device": deviceDict,
        ])
    }

    private func appDiscoveryPayload() -> String {
        encode([
            "name": "\(config.sensorName) App",
            "unique_id": "\(slug)_call_app",
            "state_topic": appTopic,
            "availability_topic": availabilityTopic,
            "payload_available": "online",
            "payload_not_available": "offline",
            "icon": "mdi:application",
            "device": deviceDict,
        ])
    }

    private func encode(_ dict: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
