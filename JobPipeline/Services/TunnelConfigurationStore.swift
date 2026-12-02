import Combine
import Foundation
import Security

@MainActor
final class TunnelConfigurationStore: ObservableObject {
    private struct StoredConfiguration: Codable {
        var tunnelID: String
    }

    enum ConfigurationError: LocalizedError {
        case invalidTunnelID
        case missingRuntimeAPIKey
        case applicationSupportUnavailable
        case persistenceVerificationFailed
        case keychain(OSStatus)

        var displayMessage: String {
            switch self {
            case .invalidTunnelID: String(localized: "tunnel.error.missingID")
            case .missingRuntimeAPIKey: String(localized: "tunnel.error.missingKey")
            case .applicationSupportUnavailable: String(localized: "tunnel.error.applicationSupport")
            case .persistenceVerificationFailed: String(localized: "tunnel.error.verify")
            case let .keychain(status):
                String(localized: "tunnel.error.keychain", defaultValue: "Could not access macOS Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)")")
            }
        }

        var errorDescription: String? {
            switch self {
            case .invalidTunnelID:
                return "请输入 Tunnel ID。"
            case .missingRuntimeAPIKey:
                return "请输入 Runtime API Key。"
            case .applicationSupportUnavailable:
                return "无法访问 JobPipeline 的应用支持目录。"
            case .persistenceVerificationFailed:
                return "Tunnel ID 保存后无法从本地配置文件重新读取。"
            case let .keychain(status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "无法访问 macOS Keychain：\(message)"
            }
        }
    }

    @Published private(set) var tunnelID = ""
    @Published private(set) var hasRuntimeAPIKey = false
    @Published private(set) var storageError: String?

    private let fileManager: FileManager
    private let configurationFile: URL?
    private let legacyConfigurationFile: URL?
    private let keychainService: String
    private let keychainAccount: String

    var isConfigured: Bool {
        !tunnelID.isEmpty && hasRuntimeAPIKey
    }

    init(
        fileManager: FileManager = .default,
        applicationSupportURL: URL? = nil,
        keychainService: String = "com.example.JobPipeline.secure-mcp-tunnel",
        keychainAccount: String = "runtime-api-key"
    ) {
        self.fileManager = fileManager
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        let applicationSupport = applicationSupportURL ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        self.configurationFile = applicationSupport?
            .appending(path: "com.example.JobPipeline", directoryHint: .isDirectory)
            .appending(path: "SecureMCP", directoryHint: .isDirectory)
            .appending(path: "tunnel-configuration.json")
        self.legacyConfigurationFile = applicationSupport?
            .appending(path: "JobPipeline", directoryHint: .isDirectory)
            .appending(path: "SecureMCP", directoryHint: .isDirectory)
            .appending(path: "tunnel-configuration.json")
        refresh()
    }

    func refresh() {
        storageError = nil
        do {
            tunnelID = try readConfiguration()?.tunnelID ?? ""
        } catch {
            tunnelID = ""
            storageError = "无法读取 Tunnel 配置：\(error.localizedDescription)"
        }

        let keychainStatus = keychainStatus()
        switch keychainStatus {
        case errSecSuccess:
            hasRuntimeAPIKey = true
        case errSecItemNotFound:
            hasRuntimeAPIKey = false
        default:
            hasRuntimeAPIKey = false
            storageError = ConfigurationError.keychain(keychainStatus).localizedDescription
        }
    }

    func save(tunnelID: String, runtimeAPIKey: String?) throws {
        let normalizedTunnelID = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTunnelID.isEmpty else { throw ConfigurationError.invalidTunnelID }
        guard hasRuntimeAPIKey || !(runtimeAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
            throw ConfigurationError.missingRuntimeAPIKey
        }

        if let runtimeAPIKey, !runtimeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try saveRuntimeAPIKey(runtimeAPIKey)
            hasRuntimeAPIKey = true
        }
        try writeConfiguration(StoredConfiguration(tunnelID: normalizedTunnelID))
        guard try readCanonicalConfiguration()?.tunnelID == normalizedTunnelID else {
            throw ConfigurationError.persistenceVerificationFailed
        }
        self.tunnelID = normalizedTunnelID
        storageError = nil
    }

    func updateRuntimeAPIKey(_ runtimeAPIKey: String) throws {
        guard !runtimeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigurationError.missingRuntimeAPIKey
        }
        try saveRuntimeAPIKey(runtimeAPIKey)
        hasRuntimeAPIKey = true
        storageError = nil
    }

    /// Returns the Keychain value only for constructing the child process environment.
    /// Callers must not log, persist, or expose this value to SwiftUI.
    func runtimeAPIKeyForRuntime() throws -> String {
        var query = keychainQuery()
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            if status == errSecItemNotFound { throw ConfigurationError.missingRuntimeAPIKey }
            throw ConfigurationError.keychain(status)
        }
        guard let data = result as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            throw ConfigurationError.missingRuntimeAPIKey
        }
        return key
    }

    func deleteConfiguration() throws {
        let status = SecItemDelete(keychainQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ConfigurationError.keychain(status)
        }

        let fileURL = try configurationFileURL()
        if fileManager.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            try fileManager.removeItem(at: fileURL)
        }
        if let legacyConfigurationFile, fileManager.fileExists(atPath: legacyConfigurationFile.path(percentEncoded: false)) {
            try fileManager.removeItem(at: legacyConfigurationFile)
        }
        tunnelID = ""
        hasRuntimeAPIKey = false
        storageError = nil
    }

    private func readConfiguration() throws -> StoredConfiguration? {
        if let canonical = try readCanonicalConfiguration() { return canonical }
        guard let legacyConfigurationFile,
              fileManager.fileExists(atPath: legacyConfigurationFile.path(percentEncoded: false))
        else {
            return nil
        }
        let legacy = try JSONDecoder().decode(StoredConfiguration.self, from: Data(contentsOf: legacyConfigurationFile))
        try writeConfiguration(legacy)
        return legacy
    }

    private func readCanonicalConfiguration() throws -> StoredConfiguration? {
        let fileURL = try configurationFileURL()
        guard fileManager.fileExists(atPath: fileURL.path(percentEncoded: false)) else { return nil }
        return try JSONDecoder().decode(StoredConfiguration.self, from: Data(contentsOf: fileURL))
    }

    private func writeConfiguration(_ configuration: StoredConfiguration) throws {
        let fileURL = try configurationFileURL()
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(configuration)
        try data.write(to: fileURL, options: .atomic)
    }

    private func configurationFileURL() throws -> URL {
        guard let configurationFile else { throw ConfigurationError.applicationSupportUnavailable }
        return configurationFile
    }

    private func keychainStatus() -> OSStatus {
        SecItemCopyMatching(keychainQuery() as CFDictionary, nil)
    }

    private func saveRuntimeAPIKey(_ value: String) throws {
        let data = Data(value.utf8)
        let query = keychainQuery()
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var item = query
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw ConfigurationError.keychain(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw ConfigurationError.keychain(updateStatus)
        }
    }

    private func keychainQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount
        ]
    }
}
