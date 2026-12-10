import Darwin
import Foundation

public enum MemoryPressureLevel: String, Codable, Comparable, Sendable {
    case normal
    case warning
    case critical

    private var rank: Int {
        switch self {
        case .normal: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }

    public static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    public var displayName: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

public struct SystemMemorySnapshot: Codable, Equatable, Sendable {
    public var totalBytes: UInt64
    public var activeBytes: UInt64
    public var inactiveBytes: UInt64
    public var wiredBytes: UInt64
    public var compressedBytes: UInt64
    public var freeBytes: UInt64
    public var swapTotalBytes: UInt64
    public var swapUsedBytes: UInt64
    public var pressureLevel: MemoryPressureLevel

    public var usedBytes: UInt64 { activeBytes &+ wiredBytes &+ compressedBytes }
    public var availableBytes: UInt64 { freeBytes &+ inactiveBytes }

    public init(
        totalBytes: UInt64,
        activeBytes: UInt64,
        inactiveBytes: UInt64,
        wiredBytes: UInt64,
        compressedBytes: UInt64,
        freeBytes: UInt64,
        swapTotalBytes: UInt64,
        swapUsedBytes: UInt64,
        pressureLevel: MemoryPressureLevel
    ) {
        self.totalBytes = totalBytes
        self.activeBytes = activeBytes
        self.inactiveBytes = inactiveBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.freeBytes = freeBytes
        self.swapTotalBytes = swapTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.pressureLevel = pressureLevel
    }

    public static func capture() -> SystemMemorySnapshot {
        var totalBytes: UInt64 = 0
        var totalSize = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &totalBytes, &totalSize, nil, 0)

        let host = mach_host_self()
        var pageSize: vm_size_t = vm_size_t(vm_kernel_page_size)
        host_page_size(host, &pageSize)
        let page = UInt64(pageSize)

        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }

        let active = kr == KERN_SUCCESS ? UInt64(vmStats.active_count) &* page : 0
        let inactive = kr == KERN_SUCCESS ? UInt64(vmStats.inactive_count) &* page : 0
        let wired = kr == KERN_SUCCESS ? UInt64(vmStats.wire_count) &* page : 0
        let compressed = kr == KERN_SUCCESS ? UInt64(vmStats.compressor_page_count) &* page : 0
        let free = kr == KERN_SUCCESS ? UInt64(vmStats.free_count) &* page : 0

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)

        var rawPressure: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &rawPressure, &pressureSize, nil, 0)
        let pressure: MemoryPressureLevel
        if rawPressure >= 4 {
            pressure = .critical
        } else if rawPressure >= 2 {
            pressure = .warning
        } else {
            pressure = .normal
        }

        return SystemMemorySnapshot(
            totalBytes: totalBytes,
            activeBytes: active,
            inactiveBytes: inactive,
            wiredBytes: wired,
            compressedBytes: compressed,
            freeBytes: free,
            swapTotalBytes: swap.xsu_total,
            swapUsedBytes: swap.xsu_used,
            pressureLevel: pressure
        )
    }
}

public enum ProcessMemoryRole: String, Codable, Hashable, Sendable {
    case cell
    case game
    case steam
    case wineHelper
    case other

    public var displayName: String {
        switch self {
        case .cell: return "Cell"
        case .game: return "Game"
        case .steam: return "Steam"
        case .wineHelper: return "Wine Helper"
        case .other: return "Other"
        }
    }
}

public struct ProcessMemorySnapshot: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var pid: pid_t
    public var name: String
    public var executable: String
    public var containerID: UUID?
    public var role: ProcessMemoryRole
    public var startedAt: Date?
    public var footprintBytes: UInt64
    public var peakFootprintBytes: UInt64
    public var residentBytes: UInt64
    public var wiredBytes: UInt64
    public var diskReadBytes: UInt64
    public var diskWriteBytes: UInt64
    public var cpuTimeSeconds: Double

    public var id: String { "\(pid)-\(Int(startedAt?.timeIntervalSince1970 ?? 0))" }

    public init(
        pid: pid_t,
        name: String,
        executable: String,
        containerID: UUID? = nil,
        role: ProcessMemoryRole,
        startedAt: Date? = nil,
        footprintBytes: UInt64,
        peakFootprintBytes: UInt64,
        residentBytes: UInt64,
        wiredBytes: UInt64,
        diskReadBytes: UInt64,
        diskWriteBytes: UInt64,
        cpuTimeSeconds: Double
    ) {
        self.pid = pid
        self.name = name
        self.executable = executable
        self.containerID = containerID
        self.role = role
        self.startedAt = startedAt
        self.footprintBytes = footprintBytes
        self.peakFootprintBytes = peakFootprintBytes
        self.residentBytes = residentBytes
        self.wiredBytes = wiredBytes
        self.diskReadBytes = diskReadBytes
        self.diskWriteBytes = diskWriteBytes
        self.cpuTimeSeconds = cpuTimeSeconds
    }
}

public struct MemorySample: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var system: SystemMemorySnapshot
    public var processes: [ProcessMemorySnapshot]

    public var totalTrackedFootprintBytes: UInt64 {
        processes.reduce(0) { $0 &+ $1.footprintBytes }
    }

    public init(timestamp: Date = Date(), system: SystemMemorySnapshot, processes: [ProcessMemorySnapshot]) {
        self.timestamp = timestamp
        self.system = system
        self.processes = processes
    }
}

public enum MemorySampler {
    public struct ProcessUsage: Equatable, Sendable {
        public var footprintBytes: UInt64
        public var peakFootprintBytes: UInt64
        public var residentBytes: UInt64
        public var wiredBytes: UInt64
        public var diskReadBytes: UInt64
        public var diskWriteBytes: UInt64
        public var cpuTimeSeconds: Double
    }

