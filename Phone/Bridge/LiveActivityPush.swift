import CryptoKit
import Foundation

/// Updates the iPhone's Live Activity through Apple's push service, and starts a new one after iOS
/// ends the last (8 hours at most). Needs an APNs key from the developer account, set up in
/// `~/.switchboard/apns.json`: {"keyID": "…", "teamID": "…", "keyFile": "AuthKey_….p8"} (the key
/// file next to it). Without that file, the Live Activity only updates while the app is open.
final class LiveActivityPush {
    private struct Config: Decodable {
        var keyID: String
        var teamID: String
        var keyFile: String
    }

    private static let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".switchboard")
    /// Development-signed apps get their pushes from Apple's sandbox.
    private static let host = "https://api.sandbox.push.apple.com/3/device/"
    private static let topic = "com.lukefairbanks.switchboard.push-type.liveactivity"

    private let config: Config
    private let key: P256.Signing.PrivateKey
    private var jwt: (token: String, made: Date)?

    init?() {
        guard let data = try? Data(contentsOf: Self.folder.appendingPathComponent("apns.json")),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              let pem = try? String(contentsOf: Self.folder.appendingPathComponent(config.keyFile), encoding: .utf8),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { return nil }
        self.config = config
        self.key = key
    }

    enum Result: Equatable {
        case sent
        /// The activity ended or the token is no longer valid; stop sending to it.
        case gone
        case failed(String)
    }

    func update(_ state: ActivityState, to token: String, urgent: Bool) async -> Result {
        await send(["event": "update", "content-state": Self.object(state),
                    "stale-date": Int(Date().addingTimeInterval(15 * 60).timeIntervalSince1970)],
                   to: token, priority: urgent ? 10 : 5)
    }

    func start(_ state: ActivityState, mac: String, to token: String) async -> Result {
        await send(["event": "start", "content-state": Self.object(state),
                    "attributes-type": "AgentsActivityAttributes", "attributes": ["mac": mac],
                    "alert": ["title": "Switchboard", "body": "Watching your agents on \(mac)"],
                    "stale-date": Int(Date().addingTimeInterval(15 * 60).timeIntervalSince1970)],
                   to: token, priority: 10)
    }

    func end(_ state: ActivityState, to token: String) async -> Result {
        await send(["event": "end", "content-state": Self.object(state), "dismissal-date": Int(Date().timeIntervalSince1970)],
                   to: token, priority: 10)
    }

    private func send(_ aps: [String: Any], to token: String, priority: Int) async -> Result {
        var aps = aps
        aps["timestamp"] = Int(Date().timeIntervalSince1970)
        var request = URLRequest(url: URL(string: Self.host + token)!)
        request.httpMethod = "POST"
        request.setValue("bearer \(authorization())", forHTTPHeaderField: "authorization")
        request.setValue(Self.topic, forHTTPHeaderField: "apns-topic")
        request.setValue("liveactivity", forHTTPHeaderField: "apns-push-type")
        request.setValue("\(priority)", forHTTPHeaderField: "apns-priority")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["aps": aps])
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .failed("no answer from Apple") }
        if status == 200 { return .sent }
        let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String ?? "HTTP \(status)"
        return status == 410 || ["BadDeviceToken", "Unregistered", "ExpiredToken"].contains(reason) ? .gone : .failed(reason)
    }

    /// A signed token for Apple's push service. Apple wants a new one at most every 20 minutes and
    /// at least every hour.
    private func authorization() -> String {
        if let jwt, Date().timeIntervalSince(jwt.made) < 45 * 60 { return jwt.token }
        func encode(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let header = encode(try! JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": config.keyID]))
        let claims = encode(try! JSONSerialization.data(withJSONObject: ["iss": config.teamID, "iat": Int(Date().timeIntervalSince1970)]))
        let signature = encode(try! key.signature(for: Data("\(header).\(claims)".utf8)).rawRepresentation)
        let token = "\(header).\(claims).\(signature)"
        jwt = (token, Date())
        return token
    }

    private static func object(_ state: ActivityState) -> Any {
        (try? JSONSerialization.jsonObject(with: Wire.encoder.encode(state))) ?? [:]
    }
}
