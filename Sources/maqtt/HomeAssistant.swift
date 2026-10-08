import Foundation
import MQTTNIO
import NIOCore
import NIOPosix

/// Bridges the Mac and Home Assistant over MQTT using the discovery protocol.
///
/// Three entities are announced under one device (named after the Mac's hostname):
///  - a `binary_sensor` — whether you're in a call (mic/camera in use);
///  - a `sensor` — the name of the app using the mic/camera;
///  - a `notify` entity — messages sent to it show up as desktop notifications.
///
/// Richer notifications (links, action buttons, images) are sent by publishing a JSON
/// payload straight to the notify topic; see `DesktopNotification`.
///
/// On connect it publishes retained discovery configs (so HA auto-creates the entities),
/// subscribes to the notify topic and marks itself available. A Last Will marks the
/// device unavailable if the Mac sleeps or the process dies.
final class HomeAssistant {
    private let config: Config
    private let client: MQTTClient
    let hostname: String
    private let slug: String
    private(set) var lastStatus: CallStatus?
    private let onNotification: (Data) -> Void

    private var baseTopic: String { "\(config.topicPrefix)/\(slug)" }
    private var stateTopic: String { "\(baseTopic)/call/state" }
    private var appTopic: String { "\(baseTopic)/call/app" }
    private var availabilityTopic: String { "\(baseTopic)/availability" }
    var notifyTopic: String { "\(baseTopic)/notify" }
    private var stateDiscoveryTopic: String { "\(config.discoveryPrefix)/binary_sensor/\(slug)_maqtt_call/config" }
    private var appDiscoveryTopic: String { "\(config.discoveryPrefix)/sensor/\(slug)_maqtt_call_app/config" }
    private var notifyDiscoveryTopic: String { "\(config.discoveryPrefix)/notify/\(slug)_maqtt_notify/config" }

    init(config: Config, onNotification: @escaping (Data) -> Void) {
        self.config = config
        self.onNotification = onNotification
        self.hostname = macHostname()
        self.slug = slugify(hostname)
        let identifier = config.mqtt.clientId ?? "maqtt-\(slug)"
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
        client.addPublishListener(named: "notify") { [weak self] result in
            guard let self, case .success(let message) = result,
                  message.topicName == self.notifyTopic else { return }
            var buffer = message.payload
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            self.onNotification(Data(bytes))
        }
    }

    /// Connects (with LWT), publishes availability + discovery configs, and subscribes
    /// to the notify topic.
    func connectAndAnnounce() throws {
        let will: (topicName: String, payload: ByteBuffer, qos: MQTTQoS, retain: Bool) =
            (availabilityTopic, ByteBuffer(string: "offline"), .atLeastOnce, true)
        _ = try client.connect(will: will).wait()
        publish(availabilityTopic, "online", retain: true)
        publish(stateDiscoveryTopic, stateDiscoveryPayload(), retain: true)
        publish(appDiscoveryTopic, appDiscoveryPayload(), retain: true)
        publish(notifyDiscoveryTopic, notifyDiscoveryPayload(), retain: true)
        _ = try client.subscribe(to: [MQTTSubscribeInfo(topicFilter: notifyTopic, qos: .atLeastOnce)]).wait()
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
            "identifiers": ["\(slug)_maqtt"],
            "name": hostname,
            "manufacturer": "Apple",
            "model": "maqtt",
        ]
    }

    private var availabilityDict: [String: Any] {
        [
            "availability_topic": availabilityTopic,
            "payload_available": "online",
            "payload_not_available": "offline",
        ]
    }

    private func stateDiscoveryPayload() -> String {
        encode([
            "name": config.sensorName,
            "unique_id": "\(slug)_maqtt_call",
            "device_class": config.deviceClass,
            "state_topic": stateTopic,
            "payload_on": "ON",
            "payload_off": "OFF",
            "device": deviceDict,
        ].merging(availabilityDict) { a, _ in a })
    }

    private func appDiscoveryPayload() -> String {
        encode([
            "name": "\(config.sensorName) App",
            "unique_id": "\(slug)_maqtt_call_app",
            "state_topic": appTopic,
            "icon": "mdi:application",
            "device": deviceDict,
        ].merging(availabilityDict) { a, _ in a })
    }

    /// HA's MQTT notify entity only passes the message (as `value`) to the template, so
    /// it's wrapped as `{"message": ...}` to keep JSON-looking messages from being parsed.
    private func notifyDiscoveryPayload() -> String {
        encode([
            "name": config.notifyName,
            "unique_id": "\(slug)_maqtt_notify",
            "command_topic": notifyTopic,
            "command_template": "{{ {\"message\": value} | tojson }}",
            "icon": "mdi:message-badge",
            "device": deviceDict,
        ].merging(availabilityDict) { a, _ in a })
    }

    private func encode(_ dict: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