    private static let timebaseSecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let numer = Double(info.numer)
        let denom = Double(max(1, info.denom))
        return (numer / denom) / 1_000_000_000.0
    }()

    private static let steamExecutables: Set<String> = [
        "steam.exe", "steamwebhelper.exe", "steamwebhelper_real.exe",
        "steamservice.exe", "steamerrorreporter.exe", "streaming_client.exe"
    ]

    public static func sampleProcess(pid: pid_t) -> ProcessUsage? {
        guard pid > 0 else { return nil }
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        let cpuTicks = Double(info.ri_user_time &+ info.ri_system_time)
        return ProcessUsage(
            footprintBytes: info.ri_phys_footprint,
            peakFootprintBytes: info.ri_lifetime_max_phys_footprint,
            residentBytes: info.ri_resident_size,
            wiredBytes: info.ri_wired_size,
            diskReadBytes: info.ri_diskio_bytesread,
            diskWriteBytes: info.ri_diskio_byteswritten,
            cpuTimeSeconds: cpuTicks * timebaseSecondsPerTick
        )
    }

    public static func captureSample(
        containers: [Container],
        apps: [AppEntry] = [],
        runtimesRoot: URL = CellPaths.runtimes
    ) -> MemorySample {
        let now = Date()
        let system = SystemMemorySnapshot.capture()
        var snapshots: [ProcessMemorySnapshot] = []

        let selfPID = getpid()
        if let selfUsage = sampleProcess(pid: selfPID) {
            let exe = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "Cell"
            snapshots.append(ProcessMemorySnapshot(
                pid: selfPID,
                name: ProcessInfo.processInfo.processName,
                executable: exe,
                containerID: nil,
                role: .cell,
                startedAt: WineProcessScanner.startTime(of: selfPID),
                footprintBytes: selfUsage.footprintBytes,
                peakFootprintBytes: selfUsage.peakFootprintBytes,
                residentBytes: selfUsage.residentBytes,
                wiredBytes: selfUsage.wiredBytes,
                diskReadBytes: selfUsage.diskReadBytes,
                diskWriteBytes: selfUsage.diskWriteBytes,
                cpuTimeSeconds: selfUsage.cpuTimeSeconds
            ))
        }

        let wineProcesses = WineProcessScanner.detailedProcesses(containers: containers, runtimesRoot: runtimesRoot)
        for proc in wineProcesses {
            guard let usage = sampleProcess(pid: proc.pid) else { continue }
            let role = classify(proc, apps: apps)
            snapshots.append(ProcessMemorySnapshot(
                pid: proc.pid,
                name: proc.name,
                executable: proc.executable,
                containerID: proc.containerID,
                role: role,
                startedAt: proc.startedAt,
                footprintBytes: usage.footprintBytes,
                peakFootprintBytes: usage.peakFootprintBytes,
                residentBytes: usage.residentBytes,
                wiredBytes: usage.wiredBytes,
                diskReadBytes: usage.diskReadBytes,
                diskWriteBytes: usage.diskWriteBytes,
                cpuTimeSeconds: usage.cpuTimeSeconds
            ))
        }

        snapshots.sort { lhs, rhs in
            if lhs.footprintBytes != rhs.footprintBytes { return lhs.footprintBytes > rhs.footprintBytes }
            if lhs.residentBytes != rhs.residentBytes { return lhs.residentBytes > rhs.residentBytes }
            return lhs.pid < rhs.pid
        }
        return MemorySample(timestamp: now, system: system, processes: snapshots)
    }

    private static func classify(_ process: WineProcessScanner.DetailedSessionProcess, apps: [AppEntry]) -> ProcessMemoryRole {
        let lower = process.name.lowercased()
        if process.isServer || WineProcessScanner.helpers.contains(lower) {
            return .wineHelper
        }
        if steamExecutables.contains(lower) {
            return .steam
        }
        let wineProc = WineProcess(pid: process.pid, containerID: process.containerID, executable: process.executable, startedAt: process.startedAt)
        if apps.contains(where: { $0.containerID == process.containerID && $0.kind != .steamClient && WineProcessScanner.belongs(wineProc, to: $0) }) {
            return .game
        }
        if lower.hasSuffix(".exe") {
            return .game
        }
        return .other
    }
}

public enum VMRegionCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case gpuMetal = "Metal / GPU"
    case nativeHeap = "Native Heap"
    case wineVM = "Wine / Virtual Memory"
    case mappedFiles = "Mapped Files"
    case other = "Other"

    public var id: String { rawValue }

    public static func classify(_ regionType: String) -> VMRegionCategory {
        let lower = regionType.lowercased()
        let gpuNeedles = ["ioaccelerator", "iosurface", "iokit", "coreanimation", "cg image", "opengl", "metal", "agx", "graphics"]
        if gpuNeedles.contains(where: { lower.contains($0) }) {
            return .gpuMetal
        }
        if lower.hasPrefix("malloc") || lower.contains("malloc ") {
            return .nativeHeap
        }
        let wineNeedles = ["vm_allocate", "memory tag=", "rosetta", "wine"]
        if wineNeedles.contains(where: { lower.contains($0) }) {
            return .wineVM
        }
        let mappedNeedles = [
            "mapped file", "__text", "__data", "__linkedit", "__auth", "__objc", "__tpro",
            "unused but dirty shlib", "dyld", "shared memory"
        ]
        if mappedNeedles.contains(where: { lower.contains($0) }) {
            return .mappedFiles
        }
        return .other
    }
}

