import Darwin
import Foundation
import Security

public struct JSONStore<Value: Codable & Sendable>: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load(default defaultValue: @autoclosure () -> Value) throws -> Value {
        guard FileManager.default.fileExists(atPath: url.path) else { return defaultValue() }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
    }
    public func save(_ value: Value) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func applicationURL(_ name: String) throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("MacXTerm", isDirectory: true).appendingPathComponent(name)
    }
}
public enum CredentialStore {
    private static var service: String { (Bundle.main.bundleIdentifier ?? "app.macxterm.MacXTerm") + ".credentials" }
    public static func read(_ id: String) throws -> String? {
        try readData(id).flatMap { String(data: $0, encoding: .utf8) }
    }
    public static func readData(_ id: String) throws -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: id, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let code = SecItemCopyMatching(q as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess else { throw MacXError.message("无法读取钥匙串：\(code)") }
        return result as? Data
    }
    public static func save(_ value: String?, id: String) throws {
        try saveData(value.map { Data($0.utf8) }, id: id)
    }
    public static func saveData(_ value: Data?, id: String) throws {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        guard let value else {
            let r = SecItemDelete(q as CFDictionary)
            if r != errSecSuccess && r != errSecItemNotFound { throw MacXError.message("无法删除钥匙串项目：\(r)") }
            return
        }
        let values: [String: Any] = [kSecValueData as String: value]
        var status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(q.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MacXError.message("无法保存到钥匙串：\(status)") }
    }
}
public enum BookmarkStore {
    public static func create(_ url: URL, readOnly: Bool = false) throws -> Data {
        var options: URL.BookmarkCreationOptions = [.withSecurityScope]
        if readOnly { options.insert(.securityScopeAllowOnlyReadAccess) }
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    public static func resolve(_ data: Data, readOnly: Bool = false) throws -> (URL, Data?) {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
            bookmarkDataIsStale: &stale)
        let lease = SecurityScopedResource(url)
        defer { withExtendedLifetime(lease) {} }
        return (url, stale ? try create(url, readOnly: readOnly) : nil)
    }
}
public final class SecurityScopedResource: @unchecked Sendable {
    public let url: URL
    private let started: Bool
    public init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
    }
    deinit { if started { url.stopAccessingSecurityScopedResource() } }
}
public enum UserDirectories {
    /// The account's real home folder. Inside App Sandbox, NSHomeDirectory() points to the container.
    public static var home: URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }
    public static var ssh: URL { home.appendingPathComponent(".ssh", isDirectory: true) }
}
public enum StagedUploadStore {
    public static func defaultRoot() throws -> URL {
        try JSONStore<TransferJournal>.applicationURL("StagedUploads")
    }
    public static func shouldStageDroppedURL(_ url: URL, ownBundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        let path = url.path
        if path.contains("/Library/Containers/") {
            if let ownBundleIdentifier, path.contains("/Library/Containers/\(ownBundleIdentifier)/") {
                return false
            }
            return true
        }
        return path.contains("/MessageTemp/") || path.hasPrefix("/var/folders/") || path.hasPrefix("/private/var/folders/")
    }
    public static func normalizeStagedItem(at url: URL) throws {
        let fm = FileManager.default
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { return }
        _ = Darwin.chflags(url.path, 0)
        if values.isDirectory == true {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            for child in try fm.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
            {
                try normalizeStagedItem(at: child)
            }
        } else {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
    public static func stageCopy(
        of source: URL, in root: URL, preferredName: String? = nil
    ) throws -> (relativePath: String, stagedURL: URL) {
        let rawName = (preferredName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? source.lastPathComponent
        _ = try RemotePath.join("/", rawName)
        let stageID = UUID().uuidString
        let stageDir = root.appendingPathComponent(stageID, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = stageDir.appendingPathComponent(rawName)
        var cleanDestination = destination
        do {
            try copyCoordinatedOrDirect(from: source, to: cleanDestination)
            try normalizeStagedItem(at: cleanDestination)
            cleanDestination.removeAllCachedResourceValues()
            return ("\(stageID)/\(rawName)", cleanDestination)
        } catch {
            try? normalizeStagedItem(at: stageDir)
            try? fm.removeItem(at: stageDir)
            throw error
        }
    }
    private static func copyCoordinatedOrDirect(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        var coordinatorError: NSError?
        var copyError: (any Error)?
        var copied = false
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: source, options: [.withoutChanges], error: &coordinatorError) { coordinatedURL in
            do {
                try fm.copyItem(at: coordinatedURL, to: destination)
                copied = true
            } catch {
                copyError = error
            }
        }
        if copied { return }
        if fm.fileExists(atPath: destination.path) {
            try? normalizeStagedItem(at: destination)
            try? fm.removeItem(at: destination)
        }
        do {
            try fm.copyItem(at: source, to: destination)
        } catch {
            throw copyError ?? coordinatorError ?? error
        }
    }
    public static func removeStage(relativePath: String?, in root: URL) {
        guard let relativePath else { return }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts.contains(".."), !parts.contains("."), !parts.contains("") else { return }
        let stageDir = root.appendingPathComponent(String(parts[0]), isDirectory: true)
        try? normalizeStagedItem(at: stageDir)
        try? FileManager.default.removeItem(at: stageDir)
    }
    public static func pruneOrphans(keeping relativePaths: Set<String>, in root: URL) {
        let keptFolders = Set(relativePaths.compactMap { $0.split(separator: "/").first.map(String.init) })
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for child in children where !keptFolders.contains(child.lastPathComponent) {
            try? normalizeStagedItem(at: child)
            try? FileManager.default.removeItem(at: child)
        }
    }
}
