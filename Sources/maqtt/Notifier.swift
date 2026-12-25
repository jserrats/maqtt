import Foundation
import AppKit
import UserNotifications

/// A notification sent from Home Assistant to the notify topic.
///
/// The payload is JSON; only `message` is required:
///
///     {
///       "title": "Doorbell",
///       "message": "Someone is at the door",
///       "url": "https://ha.local/dashboard-cameras",
///       "image": "/api/camera_proxy/camera.front_door",
///       "actions": [{"title": "Open camera", "url": "https://ha.local/..."}],
///       "timeout": 300
///     }
///
/// A non-JSON payload is shown as-is, as the message.
struct DesktopNotification: Decodable {
    struct Action: Decodable {
        var title: String
        var url: String
    }

    var message: String
    var title: String?
    var subtitle: String?
    /// Opened when the notification itself is clicked.
    var url: String?
    /// HA-relative path (fetched with the configured HA URL + token) or absolute URL.
    var image: String?
    /// Buttons, each opening a URL.
    var actions: [Action]?
    /// Seconds after which the notification is removed from Notification Center.
    var timeout: TimeInterval?

    static func parse(_ data: Data) -> DesktopNotification? {
        if let n = try? JSONDecoder().decode(DesktopNotification.self, from: data) {
            return n
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : DesktopNotification(message: text)
    }
}

/// Shows `DesktopNotification`s through the macOS notification center and opens their
/// links when clicked.
///
/// `UNUserNotificationCenter` only works from an app bundle, so this needs maqtt to run
/// as `maqtt.app` (which `install.sh` builds); from a bare binary notifications are
/// disabled with a warning.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private static let imageTimeout: TimeInterval = 10

    private let api: Config.HomeAssistantAPI
    private let center: UNUserNotificationCenter?
    /// Every category registered so far; `setNotificationCategories` replaces the whole
    /// set, so new ones are added to this and the lot re-registered. Main-thread only.
    private var categories = Set<UNNotificationCategory>()

    init(api: Config.HomeAssistantAPI) {
        self.api = api
        self.center = Bundle.main.bundleIdentifier != nil ? .current() : nil
        super.init()
    }

    func start() {
        guard let center else {
            log("notifications disabled: not running from maqtt.app")
            return
        }
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Once the prompt has been answered (or dismissed) macOS won't ask again, and
            // reports a denial as UNError.notificationsNotAllowed.
            if granted { return }
            if let error, (error as? UNError)?.code != .notificationsNotAllowed {
                log("notification authorization failed: \(error)")
            } else {
                log("notifications are not allowed; enable maqtt in System Settings › Notifications")
            }
        }
    }

    func post(_ notification: DesktopNotification) {
        guard center != nil else { return }
        Task { await deliver(notification) }
    }

    // MARK: - Delivery

    private func deliver(_ n: DesktopNotification) async {
        let content = UNMutableNotificationContent()
        content.title = n.title ?? "Home Assistant"
        if let subtitle = n.subtitle { content.subtitle = subtitle }
        content.body = n.message
        content.sound = .default

        let actions = n.actions ?? []
        content.userInfo = [
            "url": n.url ?? "",
            "actions": actions.map(\.url),
        ]
        if !actions.isEmpty {
            content.categoryIdentifier = await registerCategory(for: actions)
        }

        if let image = n.image {
            do {
                let file = try await downloadImage(image)
                content.attachments = [try UNNotificationAttachment(identifier: "image", url: file)]
            } catch {
                log("notification image '\(image)' failed: \(error)")
            }
        }

        let id = UUID().uuidString
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        do {
            try await center?.add(request)
        } catch {
            log("failed to post notification: \(error)")
            return
        }

        if let timeout = n.timeout, timeout > 0 {
            try? await Task.sleep(for: .seconds(timeout))
            center?.removeDeliveredNotifications(withIdentifiers: [id])
        }
    }

    /// Registers (once) a category with one button per action, returning its identifier.
    @MainActor
    private func registerCategory(for actions: [DesktopNotification.Action]) -> String {
        let id = "maqtt." + actions.map(\.title).joined(separator: "|")
        if !categories.contains(where: { $0.identifier == id }) {
            let buttons = actions.enumerated().map { i, action in
                UNNotificationAction(identifier: "action_\(i)", title: action.title, options: [.foreground])
            }
            categories.insert(UNNotificationCategory(
                identifier: id, actions: buttons, intentIdentifiers: [], options: []))
            center?.setNotificationCategories(categories)
        }
        return id
    }

    // MARK: - Images

    private enum ImageError: Error, CustomStringConvertible {
        case noHomeAssistantURL
        case invalidURL
        case badResponse(Int)

        var description: String {
            switch self {
            case .noHomeAssistantURL: "relative image path but homeassistant.url is not configured"
            case .invalidURL: "invalid image URL"
            case .badResponse(let code): "HTTP \(code)"
            }
        }
    }

    /// Fetches the image to a temp file (with an extension, which attachments require).
    private func downloadImage(_ source: String) async throws -> URL {
        let url = try resolveImageURL(source)
        var request = URLRequest(url: url, timeoutInterval: Self.imageTimeout)
        if let token = api.token, let base = api.url,
           url.host == base.host, url.port == base.port {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ImageError.badResponse(status) }

        let ext = imageExtension(mimeType: response.mimeType, url: url)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("maqtt-\(UUID().uuidString).\(ext)")
        try data.write(to: file)
        return file
    }

    /// `/api/...` paths are resolved against the configured HA URL; anything else must be
    /// an absolute http(s) URL.
    private func resolveImageURL(_ source: String) throws -> URL {
        if source.hasPrefix("/") {
            guard let base = api.url else { throw ImageError.noHomeAssistantURL }
            var root = base.absoluteString
            while root.hasSuffix("/") { root.removeLast() }
            guard let url = URL(string: root + source) else { throw ImageError.invalidURL }
            return url
        }
        guard let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased()) else {
            throw ImageError.invalidURL
        }
        return url
    }

    private func imageExtension(mimeType: String?, url: URL) -> String {
        switch mimeType {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/jpeg", "image/jpg": return "jpg"
        default:
            let ext = url.pathExtension.lowercased()
            return ["png", "gif", "jpg", "jpeg"].contains(ext) ? ext : "jpg"
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let id = response.actionIdentifier
        var link: String?
        if id == UNNotificationDefaultActionIdentifier {
            link = info["url"] as? String
        } else if id.hasPrefix("action_"), let i = Int(id.dropFirst("action_".count)),
                  let urls = info["actions"] as? [String], urls.indices.contains(i) {
            link = urls[i]
        }
        if let link, !link.isEmpty, let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }
}
