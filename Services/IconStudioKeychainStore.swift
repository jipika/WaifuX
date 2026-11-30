import CryptoKit
import Foundation
import Security

// MARK: - macOSicons Keychain 多 Key 存储

enum IconStudioKeychainError: LocalizedError {
    case emptyKey
    case duplicateKey
    case encodingFailed
    case osStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyKey:
            return t("iconStudio.error.emptyApiKey")
        case .duplicateKey:
            return t("iconStudio.error.duplicateApiKey")
        case .encodingFailed:
            return t("iconStudio.error.keychainEncoding")
        case .osStatus(let status):
            return SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error (\(status))"
        }
    }
}

/// 仅本机钥匙串存储 macOSicons API Key 列表（不同步到云端或明文日志）。
final class IconStudioKeychainStore: @unchecked Sendable {
    static let shared = IconStudioKeychainStore()

    private let service: String
    private let account: String
    private let lock = NSLock()
    private var cachedKeys: [String]?

    init(service: String = "com.waifux.macosicons", account: String = "api_keys_v1") {
        self.service = service
        self.account = account
    }

    func loadKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKeys { return cachedKeys }
        let keys = readFromKeychainLocked()
        cachedKeys = keys
        return keys
    }

    func saveKeys(_ keys: [String]) throws {
        let cleaned = Self.deduplicatedNormalized(keys)
        lock.lock()
        defer { lock.unlock() }
        try writeToKeychainLocked(cleaned)
        cachedKeys = cleaned
    }

    func addKey(_ rawKey: String) throws {
        guard let normalized = Self.normalizedKey(rawKey) else {
            throw IconStudioKeychainError.emptyKey
        }
        var current = loadKeys()
        guard !current.contains(normalized) else {
            throw IconStudioKeychainError.duplicateKey
        }
        current.append(normalized)
        try saveKeys(current)
    }

    func removeKey(_ rawKey: String) throws {
        guard let normalized = Self.normalizedKey(rawKey) else { return }
        var current = loadKeys()
        current.removeAll { $0 == normalized }
        try saveKeys(current)
    }

    static func normalizedKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func maskedKey(_ key: String) -> String {
        guard key.count > 8 else { return String(repeating: "•", count: max(4, key.count)) }
        let prefix = key.prefix(4)
        let suffix = key.suffix(4)
        return "\(prefix)••••\(suffix)"
    }

    private static func deduplicatedNormalized(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in keys {
            guard let clean = normalizedKey(raw), seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func readFromKeychainLocked() -> [String] {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return []
        }
        if let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return Self.deduplicatedNormalized(decoded)
        }
        if let legacyString = String(data: data, encoding: .utf8),
           let single = Self.normalizedKey(legacyString) {
            return [single]
        }
        return []
    }

    private func writeToKeychainLocked(_ keys: [String]) throws {
        if keys.isEmpty {
            let status = SecItemDelete(baseQuery() as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw IconStudioKeychainError.osStatus(status)
            }
            return
        }

        guard let data = try? JSONEncoder().encode(keys) else {
            throw IconStudioKeychainError.encodingFailed
        }

        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw IconStudioKeychainError.osStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw IconStudioKeychainError.osStatus(updateStatus)
        }
    }
}

// MARK: - API 月度配额追踪与多 Key 轮换

enum IconStudioQuotaError: LocalizedError {
    case apiKeyMissing
    case quotaExhausted(used: Int, limit: Int)

    var errorDescription: String? {
        switch self {
        case .apiKeyMissing:
            return t("iconStudio.error.apiKeyMissing")
        case .quotaExhausted(let used, let limit):
            return String(format: t("iconStudio.error.quotaExhausted"), used, limit)
        }
    }
}

final class IconStudioAPIQuotaTracker: @unchecked Sendable {
    static let shared = IconStudioAPIQuotaTracker()

    private let countsKey = "icon_studio_api_counts_v1"
    private let resetMonthKey = "icon_studio_api_reset_month_v1"
    private let monthlyLimitKey = "icon_studio_api_monthly_limit_v1"
    private let rotationIndexKey = "icon_studio_api_rotation_index_v1"

    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = WaifuXPreferences.shared) {
        self.defaults = defaults
    }

    var perKeyMonthlyLimit: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            let stored = defaults.integer(forKey: monthlyLimitKey)
            return stored > 0 ? stored : 50
        }
        set {
            lock.lock()
            defaults.set(max(1, newValue), forKey: monthlyLimitKey)
            lock.unlock()
        }
    }

    func snapshot(keys: [String], now: Date = Date()) -> IconAPIQuotaSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let counts = normalizedCountsLocked(now: now)
        let perKey = max(1, defaults.integer(forKey: monthlyLimitKey) > 0 ? defaults.integer(forKey: monthlyLimitKey) : 50)
        let used = keys.reduce(0) { $0 + counts[Self.keyDigest($1), default: 0] }
        return IconAPIQuotaSnapshot(
            configuredKeyCount: keys.count,
            usedThisMonth: used,
            monthlyLimitTotal: keys.count * perKey
        )
    }

    func pickAuthorizedKey(
        from keys: [String],
        excluding exhaustedKeys: Set<String> = [],
        now: Date = Date()
    ) throws -> String {
        guard !keys.isEmpty else {
            throw IconStudioQuotaError.apiKeyMissing
        }
        lock.lock()
        defer { lock.unlock() }
        let counts = normalizedCountsLocked(now: now)
        let perKey = max(1, defaults.integer(forKey: monthlyLimitKey) > 0 ? defaults.integer(forKey: monthlyLimitKey) : 50)
        let startIndex = abs(defaults.integer(forKey: rotationIndexKey)) % keys.count
        let ordered = Array(keys[startIndex...]) + Array(keys[..<startIndex])

        let candidates = ordered.filter { !exhaustedKeys.contains($0) }
        guard !candidates.isEmpty else {
            let totalUsed = keys.reduce(0) { $0 + counts[Self.keyDigest($1), default: 0] }
            throw IconStudioQuotaError.quotaExhausted(used: totalUsed, limit: keys.count * perKey)
        }

        if let available = candidates.first(where: { counts[Self.keyDigest($0), default: 0] < perKey }) {
            return available
        }

        let totalUsed = keys.reduce(0) { $0 + counts[Self.keyDigest($1), default: 0] }
        throw IconStudioQuotaError.quotaExhausted(used: totalUsed, limit: keys.count * perKey)
    }

    func recordRequest(for key: String, keysCount: Int, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        var counts = normalizedCountsLocked(now: now)
        let digest = Self.keyDigest(key)
        counts[digest, default: 0] += 1
        defaults.set(counts, forKey: countsKey)
        if keysCount > 1 {
            let next = (defaults.integer(forKey: rotationIndexKey) + 1) % keysCount
            defaults.set(next, forKey: rotationIndexKey)
        }
    }

    func resetUsage(now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: countsKey)
        defaults.set(Self.monthIdentifier(for: now), forKey: resetMonthKey)
    }

    private func normalizedCountsLocked(now: Date) -> [String: Int] {
        let currentMonth = Self.monthIdentifier(for: now)
        let savedMonth = defaults.string(forKey: resetMonthKey)
        if savedMonth != currentMonth {
            defaults.removeObject(forKey: countsKey)
            defaults.set(currentMonth, forKey: resetMonthKey)
            return [:]
        }
        return defaults.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
    }

    static func keyDigest(_ key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func monthIdentifier(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
    }
}