public struct VMRegionSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var regionType: String
    public var category: VMRegionCategory
    public var virtualBytes: UInt64
    public var residentBytes: UInt64
    public var dirtyBytes: UInt64
    public var swappedBytes: UInt64
    public var regionCount: Int

    public var id: String { regionType }

    public var dirtyAndSwappedBytes: UInt64 { dirtyBytes &+ swappedBytes }

    public init(
        regionType: String,
        category: VMRegionCategory? = nil,
        virtualBytes: UInt64,
        residentBytes: UInt64,
        dirtyBytes: UInt64,
        swappedBytes: UInt64,
        regionCount: Int
    ) {
        self.regionType = regionType
        self.category = category ?? VMRegionCategory.classify(regionType)
        self.virtualBytes = virtualBytes
        self.residentBytes = residentBytes
        self.dirtyBytes = dirtyBytes
        self.swappedBytes = swappedBytes
        self.regionCount = regionCount
    }
}

public struct MemoryDeepSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var timestamp: Date
    public var pid: pid_t
    public var processName: String
    public var footprintBytes: UInt64
    public var totalVirtualBytes: UInt64
    public var totalResidentBytes: UInt64
    public var totalDirtyBytes: UInt64
    public var totalSwappedBytes: UInt64
    public var totalRegions: Int
    public var regions: [VMRegionSummary]

    public var id: String { "\(pid)-\(Int(timestamp.timeIntervalSince1970 * 1000))" }

    public init(
        timestamp: Date = Date(),
        pid: pid_t,
        processName: String,
        footprintBytes: UInt64,
        totalVirtualBytes: UInt64,
        totalResidentBytes: UInt64,
        totalDirtyBytes: UInt64,
        totalSwappedBytes: UInt64,
        totalRegions: Int,
        regions: [VMRegionSummary]
    ) {
        self.timestamp = timestamp
        self.pid = pid
        self.processName = processName
        self.footprintBytes = footprintBytes
        self.totalVirtualBytes = totalVirtualBytes
        self.totalResidentBytes = totalResidentBytes
        self.totalDirtyBytes = totalDirtyBytes
        self.totalSwappedBytes = totalSwappedBytes
        self.totalRegions = totalRegions
        self.regions = regions
    }

    public func bytesByCategory(preferDirtyAndSwapped: Bool = true) -> [VMRegionCategory: UInt64] {
        var result: [VMRegionCategory: UInt64] = [:]
        for category in VMRegionCategory.allCases { result[category] = 0 }
        for region in regions {
            let value = preferDirtyAndSwapped ? region.dirtyAndSwappedBytes : region.residentBytes
            result[region.category, default: 0] &+= value
        }
        return result
    }

    public static func capture(pid: pid_t, processName: String, timeout: TimeInterval = 10) -> MemoryDeepSnapshot? {
        guard pid > 0 else { return nil }
        let usage = MemorySampler.sampleProcess(pid: pid)
        guard let result = try? ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/vmmap"),
            arguments: ["-summary", "\(pid)"],
            timeout: timeout
        ), result.succeeded else {
            return nil
        }
        return parseVMMapSummary(
            result.stdout,
            pid: pid,
            processName: processName,
            footprintBytes: usage?.footprintBytes ?? 0
        )
    }

    public static func parseVMMapSummary(
        _ output: String,
        pid: pid_t,
        processName: String,
        footprintBytes: UInt64 = 0,
        timestamp: Date = Date()
    ) -> MemoryDeepSnapshot? {
        let lines = output.components(separatedBy: .newlines)
        var parsedFootprint: UInt64 = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Physical footprint:") {
                let tail = trimmed.dropFirst("Physical footprint:".count).trimmingCharacters(in: .whitespaces)
                if let token = tail.split(whereSeparator: { $0.isWhitespace }).first,
                   let value = parseByteToken(String(token)) {
                    parsedFootprint = value
                }
            }
        }

        guard let headerIndex = lines.firstIndex(where: { $0.contains("REGION TYPE") && $0.contains("COUNT") }) else {
            return nil
        }

        var rowStart = headerIndex + 1
        while rowStart < lines.count {
            let trimmed = lines[rowStart].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("===") {
                rowStart += 1
                break
            }
            rowStart += 1
        }
        guard rowStart < lines.count else { return nil }

        var regions: [VMRegionSummary] = []
        var totalVirtual: UInt64 = 0
        var totalResident: UInt64 = 0
        var totalDirty: UInt64 = 0
        var totalSwapped: UInt64 = 0
        var totalRegions = 0
        var sawEndSeparator = false

        for line in lines[rowStart...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("===") {
                sawEndSeparator = true
                continue
            }
            if sawEndSeparator && trimmed.hasPrefix("TOTAL") {
                if let parsed = parseRow(trimmed, expectingName: "TOTAL") {
                    totalVirtual = parsed.virtualBytes
                    totalResident = parsed.residentBytes
                    totalDirty = parsed.dirtyBytes
                    totalSwapped = parsed.swappedBytes
                    totalRegions = parsed.regionCount
                }
                break
            }
            guard !sawEndSeparator else { break }
            if let summary = parseRow(trimmed) {
                regions.append(summary)
            }
        }

        guard !regions.isEmpty || totalRegions > 0 else { return nil }
        if totalRegions == 0 {
            totalVirtual = regions.reduce(0) { $0 &+ $1.virtualBytes }
            totalResident = regions.reduce(0) { $0 &+ $1.residentBytes }
            totalDirty = regions.reduce(0) { $0 &+ $1.dirtyBytes }
            totalSwapped = regions.reduce(0) { $0 &+ $1.swappedBytes }
            totalRegions = regions.reduce(0) { $0 + $1.regionCount }
        }
        regions.sort { lhs, rhs in
            if lhs.dirtyAndSwappedBytes != rhs.dirtyAndSwappedBytes { return lhs.dirtyAndSwappedBytes > rhs.dirtyAndSwappedBytes }
            if lhs.residentBytes != rhs.residentBytes { return lhs.residentBytes > rhs.residentBytes }
            return lhs.regionCount > rhs.regionCount
        }

        return MemoryDeepSnapshot(
            timestamp: timestamp,
            pid: pid,
            processName: processName,
            footprintBytes: footprintBytes > 0 ? footprintBytes : parsedFootprint,
            totalVirtualBytes: totalVirtual,
            totalResidentBytes: totalResident,
            totalDirtyBytes: totalDirty,
            totalSwappedBytes: totalSwapped,
            totalRegions: totalRegions,
            regions: regions
        )
    }

    private struct TokenSlice {
        let text: String
        let start: String.Index
    }

    private static func tokenizeWithIndices(_ line: String) -> [TokenSlice] {
        var result: [TokenSlice] = []
        var i = line.startIndex
        while i < line.endIndex {
            while i < line.endIndex && line[i].isWhitespace {
                i = line.index(after: i)
            }
            if i == line.endIndex { break }
            let start = i
            while i < line.endIndex && !line[i].isWhitespace {
                i = line.index(after: i)
            }
            result.append(TokenSlice(text: String(line[start..<i]), start: start))
        }
        return result
    }

    private static func parseRow(_ line: String, expectingName: String? = nil) -> VMRegionSummary? {
        let tokens = tokenizeWithIndices(line)
        guard tokens.count >= 8 else { return nil }

        // Columns: REGION TYPE (1+ tokens) | VIRTUAL | RESIDENT | DIRTY | SWAPPED | VOLATILE | NONVOL | EMPTY | COUNT [optional notes...]
        // Walk from right-to-left (stopping as soon as we match) or left-to-right checking exact column shapes.
        let minStart = expectingName != nil ? 1 : 1
        guard tokens.count >= minStart + 8 else { return nil }
        for idx in (minStart...(tokens.count - 8)).reversed() {
            guard let virtualBytes = parseByteToken(tokens[idx].text),
                  let residentBytes = parseByteToken(tokens[idx + 1].text),
                  let dirtyBytes = parseByteToken(tokens[idx + 2].text),
                  let swappedBytes = parseByteToken(tokens[idx + 3].text),
                  parseByteToken(tokens[idx + 4].text) != nil,
                  parseByteToken(tokens[idx + 5].text) != nil,
                  parseByteToken(tokens[idx + 6].text) != nil,
                  let count = Int(tokens[idx + 7].text) else {
                continue
            }
            // Ensure `idx` isn't shifted right into a trailing note column when an integer happened to appear there.
            let name = String(line[..<tokens[idx].start]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            if let expectingName, name != expectingName { continue }
            // Also verify the token at idx + 7 is pure ASCII digits without suffix.
            guard tokens[idx + 7].text.allSatisfy(\.isNumber) else { continue }
            return VMRegionSummary(
                regionType: name,
                virtualBytes: virtualBytes,
                residentBytes: residentBytes,
                dirtyBytes: dirtyBytes,
                swappedBytes: swappedBytes,
                regionCount: count
            )
        }
        return nil
    }

    static func parseByteToken(_ token: String) -> UInt64? {
        if token == "--" { return 0 }
        guard let last = token.last else { return nil }
        let upper = last.uppercased()
        let multiplier: Double
        let numberPart: Substring
        switch upper {
        case "B":
            multiplier = 1
            numberPart = token.dropLast()
        case "K":
            multiplier = 1024
            numberPart = token.dropLast()
        case "M":
            multiplier = 1024 * 1024
            numberPart = token.dropLast()
        case "G":
            multiplier = 1024 * 1024 * 1024
            numberPart = token.dropLast()
        case "T":
            multiplier = 1024 * 1024 * 1024 * 1024
            numberPart = token.dropLast()
        default:
            guard token.allSatisfy(\.isNumber), let raw = UInt64(token) else { return nil }
            return raw
        }
        guard !numberPart.isEmpty, let scalar = Double(numberPart), scalar.isFinite, scalar >= 0 else { return nil }
        let scaled = scalar * multiplier
        guard scaled < Double(UInt64.max) else { return nil }
        return UInt64(scaled.rounded())
    }
}

