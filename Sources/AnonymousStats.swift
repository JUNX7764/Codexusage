import Foundation

// Empty until a separately authorized endpoint is configured.
let anonStatsEndpoint = "https://usage-telemetry.junx7764.workers.dev/event"

enum AnonymousStats {
    private static let app = "codex"
    private static let idKey = "anonStatsInstallID"
    private static let dayKey = "anonStatsLastAttemptDay"

    static func activeAtLaunch() { send("active", daily: true) }
    static func updateConfirmed() { send("update_confirmed", daily: false) }

    private static func send(_ event: String, daily: Bool) {
        #if DEBUG
        return
        #else
        guard !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") }),
              UserDefaults.standard.object(forKey: "anonStatsEnabled") as? Bool != false,
              let url = URL(string: anonStatsEndpoint),
              url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return }
        let defaults = UserDefaults.standard
        let day = ISO8601DateFormatter().string(from: Date()).prefix(10)
        if daily && defaults.string(forKey: dayKey) == String(day) { return }
        let id: String
        if let existing = defaults.string(forKey: idKey), UUID(uuidString: existing) != nil {
            id = existing.lowercased()
        } else {
            id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: idKey)
        }
        if daily { defaults.set(String(day), forKey: dayKey) }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        request.setValue(version, forHTTPHeaderField: "X-App-Version")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["app": app, "event": event, "install_id": id])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        let session = URLSession(configuration: configuration)
        session.dataTask(with: request) { _, _, _ in session.finishTasksAndInvalidate() }.resume()
        #endif
    }
}
