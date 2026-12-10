import Foundation

/// Installation estimates have different scopes, so an executable in a shared folder does not
/// get credited with the whole folder and Steam does not get credited with its games.
public struct AppStorageUsage: Sendable {
    public enum Scope: Sendable {
        case steamInstallation, installationFolder, programFile, steamProgramFiles
    }
    public let bytes: Int64
    public let scope: Scope

    public static func measure(_ app: AppEntry, in container: Container) -> Self? {
        if app.kind == .steamGame {
            guard let game = SteamIntegration.installedGames(in: container).first(where: {
                $0.appID == app.steamAppID && $0.isFullyInstalled && FileOps.isDirectory($0.installDirectory)
            }) else { return nil }
            let bytes = game.sizeOnDisk.flatMap { $0 > 0 ? $0 : nil }
                ?? FileOps.allocatedSize(of: game.installDirectory)
            return Self(bytes: bytes, scope: .steamInstallation)
        }
        if app.kind == .steamClient, let steam = SteamIntegration.steamDirectory(in: container) {
            return Self(bytes: FileOps.allocatedSize(of: steam, excludingTopLevel: ["steamapps", "userdata"]),
                        scope: .steamProgramFiles)
        }
        guard let path = app.windowsPath, let url = WinePathMapper(prefix: container.prefixURL).unixURL(forWindowsPath: path),
              let bytes = FileOps.fileSize(url), !FileOps.isDirectory(url) else { return nil }
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        let drive = container.driveC.resolvingSymlinksInPath().standardizedFileURL
        if file.path.hasPrefix(drive.path + "/") {
            let parts = file.path.dropFirst(drive.path.count + 1).split(separator: "/")
            let roots = ["program files", "program files (x86)", "games", "apps"]
            if parts.count >= 3, roots.contains(parts[0].lowercased()),
               !["common files", "windowsapps"].contains(parts[1].lowercased()) {
                let folder = drive.appendingPathComponent(String(parts[0])).appendingPathComponent(String(parts[1]))
                return Self(bytes: FileOps.allocatedSize(of: folder), scope: .installationFolder)
            }
        }
        return Self(bytes: bytes, scope: .programFile)
    }
}

/// Disk footprint breakdown for a Windows compatibility layer and its associated logs and caches.
public struct ContainerStorageBreakdown: Sendable {
    public let gamesBytes: Int64
    public let steamClientBytes: Int64
    public let systemAndAppsBytes: Int64
    public let logsAndCachesBytes: Int64
    public let totalBytes: Int64

    public init(gamesBytes: Int64, steamClientBytes: Int64, systemAndAppsBytes: Int64,
                logsAndCachesBytes: Int64, totalBytes: Int64) {
        self.gamesBytes = gamesBytes
        self.steamClientBytes = steamClientBytes
        self.systemAndAppsBytes = systemAndAppsBytes
        self.logsAndCachesBytes = logsAndCachesBytes
        self.totalBytes = totalBytes
    }

    public static func measure(for container: Container, cleanupPlan: ContainerCleanup.Plan? = nil) -> Self {
        measure(
            directory: container.directory,
            drive: container.driveC,
            steam: SteamIntegration.steamDirectory(in: container),
            logsDirectory: container.logsDirectory,
            cleanupPlan: cleanupPlan
        )
    }