public struct VMRegionDelta: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var regionType: String
    public var category: VMRegionCategory
    public var virtualDeltaBytes: Int64
    public var residentDeltaBytes: Int64
    public var dirtyDeltaBytes: Int64
    public var swappedDeltaBytes: Int64
    public var regionCountDelta: Int

    public var id: String { regionType }
    public var dirtyAndSwappedDeltaBytes: Int64 { dirtyDeltaBytes + swappedDeltaBytes }
    public var primaryGrowthBytes: Int64 {
        dirtyAndSwappedDeltaBytes != 0 ? dirtyAndSwappedDeltaBytes : residentDeltaBytes
    }
}

public struct MemoryDeepDiff: Codable, Equatable, Sendable {
    public var fromTimestamp: Date
    public var toTimestamp: Date
    public var pid: pid_t
    public var processName: String
    public var elapsedSeconds: TimeInterval
    public var footprintDeltaBytes: Int64
    public var totalDirtyDeltaBytes: Int64
    public var totalResidentDeltaBytes: Int64
    public var totalRegionCountDelta: Int
    public var regionDeltas: [VMRegionDelta]

    public static func diff(from earlier: MemoryDeepSnapshot, to later: MemoryDeepSnapshot) -> MemoryDeepDiff {
        var earlierMap: [String: VMRegionSummary] = [:]
        for item in earlier.regions { earlierMap[item.regionType] = item }
        var laterMap: [String: VMRegionSummary] = [:]
        for item in later.regions { laterMap[item.regionType] = item }

        let allKeys = Set(earlierMap.keys).union(laterMap.keys)
        var deltas: [VMRegionDelta] = []
        for key in allKeys {
            let old = earlierMap[key]
            let new = laterMap[key]
            let vDelta = signedDelta(new?.virtualBytes ?? 0, old?.virtualBytes ?? 0)
            let rDelta = signedDelta(new?.residentBytes ?? 0, old?.residentBytes ?? 0)
            let dDelta = signedDelta(new?.dirtyBytes ?? 0, old?.dirtyBytes ?? 0)
            let sDelta = signedDelta(new?.swappedBytes ?? 0, old?.swappedBytes ?? 0)
            let cDelta = (new?.regionCount ?? 0) - (old?.regionCount ?? 0)
            if vDelta == 0 && rDelta == 0 && dDelta == 0 && sDelta == 0 && cDelta == 0 { continue }
            let category = (new ?? old)?.category ?? VMRegionCategory.classify(key)
            deltas.append(VMRegionDelta(
                regionType: key,
                category: category,
                virtualDeltaBytes: vDelta,
                residentDeltaBytes: rDelta,
                dirtyDeltaBytes: dDelta,
                swappedDeltaBytes: sDelta,
                regionCountDelta: cDelta
            ))
        }

        deltas.sort { lhs, rhs in
            if lhs.dirtyAndSwappedDeltaBytes != rhs.dirtyAndSwappedDeltaBytes {
                return lhs.dirtyAndSwappedDeltaBytes > rhs.dirtyAndSwappedDeltaBytes
            }
            if lhs.residentDeltaBytes != rhs.residentDeltaBytes {
                return lhs.residentDeltaBytes > rhs.residentDeltaBytes
            }
            return lhs.regionCountDelta > rhs.regionCountDelta
        }

        return MemoryDeepDiff(
            fromTimestamp: earlier.timestamp,
            toTimestamp: later.timestamp,
            pid: later.pid,
            processName: later.processName,
            elapsedSeconds: max(0, later.timestamp.timeIntervalSince(earlier.timestamp)),
            footprintDeltaBytes: signedDelta(later.footprintBytes, earlier.footprintBytes),
            totalDirtyDeltaBytes: signedDelta(later.totalDirtyBytes, earlier.totalDirtyBytes),
            totalResidentDeltaBytes: signedDelta(later.totalResidentBytes, earlier.totalResidentBytes),
            totalRegionCountDelta: later.totalRegions - earlier.totalRegions,
            regionDeltas: deltas
        )
    }

