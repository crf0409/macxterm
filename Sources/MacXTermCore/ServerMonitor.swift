import Foundation

public struct DiskUsage: Identifiable, Sendable {
    public let device: String
    public let mount: String
    public let total: Double
    public let used: Double
    public let available: Double
    public let usedPercent: Double
    public var id: String { device + ":" + mount }
}
public struct NetworkCounter: Sendable {
    public let received: Double
    public let sent: Double
}
public struct NetworkRate: Identifiable, Sendable {
    public let name: String
    public let received: Double?
    public let sent: Double?
    public var id: String { name }
}
public struct ServerSample: Sendable {
    public let date: Date
    public let hostname: String
    public let kernel: String
    public let cpuModel: String
    public let cores: Int
    public let cpuTotal: Double
    public let cpuIdle: Double
    public let uptime: Double
    public let load: [Double]
    public let memoryTotal: Double
    public let memoryAvailable: Double
    public let swapTotal: Double
    public let swapFree: Double
    public let disks: [DiskUsage]
    public let network: [String: NetworkCounter]
    public let defaultInterface: String?
    public var platform: ServerPlatform = .linux
    public var memoryUsed: Double { max(0, memoryTotal - memoryAvailable) }
    public var memoryPercent: Double { memoryTotal > 0 ? memoryUsed / memoryTotal * 100 : 0 }
}
public struct ServerMetrics: Identifiable, Sendable {
    public let sample: ServerSample
    public let cpuPercent: Double?
    public let interfaces: [NetworkRate]
    public let segment: Int
    public var id: Date { sample.date }
    public init(sample: ServerSample, previous: ServerSample?, segment: Int = 0) {
        self.sample = sample
        self.segment = segment
        if let previous, sample.uptime > previous.uptime, sample.cpuTotal > previous.cpuTotal,
            sample.cpuIdle >= previous.cpuIdle
        {
            cpuPercent = max(
                0, min(100, (1 - (sample.cpuIdle - previous.cpuIdle) / (sample.cpuTotal - previous.cpuTotal)) * 100))
        } else {
            cpuPercent = nil
        }
        interfaces = sample.network.keys.sorted().map { name in
            let current = sample.network[name]!
            if let previous, let old = previous.network[name], sample.uptime > previous.uptime,
                current.received >= old.received, current.sent >= old.sent
            {
                return NetworkRate(
                    name: name, received: (current.received - old.received) / (sample.uptime - previous.uptime),
                    sent: (current.sent - old.sent) / (sample.uptime - previous.uptime))
            }
            return NetworkRate(name: name, received: nil, sent: nil)
        }
    }
}

