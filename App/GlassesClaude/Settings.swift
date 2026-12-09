import GlassesCore
import Foundation
import Observation
import Security

/// Relay address and mode live in UserDefaults; the relay token lives in the Keychain, never in source.
@Observable
@MainActor
final class AppSettings {
    var relayURL: String {
        didSet { UserDefaults.standard.set(relayURL, forKey: "relayURL") }
    }
    var mode: AskModeChoice {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode") }
    }
    var token: String {
        didSet { Keychain.set(token, account: "relayToken") }
    }

    init() {
        relayURL = UserDefaults.standard.string(forKey: "relayURL") ?? "https://your-pc.your-tailnet.ts.net"
        mode = AskModeChoice(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .voice
        token = Keychain.get(account: "relayToken") ?? ""
    }

    var relayConfig: RelayConfig? {
        guard let url = URL(string: relayURL.trimmingCharacters(in: .whitespaces)), url.host != nil else { return nil }
        return RelayConfig(baseURL: url, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum AskModeChoice: String, CaseIterable, Identifiable {
    case voice, silent, whisper
    var id: String { rawValue }

    var label: String {
        switch self {
        case .voice: return "Voice"
        case .silent: return "Silent"
        case .whisper: return "Whisper"
        }
    }

    func askMode(question: String) -> AskMode {
        switch self {
        case .voice: return .voice
        case .silent: return .silent(question: question, whisper: false)
        case .whisper: return .silent(question: question, whisper: true)
        }
    }
}

enum Keychain {
    private static let service = "GlassesClaude"

    static func set(_ value: String, account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