    private static func signedDelta(_ later: UInt64, _ earlier: UInt64) -> Int64 {
        if later >= earlier {
            let diff = later - earlier
            return diff <= UInt64(Int64.max) ? Int64(diff) : Int64.max
        } else {
            let diff = earlier - later
            return diff <= UInt64(Int64.max) ? -Int64(diff) : Int64.min
        }
    }
}

public enum LeakSeverity: String, Codable, Comparable, Sendable {
    case healthy
    case elevated
    case suspectedLeak
    case criticalLeak

    private var rank: Int {
        switch self {
        case .healthy: return 0
        case .elevated: return 1
        case .suspectedLeak: return 2
        case .criticalLeak: return 3
        }
    }

    public static func < (lhs: LeakSeverity, rhs: LeakSeverity) -> Bool {
        lhs.rank < rhs.rank
    }

    public var displayName: String {
        switch self {
        case .healthy: return "Healthy"
        case .elevated: return "Elevated"
        case .suspectedLeak: return "Suspected Leak"
        case .criticalLeak: return "Critical Leak"
        }
    }
}

public struct ProcessLeakSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var pid: pid_t
    public var name: String
    public var role: ProcessMemoryRole
    public var sampleCount: Int
    public var durationSeconds: TimeInterval
    public var startFootprintBytes: UInt64
    public var endFootprintBytes: UInt64
    public var peakFootprintBytes: UInt64
    public var netGrowthBytes: Int64
    public var slopeBytesPerMinute: Double
    public var monotonicGrowthRatio: Double
    public var diskWriteDeltaBytes: UInt64
    public var severity: LeakSeverity
    public var deepDiff: MemoryDeepDiff?
    public var topGrowingRegions: [VMRegionDelta]
}

public struct MemoryLeakReport: Codable, Equatable, Sendable {
    public var startTimestamp: Date?
    public var endTimestamp: Date?
    public var durationSeconds: TimeInterval
    public var sampleCount: Int
    public var peakSystemUsedBytes: UInt64
    public var peakSystemWiredBytes: UInt64
    public var peakSystemCompressedBytes: UInt64
    public var swapDeltaBytes: Int64
    public var maxPressureLevel: MemoryPressureLevel
    public var overallSeverity: LeakSeverity
    public var processSummaries: [ProcessLeakSummary]
    public var highlights: [String]

