import Darwin
import Foundation

/// Per-layer aliases used by Wine's system resolver. Only the address lookup changes.
public struct HostRewrites: Codable, Hashable, Sendable {
    public static let passthroughTarget = "passthrough"

    public static func isPassthrough(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == passthroughTarget
    }

    public var rules: [String: String] = [:]
    public var retryOriginal: Bool = true
    public var preferIPv4: Bool?

    public init() {}

    public static func url(for container: Container) -> URL {
        container.directory.appendingPathComponent("host-rewrites.tsv")
    }

    static func normalizedName(_ source: String) -> String? {
        let name = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
        guard trimmed.count <= 253,
              trimmed.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$"#,
                            options: .regularExpression) != nil else { return nil }
        return trimmed
    }

    static func isAddress(_ value: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }

    static func addresses(in value: String) -> [String] {
        let parts = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !parts.isEmpty, parts.allSatisfy(Self.isAddress) else { return [] }
        return parts
    }

    static func isAddressList(_ value: String) -> Bool {
        !addresses(in: value).isEmpty
    }

    public func validated() throws -> HostRewrites {
        var result = HostRewrites()
        result.retryOriginal = retryOriginal
        result.preferIPv4 = preferIPv4
        guard rules.count <= 256 else { throw HostRewriteError.invalid("Use at most 256 rules per layer.") }
        for (host, target) in rules {
            let address = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key = Self.normalizedName(host), !Self.isAddress(key),
                  let value = Self.isAddress(address) ? address : Self.normalizedName(address),
                  key != value, result.rules[key] == nil else {
                throw HostRewriteError.invalid("Check “\(host) → \(target)”. Use a unique hostname and a hostname or IP address as the destination.")
            }
            result.rules[key] = value
        }
        return result
    }

    public static func windowsHostsURL(for container: Container) -> URL {
        container.driveC.appendingPathComponent("windows/system32/drivers/etc/hosts")
    }

    private static let managedBegin = "# BEGIN CELL HOST REWRITES"
    private static let managedEnd = "# END CELL HOST REWRITES"

    static func mergedRules(for rules: HostRewrites, autoRules: [String: String] = [:]) throws -> (validated: HostRewrites, merged: [String: String]) {
        let value = try rules.validated()
        var merged = value.rules
        for (rawHost, rawTarget) in autoRules {
            guard let key = Self.normalizedName(rawHost), !Self.isAddress(key),
                  merged[key] == nil else { continue }
            if Self.isPassthrough(rawTarget) {
                merged[key] = Self.passthroughTarget
                continue
            }
            let ips = Self.addresses(in: rawTarget)
            guard !ips.isEmpty else { continue }
            merged[key] = ips.joined(separator: ",")
        }
        return (value, merged)
    }

    static func renderedContents(
        for rules: HostRewrites,
        autoRules: [String: String] = [:],
        directHosts: Set<String> = [],
        directInterface: String? = nil,
        directSteamHTTP: Bool = false,
        blockRouteBack: Bool = false
    ) throws -> String {
        let (value, merged) = try mergedRules(for: rules, autoRules: autoRules)
        let normalizedDirect = Set(directHosts.compactMap(Self.normalizedName))
        let manualKeys = Set(value.rules.keys)
        let activeDirect = normalizedDirect.filter { !manualKeys.contains($0) && merged[$0].map(Self.isAddressList) == true }
        let directIf = (directInterface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let useDirect = directIf != nil && !activeDirect.isEmpty
        let rows = merged.sorted { $0.key < $1.key }.map { host, target in
            if useDirect && activeDirect.contains(host) {
                return "\(host)\t\(target)\tdirect"
            }
            return "\(host)\t\(target)"
        }
        var settings = ["#retry-original\t\((blockRouteBack || !value.retryOriginal) ? "0" : "1")",
                        "#prefer-ipv4\t\(value.preferIPv4 == true ? "1" : "0")"]
        if blockRouteBack {
            settings.append("#block-route-back\t1")
        }
        if let directIf, useDirect {
            settings.append("#direct-if\t\(directIf)")
            if directSteamHTTP {
                settings.append("#direct-steam-http\t1")
            }
        }
        return (settings + rows).joined(separator: "\n") + "\n"
    }

    /// Merges numeric IP host rules into a managed block inside Windows' `etc/hosts` so Chromium's
    /// built-in HostResolver uses our verified IPs directly and never falls back to default DNS.
    static func renderedWindowsHosts(existing: String, merged: [String: String]) -> String {
        var keptLines: [String] = []
        var insideManaged = false
        for rawLine in existing.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == managedBegin { insideManaged = true; continue }
            if trimmed == managedEnd { insideManaged = false; continue }
            if !insideManaged { keptLines.append(rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))) }
        }
        while keptLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            keptLines.removeLast()
        }
        if keptLines.isEmpty {
            keptLines = ["127.0.0.1\tlocalhost"]
        }
        var ipRows: [String] = []
        for (host, target) in merged.sorted(by: { $0.key < $1.key }) {
            for ip in Self.addresses(in: target) {
                ipRows.append("\(ip)\t\(host)")
            }
        }
        if !ipRows.isEmpty {
            keptLines.append("")
            keptLines.append(managedBegin)
            keptLines.append(contentsOf: ipRows)
            keptLines.append(managedEnd)
        }
        return keptLines.joined(separator: "\r\n") + "\r\n"
    }

    func storeRules(_ autoRules: [String: String], enabled: Bool) throws -> [String: String] {
        var effective = autoRules
        let initial = try Self.mergedRules(for: self, autoRules: autoRules).merged
        // Block all unmanaged Steam hosts (`0.0.0.0`) during discovery/failover so neither
        // Wine nor Chromium routes back through system DNS or VPN Fake-IP (`198.18.x.x`).
        if enabled {
            for host in SteamNetworkOptimizer.managedHosts where initial[host] == nil {
                effective[host] = "0.0.0.0"
            }
        }
        return effective
    }

    public func write(
        for container: Container,
        autoRules: [String: String] = [:],
        directHosts: Set<String> = [],
        directInterface: String? = nil,
        directSteamHTTP: Bool? = nil,
        blockRouteBack: Bool? = nil
    ) throws {
        let effective = try storeRules(autoRules, enabled: container.settings.steamAutoBestHost)
        let merged = try Self.mergedRules(for: self, autoRules: effective).merged
        let resolvedDirectIf = directInterface ?? (directHosts.isEmpty ? nil : NetworkDiagnostics.currentNetwork().physical)
        let resolvedDirectSteamHTTP = directSteamHTTP
            ?? (!directHosts.isDisjoint(with: SteamNetworkOptimizer.httpDownloadCDNHosts)
                && SteamNetworkOptimizer.isFakeIPProxyActive())
        let resolvedBlockRouteBack = blockRouteBack ?? container.settings.steamAutoBestHost
        let contents = try Self.renderedContents(
            for: self, autoRules: effective, directHosts: directHosts,
            directInterface: resolvedDirectIf, directSteamHTTP: resolvedDirectSteamHTTP,
            blockRouteBack: resolvedBlockRouteBack
        )
        let url = Self.url(for: container)
        if (try? String(contentsOf: url, encoding: .utf8)) != contents {
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        // Mirror numeric IP rules into C:\windows\system32\drivers\etc\hosts for Chromium/CEF HostResolver.
        let hostsURL = Self.windowsHostsURL(for: container)
        let etcDir = hostsURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: container.driveC.path) {
            try? FileManager.default.createDirectory(at: etcDir, withIntermediateDirectories: true)
            let existing = (try? String(contentsOf: hostsURL, encoding: .utf8)) ?? ""
            let updated = Self.renderedWindowsHosts(existing: existing, merged: merged)
            if updated != existing {
                try updated.write(to: hostsURL, atomically: true, encoding: .utf8)
            }
        }
    }

    /// Each target is checked through the host resolver using a bounded process.
    public func unresolvedTargets() throws -> [String] {
        let targets = Set(try validated().rules.values)
        return targets.sorted().filter { host in
            if Self.isAddress(host) { return false }
            let result = try? ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/dscacheutil"),
                                                arguments: ["-q", "host", "-a", "name", host], timeout: 4)
            return result?.status != 0 || result?.stdout.contains("address:") != true
        }
    }
}

enum HostRewriteError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}
