import Darwin
import Foundation
import Network
import Security

/// Scans candidate CDN / store IPv4 addresses for Steam domains, verifies direct physical-interface
/// TLS + HTTP reachability, and picks the lowest-latency IP per host — never overriding hosts already
/// configured by the user in `HostRewrites`. Also supports fast-reconnecting Steam's Chromium web
/// helper so new routes apply live.
public enum SteamNetworkOptimizer {
    static let storeHost = "store.steampowered.com"
    static let communityHost = "steamcommunity.com"
    public static let rewriteHistoryWindow: TimeInterval = 2 * 60 * 60
    public static let permanentPromotionThreshold = 2
    private static let maxRewriteHistoryPerHost = 25

    public struct StandbyIP: Sendable, Hashable, Codable {
        public var ip: String
        public var rttMs: Int
        public var isDirect: Bool
        public var verifiedAt: Date

        public init(ip: String, rttMs: Int, isDirect: Bool, verifiedAt: Date = Date()) {
            self.ip = ip
            self.rttMs = rttMs
            self.isDirect = isDirect
            self.verifiedAt = verifiedAt
        }
    }

    public struct RewritePromotionResult: Sendable, Equatable {
        public var recentCount: Int
        public var promotedToPermanent: Bool

        public init(recentCount: Int, promotedToPermanent: Bool) {
            self.recentCount = recentCount
            self.promotedToPermanent = promotedToPermanent
        }
    }
    /// Steam game & client download CDNs that serve depot chunks/packages over plain HTTP (port 80)
    /// and fail TLS cert/handshake on port 443. Pinning them directly to the physical interface avoids
    /// TUN/Fake-IP latency spikes and 80–99% tail-chunk stalls.
    public static let httpDownloadCDNHosts: Set<String> = [
        "client-update.queniuqe.com",
        "clientconfig.queniuqe.com",
        "dl.steam.clngaa.com",
        "dl1.steam.clngaa.com",
        "media.st.dl.eccdnx.com",
        "st.dl.bscstorage.net",
        "st.dl.eccdnx.com",
        "st.dl.pinyuncloud.com",
        "static-gslb-cm.sycontroller.com",
        "xz.pphimalayanrt.com",
        "xz.sycontroller.com",
    ]

    public static let managedHostSuffixes: [String] = [
        "steampowered.com",
        "steamstatic.com",
        "steamcommunity.com",
        "steamcontent.com",
        "steamusercontent.com",
        "steamgames.com",
        "steam-chat.com",
        "valvesoftware.com",
        "queniuqe.com",
        "eccdnx.com",
        "clngaa.com",
        "pphimalayanrt.com",
        "sycontroller.com",
        "bscstorage.net",
        "pinyuncloud.com",
    ]

    private static let regionalChinaCDNSuffixes: [String] = [
        "eccdnx.com",
        "queniuqe.com",
        "clngaa.com",
        "pphimalayanrt.com",
        "sycontroller.com",
        "bscstorage.net",
        "pinyuncloud.com",
    ]

    public static func isManagedSuffix(_ host: String) -> Bool {
        matchesAnySuffix(host, suffixes: managedHostSuffixes)
    }

    private static func isRegionalChinaCDNHost(_ host: String) -> Bool {
        matchesAnySuffix(host, suffixes: regionalChinaCDNSuffixes)
    }