    public static func analyze(samples: [MemorySample], deepSnapshots: [MemoryDeepSnapshot] = []) -> MemoryLeakReport {
        guard let firstSample = samples.first, let lastSample = samples.last else {
            return MemoryLeakReport(
                startTimestamp: nil,
                endTimestamp: nil,
                durationSeconds: 0,
                sampleCount: 0,
                peakSystemUsedBytes: 0,
                peakSystemWiredBytes: 0,
                peakSystemCompressedBytes: 0,
                swapDeltaBytes: 0,
                maxPressureLevel: .normal,
                overallSeverity: .healthy,
                processSummaries: [],
                highlights: ["No memory samples recorded yet."]
            )
        }

        let duration = max(0, lastSample.timestamp.timeIntervalSince(firstSample.timestamp))
        let peakUsed = samples.map(\.system.usedBytes).max() ?? 0
        let peakWired = samples.map(\.system.wiredBytes).max() ?? 0
        let peakCompressed = samples.map(\.system.compressedBytes).max() ?? 0
        let swapDelta: Int64 = lastSample.system.swapUsedBytes >= firstSample.system.swapUsedBytes
            ? Int64(min(lastSample.system.swapUsedBytes - firstSample.system.swapUsedBytes, UInt64(Int64.max)))
            : -Int64(min(firstSample.system.swapUsedBytes - lastSample.system.swapUsedBytes, UInt64(Int64.max)))
        let maxPressure = samples.map(\.system.pressureLevel).max() ?? .normal

        var deepByPID: [pid_t: [MemoryDeepSnapshot]] = [:]
        for deep in deepSnapshots {
            deepByPID[deep.pid, default: []].append(deep)
        }
        for pid in deepByPID.keys {
            deepByPID[pid]?.sort { $0.timestamp < $1.timestamp }
        }

        struct Observation {
            let timestamp: Date
            let snapshot: ProcessMemorySnapshot
        }
        var seriesByID: [String: [Observation]] = [:]
        for sample in samples {
            for proc in sample.processes {
                seriesByID[proc.id, default: []].append(Observation(timestamp: sample.timestamp, snapshot: proc))
            }
        }

        var summaries: [ProcessLeakSummary] = []
        for (id, series) in seriesByID {
            let sorted = series.sorted { $0.timestamp < $1.timestamp }
            guard let firstObs = sorted.first, let lastObs = sorted.last else { continue }
            let procDuration = max(0, lastObs.timestamp.timeIntervalSince(firstObs.timestamp))
            let startFP = firstObs.snapshot.footprintBytes
            let endFP = lastObs.snapshot.footprintBytes
            let peakFP = max(sorted.map(\.snapshot.footprintBytes).max() ?? 0, lastObs.snapshot.peakFootprintBytes)
            let netGrowth: Int64 = endFP >= startFP
                ? Int64(min(endFP - startFP, UInt64(Int64.max)))
                : -Int64(min(startFP - endFP, UInt64(Int64.max)))
            let writeDelta = lastObs.snapshot.diskWriteBytes >= firstObs.snapshot.diskWriteBytes
                ? lastObs.snapshot.diskWriteBytes - firstObs.snapshot.diskWriteBytes
                : 0

            // Skip initial shader/map warmup if session is at least 90s long and enough tail points remain.
            let eval: [Observation]
            if procDuration >= 90 {
                let cutoff = firstObs.timestamp.addingTimeInterval(min(procDuration * 0.2, 30.0))
                let trimmed = sorted.filter { $0.timestamp >= cutoff }
                eval = trimmed.count >= 4 ? trimmed : sorted
            } else {
                eval = sorted
            }

            let slopePerMin = linearSlopeBytesPerMinute(eval.map { ($0.timestamp, $0.snapshot.footprintBytes) })
            let increases = zip(eval, eval.dropFirst()).reduce(0) { count, pair in
                count + (pair.1.snapshot.footprintBytes > pair.0.snapshot.footprintBytes ? 1 : 0)
            }
            let monotonicRatio = eval.count > 1 ? Double(increases) / Double(eval.count - 1) : 0

            let deepList = deepByPID[lastObs.snapshot.pid] ?? []
            let deepDiff: MemoryDeepDiff?
            if let earliestDeep = deepList.first, let latestDeep = deepList.last, deepList.count >= 2 {
                deepDiff = MemoryDeepDiff.diff(from: earliestDeep, to: latestDeep)
            } else {
                deepDiff = nil
            }
            let topRegions = deepDiff?.regionDeltas.filter { $0.primaryGrowthBytes > 0 || $0.regionCountDelta > 0 }.prefix(5).map { $0 } ?? []

            let evalDuration = max(0, (eval.last?.timestamp.timeIntervalSince(eval.first?.timestamp ?? firstObs.timestamp)) ?? 0)
            let severity = classifySeverity(
                role: lastObs.snapshot.role,
                slopeBytesPerMin: slopePerMin,
                netGrowthBytes: netGrowth,
                peakFootprintBytes: peakFP,
                endFootprintBytes: endFP,
                monotonicRatio: monotonicRatio,
                durationSeconds: evalDuration
            )

            summaries.append(ProcessLeakSummary(
                id: id,
                pid: lastObs.snapshot.pid,
                name: lastObs.snapshot.name,
                role: lastObs.snapshot.role,
                sampleCount: sorted.count,
                durationSeconds: procDuration,
                startFootprintBytes: startFP,
                endFootprintBytes: endFP,
                peakFootprintBytes: peakFP,
                netGrowthBytes: netGrowth,
                slopeBytesPerMinute: slopePerMin,
                monotonicGrowthRatio: monotonicRatio,
                diskWriteDeltaBytes: writeDelta,
                severity: severity,
                deepDiff: deepDiff,
                topGrowingRegions: topRegions
            ))
        }

        summaries.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            if lhs.slopeBytesPerMinute != rhs.slopeBytesPerMinute { return lhs.slopeBytesPerMinute > rhs.slopeBytesPerMinute }
            return lhs.peakFootprintBytes > rhs.peakFootprintBytes
        }

