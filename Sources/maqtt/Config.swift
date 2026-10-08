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

    /// Home Assistant HTTP API access, used to fetch notification images given as
    /// HA-relative paths (e.g. `/api/camera_proxy/camera.front_door`).
    struct HomeAssistantAPI {
        var url: URL?
        var token: String?
    }

    var mqtt: MQTT
    var homeassistant: HomeAssistantAPI
    /// Root namespace for state/availability topics. The Mac's hostname slug is appended.
    var topicPrefix: String
    /// Home Assistant MQTT discovery prefix (matches HA's `mqtt:` integration setting).
    var discoveryPrefix: String
    /// Entity name shown within the HA device.
    var sensorName: String
    /// HA binary_sensor device_class (e.g. "running", "sound", "occupancy").
    var deviceClass: String
    /// Name of the HA notify entity within the device.
    var notifyName: String

    /// Loads config from `$MAQTT_CONFIG` or `~/.config/maqtt/config.json`.
    static func load() throws -> Config {
        let path = ProcessInfo.processInfo.environment["MAQTT_CONFIG"]
            ?? (NSString(string: "~/.config/maqtt/config.json").expandingTildeInPath)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(Config.self, from: data)
    }
}

// Manual Codable so unspecified fields fall back to defaults.
extension Config: Decodable {
    enum CodingKeys: String, CodingKey {
        case mqtt, homeassistant, topicPrefix, discoveryPrefix, sensorName, deviceClass, notifyName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mqtt = try c.decode(MQTT.self, forKey: .mqtt)
        homeassistant = (try c.decodeIfPresent(HomeAssistantAPI.self, forKey: .homeassistant))
            ?? HomeAssistantAPI(url: nil, token: nil)
        topicPrefix = (try c.decodeIfPresent(String.self, forKey: .topicPrefix)) ?? "maqtt"
        discoveryPrefix = (try c.decodeIfPresent(String.self, forKey: .discoveryPrefix)) ?? "homeassistant"
        sensorName = (try c.decodeIfPresent(String.self, forKey: .sensorName)) ?? "Work Call"
        deviceClass = (try c.decodeIfPresent(String.self, forKey: .deviceClass)) ?? "running"
        notifyName = (try c.decodeIfPresent(String.self, forKey: .notifyName)) ?? "Desktop"
    }
}

extension Config.HomeAssistantAPI: Decodable {
    enum CodingKeys: String, CodingKey {
        case url, token
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url).flatMap { URL(string: $0) }
        token = try c.decodeIfPresent(String.self, forKey: .token)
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
