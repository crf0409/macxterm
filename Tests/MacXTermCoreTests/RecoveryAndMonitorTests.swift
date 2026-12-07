import Foundation
import Testing

@testable import MacXTermCore

@Suite("任务恢复与服务器状态") struct RecoveryAndMonitorTests {
    private func sample(cpu: String = "100 0 100 700 100 0 0 0 90 0", uptime: Int = 100, rx: Int = 1000, tx: Int = 2000)
        -> String
    {
        """
        __MXT_ID__
        fixture
        Linux 6.8
        __MXT_MODEL__
        Test CPU
        __MXT_STAT__
        cpu  \(cpu)
        cpu0 50 0 50 350 50 0 0 0
        cpu1 50 0 50 350 50 0 0 0
        __MXT_MEM__
        MemTotal: 1024 kB
        MemAvailable: 512 kB
        SwapTotal: 256 kB
        SwapFree: 128 kB
        __MXT_UPTIME__
        \(uptime).00 100.00
        __MXT_LOAD__
        0.10 0.20 0.30 1/100 101
        __MXT_NET__
        eth0: \(rx) 0 0 0 0 0 0 0 \(tx) 0 0 0 0 0 0 0
        lo: 100 0 0 0 0 0 0 0 100 0 0 0 0 0 0 0
        __MXT_DISK__
        Filesystem 1024-blocks Used Available Capacity Mounted on
        /dev/vda1 1000 700 250 74% /data with spaces
        __MXT_END__
        """
    }
    @Test func ratesUseDeltasExcludeGuestAndRespectMemoryAvailable() throws {
        let previous = try ServerMonitor.parse(sample())
        let current = try ServerMonitor.parse(
            sample(cpu: "150 0 100 850 100 0 0 0 110 0", uptime: 110, rx: 2000, tx: 4000))
        let metrics = ServerMetrics(sample: current, previous: previous)
        #expect(previous.cpuTotal == 1000)
        #expect(metrics.cpuPercent == 25)
        #expect(current.cores == 2)
        #expect(current.memoryUsed == 512 * 1024)
        #expect(current.memoryPercent == 50)
        #expect(metrics.interfaces.count == 1)
        #expect(metrics.interfaces.first?.received == 100)
        #expect(metrics.interfaces.first?.sent == 200)
        #expect(current.disks.first?.mount == "/data with spaces")
        #expect(current.disks.first?.usedPercent == 74)
    }
    @Test func firstSampleAndCounterResetsDoNotInventRates() throws {
        let old = try ServerMonitor.parse(sample())
        let reset = try ServerMonitor.parse(sample(cpu: "1 0 1 8 0 0 0 0", uptime: 1, rx: 1, tx: 1))
        #expect(ServerMetrics(sample: old, previous: nil).cpuPercent == nil)
        let metrics = ServerMetrics(sample: reset, previous: old)
        #expect(metrics.cpuPercent == nil)
        #expect(metrics.interfaces.first?.received == nil)
        #expect(throws: MacXError.self) { try ServerMonitor.parse("unexpected output") }
        #expect(throws: MacXError.self) { try ServerMonitor.parse(sample(cpu: "nan 0 0 0")) }
    }
    @Test func windowsProbeParsesPowerShellJSONAndComputesRates() throws {
        func output(_ stamp: Int, _ idle: Int, _ uptime: Int, _ received: Int) -> String {
            #"""
            #< CLIXML
            __MXT_WINDOWS__
            {"hostname":"WIN-办公","kernel":"Microsoft Windows 11 专业版 10.0.22631","cpuModel":"Intel(R) Core(TM) i7","cores":8,"cpuTotal":\#(stamp),"cpuIdle":\#(idle),"uptime":\#(uptime),"memoryTotal":17179869184,"memoryAvailable":4294967296,"swapTotal":2147483648,"swapFree":1073741824,"disks":{"value":[{"device":"系统","mount":"C:\\","total":500000000000,"free":125000000000}],"Count":1},"network":[{"name":"Intel[R] Ethernet","received":\#(received),"sent":1000},{"name":"Hyper-V Virtual","received":10,"sent":10}]}
            """#
        }
        let first = try ServerMonitor.parseWindows(output(1_000_000, 600_000, 100, 5000))
        let second = try ServerMonitor.parseWindows(output(2_000_000, 1_400_000, 103, 8000))
        #expect(first.platform == .windows && first.load.isEmpty)
        #expect(first.kernel == "Microsoft Windows 11 专业版 10.0.22631" && first.cores == 8)
        #expect(first.disks.first?.mount == "C:\\" && first.disks.first?.usedPercent == 75)
        #expect(first.memoryPercent == 75 && first.swapFree == 1073741824)
        #expect(first.defaultInterface == "Intel[R] Ethernet")
        let metrics = ServerMetrics(sample: second, previous: first)
        #expect(abs((metrics.cpuPercent ?? -1) - 20) < 0.001)
        #expect(metrics.interfaces.first { $0.name == "Intel[R] Ethernet" }?.received == 1000)
        #expect(throws: MacXError.self) { try ServerMonitor.parseWindows("'exec' 不是内部或外部命令") }

        let command = ServerMonitor.windowsCommand
        #expect(command.hasPrefix("powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand "))
        #expect(command.count < 8000)
        let script = Data(base64Encoded: String(command.split(separator: " ").last!))
            .flatMap { String(data: $0, encoding: .utf16LittleEndian) }
        #expect(script?.contains("__MXT_WINDOWS__") == true)

        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let message = "'exec' 不是内部或外部命令，也不是可运行的程序\r\n或批处理文件。"
        #expect(RemoteText.decode(message.data(using: gb18030)!) == message)
        #expect(RemoteText.decode(Data("中文 UTF-8".utf8)) == "中文 UTF-8")
    }
    @Test func recoveryPausesInsteadOfStartingConnections() throws {
        var job = TransferTask(name: "test.txt", direction: .upload)
        job.state = .running
        job.completedBytes = 123
        var journal = TransferJournal()
        journal.records = [
            PendingTransfer(
                task: job, hostID: UUID(), remotePath: "/test.txt", scopeBookmark: Data([1]), destinationName: nil,
                replaceExisting: false)
        ]
        let data = try JSONEncoder().encode(journal)
        var restored = try JSONDecoder().decode(TransferJournal.self, from: data)
        try restored.prepareForRecovery()
        #expect(restored.records.first?.task.state == .paused)
        #expect(restored.records.first?.task.completedBytes == 0)
        #expect(restored.records.first?.id == job.id)
        restored.version = 999
        #expect(throws: MacXError.self) { try restored.prepareForRecovery() }
    }
    @Test func recoveryRejectsEscapingDownloadNames() throws {
        let record = PendingTransfer(
            task: TransferTask(name: "bad", direction: .download), hostID: UUID(), remotePath: "/file",
            scopeBookmark: Data(), destinationName: "../outside", replaceExisting: false)
        #expect(throws: MacXError.self) { try record.localURL(in: URL(fileURLWithPath: "/safe")) }
    }
    @Test func clearInactivePreservesRunningAndQueuedTransfers() {
        var paused = TransferTask(name: "paused.zip", direction: .download)
        paused.state = .paused
        var failed = TransferTask(name: "failed.zip", direction: .upload)
        failed.state = .failed
        var running = TransferTask(name: "running.zip", direction: .upload)
        running.state = .running
        var queued = TransferTask(name: "queued.zip", direction: .download)
        queued.state = .queued

        var journal = TransferJournal()
        journal.records = [paused, failed, running, queued].map { task in
            PendingTransfer(
                task: task, hostID: UUID(), remotePath: "/\(task.name)", scopeBookmark: Data([1]),
                destinationName: nil, replaceExisting: false)
        }
        journal.clearInactive()
        #expect(journal.records.map(\.id) == [running.id, queued.id])
    }
    @Test func stopAllIdleClearsRemoteEditRecordsWhileKeepingLocalCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let relative = "MacXTerm/\(UUID().uuidString)/hash/session/test.txt"
        let localFile = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: localFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: localFile)

        let storeURL = root.appendingPathComponent("remote-edits.json")
        let session = RemoteEditSession(
            hostID: UUID(), remotePath: "/tmp/test.txt", localRelativePath: relative, hash: "h1")
        try JSONStore<[RemoteEditSession]>(url: storeURL).save([session])

        let coordinator = try RemoteEditCoordinator(root: root, storeURL: storeURL) { _ in }
        #expect(await coordinator.sessions().count == 1)
        try await coordinator.stopAllIdle()
        #expect(await coordinator.sessions().isEmpty)
        #expect(FileManager.default.fileExists(atPath: localFile.path))
    }
}