        let overall = summaries.map(\.severity).max() ?? .healthy
        var highlights: [String] = []
        if maxPressure >= .warning {
            highlights.append("macOS reported \(maxPressure.displayName.lowercased()) memory pressure (peak wired \(formatBytes(peakWired)), compressed \(formatBytes(peakCompressed))).")
        }
        if swapDelta > 256 * 1024 * 1024 {
            highlights.append("Swap usage increased by \(formatBytes(UInt64(swapDelta))) during this session.")
        }
        for summary in summaries where summary.severity >= .elevated {
            let mbPerMin = summary.slopeBytesPerMinute / (1024 * 1024)
            var line = String(
                format: "%@ (%@): %+.1f MB/min (start %@, end %@, peak %@)",
                summary.name,
                summary.severity.displayName,
                mbPerMin,
                formatBytes(summary.startFootprintBytes),
                formatBytes(summary.endFootprintBytes),
                formatBytes(summary.peakFootprintBytes)
            )
            if let top = summary.topGrowingRegions.first {
                line += " — top VM growth: \(top.regionType) (\(formatSignedBytes(top.primaryGrowthBytes)), \(top.regionCountDelta >= 0 ? "+\(top.regionCountDelta)" : "\(top.regionCountDelta)") regions)"
            }
            highlights.append(line)
        }
        if highlights.isEmpty {
            if let top = summaries.first {
                highlights.append("No sustained leak detected. Largest process: \(top.name) at peak \(formatBytes(top.peakFootprintBytes)).")
            } else {
                highlights.append("No sustained memory leak detected.")
            }
        }