    private static func matchesAnySuffix(_ host: String, suffixes: [String]) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.hasSuffix(".") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return false }
        for suffix in suffixes {
            if trimmed == suffix || trimmed.hasSuffix(".\(suffix)") {
                return true
            }
        }
        return false
    }

    public static let managedHosts: [String] = [
        storeHost,
        "steamcommunity.com",
        "api.steampowered.com",
        "checkout.steampowered.com",
        "help.steampowered.com",
        "login.steampowered.com",
        "store.akamai.steamstatic.com",
        "shared.akamai.steamstatic.com",
        "cdn.akamai.steamstatic.com",
        "avatars.akamai.steamstatic.com",
        "media.steampowered.com",
        "store.fastly.steamstatic.com",
        "shared.fastly.steamstatic.com",
        "cdn.fastly.steamstatic.com",
        "avatars.fastly.steamstatic.com",
        "store.cloudflare.steamstatic.com",
        "shared.cloudflare.steamstatic.com",
        "cdn.cloudflare.steamstatic.com",
        "avatars.cloudflare.steamstatic.com",
        "community.cloudflare.steamstatic.com",
        "video.cloudflare.steamstatic.com",
        "clan.cloudflare.steamstatic.com",
        "clan.akamai.steamstatic.com",
        "clan.fastly.steamstatic.com",
        "community.akamai.steamstatic.com",
        "community.fastly.steamstatic.com",
        "clientconfig.akamai.steamstatic.com",
        "video.akamai.steamstatic.com",
        "video.fastly.steamstatic.com",
        "store.steamstatic.com",
        "shared.steamstatic.com",
        "cdn.steamstatic.com",
        "avatars.steamstatic.com",
        "community.steamstatic.com",
        "video.steamstatic.com",
        "clan.steamstatic.com",
        "st.dl.eccdnx.com",
        "dl.steam.clngaa.com",
        "dl1.steam.clngaa.com",
        "xz.pphimalayanrt.com",
        "static-gslb-cm.sycontroller.com",
        "xz.sycontroller.com",
        "st.dl.bscstorage.net",
        "st.dl.pinyuncloud.com",
        "media.st.dl.eccdnx.com",
        "store.st.dl.eccdnx.com",
        "shared.st.dl.eccdnx.com",
        "avatars.st.dl.eccdnx.com",
        "clan.st.dl.eccdnx.com",
        "video.st.dl.eccdnx.com",
        "video.cdn.queniuqe.com",
        "store.cdn.queniuqe.com",
        "shared.cdn.queniuqe.com",
        "avatars.cdn.queniuqe.com",
        "clan.cdn.queniuqe.com",
        "media.cdn.queniuqe.com",
        "partner.steampowered.com",
        "images.steamusercontent.com",
        "client-update.akamai.steamstatic.com",
        "client-update.fastly.steamstatic.com",
        "client-update.steamstatic.com",
        "client-update.queniuqe.com",
        "clientconfig.queniuqe.com",
    ]

    static let maxFailoverIPsForCoreHost = 5
    static let maxFailoverIPsForDownloadCDN = 3

    static func isHTTPDownloadCDNHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if httpDownloadCDNHosts.contains(lower) { return true }
        return matchesAnySuffix(lower, suffixes: [
            "clngaa.com",
            "pphimalayanrt.com",
            "sycontroller.com",
            "bscstorage.net",
            "pinyuncloud.com",
        ])
    }

    static func savedIPv4s(from raw: String?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for part in raw.split(separator: ",") {
            let ip = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if isUsablePublicIPv4(ip), seen.insert(ip).inserted {
                result.append(ip)
            }
        }
        return result
    }

    public struct ScanResult: Sendable {
        public var bestRules: [String: String]
        public var directHosts: Set<String>
        public var directInterface: String?
        public var latenciesMs: [String: Int]
        public var skippedManualHosts: [String]
        public var unreachableHosts: [String]
        public var standbyCandidates: [String: [StandbyIP]]
        public var scannedAt: Date

        public init(bestRules: [String: String] = [:], directHosts: Set<String> = [], directInterface: String? = nil,
                    latenciesMs: [String: Int] = [:], skippedManualHosts: [String] = [],
                    unreachableHosts: [String] = [], standbyCandidates: [String: [StandbyIP]] = [:],
                    scannedAt: Date = Date()) {
            self.bestRules = bestRules
            self.directHosts = directHosts
            self.directInterface = directInterface
            self.latenciesMs = latenciesMs
            self.skippedManualHosts = skippedManualHosts
            self.unreachableHosts = unreachableHosts
            self.standbyCandidates = standbyCandidates
            self.scannedAt = scannedAt
        }
    }

    static let publicDNSServers = [
        "223.5.5.5",
        "223.6.6.6",
        "119.29.29.29",
        "114.114.114.114",
        "180.76.76.76",
        "1.1.1.1",
        "8.8.8.8",
    ]

    /// Steam hostnames from `managedHosts` that are already explicitly mapped in `rewrites.rules`.
    public static func conflictingManualHosts(in rewrites: HostRewrites) -> [String] {
        let manual = Set(rewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        return managedHosts.filter { manual.contains($0) }.sorted()
    }

    /// True on first launch when no auto-scanned host config exists for unmanaged Steam hosts.
    public static func isInitialHostSetup(state: ContainerState, manualRules: [String: String]) -> Bool {
        let manualKeys = Set(manualRules.keys.compactMap(HostRewrites.normalizedName))
        let targets = managedHosts.filter { !manualKeys.contains($0) }
        return !targets.isEmpty && targets.allSatisfy { state.steamAutoHostRules[$0] == nil }
    }

    /// Updates whether `steamcommunity.com` is unsupported on the current network.
    /// When unsupported, disables its active rule, direct binding, and permanent monitoring entry.
    public static func applyCommunityUnsupported(_ unsupported: Bool, to state: inout ContainerState) {
        state.steamCommunityUnsupported = unsupported
        guard unsupported else { return }
        state.steamAutoHostRules.removeValue(forKey: communityHost)
        state.steamAutoHostDirectHosts.removeAll { HostRewrites.normalizedName($0) == communityHost }
        state.steamPermanentWatchHosts.removeAll { HostRewrites.normalizedName($0) == communityHost }
    }

    /// Records a rewrite of `host` within the current continuous session's 2-hour rolling window
    /// and promotes to permanent monitoring at 2 or more triggers within 2 hours in a single session.
    @discardableResult
    public static func recordHostRewrite(
        host: String,
        at now: Date = Date(),
        sessionStartedAt: Date? = nil,
        in state: inout ContainerState
    ) -> RewritePromotionResult {
        guard let normalized = HostRewrites.normalizedName(host), !normalized.isEmpty else {
            return RewritePromotionResult(recentCount: 0, promotedToPermanent: false)
        }
        if state.steamCommunityUnsupported && normalized == communityHost {
            return RewritePromotionResult(recentCount: 0, promotedToPermanent: false)
        }
        let windowCutoff = now.addingTimeInterval(-rewriteHistoryWindow)
        let cutoff = sessionStartedAt.map { max($0, windowCutoff) } ?? windowCutoff
        for key in Array(state.steamHostRewriteHistory.keys) {
            let pruned = (state.steamHostRewriteHistory[key] ?? []).filter { $0 >= cutoff }
            if pruned.isEmpty {
                state.steamHostRewriteHistory.removeValue(forKey: key)
            } else {
                state.steamHostRewriteHistory[key] = pruned
            }
        }
        var timestamps = state.steamHostRewriteHistory[normalized] ?? []
        timestamps.append(now)
        if timestamps.count > maxRewriteHistoryPerHost {
            timestamps = Array(timestamps.suffix(maxRewriteHistoryPerHost))
        }
        state.steamHostRewriteHistory[normalized] = timestamps
        let count = timestamps.count
        var promoted = false
        var permanent = Set(state.steamPermanentWatchHosts.compactMap(HostRewrites.normalizedName))
        if count >= permanentPromotionThreshold && !permanent.contains(normalized) {
            permanent.insert(normalized)
            state.steamPermanentWatchHosts = permanent.sorted()
            promoted = true
        }
        return RewritePromotionResult(recentCount: count, promotedToPermanent: promoted)
    }

    public static func recentRewriteCounts(
        in state: ContainerState,
        sessionStartedAt: Date? = nil,
        now: Date = Date()
    ) -> [String: Int] {
        let windowCutoff = now.addingTimeInterval(-rewriteHistoryWindow)
        let cutoff = sessionStartedAt.map { max($0, windowCutoff) } ?? windowCutoff
        var counts: [String: Int] = [:]
        for (host, timestamps) in state.steamHostRewriteHistory {
            let valid = timestamps.filter { $0 >= cutoff }.count
            if valid > 0 { counts[host] = valid }
        }
        return counts
    }

    public static func removePermanentWatchHost(_ host: String, in container: Container, library: LibraryStore) {
        guard let normalized = HostRewrites.normalizedName(host) else { return }
        withFileLock(HostRewrites.url(for: container)) {
            let latest = library.container(id: container.id) ?? container
            var state = library.state(for: latest)
            let updated = state.steamPermanentWatchHosts.filter { HostRewrites.normalizedName($0) != normalized }
            guard updated != state.steamPermanentWatchHosts else { return }
            state.steamPermanentWatchHosts = updated
            library.saveState(state, for: latest)
        }
    }

    /// Scans all non-manual Steam hosts in parallel and returns the lowest-RTT HTTP-verified IP per host.
    /// Probes are bound to the physical network interface when available so VPN/proxy routes never taint
    /// direct-access IPs.
    public static func scanBestHosts(
        excluding manualRules: [String: String],
        existingRules: [String: String] = [:],
        timeout: TimeInterval = 3.0,
        includeStore: Bool = true,
        skipHosts: Set<String> = [],
        progress: (@Sendable (_ completed: Int, _ total: Int, _ host: String, _ reachableCount: Int) -> Void)? = nil
    ) async -> ScanResult {
        let manualKeys = Set(manualRules.keys.compactMap(HostRewrites.normalizedName))
        let normalizedSkip = Set(skipHosts.compactMap(HostRewrites.normalizedName))
        let skipped = managedHosts.filter { manualKeys.contains($0) }.sorted()
        let targets = managedHosts.filter {
            !manualKeys.contains($0) && !normalizedSkip.contains($0) && (includeStore || $0 != storeHost)
        }
        guard !targets.isEmpty else { return ScanResult(skippedManualHosts: skipped) }
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await resolveNWInterface(named: network.physical)

        var bestRules: [String: String] = [:]
        var directHosts = Set<String>()
        var latenciesMs: [String: Int] = [:]
        var unreachableHosts: [String] = []
        var standbyCandidates: [String: [StandbyIP]] = [:]

        let probeTargets = targets
        await withTaskGroup(of: (host: String, ip: String?, rttMs: Int?, isDirect: Bool, standbys: [StandbyIP]).self) { group in
            let maxConcurrentHosts = 10
            var nextIndex = 0
            var completedCount = 0
            func enqueueNext() {
                guard nextIndex < probeTargets.count else { return }
                let host = probeTargets[nextIndex]
                nextIndex += 1
                let hostTimeout = coreHosts.contains(host) ? max(timeout, 4.5) : timeout
                let savedIPs = savedIPv4s(from: existingRules[host])
                group.addTask {
                    var candidates = await gatherCandidateIPv4s(for: host, interfaceIndex: physicalIndex, physicalDNS: physicalDNS)
                    for savedIP in savedIPs where !candidates.contains(savedIP) {
                        candidates.append(savedIP)
                    }
                    let winner = await probeFastestIPv4(for: host, candidates: candidates,
                                                        physicalInterface: physicalInterface, timeout: hostTimeout,
                                                        vpnActive: vpnActive)
                    return (host, winner?.ip, winner?.rttMs, winner?.isDirect ?? false, winner?.standbys ?? [])
                }
            }
            for _ in 0..<min(maxConcurrentHosts, probeTargets.count) {
                enqueueNext()
            }
            for await item in group {
                if let ip = item.ip, let rtt = item.rttMs {
                    bestRules[item.host] = ip
                    latenciesMs[item.host] = rtt
                    if item.isDirect { directHosts.insert(item.host) }
                    if !item.standbys.isEmpty { standbyCandidates[item.host] = item.standbys }
                } else {
                    unreachableHosts.append(item.host)
                }
                completedCount += 1
                progress?(completedCount, targets.count, item.host, bestRules.count)
                enqueueNext()
            }
        }

        return ScanResult(
            bestRules: bestRules,
            directHosts: directHosts,
            directInterface: network.physical,
            latenciesMs: latenciesMs,
            skippedManualHosts: skipped,
            unreachableHosts: unreachableHosts.sorted(),
            standbyCandidates: standbyCandidates,
            scannedAt: Date()
        )
    }

    public struct CommunitySupportProbe: Sendable {
        public var supported: Bool
        public var ip: String?
        public var rttMs: Int?
        public var isDirect: Bool
        public var standbys: [StandbyIP]
    }

    static func probeSteamCommunitySupport(
        existingValue: String? = nil,
        timeout: TimeInterval = 3.5
    ) async -> CommunitySupportProbe {
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await resolveNWInterface(named: network.physical)
        let allowDirect = allowDirectPhysicalProbe(for: communityHost, vpnActive: vpnActive)
        let probeInterface: NWInterface? = (allowDirect && physicalInterface != nil) ? physicalInterface : nil
        let isDirect = probeInterface != nil
        let effectiveTimeout = max(timeout, 4.5)

        if let existingValue {
            let existingIPs = savedIPv4s(from: existingValue)
            for ip in existingIPs {
                if let rtt = await probeReachable(
                    host: communityHost,
                    ip: ip,
                    interface: probeInterface,
                    timeout: effectiveTimeout,
                    fastLiveness: false
                ) {
                    return CommunitySupportProbe(supported: true, ip: existingValue, rttMs: rtt, isDirect: isDirect, standbys: [])
                }
            }
        }

        let candidates = await gatherCandidateIPv4s(
            for: communityHost,
            interfaceIndex: physicalIndex,
            physicalDNS: physicalDNS
        )
        guard let winner = await probeFastestIPv4(
            for: communityHost,
            candidates: candidates,
            physicalInterface: physicalInterface,
            timeout: effectiveTimeout,
            vpnActive: vpnActive,
            fastLiveness: false
        ) else {
            return CommunitySupportProbe(supported: false, ip: nil, rttMs: nil, isDirect: false, standbys: [])
        }
        return CommunitySupportProbe(
            supported: true,
            ip: winner.ip,
            rttMs: winner.rttMs,
            isDirect: winner.isDirect,
            standbys: winner.standbys
        )
    }

    /// Tests whether `steamcommunity.com` can respond in the current network. If all IPs are unresponsive,
    /// disables temporary/permanent monitoring for `steamcommunity.com` until a later manual scan or network change.
    @discardableResult
    public static func evaluateSteamCommunitySupport(
        in container: Container,
        services: CellServices,
        reuseExistingIfReachable: Bool = false,
        status: (@Sendable (String) -> Void)? = nil
    ) async -> CommunitySupportProbe {
        let current = services.library.container(id: container.id) ?? container
        if conflictingManualHosts(in: current.settings.hostRewrites).contains(communityHost) {
            return CommunitySupportProbe(supported: true, ip: nil, rttMs: nil, isDirect: false, standbys: [])
        }
        status?("Checking Steam Community availability…")
        let initialState = services.library.state(for: current)
        let probe = await probeSteamCommunitySupport(
            existingValue: reuseExistingIfReachable ? initialState.steamAutoHostRules[communityHost] : nil
        )
        guard !Task.isCancelled else { return probe }

        let network = NetworkDiagnostics.currentNetwork()
        _ = try? withFileLock(HostRewrites.url(for: current)) {
            let latest = services.library.container(id: current.id) ?? current
            var updated = services.library.state(for: latest)
            let wasUnsupported = updated.steamCommunityUnsupported
            if !probe.supported {
                applyCommunityUnsupported(true, to: &updated)
                if latest.settings.steamAutoBestHost {
                    try latest.settings.hostRewrites.write(
                        for: latest,
                        autoRules: updated.steamAutoHostRules,
                        directHosts: Set(updated.steamAutoHostDirectHosts),
                        directInterface: network.physical
                    )
                }
                services.library.saveState(updated, for: latest)
            } else {
                updated.steamCommunityUnsupported = false
                if let ip = probe.ip {
                    updated.steamAutoHostRules[communityHost] = ip
                    var directHosts = Set(updated.steamAutoHostDirectHosts)
                    if probe.isDirect { directHosts.insert(communityHost) } else { directHosts.remove(communityHost) }
                    if latest.settings.steamAutoBestHost {
                        try latest.settings.hostRewrites.write(
                            for: latest,
                            autoRules: updated.steamAutoHostRules,
                            directHosts: directHosts,
                            directInterface: network.physical
                        )
                    }
                    updated.steamAutoHostDirectHosts = directHosts.sorted()
                    services.library.saveState(updated, for: latest)
                } else if wasUnsupported {
                    services.library.saveState(updated, for: latest)
                }
            }
        }
        await SteamHostMonitor.shared.setCommunityUnsupported(!probe.supported, for: current.id)
        if probe.supported && !probe.standbys.isEmpty {
            await SteamHostMonitor.shared.seedStandbyCandidates([communityHost: probe.standbys], for: current.id)
        }
        return probe
    }

    private static func mergeCommunityProbe(_ probe: CommunitySupportProbe, manualRules: [String: String], into scan: inout ScanResult) {
        let manualKeys = Set(manualRules.keys.compactMap(HostRewrites.normalizedName))
        guard !manualKeys.contains(communityHost) else { return }
        if probe.supported, let ip = probe.ip {
            scan.bestRules[communityHost] = ip
            if let rtt = probe.rttMs { scan.latenciesMs[communityHost] = rtt }
            if probe.isDirect { scan.directHosts.insert(communityHost) } else { scan.directHosts.remove(communityHost) }
            if !probe.standbys.isEmpty { scan.standbyCandidates[communityHost] = probe.standbys }
            scan.unreachableHosts.removeAll { $0 == communityHost }
        } else {
            scan.bestRules.removeValue(forKey: communityHost)
            scan.directHosts.remove(communityHost)
            if !scan.unreachableHosts.contains(communityHost) {
                scan.unreachableHosts.append(communityHost)
                scan.unreachableHosts.sort()
            }
        }
    }

    /// Initial launch flow: tests Steam Community availability first, scans best IPs for remaining hosts, writes host config, and seeds standby pool.
    @discardableResult
    public static func performInitialHostScan(
        in container: Container,
        services: CellServices,
        status: (@Sendable (String) -> Void)? = nil
    ) async -> ScanResult {
        let current = services.library.container(id: container.id) ?? container
        let community = await evaluateSteamCommunitySupport(
            in: current, services: services, reuseExistingIfReachable: false, status: status
        )
        guard !Task.isCancelled else { return ScanResult() }
        status?("Scanning fastest Steam hosts…")
        var scan = await scanBestHosts(
            excluding: current.settings.hostRewrites.rules,
            existingRules: [:],
            includeStore: true,
            skipHosts: [communityHost]
        ) { completed, total, _, reachable in
            status?("Scanning fastest Steam hosts (\(completed)/\(total)) — \(reachable) reachable…")
        }
        guard !Task.isCancelled else { return ScanResult() }
        mergeCommunityProbe(community, manualRules: current.settings.hostRewrites.rules, into: &scan)
        try? applyScan(scan, to: current, library: services.library)
        await SteamHostMonitor.shared.seedStandbyCandidates(scan.standbyCandidates, for: current.id)
        return scan
    }

    /// Persists the scan results into `ContainerState` and rewrites `host-rewrites.tsv` without overwriting manual rules.
    public static func applyScan(_ result: ScanResult, to container: Container, library: LibraryStore) throws {
        let current = library.container(id: container.id) ?? container
        let auto = current.settings.steamAutoBestHost ? result.bestRules : [:]
        let direct = current.settings.steamAutoBestHost ? result.directHosts : []
        try current.settings.hostRewrites.write(for: current, autoRules: auto, directHosts: direct, directInterface: result.directInterface)
        var state = library.state(for: current)
        state.steamAutoHostRules = result.bestRules
        state.steamAutoHostDirectHosts = result.directHosts.sorted()
        state.steamAutoHostScannedAt = result.scannedAt
        library.saveState(state, for: current)
    }

    /// Scans best Steam host IPs (if enabled), writes `host-rewrites.tsv`, and recycles ONLY Steam's
    /// Chromium NetworkService child process so new routes apply immediately without closing Steam's window.
    @discardableResult
    public static func fastReconnectSteam(in container: Container, services: CellServices,
                                          status: (@Sendable (String) -> Void)? = nil) async throws -> ScanResult {
        var result: ScanResult
        if container.settings.steamAutoBestHost {
            let community = await evaluateSteamCommunitySupport(
                in: container, services: services, reuseExistingIfReachable: false, status: status
            )
            await refreshStoreHost(in: container, services: services, forceDiscovery: true, status: status)
            status?("Scanning fastest Steam hosts…")
            let existing = services.library.state(for: container).steamAutoHostRules
            result = await scanBestHosts(
                excluding: container.settings.hostRewrites.rules,
                existingRules: existing,
                includeStore: false,
                skipHosts: [communityHost]
            ) { completed, total, _, reachable in
                status?("Scanning Steam hosts (\(completed)/\(total)) — \(reachable) reachable…")
            }
            try Task.checkCancellation()
            mergeCommunityProbe(community, manualRules: container.settings.hostRewrites.rules, into: &result)
            try applyWithoutChangingStore(result, to: container, library: services.library)
            await SteamHostMonitor.shared.seedStandbyCandidates(result.standbyCandidates, for: container.id)
            let updated = services.library.state(for: container)
            result.bestRules[storeHost] = updated.steamAutoHostRules[storeHost]
            if updated.steamAutoHostDirectHosts.contains(storeHost) { result.directHosts.insert(storeHost) }
        } else {
            try container.settings.hostRewrites.write(for: container, autoRules: [:])
            result = ScanResult(skippedManualHosts: conflictingManualHosts(in: container.settings.hostRewrites))
        }

        if services.launcher.steamRuns(in: container) {
            status?("Refreshing Steam network connections…")
            recycleNetworkService(in: container)
        }
        return result
    }

    static func isNetworkServiceArguments(_ arguments: [String]) -> Bool {
        arguments.contains { arg in
            arg.localizedCaseInsensitiveContains("--utility-sub-type=network.mojom.NetworkService")
        }
    }

    static let recycleLock = NSLock()
    static var lastRecycleByContainer: [UUID: Date] = [:]
    static let automaticRecycleCooldown: TimeInterval = 90
    private static let storeRepairLock = NSLock()
    private static var storeRepairs = Set<UUID>()
    private static var lastStoreDiscovery: [UUID: Date] = [:]

    static func shouldRecycleNetworkService(
        switchedHosts: Set<String>,
        lastRecycledAt: Date?,
        now: Date = Date(),
        cooldown: TimeInterval = automaticRecycleCooldown
    ) -> Bool {
        let userFacingHosts: Set<String> = ["store.steampowered.com", "steamcommunity.com"]
        guard !switchedHosts.isDisjoint(with: userFacingHosts) else { return false }
        if let lastRecycledAt, now.timeIntervalSince(lastRecycledAt) < cooldown {
            return false
        }
        return true
    }

    /// Restarts ONLY Chromium's `NetworkService` utility child process so DNS caches and sockets reset
    /// cleanly without killing the main `steamwebhelper` UI window (which can make Steam lose its window).
    static func recycleNetworkService(
        in container: Container,
        enforceCooldown: Bool = false,
        cooldown: TimeInterval = automaticRecycleCooldown
    ) {
        let helpers = WineProcessScanner.scan(containers: [container]).filter {
            ($0.executableName == SteamWebHelperWrapper.realName || $0.executableName == SteamWebHelperWrapper.helperName)
                && (WineProcessScanner.arguments(of: $0.pid).map(isNetworkServiceArguments) ?? false)
        }
        guard !helpers.isEmpty else { return }
        if enforceCooldown {
            let now = Date()
            recycleLock.lock()
            let last = lastRecycleByContainer[container.id]
            let allowed = last.map { now.timeIntervalSince($0) >= cooldown } ?? true
            if allowed { lastRecycleByContainer[container.id] = now }
            recycleLock.unlock()
            guard allowed else { return }
        } else {
            recycleLock.lock()
            lastRecycleByContainer[container.id] = Date()
            recycleLock.unlock()
        }
        for proc in helpers {
            _ = kill(proc.pid, SIGKILL)
        }
    }

    /// Checks the Store separately so stalled CDN and Cloud probes cannot delay its recovery.
    /// Chromium may use only the first IPv4 in its hosts file, so a healthy backup must move to the front.
    @discardableResult
    public static func refreshStoreHost(in container: Container, services: CellServices, forceDiscovery: Bool = false,
                                        status: (@Sendable (String) -> Void)? = nil) async -> Bool {
        let library = services.library
        let current = library.container(id: container.id) ?? container
        guard current.settings.steamAutoBestHost,
              !conflictingManualHosts(in: current.settings.hostRewrites).contains(storeHost),
              storeRepairLock.withLock({ storeRepairs.insert(current.id).inserted }) else { return false }
        defer { storeRepairLock.withLock { _ = storeRepairs.remove(current.id) } }

        let state = library.state(for: current)
        let saved = Array(savedIPv4s(from: state.steamAutoHostRules[storeHost]).prefix(maxFailoverIPsForCoreHost))
        let pinnedDirect = state.steamAutoHostDirectHosts.contains(storeHost)
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physical = await resolveNWInterface(named: network.physical)
        let directAllowed = allowDirectPhysicalProbe(for: storeHost, vpnActive: vpnActive)
        let requireDirect = directAllowed && physical != nil
        let timeout: TimeInterval = 3.5
        var result: (ip: String, direct: Bool)?
        var discoveredStandbys: [StandbyIP] = []

        if let first = saved.first, !requireDirect || physical != nil {
            let probeInterface = requireDirect ? physical : (pinnedDirect ? physical : nil)
            // Verify saved Store IPs with a full GET / check (max 3 concurrent) without double-tapping.
            let healthy = await withTaskGroup(of: (String, Int)?.self, returning: [String: Int].self) { group in
                var pending = saved.makeIterator()
                func enqueue() {
                    guard let ip = pending.next() else { return }
                    group.addTask {
                        guard let rtt = await probeReachable(
                            host: storeHost,
                            ip: ip,
                            interface: probeInterface,
                            timeout: timeout,
                            fastLiveness: false
                        ) else {
                            return nil
                        }
                        return (ip, rtt)
                    }
                }
                for _ in 0..<min(3, saved.count) { enqueue() }
                var map: [String: Int] = [:]
                for await pair in group {
                    if let (ip, rtt) = pair { map[ip] = rtt }
                    enqueue()
                }
                return map
            }
            let resultingDirect = requireDirect || pinnedDirect
            let now = Date()
            if saved.count >= 2 && healthy[first] != nil && resultingDirect == pinnedDirect {
                let standbyItems = saved.filter { $0 != first && healthy[$0] != nil }.map {
                    StandbyIP(ip: $0, rttMs: healthy[$0]!, isDirect: resultingDirect, verifiedAt: now)
                }
                if !standbyItems.isEmpty {
                    await SteamHostMonitor.shared.seedStandbyCandidates([storeHost: standbyItems], for: current.id)
                }
                return false
            }
            if healthy.count >= 2,
               let replacement = saved.first(where: { healthy[$0] != nil }) {
                let promoted = saved.filter { $0 != replacement && healthy[$0] != nil }
                result = (([replacement] + promoted).joined(separator: ","), resultingDirect)
                discoveredStandbys = promoted.map {
                    StandbyIP(ip: $0, rttMs: healthy[$0]!, isDirect: resultingDirect, verifiedAt: now)
                }
            }
        }

        if result == nil {
            let shouldDiscover = storeRepairLock.withLock {
                let now = Date()
                let due = lastStoreDiscovery[current.id].map { now.timeIntervalSince($0) >= 20 } ?? true
                guard forceDiscovery || !saved.isEmpty || due else { return false }
                lastStoreDiscovery[current.id] = now
                return true
            }
            guard shouldDiscover else { return false }
            status?("Finding a working Steam Store route…")
            let discoveryTimeout: TimeInterval = 4.5
            let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
            let candidates = await gatherCandidateIPv4s(for: storeHost, interfaceIndex: physicalIndex,
                                                         physicalDNS: network.physicalDNS, quickStoreScan: true)
            if !Task.isCancelled {
                let recent = Array(savedIPv4s(from: (saved + state.steamStoreRecentIPs).joined(separator: ",")).prefix(8))
                let community = savedIPv4s(from: state.steamAutoHostRules["steamcommunity.com"])
                var seen = Set<String>()
                let pool = (recent + community + candidates).filter { seen.insert($0).inserted }
                // Never route back to utun4 when a physical interface is available for direct Store access.
                let probeDirect = requireDirect
                let probeIface = probeDirect ? physical : nil
                if let winner = await probeFastestOnInterface(
                    for: storeHost,
                    candidates: pool,
                    interface: probeIface,
                    timeout: discoveryTimeout,
                    fastLiveness: false
                ) {
                    result = (winner.ip, probeDirect)
                    let now = Date()
                    discoveredStandbys = winner.standbys.map {
                        StandbyIP(ip: $0.ip, rttMs: $0.rttMs, isDirect: probeDirect, verifiedAt: now)
                    }
                }
                if result == nil && !saved.isEmpty { return false }
            }
        }

        guard !Task.isCancelled else { return false }
        let changed: Bool
        do {
            changed = try withFileLock(HostRewrites.url(for: current)) {
                let latest = library.container(id: current.id) ?? current
                var updated = library.state(for: latest)
                guard latest.settings.steamAutoBestHost,
                      !conflictingManualHosts(in: latest.settings.hostRewrites).contains(storeHost),
                      updated.steamAutoHostRules[storeHost] == state.steamAutoHostRules[storeHost],
                      updated.steamAutoHostRules[storeHost] != result?.ip || (result?.direct ?? false) != pinnedDirect else { return false }
                updated.steamAutoHostRules[storeHost] = result?.ip
                if state.steamAutoHostRules[storeHost] != nil, result?.ip != nil {
                    _ = recordHostRewrite(host: storeHost, in: &updated)
                }
                let recent = [result?.ip, state.steamAutoHostRules[storeHost]].compactMap { $0 } + updated.steamStoreRecentIPs
                updated.steamStoreRecentIPs = Array(savedIPv4s(from: recent.joined(separator: ",")).prefix(8))
                var directHosts = Set(updated.steamAutoHostDirectHosts)
                if result?.direct == true { directHosts.insert(storeHost) } else { directHosts.remove(storeHost) }
                try latest.settings.hostRewrites.write(for: latest, autoRules: updated.steamAutoHostRules,
                                                      directHosts: directHosts, directInterface: network.physical)
                updated.steamAutoHostDirectHosts = directHosts.sorted()
                updated.steamAutoHostScannedAt = Date()
                library.saveState(updated, for: latest)
                return true
            }
        } catch { return false }
        if !discoveredStandbys.isEmpty {
            await SteamHostMonitor.shared.seedStandbyCandidates([storeHost: discoveredStandbys], for: current.id)
        }
        guard changed else { return false }
        // Chromium and Wine can use the changed hosts for new lookups. Killing Chromium's
        // network process on every flapping Store route interrupts the page already loading.
        status?(result == nil ? "Steam Store blocked until a working host is found." : "Updated the Steam Store route.")
        return true
    }

    /// Scans only unmanaged `managedHosts` that are currently missing or blocked (`0.0.0.0`) in saved state
    /// (excluding `storeHost` and `communityHost`), returning immediately when all hosts are already populated.
    @discardableResult
    public static func repairMissingManagedHosts(
        in container: Container,
        services: CellServices,
        timeout: TimeInterval = 2.5,
        status: (@Sendable (String) -> Void)? = nil
    ) async -> [String: String] {
        let current = services.library.container(id: container.id) ?? container
        guard current.settings.steamAutoBestHost else { return [:] }
        let manualKeys = Set(current.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let state = services.library.state(for: current)
        let missing = managedHosts.filter { host in
            host != storeHost && host != communityHost && !manualKeys.contains(host)
                && (savedIPv4s(from: state.steamAutoHostRules[host]).first.map { $0 == "0.0.0.0" } ?? true)
        }
        guard !missing.isEmpty else { return [:] }

        status?("Configuring \(missing.count) Steam CDN host\(missing.count == 1 ? "" : "s")…")
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await resolveNWInterface(named: network.physical)

        var discovered: [String: String] = [:]
        var discoveredDirect = Set<String>()
        var standbyMap: [String: [StandbyIP]] = [:]

        await withTaskGroup(of: (host: String, ip: String?, isDirect: Bool, standbys: [StandbyIP]).self) { group in
            let maxConcurrent = 8
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < missing.count else { return }
                let host = missing[nextIndex]
                nextIndex += 1
                let hostTimeout = coreHosts.contains(host) ? max(timeout, 4.5) : timeout
                group.addTask {
                    let candidates = await gatherCandidateIPv4s(for: host, interfaceIndex: physicalIndex, physicalDNS: physicalDNS)
                    let winner = await probeFastestIPv4(for: host, candidates: candidates,
                                                        physicalInterface: physicalInterface, timeout: hostTimeout,
                                                        vpnActive: vpnActive)
                    return (host, winner?.ip, winner?.isDirect ?? false, winner?.standbys ?? [])
                }
            }
            for _ in 0..<min(maxConcurrent, missing.count) { enqueue() }
            for await item in group {
                if let ip = item.ip {
                    discovered[item.host] = ip
                    if item.isDirect { discoveredDirect.insert(item.host) }
                    if !item.standbys.isEmpty { standbyMap[item.host] = item.standbys }
                }
                enqueue()
            }
        }
        guard !discovered.isEmpty, !Task.isCancelled else { return [:] }

        try? withFileLock(HostRewrites.url(for: current)) {
            let latest = services.library.container(id: current.id) ?? current
            var updated = services.library.state(for: latest)
            var directHosts = Set(updated.steamAutoHostDirectHosts)
            for (host, ip) in discovered where !manualKeys.contains(host) {
                updated.steamAutoHostRules[host] = ip
                if discoveredDirect.contains(host) { directHosts.insert(host) } else { directHosts.remove(host) }
            }
            try latest.settings.hostRewrites.write(for: latest, autoRules: updated.steamAutoHostRules,
                                                  directHosts: directHosts, directInterface: network.physical)
            updated.steamAutoHostDirectHosts = directHosts.sorted()
            updated.steamAutoHostScannedAt = Date()
            services.library.saveState(updated, for: latest)
        }
        if !standbyMap.isEmpty {
            await SteamHostMonitor.shared.seedStandbyCandidates(standbyMap, for: current.id)
        }
        return discovered
    }

    static func applyWithoutChangingStore(_ scan: ScanResult, to container: Container, library: LibraryStore) throws {
        try withFileLock(HostRewrites.url(for: container)) {
            let latest = library.state(for: container)
            var result = scan
            result.bestRules[storeHost] = latest.steamAutoHostRules[storeHost]
            if latest.steamAutoHostDirectHosts.contains(storeHost) { result.directHosts.insert(storeHost) }
            else { result.directHosts.remove(storeHost) }
            try applyScan(result, to: container, library: library)
        }
    }

    /// Pre-launch check: if previously saved Steam host IPs exist, only pings those existing IPs and
    /// replaces unavailable ones (plus any missing core hosts), keeping all healthy IPs untouched.
    /// Falls back to an initial full scan only when no previous IPs exist.
    @discardableResult
    public static func verifyAndRepairExistingHosts(
        in container: Container, services: CellServices, timeout: TimeInterval = 2.5,
        recycleIfRunning: Bool = false,
        status: (@Sendable (String) -> Void)? = nil
    ) async -> (checked: Int, replaced: [String: String], kept: Int) {
        let current = services.library.container(id: container.id) ?? container
        guard current.settings.steamAutoBestHost else { return (0, [:], 0) }
        await refreshStoreHost(in: current, services: services, forceDiscovery: true, status: status)
        guard !Task.isCancelled else { return (0, [:], 0) }
        let priorCommunityRule = services.library.state(for: current).steamAutoHostRules[communityHost]
        let community = await evaluateSteamCommunitySupport(
            in: current, services: services, reuseExistingIfReachable: false, status: status
        )
        guard !Task.isCancelled else { return (0, [:], 0) }
        let manualKeys = Set(current.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let state = services.library.state(for: current)
        let existingRules = state.steamAutoHostRules.filter {
            $0.key != storeHost && $0.key != communityHost && !manualKeys.contains($0.key)
        }

        if existingRules.isEmpty {
            status?("Scanning fastest Steam hosts…")
            var scan = await scanBestHosts(
                excluding: current.settings.hostRewrites.rules,
                timeout: timeout,
                includeStore: false,
                skipHosts: [communityHost]
            ) { completed, total, _, reachable in
                status?("Scanning fastest Steam hosts (\(completed)/\(total)) — \(reachable) reachable…")
            }
            guard !Task.isCancelled else { return (0, [:], 0) }
            mergeCommunityProbe(community, manualRules: current.settings.hostRewrites.rules, into: &scan)
            try? applyWithoutChangingStore(scan, to: current, library: services.library)
            if recycleIfRunning && services.launcher.steamRuns(in: current) && scan.bestRules[communityHost] != nil {
                recycleNetworkService(in: current, enforceCooldown: true)
            }
            return (managedHosts.count - manualKeys.count, scan.bestRules, 0)
        }

        status?("Checking \(existingRules.count) saved Steam hosts…")
        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await resolveNWInterface(named: network.physical)
        var directHosts = Set(state.steamAutoHostDirectHosts.filter { existingRules[$0] != nil || ($0 == communityHost && community.supported) })
        if vpnActive {
            for host in neverDirectWhenVPNActive { directHosts.remove(host) }
        }

        var failedHosts: [String] = []
        let requiredHosts = coreHosts.subtracting([storeHost, communityHost])
            .union(httpDownloadCDNHosts)
        for host in requiredHosts.sorted() where !manualKeys.contains(host) && existingRules[host] == nil {
            failedHosts.append(host)
        }
        let checkTargets = existingRules.map { (host: $0.key, ip: $0.value) }.sorted { $0.host < $1.host }
        var keptCount = 0
        await withTaskGroup(of: (host: String, reachable: Bool, promotedDirect: Bool).self) { group in
            let maxConcurrent = 10
            var next = 0
            func enqueue() {
                guard next < checkTargets.count else { return }
                let item = checkTargets[next]
                next += 1
                let isCore = coreHosts.contains(item.host)
                let checkTimeout = isCore ? max(timeout, 4.5) : timeout
                let allowDirect = allowDirectPhysicalProbe(for: item.host, vpnActive: vpnActive)
                let isDirect = allowDirect && directHosts.contains(item.host)
                let ips = savedIPv4s(from: item.ip)
                group.addTask {
                    guard !ips.isEmpty else { return (item.host, false, false) }
                    let minHealthy = isCore ? 2 : 1
                    if isCore && ips.count < 2 {
                        // Upgrade legacy single-IP core hosts to multi-IP failover.
                        return (item.host, false, false)
                    }
                    let sample = Array(ips.prefix(isCore ? 3 : 1))
                    if allowDirect, let physicalInterface {
                        var directOK = 0
                        for ip in sample {
                            if await probeReachable(host: item.host, ip: ip, interface: physicalInterface, timeout: checkTimeout, fastLiveness: true) != nil {
                                directOK += 1
                            }
                        }
                        if directOK >= minHealthy {
                            return (item.host, true, !isDirect)
                        }
                        // Never route direct-eligible hosts back onto utun4/system default when en0 fails.
                        return (item.host, false, false)
                    }
                    var ok = 0
                    for ip in sample {
                        if await probeReachable(host: item.host, ip: ip, interface: nil, timeout: checkTimeout, fastLiveness: true) != nil {
                            ok += 1
                        }
                    }
                    return (item.host, ok >= minHealthy, false)
                }
            }
            for _ in 0..<min(maxConcurrent, checkTargets.count) { enqueue() }
            for await res in group {
                if res.promotedDirect { directHosts.insert(res.host) }
                if res.reachable { keptCount += 1 } else { failedHosts.append(res.host) }
                enqueue()
            }
        }

        guard !Task.isCancelled else { return (0, [:], 0) }
        let communityChanged = state.steamAutoHostRules[communityHost] != priorCommunityRule
        guard !failedHosts.isEmpty else {
            let updatedScan = ScanResult(bestRules: state.steamAutoHostRules, directHosts: directHosts,
                                         directInterface: network.physical, scannedAt: state.steamAutoHostScannedAt ?? Date())
            try? applyWithoutChangingStore(updatedScan, to: current, library: services.library)
            if recycleIfRunning && services.launcher.steamRuns(in: current) && communityChanged && community.supported {
                recycleNetworkService(in: current, enforceCooldown: true)
            }
            return (checkTargets.count, [:], keptCount)
        }

        status?("Replacing \(failedHosts.count) unavailable Steam host\(failedHosts.count == 1 ? "" : "s")…")
        var replaced: [String: String] = [:]
        await withTaskGroup(of: (host: String, ip: String?, isDirect: Bool).self) { group in
            let maxConcurrent = 8
            var next = 0
            func enqueue() {
                guard next < failedHosts.count else { return }
                let host = failedHosts[next]
                next += 1
                let isCore = coreHosts.contains(host)
                let probeTimeout = isCore ? max(timeout, 4.5) : timeout
                let oldIPs = savedIPv4s(from: existingRules[host])
                group.addTask {
                    var candidates = await gatherCandidateIPv4s(for: host, interfaceIndex: physicalIndex, physicalDNS: physicalDNS)
                    if isCore {
                        for ip in oldIPs where !candidates.contains(ip) { candidates.append(ip) }
                    }
                    let pool: [String]
                    if isCore {
                        pool = candidates
                    } else {
                        let prioritized = candidates.filter { !oldIPs.contains($0) }
                        pool = prioritized.isEmpty ? candidates : prioritized
                    }
                    let winner = await probeFastestIPv4(for: host, candidates: pool,
                                                        physicalInterface: physicalInterface, timeout: probeTimeout,
                                                        vpnActive: vpnActive)
                    return (host, winner?.ip, winner?.isDirect ?? false)
                }
            }
            for _ in 0..<min(maxConcurrent, failedHosts.count) { enqueue() }
            for await item in group {
                if let ip = item.ip {
                    replaced[item.host] = ip
                    if item.isDirect { directHosts.insert(item.host) } else { directHosts.remove(item.host) }
                }
                enqueue()
            }
        }

        var merged = state.steamAutoHostRules
        for (host, ip) in replaced { merged[host] = ip }
        let updatedScan = ScanResult(bestRules: merged, directHosts: directHosts, directInterface: network.physical, scannedAt: Date())
        guard !Task.isCancelled else { return (0, [:], 0) }
        try? applyWithoutChangingStore(updatedScan, to: current, library: services.library)
        if recycleIfRunning && services.launcher.steamRuns(in: current)
            && (replaced[communityHost] != nil || (communityChanged && community.supported)) {
            recycleNetworkService(in: current, enforceCooldown: true)
        }
        return (checkTargets.count, replaced, keptCount)
    }

    /// Health-checks currently active auto-scanned Steam host IPs while Steam is running and automatically
    /// re-scans & switches only those whose IP fails 2 consecutive checks (or missing core hosts), always
    /// testing and confirming the replacement IP twice before switching. Manual rules are untouched.
    @discardableResult
    public static func refreshUnavailableHosts(
        in container: Container, services: CellServices, timeout: TimeInterval = 2.5,
        status: (@Sendable (String) -> Void)? = nil
    ) async -> (checked: Int, switched: [String: String]) {
        let current = services.library.container(id: container.id) ?? container
        guard current.settings.steamAutoBestHost, current.settings.steamRealtimeAutoSwitch else { return (0, [:]) }
        let manualKeys = Set(current.settings.hostRewrites.rules.keys.compactMap(HostRewrites.normalizedName))
        let state = services.library.state(for: current)
        let communityUnsupported = state.steamCommunityUnsupported
        let activeRules = state.steamAutoHostRules.filter {
            $0.key != storeHost
                && !manualKeys.contains($0.key)
                && !(communityUnsupported && $0.key == communityHost)
        }

        let network = NetworkDiagnostics.currentNetwork()
        let vpnActive = network.vpn != nil
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalDNS = network.physicalDNS
        let physicalInterface = await resolveNWInterface(named: network.physical)
        var directHosts = Set(state.steamAutoHostDirectHosts.filter { activeRules[$0] != nil })
        if vpnActive {
            for host in neverDirectWhenVPNActive { directHosts.remove(host) }
        }
        let shouldUpgradeDirect = physicalInterface != nil && directHosts.isEmpty

        var failedHosts: [String] = []
        let checkTargets: [(host: String, ip: String)] = activeRules.map { ($0.key, $0.value) }.sorted { $0.host < $1.host }
        if checkTargets.isEmpty {
            failedHosts = managedHosts.filter {
                $0 != storeHost && !manualKeys.contains($0) && !(communityUnsupported && $0 == communityHost)
            }
        } else {
            // Also recover any core Steam host that was missing from activeRules.
            var excludedRequired: Set<String> = [storeHost]
            if communityUnsupported { excludedRequired.insert(communityHost) }
            let requiredHosts = coreHosts.subtracting(excludedRequired)
            for host in requiredHosts.sorted() where !manualKeys.contains(host) && activeRules[host] == nil {
                failedHosts.append(host)
            }
            await withTaskGroup(of: (host: String, reachable: Bool).self) { group in
                let maxConcurrent = 8
                var next = 0
                func enqueue() {
                    guard next < checkTargets.count else { return }
                    let item = checkTargets[next]
                    next += 1
                    let isCore = coreHosts.contains(item.host)
                    let checkTimeout = isCore ? max(timeout, 4.5) : timeout
                    let allowDirect = allowDirectPhysicalProbe(for: item.host, vpnActive: vpnActive)
                    let routeInterface: NWInterface? = (allowDirect && directHosts.contains(item.host)) ? physicalInterface : nil
                    let ips = savedIPv4s(from: item.ip)
                    group.addTask {
                        guard let primary = ips.first else { return (item.host, false) }
                        if shouldUpgradeDirect && isCore && allowDirect && !shouldPreferSystemRouteFirst(for: item.host, vpnActive: vpnActive) {
                            return (item.host, false)
                        }
                        if isCore && ips.count < 2 {
                            return (item.host, false)
                        }
                        if isCore {
                            // For multi-IP core hosts, check primary + backup so a single transient GFW reset doesn't trigger a rescan.
                            var ok = 0
                            for ip in ips.prefix(3) {
                                if await probeReachable(host: item.host, ip: ip, interface: routeInterface, timeout: checkTimeout) != nil {
                                    ok += 1
                                    if ok >= 2 { return (item.host, true) }
                                }
                            }
                            try? await Task.sleep(for: .milliseconds(300))
                            if await probeReachable(host: item.host, ip: primary, interface: routeInterface, timeout: checkTimeout) != nil {
                                return (item.host, ok >= 1)
                            }
                            return (item.host, false)
                        }
                        // Require 2 consecutive failures before declaring an active IP unavailable.
                        if await probeReachable(host: item.host, ip: primary, interface: routeInterface, timeout: checkTimeout) != nil {
                            return (item.host, true)
                        }
                        try? await Task.sleep(for: .milliseconds(300))
                        let retry = await probeReachable(host: item.host, ip: primary, interface: routeInterface, timeout: checkTimeout)
                        return (item.host, retry != nil)
                    }
                }
                for _ in 0..<min(maxConcurrent, checkTargets.count) { enqueue() }
                for await res in group {
                    if !res.reachable { failedHosts.append(res.host) }
                    enqueue()
                }
            }
        }
        guard !failedHosts.isEmpty else { return (checkTargets.count, [:]) }

        status?("Testing replacement IPs for \(failedHosts.count) Steam host\(failedHosts.count == 1 ? "" : "s")…")
        var switched: [String: String] = [:]
        var primaryChangedHosts = Set<String>()
        var directChanged = false
        await withTaskGroup(of: (host: String, ip: String?, isDirect: Bool).self) { group in
            let maxConcurrent = 8
            var next = 0
            func enqueue() {
                guard next < failedHosts.count else { return }
                let host = failedHosts[next]
                next += 1
                let isCore = coreHosts.contains(host)
                let probeTimeout = isCore ? max(timeout, 4.5) : timeout
                let oldIPs = savedIPv4s(from: activeRules[host])
                group.addTask {
                    var candidates = await gatherCandidateIPv4s(for: host, interfaceIndex: physicalIndex, physicalDNS: physicalDNS)
                    if isCore {
                        for ip in oldIPs where !candidates.contains(ip) { candidates.append(ip) }
                    }
                    let pool: [String]
                    if shouldUpgradeDirect || isCore {
                        pool = candidates
                    } else {
                        let prioritized = candidates.filter { !oldIPs.contains($0) }
                        pool = prioritized.isEmpty ? candidates : prioritized
                    }
                    let winner = await probeFastestIPv4(for: host, candidates: pool,
                                                        physicalInterface: physicalInterface, timeout: probeTimeout,
                                                        vpnActive: vpnActive)
                    return (host, winner?.ip, winner?.isDirect ?? false)
                }
            }
            for _ in 0..<min(maxConcurrent, failedHosts.count) { enqueue() }
            for await item in group {
                if let ip = item.ip {
                    let wasDirect = directHosts.contains(item.host)
                    let oldPrimary = savedIPv4s(from: activeRules[item.host]).first
                    let newIPs = savedIPv4s(from: ip)
                    if ip != activeRules[item.host] || item.isDirect != wasDirect {
                        switched[item.host] = ip
                        if item.isDirect != wasDirect { directChanged = true }
                        if oldPrimary == nil || !newIPs.contains(oldPrimary!) || item.isDirect != wasDirect {
                            primaryChangedHosts.insert(item.host)
                        }
                    }
                    if item.isDirect { directHosts.insert(item.host) } else { directHosts.remove(item.host) }
                }
                enqueue()
            }
        }
        guard !switched.isEmpty || directChanged else { return (checkTargets.count, [:]) }

        var merged = state.steamAutoHostRules
        var latest = services.library.state(for: current)
        for (host, ip) in switched {
            merged[host] = ip
            if activeRules[host] != nil {
                _ = recordHostRewrite(host: host, in: &latest)
            }
        }
        guard !Task.isCancelled else { return (0, [:]) }
        try? withFileLock(HostRewrites.url(for: current)) {
            let refreshed = services.library.container(id: current.id) ?? current
            var updatedState = services.library.state(for: refreshed)
            for (host, ip) in switched {
                updatedState.steamAutoHostRules[host] = ip
                if activeRules[host] != nil {
                    _ = recordHostRewrite(host: host, in: &updatedState)
                }
            }
            var finalDirect = Set(updatedState.steamAutoHostDirectHosts)
            for host in switched.keys {
                if directHosts.contains(host) { finalDirect.insert(host) } else { finalDirect.remove(host) }
            }
            try refreshed.settings.hostRewrites.write(
                for: refreshed, autoRules: updatedState.steamAutoHostRules,
                directHosts: finalDirect, directInterface: network.physical
            )
            updatedState.steamAutoHostDirectHosts = finalDirect.sorted()
            updatedState.steamAutoHostScannedAt = Date()
            services.library.saveState(updatedState, for: refreshed)
        }

        if services.launcher.steamRuns(in: current) {
            let last = recycleLock.withLock { lastRecycleByContainer[current.id] }
            if shouldRecycleNetworkService(switchedHosts: primaryChangedHosts, lastRecycledAt: last) {
                recycleNetworkService(in: current, enforceCooldown: true)
            }
        }
        return (checkTargets.count, switched)
    }

    /// Resolves the lowest-RTT reachable public IPv4 on the primary physical interface via plain TCP connect,
    /// bypassing TUN fake-IP proxies (198.18.0.0/15) for large HTTP installer CDN downloads.
    static func resolveFastestDirectIPv4(for host: String, port: UInt16 = 80) async -> String? {
        let network = NetworkDiagnostics.currentNetwork()
        let physicalIndex = network.physical.map { if_nametoindex($0) } ?? 0
        let physicalInterface = await resolveNWInterface(named: network.physical)
        let candidates = await gatherCandidateIPv4s(for: host, interfaceIndex: physicalIndex, physicalDNS: network.physicalDNS)
        guard !candidates.isEmpty else { return nil }

        var passing: [(ip: String, rttMs: Int)] = []
        await withTaskGroup(of: (ip: String, rttMs: Int)?.self) { group in
            let maxConcurrentProbes = 8
            var nextIndex = 0
            func enqueueNext() {
                guard nextIndex < candidates.count else { return }
                let ip = candidates[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard let rtt = await probeTCPConnect(ip: ip, port: port,
                                                          physicalInterface: physicalInterface, timeout: 2.0) else { return nil }
                    return (ip, rtt)
                }
            }
            for _ in 0..<min(maxConcurrentProbes, candidates.count) {
                enqueueNext()
            }
            for await item in group {
                if let item { passing.append(item) }
                enqueueNext()
            }
        }
        return passing.min { $0.rttMs < $1.rttMs }?.ip
    }

    private static func probeTCPConnect(ip: String, port: UInt16, physicalInterface: NWInterface?, timeout: TimeInterval) async -> Int? {
        guard let ipv4 = IPv4Address(ip), let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "cell.cdn.probe.\(ip)")
            let parameters = NWParameters.tcp
            if let physicalInterface {
                parameters.requiredInterface = physicalInterface
            }

            let connection = NWConnection(to: NWEndpoint.hostPort(host: .ipv4(ipv4), port: nwPort), using: parameters)
            let completion = ProbeCompletion(continuation)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(max(200, Int(timeout * 1000))))
            timer.setEventHandler {
                completion.finish(nil, connection: connection, timer: timer)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let rttMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
                    completion.finish(rttMs, connection: connection, timer: timer)
                case .failed, .cancelled:
                    completion.finish(nil, connection: connection, timer: timer)
                default:
                    break
                }
            }

            timer.resume()
            connection.start(queue: queue)
        }
    }

    // MARK: Candidate gathering & HTTPS probing

    private final class ProbeCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<Int?, Never>

        init(_ continuation: CheckedContinuation<Int?, Never>) {
            self.continuation = continuation
        }

        func finish(_ value: Int?, connection: NWConnection? = nil, timer: DispatchSourceTimer? = nil) {
            lock.lock()
            let shouldResume = !finished
            if shouldResume { finished = true }
            lock.unlock()
            guard shouldResume else { return }
            timer?.cancel()
            connection?.cancel()
            continuation.resume(returning: value)
        }
    }

    private final class InterfaceSnapshot: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<NWInterface?, Never>

        init(_ continuation: CheckedContinuation<NWInterface?, Never>) {
            self.continuation = continuation
        }

        func finish(_ iface: NWInterface?, monitor: NWPathMonitor, timer: DispatchSourceTimer) {
            lock.lock()
            let shouldResume = !finished
            if shouldResume { finished = true }
            lock.unlock()
            guard shouldResume else { return }
            timer.cancel()
            monitor.cancel()
            continuation.resume(returning: iface)
        }
    }

    static func resolveNWInterface(named name: String?) async -> NWInterface? {
        guard let name, !name.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "cell.steam-net.iface")
            let monitor = NWPathMonitor()
            let completion = InterfaceSnapshot(continuation)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250))
            timer.setEventHandler {
                completion.finish(nil, monitor: monitor, timer: timer)
            }
            monitor.pathUpdateHandler = { path in
                let match = path.availableInterfaces.first { $0.name == name }
                if match != nil {
                    completion.finish(match, monitor: monitor, timer: timer)
                }
            }
            timer.resume()
            monitor.start(queue: queue)
        }
    }

    static func isFakeIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let o1 = (hostOrder >> 24) & 0xFF
        let o2 = (hostOrder >> 16) & 0xFF
        return o1 == 198 && (o2 == 18 || o2 == 19)
    }

    static func isFakeIPProxyActive() -> Bool {
        guard NetworkDiagnostics.currentNetwork().vpn != nil else { return false }
        return systemIPv4s(for: "st.dl.eccdnx.com").contains(where: isFakeIPv4)
            || systemIPv4s(for: storeHost).contains(where: isFakeIPv4)
    }

    static func isUsablePublicIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let o1 = (hostOrder >> 24) & 0xFF
        let o2 = (hostOrder >> 16) & 0xFF
        if o1 == 0 || o1 == 10 || o1 == 127 { return false }
        if o1 == 100 && (o2 >= 64 && o2 <= 127) { return false } // CGNAT / Tailscale
        if o1 == 169 && o2 == 254 { return false }
        if o1 == 172 && (o2 >= 16 && o2 <= 31) { return false }
        if o1 == 192 && o2 == 168 { return false }
        if o1 == 198 && (o2 == 18 || o2 == 19) { return false } // Fake-IP benchmark range
        if o1 >= 224 { return false }
        return true
    }

    static let coreHosts: Set<String> = [
        "store.steampowered.com",
        "steamcommunity.com",
        "api.steampowered.com",
        "login.steampowered.com",
        "checkout.steampowered.com",
        "help.steampowered.com",
    ]
    /// Hosts whose TLS SNI is commonly filtered on direct ISP links when a VPN/proxy is active.
    private static let vpnPreferredHosts: Set<String> = [
        "steamcommunity.com",
    ]
    /// Hosts that must never be probed on the raw physical interface while a VPN is active,
    /// because sending their SNI directly can trigger ISP/GFW connection resets affecting other Steam hosts.
    private static let neverDirectWhenVPNActive: Set<String> = [
        "steamcommunity.com",
    ]

    static func shouldPreferSystemRouteFirst(for host: String, vpnActive: Bool) -> Bool {
        vpnActive && vpnPreferredHosts.contains(host.lowercased())
    }

    static func allowDirectPhysicalProbe(for host: String, vpnActive: Bool) -> Bool {
        !(vpnActive && neverDirectWhenVPNActive.contains(host.lowercased()))
    }

    private static let chineseDNSServers = ["223.5.5.5", "119.29.29.29", "114.114.114.114", "180.76.76.76"]
    /// Multi-region EDNS-Client-Subnet prefixes queried via AliDNS DoH for core Steam domains so we discover
    /// alternate global Akamai/Steam edge IPs when the local ISP's default edge IP is throttled or reset.
    private static let ecsSubnets = [
        "114.114.114.0/24",
        "119.29.29.0/24",
        "180.76.76.0/24",
        "223.5.5.0/24",
        "202.96.128.0/24",
        "210.22.70.0/24",
        "221.179.155.0/24",
        "1.0.1.0/24",
        "168.95.1.0/24",
        "203.80.96.0/24",
        "202.14.67.0/24",
        "202.181.224.0/24",
        "61.10.0.0/24",
        "133.130.0.0/16",
        "210.130.1.0/24",
        "168.126.63.0/24",
        "203.119.1.0/24",
        "103.247.36.0/24",
        "1.1.1.0/24",
        "8.8.8.0/24",
        "9.9.9.0/24",
        "208.67.222.0/24",
    ]

    private static let googleECSSubnets = [
        "168.95.1.0/24",
        "203.80.96.0/24",
        "202.14.67.0/24",
        "133.130.0.0/16",
        "168.126.63.0/24",
        "203.119.1.0/24",
        "1.1.1.0/24",
        "8.8.8.0/24",
    ]

    static func gatherCandidateIPv4s(for host: String, interfaceIndex: UInt32, physicalDNS: [String],
                                     quickStoreScan: Bool = false) async -> [String] {
        let lowerHost = host.lowercased()
        var collected = Set<String>()
        var ordered: [String] = []
        if isHTTPDownloadCDNHost(lowerHost) || isRegionalChinaCDNHost(lowerHost) {
            // Query local ISP / mainland DNS over the physical interface so China Steam CDNs resolve
            // to the user's own ISP edge nodes rather than overseas or Fake-IP results.
            var cdnDNS: [String] = []
            for s in physicalDNS + chineseDNSServers where !cdnDNS.contains(s) {
                cdnDNS.append(s)
            }
            await withTaskGroup(of: [String].self) { group in
                for server in cdnDNS {
                    group.addTask { udpDNSQueryA(host: host, server: server, interfaceIndex: interfaceIndex, timeout: 1.5) }
                }
                group.addTask { await dohQueryA(host: host, urlString: "https://dns.alidns.com/resolve?name=\(host)&type=A") }
                group.addTask { await dohQueryA(host: host, urlString: "https://doh.pub/dns-query?name=\(host)&type=A") }
                for await list in group {
                    for ip in list where isUsablePublicIPv4(ip) && collected.insert(ip).inserted {
                        ordered.append(ip)
                    }
                }
            }
            return ordered
        }

        // `steamcommunity.com` is poisoned on Chinese DNS/AliDNS; query only clean Google/Cloudflare DoH pools.
        if lowerHost == "steamcommunity.com" {
            await withTaskGroup(of: [String].self) { group in
                group.addTask { await dohQueryA(host: host, urlString: "https://cloudflare-dns.com/dns-query?name=\(host)&type=A") }
                group.addTask { await dohQueryA(host: host, urlString: "https://dns.google/resolve?name=\(host)&type=A") }
                for subnet in googleECSSubnets {
                    group.addTask {
                        await dohQueryA(host: host, urlString: "https://dns.google/resolve?name=\(host)&type=A&edns_client_subnet=\(subnet)")
                    }
                }
                for await list in group {
                    for ip in list where isUsablePublicIPv4(ip) && collected.insert(ip).inserted {
                        ordered.append(ip)
                    }
                }
            }
            return ordered
        }

        var servers: [String] = []
        let dnsServers = quickStoreScan ? Array(physicalDNS.prefix(2)) + ["223.5.5.5", "1.1.1.1"] : physicalDNS + publicDNSServers
        for s in dnsServers where !servers.contains(s) {
            servers.append(s)
        }
        await withTaskGroup(of: [String].self) { group in
            if !quickStoreScan { group.addTask { systemIPv4s(for: host) } }
            for server in servers {
                group.addTask { udpDNSQueryA(host: host, server: server, interfaceIndex: interfaceIndex, timeout: 1.5) }
            }
            if coreHosts.contains(lowerHost) {
                for server in quickStoreScan ? [] : chineseDNSServers {
                    group.addTask {
                        try? await Task.sleep(for: .milliseconds(120))
                        return udpDNSQueryA(host: host, server: server, interfaceIndex: interfaceIndex, timeout: 1.5)
                    }
                }
                let subnets = quickStoreScan ? ["223.5.5.0/24", "203.80.96.0/24", "168.126.63.0/24", "8.8.8.0/24"] : ecsSubnets
                for subnet in subnets {
                    group.addTask {
                        await dohQueryA(host: host, urlString: "https://dns.alidns.com/resolve?name=\(host)&type=A&edns_client_subnet=\(subnet)")
                    }
                }
                for subnet in googleECSSubnets {
                    group.addTask {
                        await dohQueryA(host: host, urlString: "https://dns.google/resolve?name=\(host)&type=A&edns_client_subnet=\(subnet)")
                    }
                }
                // `steamcommunity.com`'s global Akamai edge pool shares the same Valve SAN certificate
                // and serves `store.steampowered.com` cleanly when store-specific edges are congested.
                if lowerHost == storeHost {
                    for subnet in googleECSSubnets {
                        group.addTask {
                            await dohQueryA(host: "steamcommunity.com",
                                            urlString: "https://dns.google/resolve?name=steamcommunity.com&type=A&edns_client_subnet=\(subnet)")
                        }
                    }
                }
                group.addTask { await dohQueryA(host: host, urlString: "https://dns.google/resolve?name=\(host)&type=A") }
            }
            group.addTask { await dohQueryA(host: host, urlString: "https://dns.alidns.com/resolve?name=\(host)&type=A") }
            group.addTask { await dohQueryA(host: host, urlString: "https://doh.pub/dns-query?name=\(host)&type=A") }
            group.addTask { await dohQueryA(host: host, urlString: "https://cloudflare-dns.com/dns-query?name=\(host)&type=A") }
            for await list in group {
                for ip in list where isUsablePublicIPv4(ip) && collected.insert(ip).inserted {
                    ordered.append(ip)
                }
            }
        }
        return ordered
    }

    private static func systemIPv4s(for host: String) -> [String] {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let head = res else { return [] }
        defer { freeaddrinfo(head) }
        var out: [String] = []
        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let node = cur {
            if let sa = node.pointee.ai_addr, node.pointee.ai_family == AF_INET {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var mutable = addr
                if inet_ntop(AF_INET, &mutable, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    out.append(String(cString: buf))
                }
            }
            cur = node.pointee.ai_next
        }
        return out
    }

    private static func udpDNSQueryA(host: String, server: String, interfaceIndex: UInt32, timeout: TimeInterval) -> [String] {
        var serverAddr = in_addr()
        guard inet_pton(AF_INET, server, &serverAddr) == 1 else { return [] }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        if interfaceIndex != 0 {
            var idx = interfaceIndex
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }

        let secs = Int(timeout)
        let usecs = Int32((timeout - Double(secs)) * 1_000_000)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let tx0 = UInt8.random(in: 0...255), tx1 = UInt8.random(in: 0...255)
        var query: [UInt8] = [tx0, tx1, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        for label in host.split(separator: ".") {
            query.append(UInt8(label.utf8.count))
            query += Array(label.utf8)
        }
        query += [0x00, 0x00, 0x01, 0x00, 0x01]

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(53).bigEndian
        dst.sin_addr = serverAddr
        _ = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, query, query.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var buf = [UInt8](repeating: 0, count: 1500)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 12, buf[0] == tx0, buf[1] == tx1 else { return [] }
        return parseAllARecords(Array(buf[0..<n]))
    }

    private static func parseAllARecords(_ packet: [UInt8]) -> [String] {
        guard packet.count > 12 else { return [] }
        let questions = Int(packet[4]) << 8 | Int(packet[5])
        let answers = Int(packet[6]) << 8 | Int(packet[7])
        var offset = 12
        func skipName() {
            while offset < packet.count {
                let len = Int(packet[offset])
                if len == 0 { offset += 1; return }
                if (len & 0xC0) == 0xC0 { offset += 2; return }
                offset += len + 1
            }
        }
        for _ in 0..<questions { skipName(); offset += 4 }
        var out: [String] = []
        for _ in 0..<answers {
            skipName()
            guard offset + 10 <= packet.count else { break }
            let type = Int(packet[offset]) << 8 | Int(packet[offset + 1])
            let len = Int(packet[offset + 8]) << 8 | Int(packet[offset + 9])
            offset += 10
            guard offset + len <= packet.count else { break }
            if type == 1, len == 4 {
                out.append("\(packet[offset]).\(packet[offset + 1]).\(packet[offset + 2]).\(packet[offset + 3])")
            }
            offset += len
        }
        return out
    }

    private struct DoHResponse: Decodable {
        struct Answer: Decodable {
            let type: Int
            let data: String
        }
        let Answer: [Answer]?
    }

    private static func dohQueryA(host: String, urlString: String) async -> [String] {
        guard let url = URL(string: urlString) else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 2.0)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(DoHResponse.self, from: data) else { return [] }
        return (decoded.Answer ?? []).filter { $0.type == 1 }.map(\.data)
    }

    /// Probes `host` at `ip` strictly over the specified `interface` (`physicalInterface` for direct
    /// `IP_BOUND_IF` hosts that bypass VPN/TUN hijacking, or `nil` for the active system default route).
    static func probeReachable(
        host: String,
        ip: String,
        interface: NWInterface?,
        timeout: TimeInterval,
        fastLiveness: Bool = false
    ) async -> Int? {
        if isHTTPDownloadCDNHost(host) {
            return await probeHTTPConnect(host: host, ip: ip, physicalInterface: interface, timeout: timeout)
        }
        return await probeHTTPSConnect(host: host, ip: ip, physicalInterface: interface, timeout: timeout, fastLiveness: fastLiveness)
    }

    static func probeFastestOnInterface(for host: String, candidates: [String], interface: NWInterface?,
                                        timeout: TimeInterval, fastLiveness: Bool = false) async -> (ip: String, rttMs: Int, standbys: [(ip: String, rttMs: Int)])? {
        guard !candidates.isEmpty else { return nil }
        let gentleStoreProbe = host.lowercased() == storeHost && interface != nil
        let failoverLimit = coreHosts.contains(host)
            ? maxFailoverIPsForCoreHost
            : (isHTTPDownloadCDNHost(host) ? maxFailoverIPsForDownloadCDN : 0)
        var passing: [(ip: String, rttMs: Int)] = []
        await withTaskGroup(of: (ip: String, rttMs: Int)?.self) { group in
            let maxConcurrentProbes = gentleStoreProbe ? 3 : 8
            var nextIndex = 0
            func enqueueNext() {
                if gentleStoreProbe && passing.count >= max(failoverLimit, 5) { return }
                guard nextIndex < candidates.count else { return }
                let ip = candidates[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard let rtt = await probeReachable(host: host, ip: ip, interface: interface, timeout: timeout, fastLiveness: fastLiveness) else { return nil }
                    return (ip, rtt)
                }
            }
            for _ in 0..<min(maxConcurrentProbes, candidates.count) {
                enqueueNext()
            }
            for await item in group {
                if let item { passing.append(item) }
                enqueueNext()
            }
        }
        passing.sort { $0.rttMs < $1.rttMs }
        if gentleStoreProbe, failoverLimit > 0 {
            let valid = passing.filter { $0.rttMs <= 4500 }
            let top = Array(valid.prefix(failoverLimit))
            guard let best = top.first else { return nil }
            let standbys = Array(valid.filter { $0.ip != best.ip }.prefix(4))
            return (top.map(\.ip).joined(separator: ","), best.rttMs, standbys)
        }
        let confirmTimeout = host == storeHost ? timeout : max(timeout, 4.0)
        if failoverLimit > 0 {
            // Confirm multiple fastest distinct IPs so Resolver / Steam can transparently fail over
            // if a single edge IP is temporarily throttled or drops idle sockets.
            let shortlist = Array(passing.prefix(10))
            var confirmed: [(ip: String, avgMs: Int)] = []
            await withTaskGroup(of: (ip: String, avgMs: Int)?.self) { group in
                let maxConcurrent = gentleStoreProbe ? 3 : 5
                var next = 0
                func enqueue() {
                    guard next < shortlist.count else { return }
                    let candidate = shortlist[next]
                    next += 1
                    group.addTask {
                        guard let secondRTT = await probeReachable(host: host, ip: candidate.ip, interface: interface, timeout: confirmTimeout, fastLiveness: fastLiveness) else {
                            return nil
                        }
                        let avg = (candidate.rttMs + secondRTT) / 2
                        return avg <= 4500 ? (candidate.ip, avg) : nil
                    }
                }
                for _ in 0..<min(maxConcurrent, shortlist.count) { enqueue() }
                for await res in group {
                    if let res { confirmed.append(res) }
                    enqueue()
                }
            }
            confirmed.sort { $0.avgMs < $1.avgMs }
            let top = Array(confirmed.prefix(failoverLimit))
            guard let best = top.first else { return nil }
            let standbys = Array(confirmed.filter { $0.ip != best.ip }.prefix(4).map { ($0.ip, $0.avgMs) })
            return (top.map(\.ip).joined(separator: ","), best.avgMs, standbys)
        }
        var confirmedSingle: [(ip: String, avgMs: Int)] = []
        for candidate in passing.prefix(4) {
            if let secondRTT = await probeReachable(host: host, ip: candidate.ip, interface: interface, timeout: confirmTimeout, fastLiveness: fastLiveness) {
                let averageMs = (candidate.rttMs + secondRTT) / 2
                if averageMs <= 4500 {
                    confirmedSingle.append((candidate.ip, averageMs))
                }
            }
        }
        confirmedSingle.sort { $0.avgMs < $1.avgMs }
        guard let winner = confirmedSingle.first else { return nil }
        let standbys = Array(confirmedSingle.dropFirst().prefix(4).map { ($0.ip, $0.avgMs) })
        return (winner.ip, winner.avgMs, standbys)
    }

    /// Selects the fastest verified IPv4 pool for `host`.
    /// Strictly probes `physicalInterface` (`en0`, `isDirect = true`) whenever `allowDirect` and
    /// `physicalInterface` are present — never routing back onto `utun4` / VPN. Only falls back
    /// to `interface: nil` when direct physical probing is disallowed (such as `steamcommunity.com`
    /// while a VPN is active) or no physical interface exists.
    static func probeFastestIPv4(for host: String, candidates: [String], physicalInterface: NWInterface?,
                                   timeout: TimeInterval, vpnActive: Bool = false, fastLiveness: Bool = false) async -> (ip: String, rttMs: Int, isDirect: Bool, standbys: [StandbyIP])? {
        guard !candidates.isEmpty else { return nil }
        let now = Date()
        func convertStandbys(_ items: [(ip: String, rttMs: Int)], isDirect: Bool) -> [StandbyIP] {
            items.map { StandbyIP(ip: $0.ip, rttMs: $0.rttMs, isDirect: isDirect, verifiedAt: now) }
        }
        let allowDirect = allowDirectPhysicalProbe(for: host, vpnActive: vpnActive)
        if allowDirect, let physicalInterface {
            if let directWinner = await probeFastestOnInterface(for: host, candidates: candidates,
                                                                interface: physicalInterface, timeout: timeout, fastLiveness: fastLiveness) {
                return (directWinner.ip, directWinner.rttMs, true, convertStandbys(directWinner.standbys, isDirect: true))
            }
            return nil
        }
        if let systemWinner = await probeFastestOnInterface(for: host, candidates: candidates,
                                                            interface: nil, timeout: timeout, fastLiveness: fastLiveness) {
            return (systemWinner.ip, systemWinner.rttMs, false, convertStandbys(systemWinner.standbys, isDirect: false))
        }
        return nil
    }

    static func probePath(for host: String) -> String {
        host.lowercased() == "api.steampowered.com" ? "/ISteamWebAPIUtil/GetServerInfo/v1/" : "/"
    }

    static func isAcceptableHTTPStatusLine(_ response: String, for host: String) -> Bool {
        let firstLine = response.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]) else { return false }
        let lowerHost = host.lowercased()
        if lowerHost == "api.steampowered.com" {
            return (200..<300).contains(code)
        }
        let webPageHosts: Set<String> = [
            "store.steampowered.com", "steamcommunity.com",
            "login.steampowered.com", "checkout.steampowered.com", "help.steampowered.com",
        ]
        if webPageHosts.contains(lowerHost) {
            return (200..<400).contains(code)
        }
        // Static CDN roots legitimately return 403/404 for "/" after passing TLS cert verification; reject 5xx.
        return (200..<500).contains(code)
    }

    /// A partial status line is valid input while reading. A complete small response also counts as
    /// reachable, while a response that stalls after sending only its headers does not.
    static func probeHTTPResponse(_ data: Data, host: String, minimumBody: Int, complete: Bool) -> Bool? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { return complete ? false : nil }
        let headers = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
        guard isAcceptableHTTPStatusLine(headers, for: host) else { return false }
        if minimumBody == 0 { return true }
        let fields = headers.components(separatedBy: "\r\n").dropFirst()
        let bodyBytes = data.count - separator.upperBound
        let status = headers.split(whereSeparator: \.isNewline).first?
            .split(separator: " ").dropFirst().first.flatMap { Int($0) }
        if let status, (300..<400).contains(status) {
            return fields.contains { $0.lowercased().hasPrefix("location:") }
        }
        if bodyBytes >= minimumBody { return true }
        let contentLength = fields.first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
        if let contentLength, contentLength > 0, bodyBytes >= contentLength { return true }
        guard complete else { return nil }
        if fields.contains(where: { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }) {
            return bodyBytes > 5 && data.suffix(7).elementsEqual("\r\n0\r\n\r\n".utf8)
        }
        return contentLength == nil && bodyBytes > 0
    }

    /// Probes an HTTPS edge with its real hostname and TLS SNI. Omitting the address uses system DNS.
    static func probeHTTPSConnect(
        host: String,
        ip: String?,
        physicalInterface: NWInterface?,
        timeout: TimeInterval,
        fastLiveness: Bool = false
    ) async -> Int? {
        await probeHTTPOrHTTPSConnect(
            host: host,
            ip: ip,
            useTLS: true,
            physicalInterface: physicalInterface,
            timeout: timeout,
            fastLiveness: fastLiveness
        )
    }

    /// Probes a plain HTTP (port 80) Steam download CDN edge over the specified interface.
    static func probeHTTPConnect(host: String, ip: String?, physicalInterface: NWInterface?, timeout: TimeInterval) async -> Int? {
        await probeHTTPOrHTTPSConnect(host: host, ip: ip, useTLS: false, physicalInterface: physicalInterface, timeout: timeout, fastLiveness: true)
    }

    /// Probes raw TCP connectivity (no TLS ClientHello, no SNI) to `ip:port` over `interface`.
    /// Used for routine direct liveness checks on `store.steampowered.com` so repeated pings detect
    /// IP:443 blackholes in <1.5s without triggering TLS-SNI filtering.
    static func probeTCPConnect(
        ip: String,
        port: UInt16 = 443,
        interface: NWInterface?,
        timeout: TimeInterval
    ) async -> Int? {
        guard let ipv4 = IPv4Address(ip), let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "cell.steam-net.tcp-probe")
            let parameters = NWParameters.tcp
            if let interface {
                parameters.requiredInterface = interface
            }
            let connection = NWConnection(to: NWEndpoint.hostPort(host: .ipv4(ipv4), port: nwPort), using: parameters)
            let completion = ProbeCompletion(continuation)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(max(200, Int(timeout * 1000))))
            timer.setEventHandler {
                completion.finish(nil, connection: connection, timer: timer)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let totalMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
                    completion.finish(totalMs, connection: connection, timer: timer)
                case .failed, .cancelled:
                    completion.finish(nil, connection: connection, timer: timer)
                default:
                    break
                }
            }

            timer.resume()
            connection.start(queue: queue)
        }
    }

    private static func probeHTTPOrHTTPSConnect(host: String, ip: String?, useTLS: Bool,
                                                physicalInterface: NWInterface?, timeout: TimeInterval,
                                                fastLiveness: Bool = false) async -> Int? {
        let endpoint: NWEndpoint.Host
        if let ip {
            guard let ipv4 = IPv4Address(ip) else { return nil }
            endpoint = .ipv4(ipv4)
        } else {
            endpoint = NWEndpoint.Host(host)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let lowerHost = host.lowercased()
        let isAPI = useTLS && lowerHost == "api.steampowered.com"
        let isWebBody = useTLS && (lowerHost == "store.steampowered.com" || lowerHost == "steamcommunity.com")
        let needsBody = !fastLiveness && (isWebBody || isAPI)
        let minBytes = fastLiveness ? 0 : (isWebBody ? 16_384 : (isAPI ? 24 : 0))
        let acceptEncoding = isWebBody ? "gzip" : "identity"
        let path = useTLS ? probePath(for: host) : "/"

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "cell.steam-net.probe")
            let parameters: NWParameters
            if useTLS {
                let tlsOptions = NWProtocolTLS.Options()
                sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)
                parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            } else {
                parameters = .tcp
            }
            if let physicalInterface {
                parameters.requiredInterface = physicalInterface
            }

            let port: NWEndpoint.Port = useTLS ? .https : .http
            let connection = NWConnection(to: NWEndpoint.hostPort(host: endpoint, port: port), using: parameters)
            let completion = ProbeCompletion(continuation)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(max(200, Int(timeout * 1000))))
            timer.setEventHandler {
                completion.finish(nil, connection: connection, timer: timer)
            }

            var accumulated = Data()
            func receiveMore() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, recvError in
                    if let data { accumulated.append(data) }
                    if let accepted = probeHTTPResponse(accumulated, host: host, minimumBody: minBytes, complete: isComplete),
                       recvError == nil {
                        let totalMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
                        completion.finish(accepted ? totalMs : nil, connection: connection, timer: timer)
                        return
                    }
                    if recvError != nil || isComplete || accumulated.count >= 128 * 1024 {
                        completion.finish(nil, connection: connection, timer: timer)
                        return
                    }
                    receiveMore()
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let method = needsBody ? "GET" : "HEAD"
                    let request = Data("\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Cell/1.0\r\nAccept-Encoding: \(acceptEncoding)\r\nConnection: close\r\n\r\n".utf8)
                    connection.send(content: request, completion: .contentProcessed { sendError in
                        if sendError != nil {
                            completion.finish(nil, connection: connection, timer: timer)
                            return
                        }
                        receiveMore()
                    })
                case .failed, .cancelled:
                    completion.finish(nil, connection: connection, timer: timer)
                default:
                    break
                }
            }

            timer.resume()
            connection.start(queue: queue)
        }
    }

    /// Legacy TCP/TLS ServerHello probe helper kept for non-NWConnection diagnostics.
    static func probeTLSConnect(host: String, ip: String, timeout: TimeInterval) -> Int? {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }

        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(443).bigEndian
        target.sin_addr = addr

        let start = DispatchTime.now().uptimeNanoseconds
        let rc = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS { return nil }

        let timeoutMs = max(100, Int32(timeout * 1000))
        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, timeoutMs)
            guard pr > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return nil }
            var soError: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &errLen)
            guard soError == 0 else { return nil }
        }

        let hello = tlsClientHello(serverName: host)
        let sent = hello.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, hello.count, 0)
        }
        guard sent == hello.count else { return nil }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        let remainingMs = max(100, timeoutMs - Int32(elapsedMs))
        var rfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rpr = poll(&rfd, 1, remainingMs)
        guard rpr > 0, (rfd.revents & Int16(POLLIN)) != 0 else { return nil }

        var response = [UInt8](repeating: 0, count: 64)
        let received = recv(fd, &response, response.count, 0)
        // Must start with TLS Handshake record (0x16) and SSL/TLS major version (0x03).
        guard received >= 5, response[0] == 0x16, response[1] == 0x03 else { return nil }
        let totalMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
        return totalMs
    }

    static func tlsClientHello(serverName: String) -> [UInt8] {
        let nameBytes = Array(serverName.utf8)
        let sniEntryLen = 3 + nameBytes.count
        let sniListLen = sniEntryLen
        let sniExtDataLen = 2 + sniListLen

        var extensions: [UInt8] = []
        // SNI extension (0x0000)
        extensions += [0x00, 0x00, UInt8(sniExtDataLen >> 8), UInt8(sniExtDataLen & 0xFF)]
        extensions += [UInt8(sniListLen >> 8), UInt8(sniListLen & 0xFF), 0x00]
        extensions += [UInt8(nameBytes.count >> 8), UInt8(nameBytes.count & 0xFF)]
        extensions += nameBytes
        // supported_groups (0x000a): x25519, secp256r1
        extensions += [0x00, 0x0A, 0x00, 0x06, 0x00, 0x04, 0x00, 0x1D, 0x00, 0x17]
        // ec_point_formats (0x000b): uncompressed
        extensions += [0x00, 0x0B, 0x00, 0x02, 0x01, 0x00]
        // signature_algorithms (0x000d)
        extensions += [0x00, 0x0D, 0x00, 0x0C, 0x00, 0x0A, 0x04, 0x03, 0x08, 0x04, 0x04, 0x01, 0x05, 0x03, 0x08, 0x05]
        // renegotiation_info (0xff01)
        extensions += [0xFF, 0x01, 0x00, 0x01, 0x00]

        var body: [UInt8] = [0x03, 0x03] // TLS 1.2
        for _ in 0..<32 { body.append(UInt8.random(in: 0...255)) }
        body.append(0x00) // empty session ID
        // Cipher suites: ECDHE_ECDSA_AES_128_GCM_SHA256, ECDHE_RSA_AES_128_GCM_SHA256,
        // ECDHE_ECDSA_AES_256_GCM_SHA384, ECDHE_RSA_AES_256_GCM_SHA384, RSA_AES_128_GCM_SHA256
        body += [0x00, 0x0A, 0xC0, 0x2B, 0xC0, 0x2F, 0xC0, 0x2C, 0xC0, 0x30, 0x00, 0x9C]
        body += [0x01, 0x00] // null compression
        body += [UInt8(extensions.count >> 8), UInt8(extensions.count & 0xFF)]
        body += extensions

        let handshakeLen = body.count
        var handshake: [UInt8] = [
            0x01,
            UInt8((handshakeLen >> 16) & 0xFF),
            UInt8((handshakeLen >> 8) & 0xFF),
            UInt8(handshakeLen & 0xFF),
        ]
        handshake += body

        let recordLen = handshake.count
        var record: [UInt8] = [0x16, 0x03, 0x01, UInt8(recordLen >> 8), UInt8(recordLen & 0xFF)]
        record += handshake
        return record
    }
}
