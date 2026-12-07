import CryptoKit
import Foundation

public enum MacXError: Error, LocalizedError, Sendable, Equatable {
    case message(String)
    case conflict, missingFile, cancelled, nonTextFile
    public var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .conflict: "远端文件已变化。已保留本地修改，请处理冲突后继续。"
        case .missingFile: "文件不存在或已被移走。"
        case .cancelled: "操作已取消。"
        case .nonTextFile: "该文件不是支持的文本格式，请使用在线预览或下载功能。"
        }
    }
}
public enum AuthenticationMethod: String, Codable, CaseIterable, Sendable { case password, privateKey }
public enum HostConnectionType: String, Codable, CaseIterable, Sendable { case ssh, rdp }
public struct HostProfile: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var name: String = ""
    public var group: String = "我的主机"
    public var hostname: String = ""
    public var port: Int = 22
    public var username: String = ""
    public var authentication: AuthenticationMethod = .password
    public var keyBookmark: Data?
    public var keyDisplayName: String?
    public var rememberCredential = false
    public var connectionType: HostConnectionType = .ssh
    public var remoteDesktop = RemoteDesktopConfiguration()
    /// The private key's contents are in the Keychain, so connecting no longer needs the file bookmark.
    public var keyInKeychain = false
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case id, name, group, hostname, port, username, authentication, keyBookmark, keyDisplayName,
            rememberCredential, connectionType, remoteDesktop, keyInKeychain
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        group = try c.decode(String.self, forKey: .group)
        hostname = try c.decode(String.self, forKey: .hostname)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        authentication = try c.decode(AuthenticationMethod.self, forKey: .authentication)
        keyBookmark = try c.decodeIfPresent(Data.self, forKey: .keyBookmark)
        keyDisplayName = try c.decodeIfPresent(String.self, forKey: .keyDisplayName)
        rememberCredential = try c.decode(Bool.self, forKey: .rememberCredential)
        connectionType = try c.decodeIfPresent(HostConnectionType.self, forKey: .connectionType) ?? .ssh
        remoteDesktop = try c.decodeIfPresent(RemoteDesktopConfiguration.self, forKey: .remoteDesktop) ?? .init()
        keyInKeychain = try c.decodeIfPresent(Bool.self, forKey: .keyInKeychain) ?? false
    }
    public var credentialID: String { "host.\(id.uuidString).\(authentication.rawValue)" }
    public var privateKeyCredentialID: String { "host.\(id.uuidString).privateKeyData" }
    public var shouldRememberCredential: Bool { authentication == .password || rememberCredential }
    public var endpoint: String {
        connectionType == .rdp ? remoteDesktop.endpoint(for: self) : "\(username)@\(hostname):\(port)"
    }
    public func validate() throws {
        if connectionType == .rdp { try remoteDesktop.validate(for: self); return }
        guard !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !username.isEmpty, ![hostname, username].contains(where: { $0.contains("\0") || $0.contains("\n") }),
            (1...65535).contains(port)
        else { throw MacXError.message("请填写有效的主机、用户名与 SSH 端口（1–65535）。") }
        if authentication == .privateKey && keyBookmark == nil && !keyInKeychain { throw MacXError.message("请选择私钥文件。") }
    }
}
public enum TunnelKind: String, Codable, CaseIterable, Sendable {
    case local, remote, socks5
    public var title: String {
        switch self {
        case .local: "本地转发"
        case .remote: "远程转发"
        case .socks5: "SOCKS5 代理"
        }
    }
}
public struct TunnelRule: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var name = ""
    public var hostID: UUID
    public var kind: TunnelKind = .local
    public var bindHost = "127.0.0.1"
    public var bindPort = 8080
    public var targetHost = "127.0.0.1"
    public var targetPort = 80
    public init(hostID: UUID) { self.hostID = hostID }
    public func validate() throws {
        guard (1...65535).contains(bindPort), !bindHost.isEmpty, !bindHost.contains("\0") else {
            throw MacXError.message("监听地址或端口无效。")
        }
        if kind == .socks5 {
            guard ["127.0.0.1", "::1", "localhost"].contains(bindHost) else {
                throw MacXError.message("SOCKS5 仅允许监听本机回环地址。")
            }
        } else if !(1...65535).contains(targetPort) || targetHost.isEmpty || targetHost.contains("\0") {
            throw MacXError.message("目标主机或端口无效。")
        }
    }
    public var summary: String {
        "\(bindHost):\(bindPort) → " + (kind == .socks5 ? "SOCKS5" : "\(targetHost):\(targetPort)")
    }
}
public struct RemoteAttributes: Codable, Hashable, Sendable {
    public var size: UInt64
    public var permissions: UInt32
    public var modified: UInt64
    public var uid: UInt32
    public var gid: UInt32
    public var isDirectory: Bool { permissions & 0o170000 == 0o040000 }
    public var isSymbolicLink: Bool { permissions & 0o170000 == 0o120000 }
    public var isRegular: Bool { permissions & 0o170000 == 0o100000 }
    public init(size: UInt64, permissions: UInt32, modified: UInt64, uid: UInt32 = 0, gid: UInt32 = 0) {
        self.size = size
        self.permissions = permissions
        self.modified = modified
        self.uid = uid
        self.gid = gid
    }
}
public struct RemoteEntry: Identifiable, Hashable, Sendable {
    public var path: String
    public var name: String
    public var attributes: RemoteAttributes
    public var id: String { path }
    public init(path: String, name: String, attributes: RemoteAttributes) {
        self.path = path
        self.name = name
        self.attributes = attributes
    }
    public static func visibleEntries(_ entries: [RemoteEntry], showHidden: Bool) -> [RemoteEntry] {
        showHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
    }
    /// Folders stay above files; ties fall back to name, then path, for a stable order.
    public static func sorted(_ entries: [RemoteEntry], by field: RemoteSortField, ascending: Bool) -> [RemoteEntry] {
        entries.sorted { a, b in
            if a.attributes.isDirectory != b.attributes.isDirectory { return a.attributes.isDirectory }
            let nameOrder = a.name.localizedStandardCompare(b.name)
            switch field {
            case .name:
                if nameOrder != .orderedSame {
                    return ascending ? nameOrder == .orderedAscending : nameOrder == .orderedDescending
                }
            case .modified:
                if a.attributes.modified != b.attributes.modified {
                    return ascending
                        ? a.attributes.modified < b.attributes.modified : a.attributes.modified > b.attributes.modified
                }
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            }
            return a.path < b.path
        }
    }
}
public enum RemoteSortField: String, Codable, CaseIterable, Sendable { case name, modified }
public enum PrivateKeyMaterial {
    public static let maximumBytes = 64 * 1024
    /// Reads a key file the user selected; the caller holds its security scope.
    public static func load(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maximumBytes else { throw MacXError.message("私钥文件过大，请确认选择的是 SSH 私钥。") }
        let data = try Data(contentsOf: url)
        try validate(data)
        return data
    }
    public static func validate(_ data: Data) throws {
        guard !data.isEmpty, data.count <= maximumBytes, let text = String(data: data, encoding: .utf8) else {
            throw MacXError.message("私钥文件为空、过大或不是文本格式的 SSH 私钥。")
        }
        if text.contains("PRIVATE KEY-----") { return }
        if text.hasPrefix("PuTTY-User-Key-File") {
            throw MacXError.message("暂不支持 PuTTY .ppk 私钥，请先用 puttygen 转换为 OpenSSH 格式。")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ssh-") || trimmed.hasPrefix("ecdsa-") || trimmed.hasPrefix("sk-") {
            throw MacXError.message("选择的是公钥（.pub），请选择同名但不带 .pub 的私钥文件。")
        }
        throw MacXError.message("无法识别的私钥格式，请选择 OpenSSH 或 PEM 格式的私钥文件。")
    }
}
public enum RemotePath {
    public static func join(_ directory: String, _ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw MacXError.message("服务器返回了无效的文件名称。")
        }
        return directory == "/"
            ? "/" + name
            : directory.trimmingCharacters(in: CharacterSet(charactersIn: "/")).withLeadingSlash + "/" + name
    }
    public static func parent(_ path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }
    public static func basename(_ path: String) -> String { (path as NSString).lastPathComponent }
}
extension String { fileprivate var withLeadingSlash: String { "/" + self } }
public func contentHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
public struct ServerIdentity: Identifiable, Sendable {
    public var hostname: String
    public var port: Int
    public var key: Data
    public var fingerprint: String {
        "SHA256:" + Data(SHA256.hash(data: key)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
    public var id: String { "[\(hostname.lowercased())]:\(port)" }
    public init(hostname: String, port: Int, key: Data) {
        self.hostname = hostname
        self.port = port
        self.key = key
    }
}
public struct AppConfiguration: Codable, Sendable {
    public var version = 1
    public var hosts: [HostProfile] = []
    public var tunnels: [TunnelRule] = []
    public var knownHosts: [String: Data] = [:]
    public var editDirectoryBookmark: Data?
    public var editorBookmark: Data?
    public var editorDisplayName: String?
    public var downloadDirectoryBookmark: Data?
    public var terminalTheme = "dark"
    public var showHiddenFiles = true
    public var fileSortField: RemoteSortField = .name
    public var fileSortAscending = true
    public var lastKeyDirectory: String?
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case version, hosts, tunnels, knownHosts, editDirectoryBookmark, editorBookmark,
            editorDisplayName, downloadDirectoryBookmark, terminalTheme, showHiddenFiles,
            fileSortField, fileSortAscending, lastKeyDirectory
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        hosts = try c.decode([HostProfile].self, forKey: .hosts)
        tunnels = try c.decode([TunnelRule].self, forKey: .tunnels)
        knownHosts = try c.decode([String: Data].self, forKey: .knownHosts)
        editDirectoryBookmark = try c.decodeIfPresent(Data.self, forKey: .editDirectoryBookmark)
        editorBookmark = try c.decodeIfPresent(Data.self, forKey: .editorBookmark)
        editorDisplayName = try c.decodeIfPresent(String.self, forKey: .editorDisplayName)
        downloadDirectoryBookmark = try c.decodeIfPresent(Data.self, forKey: .downloadDirectoryBookmark)
        terminalTheme = try c.decode(String.self, forKey: .terminalTheme)
        showHiddenFiles = try c.decodeIfPresent(Bool.self, forKey: .showHiddenFiles) ?? true
        // An unknown sort value must not block loading hosts and credentials.
        fileSortField = (try? c.decodeIfPresent(RemoteSortField.self, forKey: .fileSortField)) ?? .name
        fileSortAscending = try c.decodeIfPresent(Bool.self, forKey: .fileSortAscending) ?? true
        lastKeyDirectory = try c.decodeIfPresent(String.self, forKey: .lastKeyDirectory)
    }
}
public enum TransferDirection: String, Codable, Sendable { case upload, download, edit }
public enum JobState: String, Codable, Sendable { case queued, running, completed, failed, cancelled, conflict, paused }
public struct TransferTask: Identifiable, Codable, Sendable {
    public var id = UUID()
    public var name: String
    public var direction: TransferDirection
    public var completedBytes: Int64 = 0
    public var totalBytes: Int64 = 0
    public var state: JobState = .queued
    public var detail = ""
    public init(name: String, direction: TransferDirection) {
        self.name = name
        self.direction = direction
    }
    public var fraction: Double { totalBytes > 0 ? min(1, Double(completedBytes) / Double(totalBytes)) : 0 }
}
public struct PendingTransfer: Identifiable, Codable, Sendable {
    public var task: TransferTask
    public var hostID: UUID
    public var remotePath: String
    public var scopeBookmark: Data
    public var destinationName: String?
    public var stagedRelativePath: String?
    public var replaceExisting: Bool
    public var id: UUID { task.id }
    public init(
        task: TransferTask, hostID: UUID, remotePath: String, scopeBookmark: Data, destinationName: String?,
        replaceExisting: Bool, stagedRelativePath: String? = nil
    ) {
        self.task = task
        self.hostID = hostID
        self.remotePath = remotePath
        self.scopeBookmark = scopeBookmark
        self.destinationName = destinationName
        self.stagedRelativePath = stagedRelativePath
        self.replaceExisting = replaceExisting
    }
    public func localURL(in scope: URL) throws -> URL {
        guard let destinationName else { return scope }
        _ = try RemotePath.join("/", destinationName)
        return scope.appendingPathComponent(destinationName)
    }
    public func stagedURL(in root: URL) throws -> URL? {
        guard let stagedRelativePath else { return nil }
        let parts = stagedRelativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
            throw MacXError.message("暂存上传路径无效。")
        }
        return root.appendingPathComponent(stagedRelativePath)
    }
}
public struct TransferJournal: Codable, Sendable {
    public var version = 1
    public var records: [PendingTransfer] = []
    public init() {}
    public mutating func prepareForRecovery() throws {
        guard version == 1 else { throw MacXError.message("传输记录版本不受支持，原文件已保留。") }
        records.removeAll { $0.task.state == .completed }
        for i in records.indices {
            records[i].task.state = .paused
            records[i].task.detail = "上次传输未完成，选择恢复后从头传输"
            records[i].task.completedBytes = 0
            records[i].task.totalBytes = 0
        }
    }
    public mutating func clearInactive(keeping activeIDs: Set<UUID> = []) {
        records.removeAll { record in
            !activeIDs.contains(record.id) && record.task.state != .running && record.task.state != .queued
        }
    }
}
public struct RemoteEditSession: Identifiable, Codable, Sendable {
    public var id = UUID()
    public var hostID: UUID
    public var remotePath: String
    public var localRelativePath: String
    public var baselineHash: String
    public var lastUploadedHash: String
    public var state: JobState = .completed
    public var detail = "已同步"
    public init(hostID: UUID, remotePath: String, localRelativePath: String, hash: String) {
        self.hostID = hostID
        self.remotePath = remotePath
        self.localRelativePath = localRelativePath
        self.baselineHash = hash
        self.lastUploadedHash = hash
    }
}