        return MemoryLeakReport(
            startTimestamp: firstSample.timestamp,
            endTimestamp: lastSample.timestamp,
            durationSeconds: duration,
            sampleCount: samples.count,
            peakSystemUsedBytes: peakUsed,
            peakSystemWiredBytes: peakWired,
            peakSystemCompressedBytes: peakCompressed,
            swapDeltaBytes: swapDelta,
            maxPressureLevel: maxPressure,
            overallSeverity: overall,
            processSummaries: summaries,
            highlights: highlights
        )
    }

    public func markdownSummary(recordingTitle: String? = nil) -> String {
        var lines: [String] = []
        let heading = recordingTitle.map { "# Cell Memory Analysis — \($0)" } ?? "# Cell Memory Analysis"
        lines.append(heading)
        lines.append("")
        lines.append("- **Overall Status:** \(overallSeverity.displayName)")
        lines.append("- **Duration:** \(Int(durationSeconds.rounded()))s (\(sampleCount) samples)")
        lines.append("- **Max Pressure:** \(maxPressureLevel.displayName)")
        lines.append("- **Peak System Used / Wired / Compressed:** \(Self.formatBytes(peakSystemUsedBytes)) / \(Self.formatBytes(peakSystemWiredBytes)) / \(Self.formatBytes(peakSystemCompressedBytes))")
        lines.append("- **Swap Delta:** \(Self.formatSignedBytes(swapDeltaBytes))")
        lines.append("")
        lines.append("## Highlights")
        for item in highlights {
            lines.append("- \(item)")
        }
        if !processSummaries.isEmpty {
            lines.append("")
            lines.append("## Processes")
            for proc in processSummaries {
                let mbPerMin = proc.slopeBytesPerMinute / (1024 * 1024)
                lines.append(String(
                    format: "- **%@** (`%d`, %@) — **%@**: `%+.1f MB/min`, net `%@`, peak `%@`, monotonic `%.0f%%`, disk writes `%@`",
                    proc.name,
                    proc.pid,
                    proc.role.displayName,
                    proc.severity.displayName,
                    mbPerMin,
                    Self.formatSignedBytes(proc.netGrowthBytes),
                    Self.formatBytes(proc.peakFootprintBytes),
                    proc.monotonicGrowthRatio * 100,
                    Self.formatBytes(proc.diskWriteDeltaBytes)
                ))
                if let diff = proc.deepDiff {
                    lines.append("  - VM Regions (`+\(diff.totalRegionCountDelta)`): dirty `\(Self.formatSignedBytes(diff.totalDirtyDeltaBytes))`, resident `\(Self.formatSignedBytes(diff.totalResidentDeltaBytes))`")
                    for region in diff.regionDeltas.prefix(5) {
                        lines.append("    - \(region.regionType) [\(region.category.rawValue)]: dirty+swap \(Self.formatSignedBytes(region.dirtyAndSwappedDeltaBytes)), resident \(Self.formatSignedBytes(region.residentDeltaBytes)), regions \(region.regionCountDelta >= 0 ? "+\(region.regionCountDelta)" : "\(region.regionCountDelta)")")
                    }
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func linearSlopeBytesPerMinute(_ points: [(Date, UInt64)]) -> Double {
        guard points.count >= 2, let t0 = points.first?.0 else { return 0 }
        let xs = points.map { $0.0.timeIntervalSince(t0) }
        let ys = points.map { Double($0.1) }
        let n = Double(points.count)
        let xMean = xs.reduce(0, +) / n
        let yMean = ys.reduce(0, +) / n
        var num = 0.0
        var den = 0.0
        for (x, y) in zip(xs, ys) {
            let dx = x - xMean
            num += dx * (y - yMean)
            den += dx * dx
        }
        guard den > 1e-6 else { return 0 }
        return (num / den) * 60.0
    }

    private static func classifySeverity(
        role: ProcessMemoryRole,
        slopeBytesPerMin: Double,
        netGrowthBytes: Int64,
        peakFootprintBytes: UInt64,
        endFootprintBytes: UInt64,
        monotonicRatio: Double,
        durationSeconds: TimeInterval
    ) -> LeakSeverity {
        let mb = 1024.0 * 1024.0
        let slopeMB = slopeBytesPerMin / mb
        let netMB = Double(netGrowthBytes) / mb
        let endGB = Double(endFootprintBytes) / (1024.0 * 1024.0 * 1024.0)
        _ = peakFootprintBytes

        if role == .cell {
            if slopeMB >= 15 && netMB >= 128 && durationSeconds >= 20 { return .criticalLeak }
            if slopeMB >= 4 && netMB >= 48 && durationSeconds >= 20 && monotonicRatio >= 0.5 { return .suspectedLeak }
            if slopeMB >= 1.5 && netMB >= 16 && durationSeconds >= 20 { return .elevated }
            return .healthy
        }

        if durationSeconds >= 20 {
            if slopeMB >= 120 || (netMB >= 1536 && slopeMB >= 40) || (endGB >= 8.0 && slopeMB >= 30) {
                return .criticalLeak
            }
            if (slopeMB >= 25 && (monotonicRatio >= 0.45 || netMB >= 256)) || (netMB >= 512 && slopeMB >= 15) {
                return .suspectedLeak
            }
            if slopeMB >= 8 && netMB >= 64 {
                return .elevated
            }
        } else if netMB >= 1024 && slopeMB >= 60 {
            return .suspectedLeak
        }
        return .healthy
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .memory)
    }

    static func formatSignedBytes(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 KB" }
        let sign = bytes > 0 ? "+" : "-"
        let mag = bytes == Int64.min ? Int64.max : abs(bytes)
        return sign + ByteCountFormatter.string(fromByteCount: mag, countStyle: .memory)
    }
}

public struct JetsamProcessSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var pid: pid_t
    public var name: String
    public var footprintBytes: UInt64
    public var internalBytes: UInt64
    public var nonInternalBytes: UInt64
    public var regionCount: Int
    public var reason: String?

    public var id: String { "\(pid)-\(name)" }
}

public struct JetsamRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { fileURL.path }
    public var fileURL: URL
    public var timestamp: Date
    public var largestProcess: String?
    public var pageSize: UInt64
    public var wiredBytes: UInt64
    public var compressedBytes: UInt64
    public var totalProcesses: Int
    public var notableProcesses: [JetsamProcessSummary]

    public static func recentJetsamEvents(
        in directory: URL = URL(fileURLWithPath: "/Library/Logs/DiagnosticReports"),
        limit: Int = 10
    ) -> [JetsamRecord] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let ipsFiles = entries.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("JetsamEvent-") && name.hasSuffix(".ips")
        }.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }

        var records: [JetsamRecord] = []
        for url in ipsFiles.prefix(limit) {
            if let parsed = parseJetsamFile(url) {
                records.append(parsed)
            }
        }
        return records
    }

    static func parseJetsamFile(_ url: URL) -> JetsamRecord? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Apple .ips files typically put a compact metadata JSON line first, then the main JSON body.
        var payloadData = data
        if let newline = text.firstIndex(of: "\n") {
            let remainder = text[text.index(after: newline)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.hasPrefix("{"), let bodyData = remainder.data(using: .utf8) {
                payloadData = bodyData
            }
        }

        guard let root = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }

        let pageSize = (root["pageSize"] as? NSNumber)?.uint64Value
            ?? ((root["memoryStatus"] as? [String: Any])?["pageSize"] as? NSNumber)?.uint64Value
            ?? 16_384
        let largest = root["largestProcess"] as? String
        let memoryStatus = root["memoryStatus"] as? [String: Any]
        let memoryPages = memoryStatus?["memoryPages"] as? [String: Any]
        let wiredPages = (memoryPages?["wired"] as? NSNumber)?.uint64Value ?? 0
        let compressorPages = (memoryStatus?["compressorSize"] as? NSNumber)?.uint64Value ?? 0

        let rawDate = root["date"] as? String
        let timestamp = parseIPSDate(rawDate)
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast

        let rawProcs = (root["processes"] as? [[String: Any]]) ?? []
        var parsedProcs: [JetsamProcessSummary] = []
        parsedProcs.reserveCapacity(rawProcs.count)
        for proc in rawProcs {
            let pid = (proc["pid"] as? NSNumber)?.int32Value ?? 0
            let name = (proc["name"] as? String) ?? "unknown"
            let rpages = (proc["rpages"] as? NSNumber)?.uint64Value ?? 0
            let total = rpages &* pageSize
            let physical = proc["physicalPages"] as? [String: Any]
            let internalPages = (physical?["internal"] as? [NSNumber])?.reduce(UInt64(0)) { $0 &+ $1.uint64Value } ?? 0
            let internalBytes = internalPages &* pageSize
            let nonInternal = total > internalBytes ? total - internalBytes : 0
            let regions = (proc["mem_regions"] as? NSNumber)?.intValue ?? 0
            let reason = proc["reason"] as? String
            parsedProcs.append(JetsamProcessSummary(
                pid: pid,
                name: name,
                footprintBytes: total,
                internalBytes: internalBytes,
                nonInternalBytes: nonInternal,
                regionCount: regions,
                reason: reason
            ))
        }

        let sortedBySize = parsedProcs.sorted { $0.footprintBytes > $1.footprintBytes }
        let needles = ["cell", "forza", "horizon", "wine", "steam", "mtlcompilerservice"]
        var notable: [JetsamProcessSummary] = []
        var seen = Set<String>()
        for item in sortedBySize.prefix(8) {
            if seen.insert(item.id).inserted { notable.append(item) }
        }
        for item in sortedBySize {
            let lower = item.name.lowercased()
            if needles.contains(where: { lower.contains($0) }), seen.insert(item.id).inserted {
                notable.append(item)
            }
            if notable.count >= 20 { break }
        }

        return JetsamRecord(
            fileURL: url,
            timestamp: timestamp,
            largestProcess: largest,
            pageSize: pageSize,
            wiredBytes: wiredPages &* pageSize,
            compressedBytes: compressorPages &* pageSize,
            totalProcesses: parsedProcs.count,
            notableProcesses: notable
        )
    }

    private static func parseIPSDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = iso.date(from: value) { return parsed }
        let formats = ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss.SSS Z"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            df.dateFormat = fmt
            if let parsed = df.date(from: value) { return parsed }
        }
        return nil
    }
}