    static func measure(directory: URL, drive: URL, steam: URL?, logsDirectory: URL?,
                        cleanupPlan: ContainerCleanup.Plan? = nil) -> Self {
        let containerBytes = FileOps.allocatedSize(of: directory)
        let logsDirBytes = logsDirectory.map { FileOps.allocatedSize(of: $0) } ?? 0

        var rawGamesBytes: Int64 = 0
        let steamCommon = steam?.appendingPathComponent("steamapps/common", isDirectory: true)
        if let steamCommon, FileOps.isDirectory(steamCommon), !FileOps.isSymlink(steamCommon) {
            rawGamesBytes += FileOps.allocatedSize(of: steamCommon)
        }
        let standaloneGames = drive.appendingPathComponent("Games", isDirectory: true)
        let standaloneGamesValid = FileOps.isDirectory(standaloneGames) && !FileOps.isSymlink(standaloneGames)
        if standaloneGamesValid {
            rawGamesBytes += FileOps.allocatedSize(of: standaloneGames)
        }

        let rawSteamClientBytes: Int64
        if let steam, !FileOps.isSymlink(steam) {
            rawSteamClientBytes = FileOps.allocatedSize(of: steam, excludingTopLevel: ["steamapps", "userdata"])
        } else {
            rawSteamClientBytes = 0
        }

        let plan = cleanupPlan ?? ContainerCleanup.plan(
            directory: directory,
            drive: drive,
            steam: steam,
            logsDirectory: logsDirectory,
            moltenVKCacheDirectory: nil,
            appExecutableNames: [],
            ageScope: .all,
            now: .now
        )

        let containerPrefix = ContainerCleanup.canonicalPath(directory) + "/"
        let logsPrefix = logsDirectory.map { ContainerCleanup.canonicalPath($0) + "/" }
        let steamClientPrefixes: [String] = steam.map {
            let base = ContainerCleanup.canonicalPath($0) + "/"
            return ["logs", "dumps", "appcache", "depotcache"].map { base + $0 + "/" } + [base + "logs", base + "dumps"]
        } ?? []
        let standaloneGamesPrefix = standaloneGamesValid ? ContainerCleanup.canonicalPath(standaloneGames) + "/" : nil
        let steamCommonPrefix = steamCommon.map { ContainerCleanup.canonicalPath($0) + "/" }

        var cleanableInContainer: Int64 = 0
        var cleanableInLogs: Int64 = 0
        var cleanableExternal: Int64 = 0
        var cleanableInSteamClient: Int64 = 0
        var cleanableInGames: Int64 = 0

        for candidate in plan.candidates {
            let path = ContainerCleanup.canonicalPath(candidate.url)
            if path.hasPrefix(containerPrefix) {
                cleanableInContainer += candidate.bytes
                if steamClientPrefixes.contains(where: { path == $0 || path.hasPrefix($0) }) {
                    cleanableInSteamClient += candidate.bytes
                }
                if (standaloneGamesPrefix.map { path.hasPrefix($0) } == true)
                    || (steamCommonPrefix.map { path.hasPrefix($0) } == true) {
                    cleanableInGames += candidate.bytes
                }
            } else if let logsPrefix, path.hasPrefix(logsPrefix) {
                cleanableInLogs += candidate.bytes
            } else {
                cleanableExternal += candidate.bytes
            }
        }

        let gamesBytes = max(Int64(0), rawGamesBytes - cleanableInGames)
        let steamClientBytes = max(Int64(0), rawSteamClientBytes - cleanableInSteamClient)
        let systemAndAppsBytes = max(Int64(0), containerBytes - gamesBytes - steamClientBytes - cleanableInContainer)
        let logsAndCachesBytes = plan.bytes
        let totalBytes = containerBytes + max(logsDirBytes, cleanableInLogs) + cleanableExternal

        return Self(
            gamesBytes: gamesBytes,
            steamClientBytes: steamClientBytes,
            systemAndAppsBytes: systemAndAppsBytes,
            logsAndCachesBytes: logsAndCachesBytes,
            totalBytes: totalBytes
        )
    }
}

public enum ContainerCleanup {
    public enum AgeScope: String, CaseIterable, Identifiable, Sendable {
        case all = "All temporary & cache files"
        case olderThan7Days = "Older than 7 days"

        public var id: String { rawValue }

        public var shortLabel: String {
            switch self {
            case .all: return "All"
            case .olderThan7Days: return "7+ Days"
            }
        }
    }

