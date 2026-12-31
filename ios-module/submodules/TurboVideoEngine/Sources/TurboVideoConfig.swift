import Foundation
import Security
import SwiftSignalKit

public struct TurboVideoSettings: Equatable {
    public var isEnabled: Bool
    public var enableKoreaVPS: Bool
    public var edgeServerBaseURL: String
    public var maxLocalDiskCacheGB: Int
    public var ramWindowMB: Int
    public var parallelRangeConnections: Int
    public var enableChannelPrefetch: Bool
    public var enableWifiFullPreload: Bool
    public var showDebugHUD: Bool
    public var vpsConnectTimeoutSeconds: TimeInterval
    public var inlineAutoplayMaxDecoders: Int

    public static let `default` = TurboVideoSettings(
        isEnabled: true,
        enableKoreaVPS: true,
        edgeServerBaseURL: "",
        maxLocalDiskCacheGB: 20,
        ramWindowMB: 48,
        parallelRangeConnections: 6,
        enableChannelPrefetch: true,
        enableWifiFullPreload: true,
        showDebugHUD: true,
        vpsConnectTimeoutSeconds: 1.5,
        inlineAutoplayMaxDecoders: 2
    )

    public var maxLocalDiskCacheBytes: Int64 {
        return Int64(max(1, self.maxLocalDiskCacheGB)) * 1024 * 1024 * 1024
    }

    public var ramWindowBytes: Int {
        return max(16, self.ramWindowMB) * 1024 * 1024
    }
}

public final class TurboVideoConfigStore {
    public static let shared = TurboVideoConfigStore()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let suiteKey = "org.telegram.turboVideoEngine.settings.v1"
    private let keychainService = "org.telegram.turboVideoEngine.edgeAuth"
    private let keychainAccount = "koreaVpsBearerToken"

    private var cached: TurboVideoSettings
    private var cachedToken: String?
    private let promise: ValuePromise<TurboVideoSettings>

    public var settingsSignal: Signal<TurboVideoSettings, NoError> {
        return self.promise.get()
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded = TurboVideoConfigStore.loadSettings(from: defaults, key: "org.telegram.turboVideoEngine.settings.v1")
        self.cached = loaded
        self.promise = ValuePromise<TurboVideoSettings>(loaded, ignoreRepeated: true)
    }

    public var current: TurboVideoSettings {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cached
    }

    public func update(_ transform: (inout TurboVideoSettings) -> Void) {
        self.lock.lock()
        var next = self.cached
        transform(&next)
        next.parallelRangeConnections = max(1, min(8, next.parallelRangeConnections))
        next.maxLocalDiskCacheGB = max(2, min(100, next.maxLocalDiskCacheGB))
        next.ramWindowMB = max(16, min(128, next.ramWindowMB))
        next.inlineAutoplayMaxDecoders = max(1, min(4, next.inlineAutoplayMaxDecoders))
        self.cached = next
        TurboVideoConfigStore.saveSettings(next, to: self.defaults, key: self.suiteKey)
        self.lock.unlock()
        self.promise.set(next)
    }

    /// Cached in memory after first Keychain read so playback / HUD / router NEVER trigger
    /// repeated synchronous `securityd` XPC IPC on the main thread.
    public var edgeAuthToken: String {
        get {
            self.lock.lock()
            if let mem = self.cachedToken {
                self.lock.unlock()
                return mem
            }
            self.lock.unlock()

            let fromKeychain = self.readKeychainToken() ?? ""
            self.lock.lock()
            if self.cachedToken == nil {
                self.cachedToken = fromKeychain
            }
            let result = self.cachedToken ?? fromKeychain
            self.lock.unlock()
            return result
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.lock.lock()
            self.cachedToken = trimmed
            self.lock.unlock()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.writeKeychainToken(trimmed)
            }
        }
    }

    public var isEdgeConfigured: Bool {
        let s = self.current
        guard s.isEnabled && s.enableKoreaVPS && !s.edgeServerBaseURL.isEmpty else {
            return false
        }
        return !self.edgeAuthToken.isEmpty
    }

    // MARK: - Persistence

    private static func loadSettings(from defaults: UserDefaults, key: String) -> TurboVideoSettings {
        guard let dict = defaults.dictionary(forKey: key) else {
            return .default
        }
        var s = TurboVideoSettings.default
        if let v = dict["isEnabled"] as? Bool { s.isEnabled = v }
        if let v = dict["enableKoreaVPS"] as? Bool { s.enableKoreaVPS = v }
        if let v = dict["edgeServerBaseURL"] as? String, !v.isEmpty { s.edgeServerBaseURL = v }
        if let v = dict["maxLocalDiskCacheGB"] as? Int { s.maxLocalDiskCacheGB = v }
        if let v = dict["ramWindowMB"] as? Int { s.ramWindowMB = v }
        if let v = dict["parallelRangeConnections"] as? Int { s.parallelRangeConnections = v }
        if let v = dict["enableChannelPrefetch"] as? Bool { s.enableChannelPrefetch = v }
        if let v = dict["enableWifiFullPreload"] as? Bool { s.enableWifiFullPreload = v }
        if let v = dict["showDebugHUD"] as? Bool { s.showDebugHUD = v }
        if let v = dict["vpsConnectTimeoutSeconds"] as? Double { s.vpsConnectTimeoutSeconds = v }
        if let v = dict["inlineAutoplayMaxDecoders"] as? Int { s.inlineAutoplayMaxDecoders = v }
        return s
    }

    private static func saveSettings(_ s: TurboVideoSettings, to defaults: UserDefaults, key: String) {
        let dict: [String: Any] = [
            "isEnabled": s.isEnabled,
            "enableKoreaVPS": s.enableKoreaVPS,
            "edgeServerBaseURL": s.edgeServerBaseURL,
            "maxLocalDiskCacheGB": s.maxLocalDiskCacheGB,
            "ramWindowMB": s.ramWindowMB,
            "parallelRangeConnections": s.parallelRangeConnections,
            "enableChannelPrefetch": s.enableChannelPrefetch,
            "enableWifiFullPreload": s.enableWifiFullPreload,
            "showDebugHUD": s.showDebugHUD,
            "vpsConnectTimeoutSeconds": s.vpsConnectTimeoutSeconds,
            "inlineAutoplayMaxDecoders": s.inlineAutoplayMaxDecoders,
        ]
        defaults.set(dict, forKey: key)
    }

    // MARK: - Keychain Token Storage

    private func readKeychainToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.keychainService,
            kSecAttrAccount as String: self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func writeKeychainToken(_ token: String) {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.keychainService,
            kSecAttrAccount as String: self.keychainAccount,
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        guard !token.isEmpty, let data = token.data(using: .utf8) else {
            return
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.keychainService,
            kSecAttrAccount as String: self.keychainAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }
}
