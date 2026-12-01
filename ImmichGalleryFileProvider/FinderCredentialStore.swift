import Foundation
import Security

/// The extension's own keychain items, one per domain. Without a provisioning profile the app and the extension can't
/// share a keychain item, so the app hands the credential over through `FinderAccessService` and only the extension,
/// which created the item, can read it.
enum FinderCredentialStore {
    private static var service: String { (Bundle.main.bundleIdentifier ?? "ImmichGalleryFileProvider") + ".credentials" }
    private static var proxyService: String { service + ".proxy" }

    private static func query(_ account: String, service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func load(_ account: String, service: String) -> Data? {
        var query = query(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func save(_ data: Data, account: String, service: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                                         kSecAttrLabel as String: "Immich Gallery Finder access"]
        let query = query(account, service: service)
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func load(_ domain: String) -> Data? { load(domain, service: service) }

    static func save(_ data: Data, domain: String) throws { try save(data, account: domain, service: service) }

    static func loadProxy(_ domain: String, revision: UUID) -> Data? {
        load(domain + "|" + revision.uuidString, service: proxyService)
    }

    static func saveProxy(_ data: Data, domain: String, revision: UUID) throws {
        try save(data, account: domain + "|" + revision.uuidString, service: proxyService)
    }

    static func delete(_ domain: String) {
        SecItemDelete(query(domain, service: service) as CFDictionary)
        for account in accounts(in: proxyService) where account.hasPrefix(domain + "|") {
            SecItemDelete(query(account, service: proxyService) as CFDictionary)
        }
    }

    private static func accounts(in service: String) -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    /// Forget removed domains and obsolete proxy revisions. Pending handoffs are kept until a route is published.
    static func pruneOrphans() {
        guard let root = FinderAccess.rootDirectory, FileManager.default.fileExists(atPath: root.path) else { return }
        for domain in accounts(in: service)
        where FinderAccess.configurationURL(for: domain).map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
            SecItemDelete(query(domain, service: service) as CFDictionary)
        }
        for account in accounts(in: proxyService) {
            let fields = account.split(separator: "|")
            guard fields.count == 2, let revision = UUID(uuidString: String(fields[1])) else { continue }
            let domain = String(fields[0])
            if FinderAccess.configurationURL(for: domain).map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
                SecItemDelete(query(account, service: proxyService) as CFDictionary)
                continue
            }
            let route = FinderAccess.proxyRoute(for: domain)
            if !route.isPaused, route != .proxied(revision) {
                SecItemDelete(query(account, service: proxyService) as CFDictionary)
            }
        }
    }
}
