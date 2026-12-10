import Darwin
import Foundation
import Network

/// Parses incremental Steam log chunks and `dockname.m` socket-error telemetry for live host failures.
public enum SteamNetworkErrorParser {
    public struct Signal: Sendable, Equatable {
        public var explicitHosts: Set<String> = []
        public var explicitHostIPs: [String: String] = [:]
        public var genericWebError: Bool = false
        public var genericCloudError: Bool = false

        public var isEmpty: Bool {
            explicitHosts.isEmpty && !genericWebError && !genericCloudError
        }

        public init(
            explicitHosts: Set<String> = [],
            explicitHostIPs: [String: String] = [:],
            genericWebError: Bool = false,
            genericCloudError: Bool = false
        ) {
            self.explicitHosts = explicitHosts
            self.explicitHostIPs = explicitHostIPs
            self.genericWebError = genericWebError
            self.genericCloudError = genericCloudError
        }

        public mutating func formUnion(_ other: Signal) {
            explicitHosts.formUnion(other.explicitHosts)
            for (host, ip) in other.explicitHostIPs {
                explicitHostIPs[host] = ip
            }
            genericWebError = genericWebError || other.genericWebError
            genericCloudError = genericCloudError || other.genericCloudError
        }
    }

    static let monitoredLogs = [
        "cef_log.txt",
        "connection_log.txt",
        "content_log.txt",
        "cloud_log.txt",
        "webhelper_js.txt",
        "webhelper.txt",
    ]

    public static func parseLogChunk(
        _ text: String,
        logName: String,
        managedHosts: Set<String> = Set(SteamNetworkOptimizer.managedHosts)
    ) -> Signal {
        var signal = Signal()
        guard !text.isEmpty else { return signal }
        let normalizedLog = logName.lowercased()
        let lines = text.components(separatedBy: .newlines)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            let matchedHosts = extractManagedHosts(from: lower, managedHosts: managedHosts)

            if normalizedLog == "content_log.txt" {
                let isContentFailure = lower.contains("chunk download failures")
                    || lower.contains("http error")
                    || lower.contains("connection reset")
                    || lower.contains("timed out")
                    || lower.contains("failed")
                    || lower.range(of: #"status\s*5\d\d"#, options: .regularExpression) != nil
                if isContentFailure && !matchedHosts.isEmpty {
                    signal.explicitHosts.formUnion(matchedHosts)
                }
            } else if normalizedLog == "cef_log.txt" {
                // Ignore Wine's benign Winsock SO_ERROR / WSAEOPNOTSUPP stub warning so startup does not recycle NetworkService.
                if lower.contains("unknown error 10045") || lower.contains("net_errors_win.cc") {
                    continue
                }
                let isCEFFailure = lower.contains("handshake failed")
                    || lower.contains("net::err_timed_out")
                    || lower.contains("net::err_connection_")
                    || lower.contains("net::err_ssl_")
                    || lower.range(
                        of: #"net_error\s*-(?:100|101|102|105|107|111|113|118|200|202|324)\b"#,
                        options: .regularExpression
                    ) != nil
                if isCEFFailure {
                    if !matchedHosts.isEmpty {
                        signal.explicitHosts.formUnion(matchedHosts)
                    } else {
                        signal.genericWebError = true
                    }
                }
            } else if normalizedLog == "connection_log.txt" {
                if lower.contains("getcmlistforconnect") && lower.contains("failed") {
                    signal.explicitHosts.insert("api.steampowered.com")
                }
            } else if normalizedLog == "webhelper_js.txt" || normalizedLog == "webhelper.txt" {
                var isSlowStoreLoad = false
                if normalizedLog == "webhelper.txt",
                   let match = lower.firstMatch(of: #/steambrowser-'store\.stea':\s*startup\s+loadend\b.*?\+(\d+(?:\.\d+)?)ms/#),
                   let elapsedMs = Double(match.1),
                   elapsedMs > 8000 {
                    isSlowStoreLoad = true
                }
                let isWebFailure = isSlowStoreLoad
                    || lower.contains("axioserror: network error")
                    || lower.contains("axioserror: timeout")
                    || lower.contains("typeerror: failed to fetch")
                    || lower.contains("steambrowser-'error'")
                    || lower.contains("err_connection_")
                if isWebFailure {
                    if !matchedHosts.isEmpty {
                        signal.explicitHosts.formUnion(matchedHosts)
                    } else {
                        signal.genericWebError = true
                    }
                }
            } else if normalizedLog == "cloud_log.txt" {
                let isCloudFailure = lower.contains("byieldingbuildfilelisttosync failed")
                    || lower.contains("failed")
                    || lower.contains("timeout")
                    || (lower.contains("error") && !lower.contains("no error"))
                if isCloudFailure {
                    if !matchedHosts.isEmpty {
                        signal.explicitHosts.formUnion(matchedHosts)
                    } else {
                        signal.genericCloudError = true
                    }
                }
            }
        }
        return signal
    }

    public static func parseSocketErrors(
        _ text: String,
        managedHosts: Set<String> = Set(SteamNetworkOptimizer.managedHosts)
    ) -> Signal {
        var signal = Signal()
        guard !text.isEmpty else { return signal }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 4,
                  let normalized = HostRewrites.normalizedName(String(fields[1])),
                  normalized != "lancache.steamcontent.com",
                  managedHosts.contains(normalized) || SteamNetworkOptimizer.isManagedSuffix(normalized) else { continue }
            signal.explicitHosts.insert(normalized)
            let ip = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if HostRewrites.isAddress(ip) {
                signal.explicitHostIPs[normalized] = ip
            }
        }
        return signal
    }

    private static func extractManagedHosts(from lowerLine: String, managedHosts: Set<String>) -> [String] {
        var matches: [String] = []
        for host in managedHosts where lowerLine.contains(host) {
            let escaped = NSRegularExpression.escapedPattern(for: host)
            if lowerLine.range(of: "(?:^|[^a-z0-9.-])\(escaped)(?:$|[^a-z0-9.-])", options: .regularExpression) != nil {
                matches.append(host)
            }
        }
        return matches
    }
}

