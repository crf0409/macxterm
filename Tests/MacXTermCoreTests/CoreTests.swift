import Foundation
import Testing

@testable import MacXTermCore

@Suite("配置与协议") struct CoreTests {
    @Test(arguments: [0, -1, 65536]) func rejectsInvalidPort(_ port: Int) {
        var host = HostProfile()
        host.hostname = "127.0.0.1"
        host.username = "test"
        host.port = port
        #expect(throws: MacXError.self) { try host.validate() }
    }
    @Test func rejectsMissingKey() {
        var host = HostProfile()
        host.hostname = "server"
        host.username = "user"
        host.authentication = .privateKey
        #expect(throws: MacXError.self) { try host.validate() }
    }
    @Test func passwordRememberPolicyIncludesExistingHosts() throws {
        var host = HostProfile()
        #expect(host.authentication == .password)
        #expect(host.rememberCredential == false)
        #expect(host.shouldRememberCredential)
        let restored = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(host))
        #expect(restored.shouldRememberCredential)
        host.authentication = .privateKey
        #expect(!host.shouldRememberCredential)
        host.rememberCredential = true
        #expect(host.shouldRememberCredential)
    }
    @Test func keychainRoundTripAndDeletion() throws {
        let id = "test.\(UUID().uuidString)"
        defer { try? CredentialStore.save(nil, id: id) }
        try CredentialStore.save("fixture-value", id: id)
        #expect(try CredentialStore.read(id) == "fixture-value")
        try CredentialStore.save("updated-fixture", id: id)
        #expect(try CredentialStore.read(id) == "updated-fixture")
        try CredentialStore.save(nil, id: id)
        #expect(try CredentialStore.read(id) == nil)
    }
    @Test(arguments: ["..", ".", "x/y", "x\0y", ""]) func rejectsTraversal(_ component: String) {
        #expect(throws: MacXError.self) { try RemotePath.join("/safe", component) }
    }
    @Test func preservesUnicodePaths() throws {
        #expect(try RemotePath.join("/home/test", "中文 a.txt") == "/home/test/中文 a.txt")
        #expect(try RemotePath.join("/", "a") == "/a")
        #expect(RemotePath.parent("/file") == "/")
    }
    @Test func socksOnlyListensLocally() {
        var rule = TunnelRule(hostID: UUID())
        rule.kind = .socks5
        rule.bindHost = "0.0.0.0"
        #expect(throws: MacXError.self) { try rule.validate() }
        rule.bindHost = "::1"
        #expect(throws: Never.self) { try rule.validate() }
    }
    @Test func socksFragmentationAndEarlyPayload() throws {
        var parser = SOCKS5Parser()
        #expect(try parser.receive(Data([5])).isEmpty)
        #expect(try parser.receive(Data([1, 0])) == [.reply(Data([5, 0]))])
        let host = Array("db.internal".utf8)
        let request = Data([5, 1, 0, 3, UInt8(host.count)] + host + [0x15, 0x38] + Array("payload".utf8))
        #expect(try parser.receive(request.prefix(6)).isEmpty)
        #expect(try parser.receive(request.dropFirst(6)) == [.connect("db.internal", 5432)])
        #expect(parser.takeRemainder() == Data("payload".utf8))
    }
    @Test func socksPipelinedIPv4() throws {
        var parser = SOCKS5Parser()
        let events = try parser.receive(Data([5, 1, 0, 5, 1, 0, 1, 127, 0, 0, 1, 0, 80]))
        #expect(events == [.reply(Data([5, 0])), .connect("127.0.0.1", 80)])
    }
    @Test func socksRejectsUnsupportedAuthentication() throws {
        var parser = SOCKS5Parser()
        #expect(try parser.receive(Data([5, 1, 2])) == [.reject(Data([5, 255]))])
    }
    @Test func socksRejectsUDP() throws {
        var parser = SOCKS5Parser()
        _ = try parser.receive(Data([5, 1, 0]))
        #expect(try parser.receive(Data([5, 3, 0, 1])) == [.reject(SOCKS5Parser.response(7))])
    }
    @Test func socksIPv6() throws {
        var parser = SOCKS5Parser()
        _ = try parser.receive(Data([5, 1, 0]))
        let request = Data([5, 1, 0, 4] + Array(repeating: UInt8(0), count: 15) + [1, 1, 187])
        #expect(try parser.receive(request) == [.connect("::1", 443)])
    }
    @Test func rejectsBinaryEdit() {
        #expect(throws: MacXError.self) { try RemoteEditCoordinator.validateText(Data([0, 1, 2, 3])) }
        #expect(throws: MacXError.self) {
            try RemoteEditCoordinator.validateText(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        }
        #expect(throws: Never.self) { try RemoteEditCoordinator.validateText(Data("中文 UTF8\n".utf8)) }
        #expect(throws: Never.self) { try RemoteEditCoordinator.validateText(Data([255, 254, 65, 0])) }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbkData = "中文 GBK 编码文本\r\n".data(using: gb18030) {
            #expect(throws: Never.self) { try RemoteEditCoordinator.validateText(gbkData) }
        }
    }
    @Test func stagedUploadUnlocksImmutableReadOnlyFilesAndCleansUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let stageRoot = root.appendingPathComponent("stages", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let lockedFile = sourceDir.appendingPathComponent("微信锁定文件.pdf")
        defer {
            _ = chflags(lockedFile.path, 0)
            try? FileManager.default.removeItem(at: root)
        }
        let payload = Data([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37])
        try payload.write(to: lockedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: lockedFile.path)
        #expect(chflags(lockedFile.path, UInt32(UF_IMMUTABLE)) == 0)

        let staged = try StagedUploadStore.stageCopy(of: lockedFile, in: stageRoot)
        #expect(try Data(contentsOf: staged.stagedURL) == payload)
        let values = try staged.stagedURL.resourceValues(forKeys: [.isUserImmutableKey])
        #expect(values.isUserImmutable != true)
        let mode = try FileManager.default.attributesOfItem(atPath: staged.stagedURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        StagedUploadStore.removeStage(relativePath: staged.relativePath, in: stageRoot)
        #expect(!FileManager.default.fileExists(atPath: staged.stagedURL.path))

        let wechatContainerURL = URL(
            fileURLWithPath: "/Users/mock/Library/Containers/com.tencent.xinWeChat/Data/Documents/a.zip")
        let downloadsURL = URL(fileURLWithPath: "/Users/mock/Downloads/a.zip")
        #expect(StagedUploadStore.shouldStageDroppedURL(wechatContainerURL, ownBundleIdentifier: "app.macxterm.MacXTerm"))
        #expect(!StagedUploadStore.shouldStageDroppedURL(downloadsURL, ownBundleIdentifier: "app.macxterm.MacXTerm"))
    }
    @Test func corruptionDoesNotResetConfiguration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JSONStore<AppConfiguration>(url: root.appendingPathComponent("config.json"))
        try Data("corrupt".utf8).write(to: store.url)
        #expect(throws: (any Error).self) { try store.load(default: AppConfiguration()) }
        #expect(try Data(contentsOf: store.url) == Data("corrupt".utf8))
    }
    @Test func persistenceRoundTripHasNoSecretField() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JSONStore<AppConfiguration>(url: root.appendingPathComponent("config.json"))
        var config = AppConfiguration()
        var host = HostProfile()
        host.hostname = "localhost"
        host.username = "test"
        config.hosts = [host]
        try store.save(config)
        let read = try store.load(default: AppConfiguration())
        #expect(read.hosts == config.hosts)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        let row = try #require((object["hosts"] as? [[String: Any]])?.first)
        #expect(row["password"] == nil)
        #expect(row["secret"] == nil)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
    @Test func privateKeyMaterialAndKeychainStorage() throws {
        let openSSH = Data("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
        #expect(throws: Never.self) { try PrivateKeyMaterial.validate(openSSH) }
        #expect(throws: Never.self) { try PrivateKeyMaterial.validate(Data("-----BEGIN RSA PRIVATE KEY-----\nAA\n".utf8)) }
        for invalid in ["ssh-ed25519 AAAAC3Nza user@mac\n", "PuTTY-User-Key-File-3: ssh-ed25519\n", "", "hello"] {
            #expect(throws: MacXError.self) { try PrivateKeyMaterial.validate(Data(invalid.utf8)) }
        }
        #expect(throws: MacXError.self) {
            try PrivateKeyMaterial.validate(Data(repeating: 0x41, count: PrivateKeyMaterial.maximumBytes + 1))
        }

        let id = "test.key.\(UUID().uuidString)"
        defer { try? CredentialStore.saveData(nil, id: id) }
        try CredentialStore.saveData(openSSH, id: id)
        #expect(try CredentialStore.readData(id) == openSSH)
        try CredentialStore.saveData(nil, id: id)
        #expect(try CredentialStore.readData(id) == nil)

        var host = HostProfile()
        host.hostname = "server"
        host.username = "user"
        host.authentication = .privateKey
        #expect(throws: MacXError.self) { try host.validate() }
        host.keyInKeychain = true
        #expect(throws: Never.self) { try host.validate() }
        #expect(host.privateKeyCredentialID != host.credentialID)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as! [String: Any]
        legacy.removeValue(forKey: "keyInKeychain")
        #expect(try JSONDecoder().decode(HostProfile.self, from: JSONSerialization.data(withJSONObject: legacy)).keyInKeychain == false)

        var config = AppConfiguration()
        config.lastKeyDirectory = "/Users/mock/keys"
        #expect(try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(config)).lastKeyDirectory == "/Users/mock/keys")
        #expect(UserDirectories.ssh.lastPathComponent == ".ssh")
        #expect(!UserDirectories.ssh.path.contains("/Library/Containers/"))
    }
    @Test func sortsByNameOrModifiedTimeWithFoldersFirst() throws {
        func entry(_ name: String, modified: UInt64, directory: Bool = false) -> RemoteEntry {
            RemoteEntry(path: "/data/" + name, name: name,
                attributes: .init(size: 1, permissions: directory ? 0o040755 : 0o100644, modified: modified))
        }
        let entries = [
            entry("b.txt", modified: 300), entry("a10.txt", modified: 100), entry("a2.txt", modified: 200),
            entry("zeta", modified: 50, directory: true), entry("alpha", modified: 400, directory: true),
            entry("same-b.log", modified: 500), entry("same-a.log", modified: 500),
        ]
        let names = { (field: RemoteSortField, ascending: Bool) in
            RemoteEntry.sorted(entries, by: field, ascending: ascending).map(\.name)
        }
        #expect(names(.name, true) == ["alpha", "zeta", "a2.txt", "a10.txt", "b.txt", "same-a.log", "same-b.log"])
        #expect(names(.name, false) == ["zeta", "alpha", "same-b.log", "same-a.log", "b.txt", "a10.txt", "a2.txt"])
        #expect(names(.modified, true) == ["zeta", "alpha", "a10.txt", "a2.txt", "b.txt", "same-a.log", "same-b.log"])
        #expect(names(.modified, false) == ["alpha", "zeta", "same-a.log", "same-b.log", "b.txt", "a2.txt", "a10.txt"])

        let legacy = try JSONDecoder().decode(AppConfiguration.self, from: Data(
            #"{"version":1,"hosts":[],"tunnels":[],"knownHosts":{},"terminalTheme":"dark","fileSortField":"future"}"#.utf8))
        #expect(legacy.fileSortField == .name && legacy.fileSortAscending)
        var saved = AppConfiguration()
        saved.fileSortField = .modified
        saved.fileSortAscending = false
        let restored = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(saved))
        #expect(restored.fileSortField == .modified && !restored.fileSortAscending)
    }
    @Test func hiddenDotFilesShowByDefaultAndMigrateOldConfigurations() throws {
        let entries = [
            RemoteEntry(path: "/home/user/.local", name: ".local", attributes: .init(size: 4096, permissions: 0o040755, modified: 0)),
            RemoteEntry(path: "/home/user/.bashrc", name: ".bashrc", attributes: .init(size: 128, permissions: 0o100644, modified: 0)),
            RemoteEntry(path: "/home/user/docs", name: "docs", attributes: .init(size: 4096, permissions: 0o040755, modified: 0)),
        ]
        #expect(AppConfiguration().showHiddenFiles == true)
        #expect(RemoteEntry.visibleEntries(entries, showHidden: true).map(\.name) == [".local", ".bashrc", "docs"])
        #expect(RemoteEntry.visibleEntries(entries, showHidden: false).map(\.name) == ["docs"])

        let legacyJSON = Data(#"{"version":1,"hosts":[],"tunnels":[],"knownHosts":{},"terminalTheme":"dark"}"#.utf8)
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: legacyJSON)
        #expect(decoded.showHiddenFiles == true)

        var updated = decoded
        updated.showHiddenFiles = false
        let roundTrip = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(updated))
        #expect(roundTrip.showHiddenFiles == false)
    }
    @Test func fingerprintStable() {
        let identity = ServerIdentity(hostname: "EXAMPLE.COM", port: 2222, key: Data("host-key".utf8))
        #expect(identity.id == "[example.com]:2222")
        #expect(identity.fingerprint.hasPrefix("SHA256:"))
        #expect(!identity.fingerprint.contains("="))
    }
}
