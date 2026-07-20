import Foundation

/// Service configuration, loaded from a JSON file.
///
/// Only `mqtt.host` is strictly required; everything else has a sensible default so a
/// minimal config file just needs the broker connection details.
struct Config {
    struct MQTT {
        var host: String
        var port: Int
        var username: String?
        var password: String?
        var clientId: String?
    }

    var mqtt: MQTT
    /// Root namespace for state/availability topics. The Mac's hostname slug is appended.
    var topicPrefix: String
    /// Home Assistant MQTT discovery prefix (matches HA's `mqtt:` integration setting).
    var discoveryPrefix: String
    /// Entity name shown within the HA device.
    var sensorName: String
    /// HA binary_sensor device_class (e.g. "running", "sound", "occupancy").
    var deviceClass: String

    /// Loads config from `$CALLSTATUS_CONFIG` or `~/.config/callstatus/config.json`.
    static func load() throws -> Config {
        let path = ProcessInfo.processInfo.environment["CALLSTATUS_CONFIG"]
            ?? (NSString(string: "~/.config/callstatus/config.json").expandingTildeInPath)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(Config.self, from: data)
    }
}

// Manual Codable so unspecified fields fall back to defaults.
extension Config: Decodable {
    enum CodingKeys: String, CodingKey {
        case mqtt, topicPrefix, discoveryPrefix, sensorName, deviceClass
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mqtt = try c.decode(MQTT.self, forKey: .mqtt)
        topicPrefix = (try c.decodeIfPresent(String.self, forKey: .topicPrefix)) ?? "mac"
        discoveryPrefix = (try c.decodeIfPresent(String.self, forKey: .discoveryPrefix)) ?? "homeassistant"
        sensorName = (try c.decodeIfPresent(String.self, forKey: .sensorName)) ?? "Work Call"
        deviceClass = (try c.decodeIfPresent(String.self, forKey: .deviceClass)) ?? "running"
    }
}

extension Config.MQTT: Decodable {
    enum CodingKeys: String, CodingKey {
        case host, port, username, password, clientId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = (try c.decodeIfPresent(Int.self, forKey: .port)) ?? 1883
        username = try c.decodeIfPresent(String.self, forKey: .username)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        clientId = try c.decodeIfPresent(String.self, forKey: .clientId)
    }
}

/// The Mac's friendly computer name (falls back to the network hostname).
func macHostname() -> String {
    if let name = Host.current().localizedName, !name.isEmpty {
        return name
    }
    let h = ProcessInfo.processInfo.hostName
    if h.hasSuffix(".local") {
        return String(h.dropLast(".local".count))
    }
    return h
}

/// Lowercase, MQTT/HA-safe slug: only [a-z0-9_], collapsed, trimmed.
func slugify(_ s: String) -> String {
    var out = ""
    for ch in s.lowercased() {
        if ch.isLetter || ch.isNumber {
            out.append(ch)
        } else if out.last != "_" {
            out.append("_")
        }
    }
    while out.hasPrefix("_") { out.removeFirst() }
    while out.hasSuffix("_") { out.removeLast() }
    return out.isEmpty ? "mac" : out
}