/// Coordinates Steam's live host monitor loop across sessions using non-blocking concurrent phases:
/// - `fastTick` (0.4s loop / 3s priority, 6s Store): error telemetry + priority pings (permanent ∪ session ∪ core hosts) + instant switch
/// - `warmTick` (2s): proactive standby IP probing even when all active hosts are healthy
/// - `generalSweepTick` (4s): rotating sweep of remaining saved host config and unpinned `managedHosts`
/// - Session lifecycle (`beginSession` / `endSession`): maintains session priority hosts (cleared on exit)
///   and permanent priority hosts (auto-promoted when 2 or more triggers occur within 2 hours in one continuous session).
public actor SteamHostMonitor {
    public static let shared = SteamHostMonitor()

    public typealias StandbyIP = SteamNetworkOptimizer.StandbyIP

    public struct Snapshot: Sendable, Equatable {
        public var sessionActive: Bool
        public var temporaryHosts: [String]
        public var permanentHosts: [String]
        public var recentRewriteCounts: [String: Int]
        public var standbyCounts: [String: Int]
        public var standbyPool: [String: [StandbyIP]]
        public var lastSwitchSummary: String?
        public var communityUnsupported: Bool

        public init(
            sessionActive: Bool = false,
            temporaryHosts: [String] = [],
            permanentHosts: [String] = [],
            recentRewriteCounts: [String: Int] = [:],
            standbyCounts: [String: Int] = [:],
            standbyPool: [String: [StandbyIP]] = [:],
            lastSwitchSummary: String? = nil,
            communityUnsupported: Bool = false
        ) {
            self.sessionActive = sessionActive
            self.temporaryHosts = temporaryHosts
            self.permanentHosts = permanentHosts
            self.recentRewriteCounts = recentRewriteCounts
            self.standbyCounts = standbyCounts
            self.standbyPool = standbyPool
            self.lastSwitchSummary = lastSwitchSummary
            self.communityUnsupported = communityUnsupported
        }
    }

    public struct TickResult: Sendable, Equatable {
        public var switchedHosts: [String: String]
        public var promotedToPermanent: [String]
        public var sessionEnded: Bool
        public var summary: String?

        public init(
            switchedHosts: [String: String] = [:],
            promotedToPermanent: [String] = [],
            sessionEnded: Bool = false,
            summary: String? = nil
        ) {
            self.switchedHosts = switchedHosts
            self.promotedToPermanent = promotedToPermanent
            self.sessionEnded = sessionEnded
            self.summary = summary
        }
    }

    private struct CandidatePoolEntry: Sendable {
        var ips: [String]
        var refreshedAt: Date
        var cursor: Int
    }

    private struct Session {
        var sessionActive: Bool = false
        var sessionStartedAt: Date = .distantPast
        var temporaryHosts: Set<String> = []
        var standbyPool: [String: [StandbyIP]] = [:]
        var candidatePool: [String: CandidatePoolEntry] = [:]
        var inFlightRepairs: Set<String> = []
        var fastTickInProgress: Bool = false
        var warmingInProgress: Bool = false
        var sweepInProgress: Bool = false
        var lastPriorityPingAt: Date?
        var lastStorePingAt: Date?
        var lastStoreWarmAt: Date?
        var generalSweepCursor: Int = 0
        var generalWarmCursor: Int = 0
        var lastSwitchAt: [String: Date] = [:]
        var lastFailedRepairAt: [String: Date] = [:]
        var logOffsets: [String: UInt64] = [:]
        var socketErrorOffset: UInt64 = 0
        var lastSwitchSummary: String?
    }

    private struct ProbeWork: Sendable {
        var host: String
        var ip: String
        var isDirect: Bool
        var interface: NWInterface?
        var replacingExisting: Bool
    }

    struct HostRepairResult: Sendable {
        var host: String
        var value: String
        var primary: String
        var isDirect: Bool
        var standbys: [StandbyIP]
        var freshCandidates: [String]? = nil
    }

    private static let socketErrorsFileName = "steam-net-errors.tsv"
    private static let maxStandbyPerHost = 3
    private static let standbyFreshnessWindow: TimeInterval = 90
    private static let standbyReverifyAge: TimeInterval = 6
    private static let storeStandbyReverifyAge: TimeInterval = 15
    private static let priorityInterval: TimeInterval = 3.0
    private static let storePriorityInterval: TimeInterval = 6.0
    private static let storeWarmInterval: TimeInterval = 12.0
    private static let switchCooldown: TimeInterval = 2.0
    private static let routineSwitchCooldown: TimeInterval = 15.0
    private static let failedRepairBackoff: TimeInterval = 30.0
    static let startupRecycleGracePeriod: TimeInterval = 15
    static let automaticRecycleCooldown: TimeInterval = SteamNetworkOptimizer.automaticRecycleCooldown
    private static let candidateRefreshInterval: TimeInterval = 600
    private static let candidateEmptyRetryInterval: TimeInterval = 15
    private static let sweepBatchSize = 12
    private static let generalWarmBatchSize = 4
    private static let priorityCoreHosts: [String] = [
        "store.steampowered.com",
        "store.st.dl.eccdnx.com",
        "shared.st.dl.eccdnx.com",
        "store.cdn.queniuqe.com",
        "shared.cdn.queniuqe.com",
        "steamcommunity.com",
        "api.steampowered.com",
    ]

    private nonisolated static func isStoreOrCommunityHost(_ host: String) -> Bool {
        host == SteamNetworkOptimizer.storeHost || host == SteamNetworkOptimizer.communityHost
    }

    nonisolated static func shouldUseSNIFreeTCPProbe(
        host: String,
        hasDirectInterface: Bool,
        errorTriggered: Bool,
        replacingExistingStandby: Bool
    ) -> Bool {
        guard host == SteamNetworkOptimizer.storeHost, hasDirectInterface else { return false }
        return replacingExistingStandby
    }

    nonisolated static func shouldEvictPrimaryOnSocketError(
        primary: String?,
        socketErrorIP: String?
    ) -> Bool {
        guard let primary, primary != "0.0.0.0", let socketErrorIP else { return false }
        return primary == socketErrorIP
    }

    nonisolated static func warmCandidatePickLimit(
        for host: String,
        hasDirectInterface: Bool,
        existingStandbyCount: Int,
        freshStandbyCount: Int
    ) -> Int {
        if host == SteamNetworkOptimizer.storeHost && hasDirectInterface {
            return max(0, 2 - existingStandbyCount)
        }
        if host == SteamNetworkOptimizer.storeHost {
            return 2
        }
        return freshStandbyCount < maxStandbyPerHost ? 4 : 3
    }

    private static func activePriorityCoreHosts(communityUnsupported: Bool) -> [String] {
        communityUnsupported
            ? [
                "store.steampowered.com",
                "store.st.dl.eccdnx.com",
                "shared.st.dl.eccdnx.com",
                "store.cdn.queniuqe.com",
                "shared.cdn.queniuqe.com",
                "api.steampowered.com",
            ]
            : priorityCoreHosts
    }

    static func shouldAutoRecycleNetworkService(
        switchedHosts: Set<String>,
        errorTriggered: Bool,
        sessionStartedAt: Date,
        lastRecycledAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard errorTriggered,
              switchedHosts.contains(SteamNetworkOptimizer.storeHost),
              now.timeIntervalSince(sessionStartedAt) >= startupRecycleGracePeriod else {
            return false
        }
        return SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: switchedHosts,
            lastRecycledAt: lastRecycledAt,
            now: now,
            cooldown: automaticRecycleCooldown
        )
    }

    private var sessions: [UUID: Session] = [:]

    public init() {}

    private func session(for id: UUID) -> Session {
        sessions[id] ?? Session()
    }

    public func beginSession(for container: Container, library: LibraryStore, now: Date = Date()) {
        var current = session(for: container.id)
        current.sessionActive = true
        current.sessionStartedAt = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970))
        current.temporaryHosts.removeAll()
        current.standbyPool.removeAll()
        current.candidatePool.removeAll()
        current.inFlightRepairs.removeAll()
        current.fastTickInProgress = false
        current.warmingInProgress = false
        current.sweepInProgress = false
        current.lastSwitchAt.removeAll()
        current.lastFailedRepairAt.removeAll()
        current.lastPriorityPingAt = nil
        current.lastStorePingAt = nil
        current.lastStoreWarmAt = nil
        current.generalSweepCursor = 0
        current.generalWarmCursor = 0
        current.socketErrorOffset = 0
        current.lastSwitchSummary = nil

        let socketURL = socketErrorsURL(for: container)
        try? FileManager.default.removeItem(at: socketURL)

        var offsets: [String: UInt64] = [:]
        if let steamDir = SteamIntegration.steamDirectory(in: container) {
            let logsDir = steamDir.appendingPathComponent("logs", isDirectory: true)
            for name in SteamNetworkErrorParser.monitoredLogs {
                let file = logsDir.appendingPathComponent(name)
                offsets[name] = FileOps.fileSize(file).map { UInt64(max(0, $0)) } ?? 0
            }
        }
        current.logOffsets = offsets

        // Seed candidatePool (never standbyPool) from saved backup IPs and recent Store IPs so
        // `warmTick` must verify live HTTP reachability before any IP becomes a ready standby.
        var state = library.state(for: container)
        if !state.steamHostRewriteHistory.isEmpty {
            state.steamHostRewriteHistory.removeAll()
            library.saveState(state, for: container)
        }
        for (rawHost, rawValue) in state.steamAutoHostRules {
            guard let host = HostRewrites.normalizedName(rawHost) else { continue }
            if state.steamCommunityUnsupported && host == SteamNetworkOptimizer.communityHost { continue }
            let backups = Array(SteamNetworkOptimizer.savedIPv4s(from: rawValue).dropFirst())
            if !backups.isEmpty {
                current.candidatePool[host] = CandidatePoolEntry(ips: backups, refreshedAt: .distantPast, cursor: 0)
            }
        }
        let storePrimary = SteamNetworkOptimizer.savedIPv4s(from: state.steamAutoHostRules[SteamNetworkOptimizer.storeHost]).first
        var storeSeeds = current.candidatePool[SteamNetworkOptimizer.storeHost]?.ips ?? []
        for ip in state.steamStoreRecentIPs where ip != storePrimary && !storeSeeds.contains(ip) {
            storeSeeds.append(ip)
        }
        if !storeSeeds.isEmpty {
            current.candidatePool[SteamNetworkOptimizer.storeHost] = CandidatePoolEntry(
                ips: storeSeeds, refreshedAt: .distantPast, cursor: 0
            )
        }

        sessions[container.id] = current
    }

    public func endSession(for containerID: UUID, containerDirectory: URL? = nil) {
        var current = session(for: containerID)
        current.sessionActive = false
        current.temporaryHosts.removeAll()
        current.standbyPool.removeAll()
        current.inFlightRepairs.removeAll()
        current.fastTickInProgress = false
        current.warmingInProgress = false
        current.sweepInProgress = false
        current.lastSwitchAt.removeAll()
        current.lastFailedRepairAt.removeAll()
        current.logOffsets.removeAll()
        current.socketErrorOffset = 0
        sessions[containerID] = current
        if let containerDirectory {
            let socketURL = containerDirectory.appendingPathComponent(Self.socketErrorsFileName)
            try? FileManager.default.removeItem(at: socketURL)
        }
    }

    public func setCommunityUnsupported(_ unsupported: Bool, for containerID: UUID) {
        guard unsupported else { return }
        var current = session(for: containerID)
        let host = SteamNetworkOptimizer.communityHost
        current.temporaryHosts.remove(host)
        current.standbyPool.removeValue(forKey: host)
        current.candidatePool.removeValue(forKey: host)
        current.inFlightRepairs.remove(host)
        current.lastSwitchAt.removeValue(forKey: host)
        current.lastFailedRepairAt.removeValue(forKey: host)
        sessions[containerID] = current
    }

    public func seedStandbyCandidates(_ candidates: [String: [StandbyIP]], for containerID: UUID) {
        guard !candidates.isEmpty else { return }
        var current = session(for: containerID)
        for (rawHost, additions) in candidates {
            guard let host = HostRewrites.normalizedName(rawHost), !additions.isEmpty else { continue }
            mergeStandbys(additions, for: host, in: &current)
        }
        sessions[containerID] = current
    }

    public func handleNetworkChange(for container: Container, services: CellServices) async {
        var current = session(for: container.id)
        current.standbyPool.removeAll()
        current.candidatePool.removeAll()
        current.inFlightRepairs.removeAll()
        current.lastFailedRepairAt.removeAll()
        sessions[container.id] = current
        _ = await SteamNetworkOptimizer.verifyAndRepairExistingHosts(
            in: container,
            services: services,
            timeout: 3.0,
            recycleIfRunning: true
        )
    }

    public func snapshot(for container: Container, library: LibraryStore, now: Date = Date()) -> Snapshot {
        let current = session(for: container.id)
        let state = library.state(for: container)
        let permanent = Array(Set(state.steamPermanentWatchHosts.compactMap(HostRewrites.normalizedName))).sorted()
        let counts = current.sessionActive
            ? SteamNetworkOptimizer.recentRewriteCounts(in: state, sessionStartedAt: current.sessionStartedAt, now: now)
            : [:]
        var standbyCounts: [String: Int] = [:]
        var freshPool: [String: [StandbyIP]] = [:]
        for (host, items) in current.standbyPool {
            let fresh = items.filter { now.timeIntervalSince($0.verifiedAt) <= Self.standbyFreshnessWindow }
            if !fresh.isEmpty {
                standbyCounts[host] = fresh.count
                freshPool[host] = fresh
            }
        }
        return Snapshot(
            sessionActive: current.sessionActive,
            temporaryHosts: current.temporaryHosts.sorted(),
            permanentHosts: permanent,
            recentRewriteCounts: counts,
            standbyCounts: standbyCounts,
            standbyPool: freshPool,
            lastSwitchSummary: current.lastSwitchSummary,
            communityUnsupported: state.steamCommunityUnsupported
        )
    }

    /// Immediately fails over `host` using its warmest fresh standby IP, updating saved host config,
    /// recording `host` in session priority hosts, updating current-session 2-hour rewrite history, and promoting to permanent monitoring at 2 or more triggers in 2 hours.
    public func applyInstantSwitchFromStandby(
        host rawHost: String,
        container: Container,
        library: LibraryStore,
        reason: String,
        now: Date = Date(),
        requireDirectWhenAllowed: Bool = false,
        isErrorTriggered: Bool = true
    ) -> (newIP: String, promotedToPermanent: Bool)? {
        guard let host = HostRewrites.normalizedName(rawHost) else { return nil }
        let latestContainer = library.container(id: container.id) ?? container
        let manualKeys = Set(latestContainer.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        guard !manualKeys.contains(host) else { return nil }

        var current = session(for: latestContainer.id)
        let state = library.state(for: latestContainer)
        if state.steamCommunityUnsupported && host == SteamNetworkOptimizer.communityHost {
            return nil
        }
        let existingIPs = SteamNetworkOptimizer.savedIPv4s(from: state.steamAutoHostRules[host])
        let currentPrimary = existingIPs.first
        let hasActiveRoute = currentPrimary != nil && currentPrimary != "0.0.0.0"

        let cooldown = isErrorTriggered ? Self.switchCooldown : Self.routineSwitchCooldown
        if hasActiveRoute,
           let lastSwitch = current.lastSwitchAt[host],
           now.timeIntervalSince(lastSwitch) < cooldown {
            return nil
        }

        let candidates = (current.standbyPool[host] ?? [])
            .filter { item in
                item.ip != currentPrimary
                    && now.timeIntervalSince(item.verifiedAt) <= Self.standbyFreshnessWindow
                    && (!requireDirectWhenAllowed || item.isDirect)
            }
            .sorted { $0.rttMs < $1.rttMs }
        guard let chosen = candidates.first else { return nil }

        let remainingStandbys = candidates.filter { $0.ip != chosen.ip }
        current.standbyPool[host] = remainingStandbys

        let updatedValue: String
        let failoverLimit = SteamNetworkOptimizer.coreHosts.contains(host)
            ? SteamNetworkOptimizer.maxFailoverIPsForCoreHost
            : (SteamNetworkOptimizer.isHTTPDownloadCDNHost(host) ? SteamNetworkOptimizer.maxFailoverIPsForDownloadCDN : 1)
        if failoverLimit > 1 {
            var backups: [String] = []
            for ip in remainingStandbys.map(\.ip) where ip != chosen.ip && !backups.contains(ip) {
                backups.append(ip)
            }
            for ip in existingIPs where ip != currentPrimary && ip != chosen.ip && !backups.contains(ip) {
                backups.append(ip)
            }
            updatedValue = ([chosen.ip] + backups.prefix(failoverLimit - 1)).joined(separator: ",")
        } else {
            updatedValue = chosen.ip
        }

        let network = NetworkDiagnostics.currentNetwork()
        var promoted = false
        let written: Bool
        do {
            written = try withFileLock(HostRewrites.url(for: latestContainer)) {
                let freshContainer = library.container(id: latestContainer.id) ?? latestContainer
                var updated = library.state(for: freshContainer)
                var directHosts = Set(updated.steamAutoHostDirectHosts)
                if chosen.isDirect { directHosts.insert(host) } else { directHosts.remove(host) }
                updated.steamAutoHostRules[host] = updatedValue
                if host == SteamNetworkOptimizer.storeHost {
                    let recent = [chosen.ip] + updated.steamStoreRecentIPs
                    updated.steamStoreRecentIPs = Array(SteamNetworkOptimizer.savedIPv4s(from: recent.joined(separator: ",")).prefix(8))
                }
                let sessionStart = current.sessionActive ? current.sessionStartedAt : nil
                let promo = SteamNetworkOptimizer.recordHostRewrite(
                    host: host,
                    at: now,
                    sessionStartedAt: sessionStart,
                    in: &updated
                )
                promoted = promo.promotedToPermanent
                try freshContainer.settings.hostRewrites.write(
                    for: freshContainer,
                    autoRules: updated.steamAutoHostRules,
                    directHosts: directHosts,
                    directInterface: network.physical
                )
                updated.steamAutoHostDirectHosts = directHosts.sorted()
                updated.steamAutoHostScannedAt = now
                library.saveState(updated, for: freshContainer)
                return true
            }
        } catch {
            written = false
        }
        guard written else { return nil }

        current.temporaryHosts.insert(host)
        current.lastSwitchAt[host] = now
        current.lastFailedRepairAt.removeValue(forKey: host)
        current.lastSwitchSummary = "\(host) → \(chosen.ip) (\(reason))"
        sessions[latestContainer.id] = current
        return (chosen.ip, promoted)
    }

    // MARK: - Split Non-Blocking Loops

    /// Fast sensitivity pass (0.8s loop / 1s priority interval): tracks Steam session exit, reads `steam-net-errors.tsv` + Steam logs,
    /// pings `permanentHosts ∪ temporaryHosts ∪ core priority hosts` every 1s (or immediately on errors),
    /// and switches dead hosts instantaneously from `standbyPool` (spawning async background repairs without blocking).
    public func fastTick(
        for container: Container,
        services: CellServices,
        allowNetworkProbes: Bool = true
    ) async -> TickResult {
        let library = services.library
        let latest = library.container(id: container.id) ?? container
        let steamRunning = services.launcher.steamRuns(in: latest)

        if !steamRunning {
            if session(for: latest.id).sessionActive {
                endSession(for: latest.id, containerDirectory: latest.directory)
                return TickResult(sessionEnded: true)
            }
            return TickResult()
        }

        if !session(for: latest.id).sessionActive {
            beginSession(for: latest, library: library)
        }

        guard latest.settings.steamAutoBestHost, latest.settings.steamRealtimeAutoSwitch else {
            return TickResult()
        }
        guard allowNetworkProbes else {
            return TickResult()
        }

        var tickSession = session(for: latest.id)
        guard !tickSession.fastTickInProgress else { return TickResult() }
        tickSession.fastTickInProgress = true
        sessions[latest.id] = tickSession
        defer { finishFastTick(for: latest.id) }

        let now = Date()
        let manualKeys = Set(latest.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let state = library.state(for: latest)
        let communityUnsupported = state.steamCommunityUnsupported
        let corePriorityHosts = Self.activePriorityCoreHosts(communityUnsupported: communityUnsupported)
        let activeRules = state.steamAutoHostRules.filter { !manualKeys.contains($0.key) }

        let errorSignal = readNewErrors(for: latest)
        var errorHosts = Set(errorSignal.explicitHosts.filter {
            !manualKeys.contains($0) && !(communityUnsupported && $0 == SteamNetworkOptimizer.communityHost)
        })
        if errorSignal.genericWebError {
            for h in corePriorityHosts where !manualKeys.contains(h) {
                errorHosts.insert(h)
            }
            let currentSession = session(for: latest.id)
            for h in state.steamPermanentWatchHosts where !manualKeys.contains(h) {
                if let normalized = HostRewrites.normalizedName(h),
                   !(communityUnsupported && normalized == SteamNetworkOptimizer.communityHost) {
                    errorHosts.insert(normalized)
                }
            }
            for h in currentSession.temporaryHosts where !manualKeys.contains(h) {
                if !(communityUnsupported && h == SteamNetworkOptimizer.communityHost) {
                    errorHosts.insert(h)
                }
            }
        }
        if errorSignal.genericCloudError {
            for h in ["api.steampowered.com"] where !manualKeys.contains(h) {
                errorHosts.insert(h)
            }
        }

        var hostsToCheck = errorHosts
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        var currentSession = session(for: latest.id)
        let nonStorePriorityDue = currentSession.lastPriorityPingAt.map { now.timeIntervalSince($0) >= Self.priorityInterval } ?? true
        let storePriorityDue = currentSession.lastStorePingAt.map { now.timeIntervalSince($0) >= Self.storePriorityInterval } ?? true
        if nonStorePriorityDue || storePriorityDue {
            if nonStorePriorityDue { currentSession.lastPriorityPingAt = now }
            if storePriorityDue { currentSession.lastStorePingAt = now }

            var priorityCandidates: [String] = []
            for h in corePriorityHosts where !manualKeys.contains(h) {
                priorityCandidates.append(h)
            }
            for h in state.steamPermanentWatchHosts where !manualKeys.contains(h) {
                if let normalized = HostRewrites.normalizedName(h),
                   !(communityUnsupported && normalized == SteamNetworkOptimizer.communityHost) {
                    priorityCandidates.append(normalized)
                }
            }
            for h in currentSession.temporaryHosts where !manualKeys.contains(h) {
                if !(communityUnsupported && h == SteamNetworkOptimizer.communityHost) {
                    priorityCandidates.append(h)
                }
            }

            for h in priorityCandidates {
                let primary = SteamNetworkOptimizer.savedIPv4s(from: activeRules[h]).first
                let needsImmediateRepair = (primary == nil || primary == "0.0.0.0")
                if needsImmediateRepair,
                   !errorHosts.contains(h),
                   let lastFail = currentSession.lastFailedRepairAt[h],
                   now.timeIntervalSince(lastFail) < Self.failedRepairBackoff {
                    continue
                }
                let isStore = Self.isStoreOrCommunityHost(h)
                if needsImmediateRepair || (isStore ? storePriorityDue : nonStorePriorityDue) {
                    hostsToCheck.insert(h)
                }
            }
            sessions[latest.id] = currentSession
        }

        guard !hostsToCheck.isEmpty else { return TickResult() }

        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await SteamNetworkOptimizer.resolveNWInterface(named: network.physical)
        let directSet = Set(state.steamAutoHostDirectHosts)
        let standbySession = session(for: latest.id)
        let hostsWithFreshStandby = Set(standbySession.standbyPool.compactMap { host, items -> String? in
            let hasFresh = items.contains { now.timeIntervalSince($0.verifiedAt) <= Self.standbyFreshnessWindow }
            return hasFresh ? host : nil
        })

        let checkResults = await Self.probeHostLivenessBatch(
            hosts: hostsToCheck.sorted(),
            activeRules: activeRules,
            directHosts: directSet,
            errorHosts: errorHosts,
            socketErrorIPs: errorSignal.explicitHostIPs,
            hostsWithFreshStandby: hostsWithFreshStandby,
            physicalInterface: physicalInterface,
            vpnActive: vpnActive
        )

        var upgradedDirectHosts: [String] = []
        var unavailableHosts: [String] = []
        for res in checkResults {
            if res.ok {
                if res.upgradedDirect { upgradedDirectHosts.append(res.host) }
            } else {
                unavailableHosts.append(res.host)
            }
        }

        if !upgradedDirectHosts.isEmpty {
            promoteHostsToDirect(upgradedDirectHosts, in: latest, library: library, physicalName: network.physical)
        }

        guard !unavailableHosts.isEmpty else { return TickResult() }

        return handleUnavailableHostsNonBlocking(
            unavailableHosts,
            in: latest,
            services: services,
            errorHosts: errorHosts,
            physicalIndex: physicalIndex,
            physicalDNS: physicalDNS,
            physicalInterface: physicalInterface,
            physicalName: network.physical,
            vpnActive: vpnActive,
            now: now
        )
    }

    /// Proactive standby warming pass (every 2s): keeps up to 3 verified fresh `StandbyIP`s ready for
    /// priority and rotating hosts even when there are zero errors and zero unavailable hosts.
    public func warmTick(for container: Container, services: CellServices) async {
        let library = services.library
        let latest = library.container(id: container.id) ?? container
        guard latest.settings.steamAutoBestHost,
              latest.settings.steamRealtimeAutoSwitch,
              services.launcher.steamRuns(in: latest) else { return }

        var current = session(for: latest.id)
        guard current.sessionActive, !current.warmingInProgress else { return }
        current.warmingInProgress = true

        let now = Date()
        let state = library.state(for: latest)
        let communityUnsupported = state.steamCommunityUnsupported
        let corePriorityHosts = Self.activePriorityCoreHosts(communityUnsupported: communityUnsupported)
        let manualKeys = Set(latest.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil

        var warmSet = Set<String>()
        var warmedStore = false
        let storeWarmDue = current.lastStoreWarmAt.map { now.timeIntervalSince($0) >= Self.storeWarmInterval } ?? true
        func considerWarm(_ host: String) {
            guard !manualKeys.contains(host) else { return }
            if Self.isStoreOrCommunityHost(host) {
                let standbyCount = (current.standbyPool[host] ?? []).count
                guard standbyCount < 2 || storeWarmDue else { return }
                warmedStore = true
            }
            warmSet.insert(host)
        }
        for core in corePriorityHosts {
            considerWarm(core)
        }
        for host in state.steamPermanentWatchHosts where !manualKeys.contains(host) {
            if let normalized = HostRewrites.normalizedName(host),
               !(communityUnsupported && normalized == SteamNetworkOptimizer.communityHost) {
                considerWarm(normalized)
            }
        }
        for host in current.temporaryHosts where !manualKeys.contains(host) {
            if !(communityUnsupported && host == SteamNetworkOptimizer.communityHost) {
                considerWarm(host)
            }
        }
        if warmedStore {
            current.lastStoreWarmAt = now
        }

        let generalHosts = SteamNetworkOptimizer.managedHosts
            .filter {
                !manualKeys.contains($0)
                    && !warmSet.contains($0)
                    && !(communityUnsupported && $0 == SteamNetworkOptimizer.communityHost)
            }
            .sorted()
        if !generalHosts.isEmpty {
            let start = current.generalWarmCursor % generalHosts.count
            for offset in 0..<min(Self.generalWarmBatchSize, generalHosts.count) {
                warmSet.insert(generalHosts[(start + offset) % generalHosts.count])
            }
            current.generalWarmCursor = (start + Self.generalWarmBatchSize) % generalHosts.count
        }
        let cachedPools = current.candidatePool
        let currentStandbys = current.standbyPool
        sessions[latest.id] = current

        let targetHosts = warmSet.sorted()
        guard !targetHosts.isEmpty else {
            finishWarming(for: latest.id)
            return
        }

        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await SteamNetworkOptimizer.resolveNWInterface(named: network.physical)

        // Gather/refresh candidate pools off-actor. Refresh promptly (15s) when a host has no verified standby.
        var hostsNeedingCandidates: [String] = []
        for host in targetHosts {
            let hasVerifiedStandby = !(currentStandbys[host] ?? []).isEmpty
            let refreshTTL: TimeInterval = hasVerifiedStandby ? Self.candidateRefreshInterval : Self.candidateEmptyRetryInterval
            if let entry = cachedPools[host],
               now.timeIntervalSince(entry.refreshedAt) < refreshTTL,
               !entry.ips.isEmpty {
                continue
            }
            hostsNeedingCandidates.append(host)
        }

        var updatedPools = cachedPools
        if !hostsNeedingCandidates.isEmpty {
            let gathered = await Self.gatherCandidatesBatch(
                hosts: hostsNeedingCandidates,
                interfaceIndex: physicalIndex,
                physicalDNS: physicalDNS
            )
            let gatheredAt = Date()
            for (host, ips) in gathered where !ips.isEmpty {
                var merged = ips
                if host == SteamNetworkOptimizer.storeHost {
                    for recent in state.steamStoreRecentIPs where !merged.contains(recent) {
                        merged.append(recent)
                    }
                }
                for prior in (updatedPools[host]?.ips ?? []) where !merged.contains(prior) {
                    merged.append(prior)
                }
                let prevCursor = updatedPools[host]?.cursor ?? 0
                updatedPools[host] = CandidatePoolEntry(ips: merged, refreshedAt: gatheredAt, cursor: prevCursor)
            }
            var s = session(for: latest.id)
            for (host, entry) in updatedPools {
                s.candidatePool[host] = entry
            }
            sessions[latest.id] = s
        } else if let storeEntry = updatedPools[SteamNetworkOptimizer.storeHost] {
            var merged = storeEntry.ips
            for recent in state.steamStoreRecentIPs where !merged.contains(recent) {
                merged.append(recent)
            }
            if merged.count != storeEntry.ips.count {
                updatedPools[SteamNetworkOptimizer.storeHost] = CandidatePoolEntry(
                    ips: merged, refreshedAt: storeEntry.refreshedAt, cursor: storeEntry.cursor
                )
            }
        }

        // Build probe list: re-verify aged standbys plus 2–3 fresh candidates (gentle 2 max for Store).
        var workItems: [ProbeWork] = []
        var cursorUpdates: [String: CandidatePoolEntry] = [:]
        var prunedStandbys: [String: [StandbyIP]] = [:]

        for host in targetHosts {
            let primaryIP = SteamNetworkOptimizer.savedIPv4s(from: state.steamAutoHostRules[host]).first
            let allowDirect = SteamNetworkOptimizer.allowDirectPhysicalProbe(for: host, vpnActive: vpnActive)
            let useDirect = allowDirect && physicalInterface != nil
            let interface: NWInterface? = useDirect ? physicalInterface : nil

            let existing = (currentStandbys[host] ?? []).filter { item in
                item.ip != primaryIP && (!useDirect || item.isDirect)
            }
            prunedStandbys[host] = existing

            var freshIPs = Set<String>()
            var agedStandbys: [StandbyIP] = []
            let reverifyAge = Self.isStoreOrCommunityHost(host) ? Self.storeStandbyReverifyAge : Self.standbyReverifyAge
            for item in existing {
                if Date().timeIntervalSince(item.verifiedAt) >= reverifyAge {
                    agedStandbys.append(item)
                    workItems.append(ProbeWork(
                        host: host,
                        ip: item.ip,
                        isDirect: useDirect,
                        interface: interface,
                        replacingExisting: true
                    ))
                } else {
                    freshIPs.insert(item.ip)
                }
            }

            if var entry = updatedPools[host], !entry.ips.isEmpty {
                var picked = 0
                let maxPick = Self.warmCandidatePickLimit(
                    for: host,
                    hasDirectInterface: interface != nil,
                    existingStandbyCount: existing.count,
                    freshStandbyCount: freshIPs.count
                )
                var checked = 0
                while checked < entry.ips.count && picked < maxPick {
                    let idx = (entry.cursor + checked) % entry.ips.count
                    checked += 1
                    let candidate = entry.ips[idx]
                    if candidate == primaryIP || freshIPs.contains(candidate)
                        || agedStandbys.contains(where: { $0.ip == candidate }) {
                        continue
                    }
                    workItems.append(ProbeWork(
                        host: host,
                        ip: candidate,
                        isDirect: useDirect,
                        interface: interface,
                        replacingExisting: false
                    ))
                    picked += 1
                }
                entry.cursor = (entry.cursor + max(1, checked)) % entry.ips.count
                cursorUpdates[host] = entry
            }
        }

        // Apply pruned standbys and cursor advances cleanly before off-actor probing.
        var beforeProbeSession = session(for: latest.id)
        for (host, existing) in prunedStandbys {
            beforeProbeSession.standbyPool[host] = existing
        }
        for (host, entry) in cursorUpdates {
            beforeProbeSession.candidatePool[host] = entry
        }
        sessions[latest.id] = beforeProbeSession

        if !workItems.isEmpty {
            let probeResults = await Self.probeWorkBatch(workItems)
            let verifiedAt = Date()
            let latestState = library.state(for: latest)
            var afterSession = session(for: latest.id)
            var hostsWithNewStandbys = Set<String>()

            for (work, rtt) in probeResults {
                let primaryIP = SteamNetworkOptimizer.savedIPv4s(from: latestState.steamAutoHostRules[work.host]).first
                if work.replacingExisting && rtt == nil {
                    afterSession.standbyPool[work.host]?.removeAll { $0.ip == work.ip }
                    continue
                }
                if let rtt, work.ip != primaryIP {
                    mergeStandbys(
                        [StandbyIP(ip: work.ip, rttMs: rtt, isDirect: work.isDirect, verifiedAt: verifiedAt)],
                        for: work.host,
                        in: &afterSession
                    )
                    hostsWithNewStandbys.insert(work.host)
                }
            }
            sessions[latest.id] = afterSession

            // Promote newly warmed standby IPs for any currently blocked/unassigned host (e.g. "0.0.0.0" or nil)
            // without crashing NetworkService's IPC sockets.
            for host in hostsWithNewStandbys where !afterSession.inFlightRepairs.contains(host) {
                let rawRule = latestState.steamAutoHostRules[host]
                let currentPrimary = SteamNetworkOptimizer.savedIPv4s(from: rawRule).first
                if currentPrimary == nil || currentPrimary == "0.0.0.0" {
                    _ = applyInstantSwitchFromStandby(
                        host: host,
                        container: latest,
                        library: library,
                        reason: "warm standby ready",
                        requireDirectWhenAllowed: false
                    )
                }
            }
        }

        finishWarming(for: latest.id)
    }

    /// Periodic sweep pass (every 5s): rotates through general saved host config entries AND discovers/upgrades
    /// any missing or `0.0.0.0` `managedHosts` (such as `*.cloudflare.steamstatic.com`).
    public func generalSweepTick(for container: Container, services: CellServices) async -> TickResult {
        let library = services.library
        let latest = library.container(id: container.id) ?? container
        guard latest.settings.steamAutoBestHost,
              latest.settings.steamRealtimeAutoSwitch,
              services.launcher.steamRuns(in: latest) else { return TickResult() }

        var current = session(for: latest.id)
        guard current.sessionActive, !current.sweepInProgress else { return TickResult() }
        current.sweepInProgress = true

        let manualKeys = Set(latest.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let state = library.state(for: latest)
        let communityUnsupported = state.steamCommunityUnsupported
        let activeRules = state.steamAutoHostRules.filter { !manualKeys.contains($0.key) }
        let prioritySet = Set(Self.activePriorityCoreHosts(communityUnsupported: communityUnsupported))
            .union(state.steamPermanentWatchHosts.compactMap(HostRewrites.normalizedName))
            .union(current.temporaryHosts)

        var batchHosts = Set<String>()
        let generalHosts = activeRules.keys
            .filter { !prioritySet.contains($0) && !(communityUnsupported && $0 == SteamNetworkOptimizer.communityHost) }
            .sorted()
        if !generalHosts.isEmpty {
            let start = current.generalSweepCursor % generalHosts.count
            for offset in 0..<min(Self.sweepBatchSize, generalHosts.count) {
                batchHosts.insert(generalHosts[(start + offset) % generalHosts.count])
            }
            current.generalSweepCursor = (start + Self.sweepBatchSize) % generalHosts.count
        }
        let now = Date()
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        // Always sweep any unmanaged managedHost that is missing or blocked at `0.0.0.0` (past failed-repair backoff).
        for host in SteamNetworkOptimizer.managedHosts
        where !manualKeys.contains(host) && !(communityUnsupported && host == SteamNetworkOptimizer.communityHost) {
            if let lastFail = current.lastFailedRepairAt[host],
               now.timeIntervalSince(lastFail) < Self.failedRepairBackoff {
                continue
            }
            let primary = SteamNetworkOptimizer.savedIPv4s(from: activeRules[host]).first
            if primary == nil || primary == "0.0.0.0" {
                batchHosts.insert(host)
            }
        }
        sessions[latest.id] = current

        guard !batchHosts.isEmpty else {
            finishSweep(for: latest.id)
            return TickResult()
        }

        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await SteamNetworkOptimizer.resolveNWInterface(named: network.physical)
        let directSet = Set(state.steamAutoHostDirectHosts)

        let checkResults = await Self.probeHostLivenessBatch(
            hosts: batchHosts.sorted(),
            activeRules: activeRules,
            directHosts: directSet,
            errorHosts: [],
            socketErrorIPs: [:],
            hostsWithFreshStandby: [],
            physicalInterface: physicalInterface,
            vpnActive: vpnActive
        )

        var upgradedDirectHosts: [String] = []
        var unavailableHosts: [String] = []
        for res in checkResults {
            if res.ok {
                if res.upgradedDirect { upgradedDirectHosts.append(res.host) }
            } else {
                unavailableHosts.append(res.host)
            }
        }

        if !upgradedDirectHosts.isEmpty {
            promoteHostsToDirect(upgradedDirectHosts, in: latest, library: library, physicalName: network.physical)
        }

        let result: TickResult
        if !unavailableHosts.isEmpty {
            result = handleUnavailableHostsNonBlocking(
                unavailableHosts,
                in: latest,
                services: services,
                errorHosts: [],
                physicalIndex: physicalIndex,
                physicalDNS: physicalDNS,
                physicalInterface: physicalInterface,
                physicalName: network.physical,
                vpnActive: vpnActive,
                now: Date()
            )
        } else {
            result = TickResult()
        }

        finishSweep(for: latest.id)
        return result
    }

    /// Convenience single-cycle tick (runs fast check, sweep, and warm sequentially when invoked directly).
    public func tick(
        for container: Container,
        services: CellServices,
        allowNetworkProbes: Bool = true
    ) async -> TickResult {
        let fast = await fastTick(for: container, services: services, allowNetworkProbes: allowNetworkProbes)
        if fast.sessionEnded || !allowNetworkProbes {
            return fast
        }
        let sweep = await generalSweepTick(for: container, services: services)
        await warmTick(for: container, services: services)

        var switched = fast.switchedHosts
        for (h, ip) in sweep.switchedHosts { switched[h] = ip }
        let promoted = Array(Set(fast.promotedToPermanent + sweep.promotedToPermanent)).sorted()
        let summary = fast.summary ?? sweep.summary
        return TickResult(switchedHosts: switched, promotedToPermanent: promoted, sessionEnded: false, summary: summary)
    }

    // MARK: - Switch & Non-Blocking Background Repair

    private func finishFastTick(for containerID: UUID) {
        var current = session(for: containerID)
        current.fastTickInProgress = false
        sessions[containerID] = current
    }

    private func finishWarming(for containerID: UUID) {
        var current = session(for: containerID)
        current.warmingInProgress = false
        sessions[containerID] = current
    }

    private func finishSweep(for containerID: UUID) {
        var current = session(for: containerID)
        current.sweepInProgress = false
        sessions[containerID] = current
    }

    private func completeBackgroundRepair(
        host: String,
        result: HostRepairResult?,
        errorTriggered: Bool,
        container: Container,
        services: CellServices,
        physicalName: String?
    ) {
        var current = session(for: container.id)
        current.inFlightRepairs.remove(host)

        guard let result else {
            current.lastFailedRepairAt[host] = Date()
            sessions[container.id] = current
            return
        }

        current.lastFailedRepairAt.removeValue(forKey: host)
        if !result.standbys.isEmpty {
            mergeStandbys(result.standbys, for: host, in: &current)
        }

        let switchTime = Date()
        if let freshCandidates = result.freshCandidates, !freshCandidates.isEmpty {
            current.candidatePool[host] = CandidatePoolEntry(
                ips: freshCandidates,
                refreshedAt: switchTime,
                cursor: 0
            )
        }
        var oldPrimary: String?
        let saved: Bool
        do {
            saved = try withFileLock(HostRewrites.url(for: container)) {
                let fresh = services.library.container(id: container.id) ?? container
                let manualKeys = Set(fresh.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
                guard !manualKeys.contains(host) else { return false }
                var updated = services.library.state(for: fresh)
                oldPrimary = SteamNetworkOptimizer.savedIPv4s(from: updated.steamAutoHostRules[host]).first
                updated.steamAutoHostRules[host] = result.value
                var directHosts = Set(updated.steamAutoHostDirectHosts)
                if result.isDirect { directHosts.insert(host) } else { directHosts.remove(host) }
                if host == SteamNetworkOptimizer.storeHost {
                    let recent = [result.primary] + updated.steamStoreRecentIPs
                    updated.steamStoreRecentIPs = Array(SteamNetworkOptimizer.savedIPv4s(from: recent.joined(separator: ",")).prefix(8))
                }
                let sessionStart = current.sessionActive ? current.sessionStartedAt : nil
                _ = SteamNetworkOptimizer.recordHostRewrite(
                    host: host,
                    at: switchTime,
                    sessionStartedAt: sessionStart,
                    in: &updated
                )
                try fresh.settings.hostRewrites.write(
                    for: fresh,
                    autoRules: updated.steamAutoHostRules,
                    directHosts: directHosts,
                    directInterface: physicalName
                )
                updated.steamAutoHostDirectHosts = directHosts.sorted()
                updated.steamAutoHostScannedAt = switchTime
                services.library.saveState(updated, for: fresh)
                return true
            }
        } catch {
            saved = false
        }

        if saved {
            current.temporaryHosts.insert(host)
            current.lastSwitchAt[host] = switchTime
            current.lastSwitchSummary = "\(host) → \(result.primary) (repair)"
        }
        sessions[container.id] = current

        if saved && oldPrimary != result.primary && services.launcher.steamRuns(in: container) {
            let lastRecycled = SteamNetworkOptimizer.recycleLock.withLock {
                SteamNetworkOptimizer.lastRecycleByContainer[container.id]
            }
            if Self.shouldAutoRecycleNetworkService(
                switchedHosts: [host],
                errorTriggered: errorTriggered,
                sessionStartedAt: current.sessionStartedAt,
                lastRecycledAt: lastRecycled,
                now: switchTime
            ) {
                SteamNetworkOptimizer.recycleNetworkService(
                    in: container, enforceCooldown: true, cooldown: Self.automaticRecycleCooldown
                )
            }
        }
    }

    private func handleUnavailableHostsNonBlocking(
        _ unavailable: [String],
        in container: Container,
        services: CellServices,
        errorHosts: Set<String>,
        physicalIndex: UInt32,
        physicalDNS: [String],
        physicalInterface: NWInterface?,
        physicalName: String?,
        vpnActive: Bool,
        now: Date
    ) -> TickResult {
        var switchedHosts: [String: String] = [:]
        var primaryChangedHosts = Set<String>()
        var promotedHosts: [String] = []
        var missingStandbyHosts: [String] = []

        for host in unavailable {
            let allowDirect = SteamNetworkOptimizer.allowDirectPhysicalProbe(for: host, vpnActive: vpnActive)
            let requireDirect = allowDirect && physicalInterface != nil
            let reason = errorHosts.contains(host) ? "network error" : "unreachable"
            if let instant = applyInstantSwitchFromStandby(
                host: host,
                container: container,
                library: services.library,
                reason: reason,
                now: now,
                requireDirectWhenAllowed: requireDirect,
                isErrorTriggered: errorHosts.contains(host)
            ) {
                switchedHosts[host] = instant.newIP
                primaryChangedHosts.insert(host)
                if instant.promotedToPermanent { promotedHosts.append(host) }
            } else {
                missingStandbyHosts.append(host)
            }
        }

        if !primaryChangedHosts.isEmpty && services.launcher.steamRuns(in: container) {
            let lastRecycled = SteamNetworkOptimizer.recycleLock.withLock {
                SteamNetworkOptimizer.lastRecycleByContainer[container.id]
            }
            let sessionStartedAt = session(for: container.id).sessionStartedAt
            let anyErrorTriggered = !errorHosts.isDisjoint(with: primaryChangedHosts)
            if Self.shouldAutoRecycleNetworkService(
                switchedHosts: primaryChangedHosts,
                errorTriggered: anyErrorTriggered,
                sessionStartedAt: sessionStartedAt,
                lastRecycledAt: lastRecycled,
                now: now
            ) {
                SteamNetworkOptimizer.recycleNetworkService(
                    in: container, enforceCooldown: true, cooldown: Self.automaticRecycleCooldown
                )
            }
        }

        // Dispatch async background repair for hosts without a ready standby IP so `fastTick` returns immediately.
        if !missingStandbyHosts.isEmpty {
            var current = session(for: container.id)
            let state = services.library.state(for: container)
            for host in missingStandbyHosts where !current.inFlightRepairs.contains(host) {
                let hostErrorTriggered = errorHosts.contains(host)
                if !hostErrorTriggered,
                   let lastFail = current.lastFailedRepairAt[host],
                   now.timeIntervalSince(lastFail) < Self.failedRepairBackoff {
                    continue
                }
                current.inFlightRepairs.insert(host)
                let cachedPool = current.candidatePool[host]?.ips ?? []
                let recentIPs = (host == SteamNetworkOptimizer.storeHost) ? state.steamStoreRecentIPs : []
                let oldPrimary = SteamNetworkOptimizer.savedIPv4s(from: state.steamAutoHostRules[host]).first
                Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    let repaired = await Self.probeSingleHostReplacement(
                        host: host,
                        cachedCandidates: cachedPool,
                        recentStoreIPs: recentIPs,
                        oldPrimary: oldPrimary,
                        interfaceIndex: physicalIndex,
                        physicalDNS: physicalDNS,
                        physicalInterface: physicalInterface,
                        vpnActive: vpnActive
                    )
                    await self.completeBackgroundRepair(
                        host: host,
                        result: repaired,
                        errorTriggered: hostErrorTriggered,
                        container: container,
                        services: services,
                        physicalName: physicalName
                    )
                }
            }
            sessions[container.id] = current
        }

        var summary: String?
        if !switchedHosts.isEmpty {
            if !promotedHosts.isEmpty {
                summary = "Added \(promotedHosts.joined(separator: ", ")) to Always monitor while running and switched \(switchedHosts.count) host\(switchedHosts.count == 1 ? "" : "s")."
            } else {
                summary = "Switched \(switchedHosts.count) Steam host\(switchedHosts.count == 1 ? "" : "s") instantly."
            }
        }
        return TickResult(
            switchedHosts: switchedHosts,
            promotedToPermanent: promotedHosts,
            sessionEnded: false,
            summary: summary
        )
    }

    private func promoteHostsToDirect(
        _ hosts: [String],
        in container: Container,
        library: LibraryStore,
        physicalName: String?
    ) {
        let hostSet = Set(hosts)
        _ = try? withFileLock(HostRewrites.url(for: container)) {
            let fresh = library.container(id: container.id) ?? container
            var updated = library.state(for: fresh)
            var directHosts = Set(updated.steamAutoHostDirectHosts)
            let beforeCount = directHosts.count
            directHosts.formUnion(hostSet)
            guard directHosts.count != beforeCount else { return }
            try fresh.settings.hostRewrites.write(
                for: fresh,
                autoRules: updated.steamAutoHostRules,
                directHosts: directHosts,
                directInterface: physicalName
            )
            updated.steamAutoHostDirectHosts = directHosts.sorted()
            library.saveState(updated, for: fresh)
        }
    }

    // MARK: - Off-Actor Static Probe & Gather Helpers

    private nonisolated static func gatherCandidatesBatch(
        hosts: [String],
        interfaceIndex: UInt32,
        physicalDNS: [String]
    ) async -> [(String, [String])] {
        var gathered: [(String, [String])] = []
        await withTaskGroup(of: (String, [String]).self) { group in
            for host in hosts {
                group.addTask {
                    let list = await SteamNetworkOptimizer.gatherCandidateIPv4s(
                        for: host,
                        interfaceIndex: interfaceIndex,
                        physicalDNS: physicalDNS,
                        quickStoreScan: false
                    )
                    return (host, list)
                }
            }
            for await pair in group { gathered.append(pair) }
        }
        return gathered
    }

    private nonisolated static func probeWorkBatch(_ workItems: [ProbeWork]) async -> [(ProbeWork, Int?)] {
        var results: [(ProbeWork, Int?)] = []
        await withTaskGroup(of: (ProbeWork, Int?).self) { group in
            let maxConcurrent = 14
            var next = 0
            func enqueue() {
                guard next < workItems.count else { return }
                let item = workItems[next]
                next += 1
                group.addTask {
                    let isCore = SteamNetworkOptimizer.coreHosts.contains(item.host)
                    let timeout: TimeInterval = (item.interface == nil) ? 3.0 : (isCore ? 2.2 : 1.8)
                    let rtt: Int?
                    if item.replacingExisting,
                       Self.shouldUseSNIFreeTCPProbe(
                           host: item.host,
                           hasDirectInterface: item.interface != nil,
                           errorTriggered: false,
                           replacingExistingStandby: true
                       ) {
                        rtt = await SteamNetworkOptimizer.probeTCPConnect(
                            ip: item.ip,
                            port: 443,
                            interface: item.interface,
                            timeout: timeout
                        )
                    } else {
                        let fastLiveness = !isCore || (item.replacingExisting && Self.isStoreOrCommunityHost(item.host))
                        rtt = await SteamNetworkOptimizer.probeReachable(
                            host: item.host,
                            ip: item.ip,
                            interface: item.interface,
                            timeout: timeout,
                            fastLiveness: fastLiveness
                        )
                    }
                    return (item, rtt)
                }
            }
            for _ in 0..<min(maxConcurrent, workItems.count) { enqueue() }
            for await res in group {
                results.append(res)
                enqueue()
            }
        }
        return results
    }

    private nonisolated static func probeHostLivenessBatch(
        hosts: [String],
        activeRules: [String: String],
        directHosts: Set<String>,
        errorHosts: Set<String>,
        socketErrorIPs: [String: String],
        hostsWithFreshStandby: Set<String>,
        physicalInterface: NWInterface?,
        vpnActive: Bool
    ) async -> [(host: String, ok: Bool, upgradedDirect: Bool)] {
        var results: [(host: String, ok: Bool, upgradedDirect: Bool)] = []
        await withTaskGroup(of: (host: String, ok: Bool, upgradedDirect: Bool).self) { group in
            let maxConcurrent = 12
            var index = 0
            func enqueue() {
                guard index < hosts.count else { return }
                let host = hosts[index]
                index += 1
                let ips = SteamNetworkOptimizer.savedIPv4s(from: activeRules[host])
                let primary = ips.first
                let allowDirect = SteamNetworkOptimizer.allowDirectPhysicalProbe(for: host, vpnActive: vpnActive)
                let enforceDirect = allowDirect && physicalInterface != nil
                let routeInterface: NWInterface? = enforceDirect ? physicalInterface : nil
                let needsDirectUpgrade = enforceDirect && !directHosts.contains(host)
                let isCore = SteamNetworkOptimizer.coreHosts.contains(host)
                let fastLiveness = !isCore || (Self.isStoreOrCommunityHost(host) && !errorHosts.contains(host))
                let useSNIFreeTCP = Self.shouldUseSNIFreeTCPProbe(
                    host: host,
                    hasDirectInterface: routeInterface != nil,
                    errorTriggered: errorHosts.contains(host),
                    replacingExistingStandby: false
                )
                let socketErroredPrimary = socketErrorIPs[host] == primary && primary != nil
                let isErrorTriggered = errorHosts.contains(host)
                let primaryTimeout: TimeInterval = isErrorTriggered
                    ? (routeInterface == nil ? 2.5 : 2.0)
                    : (routeInterface == nil ? 4.0 : 3.5)
                let retryTimeout: TimeInterval = routeInterface == nil ? 3.5 : 3.0

                group.addTask {
                    guard let primary, primary != "0.0.0.0" else {
                        return (host, false, false)
                    }
                    if Self.shouldEvictPrimaryOnSocketError(primary: primary, socketErrorIP: socketErrorIPs[host]) {
                        return (host, false, false)
                    }
                    func probePrimary(_ timeout: TimeInterval) async -> Int? {
                        if useSNIFreeTCP {
                            return await SteamNetworkOptimizer.probeTCPConnect(
                                ip: primary,
                                port: 443,
                                interface: routeInterface,
                                timeout: timeout
                            )
                        }
                        return await SteamNetworkOptimizer.probeReachable(
                            host: host,
                            ip: primary,
                            interface: routeInterface,
                            timeout: timeout,
                            fastLiveness: fastLiveness
                        )
                    }
                    let start = DispatchTime.now().uptimeNanoseconds
                    if await probePrimary(primaryTimeout) != nil {
                        return (host, true, needsDirectUpgrade)
                    }
                    let elapsedMs = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    // Skip retry on primary socket errors, active error signals, or fast RST (<300ms).
                    if socketErroredPrimary || isErrorTriggered || elapsedMs < 300 {
                        return (host, false, false)
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                    let retry = await probePrimary(retryTimeout)
                    return (host, retry != nil, needsDirectUpgrade)
                }
            }
            for _ in 0..<min(maxConcurrent, hosts.count) { enqueue() }
            for await item in group {
                results.append(item)
                enqueue()
            }
        }
        return results
    }

    static func probeSingleHostReplacement(
        host: String,
        cachedCandidates: [String],
        recentStoreIPs: [String],
        oldPrimary: String?,
        interfaceIndex: UInt32,
        physicalDNS: [String],
        physicalInterface: NWInterface?,
        vpnActive: Bool,
        gatherCandidates: @Sendable (String, UInt32, [String]) async -> [String] = { h, idx, dns in
            await SteamNetworkOptimizer.gatherCandidateIPv4s(
                for: h,
                interfaceIndex: idx,
                physicalDNS: dns,
                quickStoreScan: false
            )
        },
        probeFastest: @Sendable (String, [String], NWInterface?, TimeInterval, Bool, Bool) async -> (ip: String, rttMs: Int, isDirect: Bool, standbys: [StandbyIP])? = { h, pool, iface, timeout, vpn, fast in
            await SteamNetworkOptimizer.probeFastestIPv4(
                for: h,
                candidates: pool,
                physicalInterface: iface,
                timeout: timeout,
                vpnActive: vpn,
                fastLiveness: fast
            )
        }
    ) async -> HostRepairResult? {
        func filteredPool(_ raw: [String], excluding excluded: Set<String>) -> [String] {
            var seen = Set<String>()
            var result: [String] = []
            for ip in raw where !excluded.contains(ip) && seen.insert(ip).inserted {
                result.append(ip)
            }
            return result
        }

        let isCore = SteamNetworkOptimizer.coreHosts.contains(host)
        let timeout: TimeInterval = (host == "steamcommunity.com" && vpnActive) ? 5.5 : (host == SteamNetworkOptimizer.storeHost ? 4.0 : (isCore ? 3.5 : 3.0))

        var candidates = cachedCandidates
        for recent in recentStoreIPs where !candidates.contains(recent) {
            candidates.append(recent)
        }
        var excludedForInitial: Set<String> = []
        if let oldPrimary, oldPrimary != "0.0.0.0" {
            excludedForInitial.insert(oldPrimary)
        }

        var freshCandidates: [String]? = nil
        var pool = filteredPool(candidates, excluding: excludedForInitial)
        if pool.isEmpty {
            let gathered = await gatherCandidates(host, interfaceIndex, physicalDNS)
            freshCandidates = gathered
            pool = filteredPool(gathered + recentStoreIPs, excluding: excludedForInitial)
        }

        if !pool.isEmpty,
           let winner = await probeFastest(host, pool, physicalInterface, timeout, vpnActive, !isCore) {
            let primary = SteamNetworkOptimizer.savedIPv4s(from: winner.ip).first ?? winner.ip
            return HostRepairResult(
                host: host,
                value: winner.ip,
                primary: primary,
                isDirect: winner.isDirect,
                standbys: winner.standbys,
                freshCandidates: freshCandidates
            )
        }

        // Cached pool produced no reachable IP: force a fresh DNS/DoH gather bypassing the 10-minute cache.
        if freshCandidates == nil {
            let gathered = await gatherCandidates(host, interfaceIndex, physicalDNS)
            freshCandidates = gathered
            var retryExcluded = excludedForInitial
            retryExcluded.formUnion(pool)
            var retryPool = filteredPool(gathered, excluding: retryExcluded)
            if retryPool.isEmpty {
                retryPool = filteredPool(gathered, excluding: excludedForInitial)
            }
            if !retryPool.isEmpty,
               let winner = await probeFastest(host, retryPool, physicalInterface, timeout, vpnActive, !isCore) {
                let primary = SteamNetworkOptimizer.savedIPv4s(from: winner.ip).first ?? winner.ip
                return HostRepairResult(
                    host: host,
                    value: winner.ip,
                    primary: primary,
                    isDirect: winner.isDirect,
                    standbys: winner.standbys,
                    freshCandidates: gathered
                )
            }
        }
        return nil
    }

    // MARK: - Private Incremental IO & Standby Pool Merge

    private func socketErrorsURL(for container: Container) -> URL {
        container.directory.appendingPathComponent(Self.socketErrorsFileName)
    }

    private func readNewErrors(for container: Container) -> SteamNetworkErrorParser.Signal {
        var current = session(for: container.id)
        var combined = SteamNetworkErrorParser.Signal()

        let socketURL = socketErrorsURL(for: container)
        let socketChunk = readAppendedText(at: socketURL, offset: &current.socketErrorOffset)
        if !socketChunk.isEmpty {
            combined.formUnion(SteamNetworkErrorParser.parseSocketErrors(socketChunk))
        }

        if let steamDir = SteamIntegration.steamDirectory(in: container) {
            let logsDir = steamDir.appendingPathComponent("logs", isDirectory: true)
            for name in SteamNetworkErrorParser.monitoredLogs {
                var offset = current.logOffsets[name] ?? 0
                let chunk = readAppendedText(at: logsDir.appendingPathComponent(name), offset: &offset)
                current.logOffsets[name] = offset
                if !chunk.isEmpty {
                    combined.formUnion(SteamNetworkErrorParser.parseLogChunk(chunk, logName: name))
                }
            }
        }

        sessions[container.id] = current
        return combined
    }

    private func readAppendedText(at fileURL: URL, offset: inout UInt64) -> String {
        guard let sizeInt = FileOps.fileSize(fileURL) else { return "" }
        let fileSize = UInt64(max(0, sizeInt))
        if fileSize < offset { offset = 0 }
        guard fileSize > offset, let handle = try? FileHandle(forReadingFrom: fileURL) else { return "" }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            let unread = Int(min(fileSize - offset, 512 * 1024))
            guard unread > 0, let data = try handle.read(upToCount: unread), !data.isEmpty else { return "" }
            offset += UInt64(data.count)
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }

    private func mergeStandbys(_ additions: [StandbyIP], for host: String, in session: inout Session) {
        var list = session.standbyPool[host] ?? []
        for item in additions where SteamNetworkOptimizer.isUsablePublicIPv4(item.ip) {
            if let idx = list.firstIndex(where: { $0.ip == item.ip }) {
                if item.verifiedAt >= list[idx].verifiedAt {
                    list[idx] = item
                }
            } else {
                list.append(item)
            }
        }
        list.sort { $0.rttMs < $1.rttMs }
        if list.count > Self.maxStandbyPerHost {
            list = Array(list.prefix(Self.maxStandbyPerHost))
        }
        if !list.isEmpty {
            session.standbyPool[host] = list
        }
    }
}