public enum ServerMonitor {
    /// Windows OpenSSH runs exec requests through cmd.exe or PowerShell, never `sh`. The script is
    /// passed as -EncodedCommand so neither shell re-parses its quotes or `$` variables.
    private static let windowsProbe = #"""
        $ProgressPreference = 'SilentlyContinue'
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
        function Q($Class, $Filter) {
          try {
            if ($Filter) { Get-CimInstance -ClassName $Class -Filter $Filter -ErrorAction Stop }
            else { Get-CimInstance -ClassName $Class -ErrorAction Stop }
          } catch { }
        }
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $cpus = @(Q Win32_PerfRawData_PerfOS_Processor | Where-Object { $_.Name -ne '_Total' })
        $idle = [double]0
        foreach ($c in $cpus) { $idle += [double]$c.PercentIdleTime }
        $stamp = [double]0
        if ($cpus.Count -gt 0) { $stamp = [double]$cpus[0].Timestamp_Sys100NS }
        $model = ''
        $proc = @(Q Win32_Processor)
        if ($proc.Count -gt 0) { $model = ([string]$proc[0].Name).Trim() }
        $pageTotal = [double]0
        $pageUsed = [double]0
        foreach ($p in @(Q Win32_PageFileUsage)) { $pageTotal += [double]$p.AllocatedBaseSize; $pageUsed += [double]$p.CurrentUsage }
        $disks = @(Q Win32_LogicalDisk 'DriveType=3' | ForEach-Object {
          [pscustomobject]@{ device = [string]$_.VolumeName; mount = [string]$_.DeviceID + '\'; total = [double]$_.Size; free = [double]$_.FreeSpace }
        })
        $net = @(Q Win32_PerfRawData_Tcpip_NetworkInterface | ForEach-Object {
          [pscustomobject]@{ name = [string]$_.Name; received = [double]$_.BytesReceivedPersec; sent = [double]$_.BytesSentPersec }
        })
        $result = [pscustomobject]@{
          hostname = [string]$env:COMPUTERNAME
          kernel = ([string]$os.Caption + ' ' + [string]$os.Version).Trim()
          cpuModel = $model
          cores = [int][Environment]::ProcessorCount
          cpuTotal = $stamp * $cpus.Count
          cpuIdle = $idle
          uptime = ((Get-Date) - $os.LastBootUpTime).TotalSeconds
          memoryTotal = [double]$os.TotalVisibleMemorySize * 1024
          memoryAvailable = [double]$os.FreePhysicalMemory * 1024
          swapTotal = $pageTotal * 1048576
          swapFree = [Math]::Max([double]0, $pageTotal - $pageUsed) * 1048576
          disks = $disks
          network = $net
        }
        Write-Output '__MXT_WINDOWS__'
        $result | ConvertTo-Json -Compress -Depth 4
        """#
    public static var windowsCommand: String {
        "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand "
            + windowsProbe.data(using: .utf16LittleEndian)!.base64EncodedString()
    }
    /// Per-processor idle ticks and the shared 100 ns timestamp map onto the Linux total/idle model.
    public static func parseWindows(_ text: String, date: Date = Date()) throws -> ServerSample {
        guard let marker = text.range(of: "__MXT_WINDOWS__"),
            let start = text[marker.upperBound...].firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end
        else { throw MacXError.message("无法读取 Windows 服务器状态。") }
        let probe = try JSONDecoder().decode(WindowsProbe.self, from: Data(text[start...end].utf8))
        guard let total = probe.memoryTotal, total > 0, total.isFinite,
            let cpuTotal = probe.cpuTotal, cpuTotal.isFinite, cpuTotal >= 0,
            let cpuIdle = probe.cpuIdle, cpuIdle.isFinite, cpuIdle >= 0,
            let uptime = probe.uptime, uptime.isFinite, uptime >= 0
        else { throw MacXError.message("Windows 服务器返回了无效的系统状态。") }
        let disks = (probe.disks?.items ?? []).compactMap { disk -> DiskUsage? in
            guard let size = disk.total, size > 0, size.isFinite, let free = disk.free, free.isFinite, free >= 0 else {
                return nil
            }
            let used = max(0, size - free)
            let mount = disk.mount ?? ""
            return DiskUsage(
                device: (disk.device ?? "").isEmpty ? mount : disk.device!, mount: mount, total: size, used: used,
                available: min(size, free), usedPercent: used / size * 100)
        }
        var network = [String: NetworkCounter]()
        for item in probe.network?.items ?? [] {
            guard let name = item.name, !name.isEmpty, let received = item.received, let sent = item.sent,
                received.isFinite, sent.isFinite, received >= 0, sent >= 0
            else { continue }
            network[name] = NetworkCounter(received: received, sent: sent)
        }
        // Windows has no default-route table here; the busiest adapter is the useful one for the status bar.
        let defaultInterface = network.max { $0.value.received + $0.value.sent < $1.value.received + $1.value.sent }?.key
        let swapTotal = max(0, probe.swapTotal ?? 0)
        return ServerSample(
            date: date, hostname: probe.hostname ?? "", kernel: probe.kernel ?? "Windows",
            cpuModel: probe.cpuModel ?? "", cores: max(1, probe.cores ?? 1), cpuTotal: cpuTotal, cpuIdle: cpuIdle,
            uptime: uptime, load: [], memoryTotal: total,
            memoryAvailable: min(total, max(0, probe.memoryAvailable ?? 0)), swapTotal: swapTotal,
            swapFree: min(swapTotal, max(0, probe.swapFree ?? 0)), disks: disks, network: network,
            defaultInterface: defaultInterface, platform: .windows)
    }
    // Fast probes use POSIX shell builtins only; static facts and df run separately.
    // There is no installed agent and no command touches the interactive shell.
    private static let metadataProbe = #"""
        export LC_ALL=C
        if [ ! -r /proc/stat ] || [ ! -r /proc/meminfo ]; then
            printf 'Server monitoring currently requires Linux /proc.\n'; exit 78
        fi
        printf '__MXT_ID__\n'; hostname; uname -sr
        printf '__MXT_MODEL__\n'; awk -F ': *' '/model name|Hardware/ {print $2; exit}' /proc/cpuinfo
        printf '__MXT_CORES__\n'; getconf _NPROCESSORS_ONLN
        """#
    private static let fastProbe = #"""
        export LC_ALL=C
        printf '__MXT_STAT__\n'; IFS= read -r line < /proc/stat; printf '%s\n' "$line"
        printf '__MXT_MEM__\n'
        while IFS= read -r line; do
            case "$line" in
                MemTotal:*|MemAvailable:*|MemFree:*|Buffers:*|Cached:*|SReclaimable:*|Shmem:*|SwapTotal:*|SwapFree:*) printf '%s\n' "$line";;
            esac
        done < /proc/meminfo
        printf '__MXT_UPTIME__\n'; IFS= read -r line < /proc/uptime; printf '%s\n' "$line"
        printf '__MXT_LOAD__\n'; IFS= read -r line < /proc/loadavg; printf '%s\n' "$line"
        printf '__MXT_NET__\n'; while IFS= read -r line; do printf '%s\n' "$line"; done < /proc/net/dev
        printf '__MXT_ROUTE__\n'; while IFS= read -r line; do printf '%s\n' "$line"; done < /proc/net/route
        """#
    private static let diskProbe = #"""
        export LC_ALL=C
        printf '__MXT_DISK__\n'
        if command -v timeout >/dev/null 2>&1; then
            timeout 3 df -Pk -x tmpfs -x devtmpfs -x squashfs 2>/dev/null
        else
            df -Pk -x tmpfs -x devtmpfs -x squashfs 2>/dev/null
        fi
        """#
    private static func shell(_ text: String) -> String {
        "exec sh -c '" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
    public static var command: String { shell(metadataProbe + "\n" + fastProbe + "\n" + diskProbe) }
    public static var metadataCommand: String { shell(metadataProbe) }
    public static var fastCommand: String { shell(fastProbe) }
    public static var diskCommand: String { shell(diskProbe) }
    public static func fetch(using session: SSHSessionService) async throws -> ServerSample {
        let data = try await session.execute(command)
        return try parse(String(decoding: data, as: UTF8.self))
    }
    public static func parse(_ text: String, date: Date = Date()) throws -> ServerSample {
        var sections = [String: [String]]()
        var current = ""
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("__MXT_"), line.hasSuffix("__") {
                current = line
                sections[current] = []
            } else {
                sections[current, default: []].append(line)
            }
        }
        func lines(_ key: String) -> [String] { sections["__MXT_\(key)__"] ?? [] }
        func numbers(_ line: String) -> [Double] {
            line.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        }
        let stat = lines("STAT")
        guard let cpuLine = stat.first(where: { $0.hasPrefix("cpu ") }) else {
            throw MacXError.message("无法读取 CPU 状态；服务器状态面板目前支持 Linux /proc。")
        }
        let cpu = numbers(cpuLine)
        guard cpu.count >= 4, cpu.allSatisfy({ $0.isFinite && $0 >= 0 }), cpu.prefix(8).reduce(0, +).isFinite,
            let uptime = lines("UPTIME").first.flatMap({ numbers($0).first }), uptime.isFinite, uptime >= 0
        else { throw MacXError.message("服务器返回了无效的系统状态。") }
        var memory = [String: Double]()
        for line in lines("MEM") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2, let value = Double(fields[1]), value.isFinite, value >= 0 {
                memory[String(fields[0].dropLast())] = value * 1024
            }
        }
        guard let total = memory["MemTotal"], total > 0 else { throw MacXError.message("无法读取服务器内存状态。") }
        let available =
            memory["MemAvailable"]
            ?? ((memory["MemFree"] ?? 0) + (memory["Buffers"] ?? 0) + (memory["Cached"] ?? 0)
                + (memory["SReclaimable"] ?? 0) - (memory["Shmem"] ?? 0))
        var network = [String: NetworkCounter]()
        for line in lines("NET") {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            let counts = numbers(String(pair[1]))
            if name != "lo", counts.count >= 16, counts[0].isFinite, counts[8].isFinite {
                network[name] = NetworkCounter(received: counts[0], sent: counts[8])
            }
        }
        var disks = [DiskUsage]()
        for line in lines("DISK") {
            let fields = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
            guard fields.count == 6, let capacity = Double(fields[1]), let used = Double(fields[2]),
                let free = Double(fields[3]), let percent = Double(fields[4].replacingOccurrences(of: "%", with: "")),
                capacity > 0, capacity.isFinite
            else { continue }
            disks.append(
                DiskUsage(
                    device: String(fields[0]), mount: String(fields[5]), total: capacity * 1024, used: used * 1024,
                    available: free * 1024, usedPercent: percent))
        }
        let defaultInterface = lines("ROUTE").compactMap { line -> (String, Int)? in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 8, parts[1] == "00000000", let flags = Int(parts[3], radix: 16), flags & 1 == 1,
                let metric = Int(parts[6])
            else { return nil }
            return (String(parts[0]), metric)
        }.sorted { $0.1 < $1.1 }.first?.0
        let cores =
            lines("CORES").first.flatMap(Int.init)
            ?? stat.filter { $0.hasPrefix("cpu") && $0.dropFirst(3).first?.isNumber == true }.count
        let identity = lines("ID")
        return ServerSample(
            date: date, hostname: identity.first ?? "", kernel: identity.dropFirst().first ?? "",
            cpuModel: lines("MODEL").first ?? "", cores: max(1, cores), cpuTotal: cpu.prefix(8).reduce(0, +),
            cpuIdle: cpu[3] + (cpu.count > 4 ? cpu[4] : 0), uptime: uptime,
            load: Array(numbers(lines("LOAD").first ?? "").prefix(3)), memoryTotal: total,
            memoryAvailable: min(total, max(0, available)), swapTotal: memory["SwapTotal"] ?? 0,
            swapFree: memory["SwapFree"] ?? 0, disks: disks, network: network, defaultInterface: defaultInterface)
    }
}

public enum ServerPlatform: String, Sendable { case linux, windows }
public struct UnsupportedServerPlatform: LocalizedError, Sendable {
    public let detail: String
    public var errorDescription: String? {
        "服务器状态面板支持 Linux 与 Windows（PowerShell）主机，当前主机无法读取：" + detail
    }
}
private struct WindowsProbe: Decodable {
    struct Disk: Decodable { let device: String?; let mount: String?; let total: Double?; let free: Double? }
    struct Interface: Decodable { let name: String?; let received: Double?; let sent: Double? }
    let hostname: String?, kernel: String?, cpuModel: String?, cores: Int?
    let cpuTotal: Double?, cpuIdle: Double?, uptime: Double?
    let memoryTotal: Double?, memoryAvailable: Double?, swapTotal: Double?, swapFree: Double?
    let disks: FlexibleList<Disk>?, network: FlexibleList<Interface>?
}
/// Windows PowerShell 5.1 can serialize an array as one object or as {"value": [...], "Count": n}.
private struct FlexibleList<Element: Decodable>: Decodable {
    let items: [Element]
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let list = try? container.decode([Element].self) {
            items = list
        } else if let wrapped = try? container.decode(ValueWrapper<Element>.self) {
            items = wrapped.value
        } else {
            items = [try container.decode(Element.self)]
        }
    }
}
private struct ValueWrapper<Element: Decodable>: Decodable { let value: [Element] }

/// One cache per observed SSH session. Disk probes are rate-limited independently.
public actor ServerSampler {
    private var metadata: String?
    private var disks = ""
    private var diskReadAt = Date.distantPast
    public private(set) var diskWarning = ""
    public private(set) var platform: ServerPlatform?
    /// Each Windows sample starts PowerShell, so it runs less often to stay light on the host.
    public var refreshInterval: Duration { platform == .windows ? .seconds(3) : .seconds(1) }
    public init() {}
    public func sample(using session: SSHSessionService) async throws -> ServerSample {
        if platform == nil {
            do {
                metadata = RemoteText.decode(
                    try await session.execute(ServerMonitor.metadataCommand, maximumBytes: 16384))
                platform = .linux
            } catch let linuxError {
                try Task.checkCancellation()
                let linuxFailure = linuxError.localizedDescription
                if linuxFailure.contains("requires Linux") { throw UnsupportedServerPlatform(detail: linuxFailure) }
                do {
                    let sample = try await windowsSample(using: session)
                    platform = .windows
                    return sample
                } catch {
                    try Task.checkCancellation()
                    // Both commands ran and failed: neither a POSIX shell nor PowerShell can report status.
                    let ran = { (text: String) in text.contains("远端命令未成功完成") }
                    if ran(linuxFailure) && ran(error.localizedDescription) {
                        throw UnsupportedServerPlatform(detail: error.localizedDescription)
                    }
                    throw linuxError
                }
            }
        }
        if platform == .windows { return try await windowsSample(using: session) }
        if Date().timeIntervalSince(diskReadAt) >= 30 {
            diskReadAt = Date()
            do {
                disks = String(
                    decoding: try await session.execute(ServerMonitor.diskCommand, maximumBytes: 256 * 1024),
                    as: UTF8.self)
                diskWarning = ""
            } catch {
                try Task.checkCancellation()
                diskWarning = "磁盘采样失败，保留上次结果：" + error.localizedDescription
            }
        }
        let fast = String(
            decoding: try await session.execute(ServerMonitor.fastCommand, maximumBytes: 256 * 1024), as: UTF8.self)
        return try ServerMonitor.parse((metadata ?? "") + "\n" + fast + "\n" + disks)
    }
    private func windowsSample(using session: SSHSessionService) async throws -> ServerSample {
        let output = try await session.execute(
            ServerMonitor.windowsCommand, maximumBytes: 256 * 1024, timeout: .seconds(20))
        return try ServerMonitor.parseWindows(RemoteText.decode(output))
    }
}