    public struct Candidate: Identifiable, Hashable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let relativePath: String
        public let bytes: Int64
        public let category: Category
        fileprivate let modification: Date?
    }

    public enum Category: String, CaseIterable, Identifiable, Sendable {
        case temporary = "Windows temporary files"
        case browserCache = "Launcher & browser caches"
        case logsAndDumps = "Logs & crash reports"
        case shaderCache = "Rebuildable shader caches"

        public var id: String { rawValue }

        public var defaultSelected: Bool { self != .shaderCache }

        public var summary: String {
            switch self {
            case .temporary: return "Temp folders, crash dumps, and setup logs"
            case .browserCache: return "Steam & WebView2 caches (keeps cookies and logins)"
            case .logsAndDumps: return "Cell launch logs, Steam logs, and minidumps"
            case .shaderCache: return "Compiled GPU shaders (rebuilt automatically next launch)"
            }
        }
    }

    public struct Plan: Sendable {
        public let candidates: [Candidate]
        public var bytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }

        public init(candidates: [Candidate]) {
            self.candidates = candidates
        }

        public func filtered(categories: Set<Category>) -> Plan {
            Plan(candidates: candidates.filter { categories.contains($0.category) })
        }

        public func candidates(in category: Category) -> [Candidate] {
            candidates.filter { $0.category == category }
        }

        public func bytes(in category: Category) -> Int64 {
            candidates.reduce(0) { $1.category == category ? $0 + $1.bytes : $0 }
        }
    }

    public struct Result: Sendable {
        public var moved = 0
        public var skipped = 0
    }

    static var defaultMoltenVKCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base.appendingPathComponent("MoltenVK", isDirectory: true)
    }

    public static func plan(for container: Container,
                            ageScope: AgeScope = .all,
                            appExecutableNames: Set<String> = [],
                            now: Date = .now) -> Plan {
        guard container.platform == .windows else { return Plan(candidates: []) }
        let moltenVK = CellPaths.customHome == nil ? defaultMoltenVKCacheDirectory : nil
        return plan(
            directory: container.directory,
            drive: container.driveC,
            steam: SteamIntegration.steamDirectory(in: container),
            logsDirectory: container.logsDirectory,
            moltenVKCacheDirectory: moltenVK,
            appExecutableNames: appExecutableNames,
            ageScope: ageScope,
            now: now
        )
    }

    /// Preserves the 4-parameter signature used by unit tests (older than 7 days, container-only).
    static func plan(directory: URL, drive: URL, steam: URL?, now: Date) -> Plan {
        plan(
            directory: directory,
            drive: drive,
            steam: steam,
            logsDirectory: nil,
            moltenVKCacheDirectory: nil,
            appExecutableNames: [],
            ageScope: .olderThan7Days,
            now: now
        )
    }

    static func plan(directory: URL,
                     drive: URL,
                     steam: URL?,
                     logsDirectory: URL?,
                     moltenVKCacheDirectory: URL? = nil,
                     appExecutableNames: Set<String> = [],
                     ageScope: AgeScope,
                     now: Date) -> Plan {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey
        ]
        let cutoff: Date? = ageScope == .olderThan7Days ? now.addingTimeInterval(-7 * 24 * 60 * 60) : nil
        let drivePrefix = canonicalPath(drive) + "/"
        let containerPrefix = canonicalPath(directory) + "/"

        var candidates: [Candidate] = []
        var seenPaths: Set<String> = []

        func displayRelativePath(for item: URL, root: URL) -> String {
            let std = canonicalPath(item)
            if std.hasPrefix(drivePrefix) { return String(std.dropFirst(drivePrefix.count)) }
            if std.hasPrefix(containerPrefix) { return String(std.dropFirst(containerPrefix.count)) }
            if let logsDirectory, canonicalPath(root) == canonicalPath(logsDirectory) {
                return "Logs/\(item.lastPathComponent)"
            }
            if let moltenVKCacheDirectory, canonicalPath(root) == canonicalPath(moltenVKCacheDirectory) {
                return "MoltenVK/\(item.lastPathComponent)"
            }
            return item.lastPathComponent
        }

        func children(of parent: URL, inside root: URL) -> [URL] {
            let allowed = (canonicalPath(parent) == canonicalPath(root) && !FileOps.isSymlink(root))
                || isLocal(parent, inside: root)
            guard allowed else { return [] }
            let raw = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys))) ?? []
            let parentPath = canonicalPath(parent)
            if parent.standardizedFileURL.path == parentPath {
                return raw.map { item in
                    let normalized = normalizeSystemRoot(item.standardizedFileURL.path)
                    return normalized == item.path ? item : URL(fileURLWithPath: normalized, isDirectory: item.hasDirectoryPath)
                }
            }
            return raw
        }

        func appendCandidate(_ item: URL, values: URLResourceValues, inside root: URL, as category: Category) {
            let stdPath = canonicalPath(item)
            guard seenPaths.insert(stdPath).inserted else { return }
            let bytes = values.isDirectory == true
                ? FileOps.allocatedSize(of: item)
                : Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            candidates.append(Candidate(
                url: item,
                relativePath: displayRelativePath(for: item, root: root),
                bytes: bytes,
                category: category,
                modification: values.contentModificationDate
            ))
        }

        func collect(_ parent: URL, inside root: URL = directory, as category: Category,
                     where predicate: (URL, URLResourceValues) -> Bool = { _, _ in true }) {
            for item in children(of: parent, inside: root) {
                guard let values = try? item.resourceValues(forKeys: keys), values.isSymbolicLink == false,
                      let modified = values.contentModificationDate else { continue }
                if let cutoff, modified >= cutoff { continue }
                guard values.isDirectory == true || values.isRegularFile == true else { continue }
                guard predicate(item, values) else { continue }
                appendCandidate(item, values: values, inside: root, as: category)
            }
        }

        let tempFileExtensions: Set<String> = ["tmp", "temp", "dmp", "mdmp", "log", "etl", "bak", "old"]

        // 1. Windows temporary files
        collect(drive.appendingPathComponent("windows/temp"), as: .temporary) { item, values in
            let lower = item.lastPathComponent.lowercased()
            if lower.hasPrefix("cell-webview") { return false }
            let ext = item.pathExtension.lowercased()
            if values.isDirectory == true { return ext == "tmp" || ext == "temp" }
            return values.isRegularFile == true && tempFileExtensions.contains(ext)
        }

        let userDirectories = children(of: drive.appendingPathComponent("users"), inside: directory)
        for user in userDirectories {
            guard let userValues = try? user.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  userValues.isSymbolicLink == false, userValues.isDirectory == true else { continue }
            let local = user.appendingPathComponent("AppData/Local")

            collect(local.appendingPathComponent("Temp"), as: .temporary) { item, values in
                let lower = item.lastPathComponent.lowercased()
                if lower.hasPrefix("cell-") { return false }
                if values.isDirectory == true { return true }
                return values.isRegularFile == true && tempFileExtensions.contains(item.pathExtension.lowercased())
            }

            collect(local.appendingPathComponent("CrashDumps"), as: .temporary)
            collect(local.appendingPathComponent("CrashReportClient"), as: .temporary)
            collect(local, as: .temporary) { item, values in
                let lower = item.lastPathComponent.lowercased()
                return values.isRegularFile == true && lower.hasPrefix("dd_vcredist") && item.pathExtension.lowercased() == "txt"
            }

            // 2. Launcher & browser caches (strictly preserve cookies, local storage, preferences, logins)
            let chromiumCacheSubdirs = [
                "Cache", "Code Cache", "GPUCache", "GrShaderCache", "ShaderCache",
                "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
                "BrowserMetrics", "Crashpad/reports",
                "Default/Cache", "Default/Code Cache", "Default/GPUCache",
                "Default/DawnCache", "Default/DawnGraphiteCache", "Default/DawnWebGPUCache"
            ]
            let html = local.appendingPathComponent("Steam/htmlcache")
            for sub in chromiumCacheSubdirs {
                collect(html.appendingPathComponent(sub), as: .browserCache)
            }
            collect(html, as: .browserCache) { item, values in
                let lower = item.lastPathComponent.lowercased()
                return values.isRegularFile == true && lower.hasPrefix("browsermetrics") && lower.hasSuffix(".pma")
            }

            var webProfileRoots = [
                local.appendingPathComponent("User Data"),
                local.appendingPathComponent("CEF/User Data")
            ]
            for appLocalDir in children(of: local, inside: directory) {
                let webview2 = appLocalDir.appendingPathComponent("webview2/EBWebView")
                if FileOps.isDirectory(webview2) {
                    webProfileRoots.append(webview2)
                }
            }
            for profileRoot in webProfileRoots {
                for sub in chromiumCacheSubdirs {
                    collect(profileRoot.appendingPathComponent(sub), as: .browserCache)
                }
                collect(profileRoot, as: .browserCache) { item, values in
                    let lower = item.lastPathComponent.lowercased()
                    return values.isRegularFile == true && lower.hasPrefix("crashpadmetrics") && lower.hasSuffix(".pma")
                }
            }

            // Forza Horizon 4 CEF cache (never touch cef/userdata)
            collect(local.appendingPathComponent("ForzaHorizon4/cef/cache"), as: .browserCache)

            // 3. Logs & crash reports (Forza reports) & 4. Opt-in shader caches (Forza scratch)
            for appLocalDir in children(of: local, inside: directory) where appLocalDir.lastPathComponent.hasPrefix("ForzaHorizon") {
                collect(appLocalDir, as: .logsAndDumps) { item, values in
                    guard values.isRegularFile == true else { return false }
                    let lower = item.lastPathComponent.lowercased()
                    return lower == "precrashreport.xml" || lower == "crashreport.xml" || item.pathExtension.lowercased() == "dmp"
                }
                collect(appLocalDir.appendingPathComponent("scratch/GraphicsCache"), as: .shaderCache)
                collect(appLocalDir.appendingPathComponent("scratch/LiveryCache"), as: .shaderCache)
            }

            // Additional Windows opt-in shader caches
            collect(local.appendingPathComponent("dxvk"), as: .shaderCache)
            let nvidia = local.appendingPathComponent("NVIDIA Corporation")
            for sub in ["DXCache", "GLCache", "NV_Cache"] {
                collect(nvidia.appendingPathComponent(sub), as: .shaderCache)
            }
        }

        if let steam {
            // Browser/download cache inside Steam
            collect(steam.appendingPathComponent("appcache/httpcache"), as: .browserCache)
            collect(steam.appendingPathComponent("depotcache"), as: .browserCache) { item, values in
                values.isRegularFile == true && item.pathExtension.lowercased() == "tmp"
            }
            // Logs & crash dumps inside Steam
            collect(steam.appendingPathComponent("logs"), as: .logsAndDumps) { item, values in
                let ext = item.pathExtension.lowercased()
                return values.isRegularFile == true && (ext == "txt" || ext == "log")
            }
            collect(steam.appendingPathComponent("dumps"), as: .logsAndDumps) { item, values in
                let ext = item.pathExtension.lowercased()
                return values.isRegularFile == true && (ext == "dmp" || ext == "txt" || ext == "mdmp")
            }
            // Opt-in Steam shader cache
            collect(steam.appendingPathComponent("steamapps/shadercache"), as: .shaderCache)
        }

        // Highball / VKD3D shader caches inside container
        collect(drive.appendingPathComponent("highball/shaders"), as: .shaderCache)
        collect(drive.appendingPathComponent("highball/roots"), as: .shaderCache)

        // Cell container launch logs (stored outside container in ~/Library/Logs/Cell/<id>)
        if let logsDirectory {
            collect(logsDirectory, inside: logsDirectory, as: .logsAndDumps) { item, values in
                values.isRegularFile == true && item.pathExtension.lowercased() == "log"
            }
        }

        // Opt-in MoltenVK caches scoped strictly to this container's executables and orphan metallibs
        if let moltenVKCacheDirectory {
            let stems = Set(appExecutableNames.map { $0.lowercased() }.filter { !$0.isEmpty && $0 != "steam.exe" })
            collect(moltenVKCacheDirectory, inside: moltenVKCacheDirectory, as: .shaderCache) { item, values in
                guard values.isRegularFile == true else { return false }
                let lower = item.lastPathComponent.lowercased()
                if item.pathExtension.lowercased() == "metallib" { return true }
                return stems.contains { lower.hasPrefix("\($0)-") }
            }
        }

        return Plan(candidates: candidates.sorted { $0.url.path < $1.url.path })
    }

    /// Move only the reviewed items. Don't follow links, clean active containers, or empty the macOS Trash.
    public static func moveToTrash(_ plan: Plan, in container: Container) throws -> Result {
        guard WineProcessScanner.sessionProcesses(of: container).allSatisfy(\.isServer) else {
            throw CleanupError.inUse
        }
        var allowedRoots = [container.directory, container.logsDirectory]
        if CellPaths.customHome == nil {
            allowedRoots.append(defaultMoltenVKCacheDirectory)
        }
        return moveReviewed(plan, allowedRoots: allowedRoots) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    static func moveReviewed(_ plan: Plan, directory: URL, move: (URL) throws -> Void) -> Result {
        moveReviewed(plan, allowedRoots: [directory], move: move)
    }

    static func moveReviewed(_ plan: Plan, allowedRoots: [URL], move: (URL) throws -> Void) -> Result {
        var result = Result()
        for item in plan.candidates {
            let url = URL(fileURLWithPath: item.url.path)
            guard allowedRoots.contains(where: { isLocal(url, inside: $0) }),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .isRegularFileKey]),
                  values.contentModificationDate == item.modification,
                  values.isDirectory == true || values.isRegularFile == true else {
                result.skipped += 1
                continue
            }
            do {
                try move(url)
                result.moved += 1
            } catch {
                result.skipped += 1
            }
        }
        return result
    }

    private static func normalizeSystemRoot(_ path: String) -> String {
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] {
            if path.hasPrefix(prefix) {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }

    static func canonicalPath(_ url: URL) -> String {
        normalizeSystemRoot(url.standardizedFileURL.path)
    }

    private static func isLocal(_ url: URL, inside directory: URL) -> Bool {
        let root = canonicalPath(directory)
        var cursor = URL(fileURLWithPath: canonicalPath(url))
        guard cursor.path.hasPrefix(root + "/") else { return false }
        while cursor.path != root {
            guard !FileOps.isSymlink(cursor) else { return false }
            cursor.deleteLastPathComponent()
        }
        return !FileOps.isSymlink(directory) &&
            normalizeSystemRoot(url.resolvingSymlinksInPath().standardizedFileURL.path).hasPrefix(
                normalizeSystemRoot(directory.resolvingSymlinksInPath().standardizedFileURL.path) + "/")
    }

    enum CleanupError: LocalizedError {
        case inUse
        var errorDescription: String? { "Quit the programs in this layer and wait for Wine to finish before cleaning." }
    }
}
