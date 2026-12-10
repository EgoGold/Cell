import Foundation

public struct SteamGame: Identifiable, Hashable, Sendable {
    public var id: String { appID }
    public var appID: String
    public var name: String
    public var installDirectory: URL
    public var libraryRoot: URL
    public var sizeOnDisk: Int64?
    public var isFullyInstalled: Bool
}

public struct SteamArtwork: Hashable, Sendable {
    public var portrait: URL?
    public var header: URL?
    public var hero: URL?
    public var logo: URL?
    public var icon: URL?
    public var best: URL? { portrait ?? header ?? hero }
}

/// Steam client inside a Windows container.
public enum SteamIntegration {
    /// The registry retains the prior account across some Wine restarts. Read the current session's
    /// login state before starting a game that immediately requires the Steam account.
    static func hasActiveLogin(in container: Container) -> Bool {
        guard let steam = steamDirectory(in: container),
              let log = LogAnalyzer.tail(of: steam.appendingPathComponent("logs/connection_log.txt"), bytes: 128_000) else { return false }
        return hasActiveLogin(in: log)
    }

    static func hasActiveLogin(in log: String) -> Bool {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            if line.contains("Client version:") || line.contains("Log session ended") || line.contains("LogOff()") { return false }
            if line.contains("[Logged On,") && line.contains("RecvMsgClientLogOnResponse() : processing complete") { return true }
        }
        return false
    }
    /// Redistributables, runtimes and tools that are not games.
    public static let ignoredAppIDs: Set<String> = ["228980", "1070560", "1391110", "1628350", "1493710", "2180100", "250820"]
    static let restoredManifestFileName = ".cell-steam-manifest.acf"

    public static func steamDirectory(in container: Container) -> URL? {
        for relative in ["Program Files (x86)/Steam", "Program Files/Steam"] {
            let dir = container.driveC.appendingPathComponent(relative, isDirectory: true)
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("steam.exe").path) { return dir }
        }
        return nil
    }

    public static func steamWindowsPath(in container: Container) -> String? {
        guard let dir = steamDirectory(in: container) else { return nil }
        return WinePathMapper(prefix: container.prefixURL).windowsPath(for: dir.appendingPathComponent("steam.exe"))
    }

    public static func isInstalled(in container: Container) -> Bool { steamDirectory(in: container) != nil }

    /// Steam stores these Library preferences locally for each signed-in account.
    static func lightenLibrary(steamDirectory: URL) {
        let accounts = steamDirectory.appendingPathComponent("userdata", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)) ?? []
        for account in folders where UInt64(account.lastPathComponent) != nil {
            let config = account.appendingPathComponent("config/localconfig.vdf")
            guard let original = try? String(contentsOf: config, encoding: .utf8),
                  let updated = VDFNode.settingValues(["LibraryLowBandwidthMode": "1", "LibraryLowPerfMode": "1"],
                                                     in: "UserLocalConfigStore", of: original),
                  updated != original else { continue }
            try? updated.write(to: config, atomically: true, encoding: .utf8)
        }
    }

    /// Disables Steam's startup Special Offers/News popup and Home store recommendations for each signed-in account.
    static func skipStartupAds(steamDirectory: URL) {
        let accounts = steamDirectory.appendingPathComponent("userdata", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)) ?? []
        for account in folders where UInt64(account.lastPathComponent) != nil {
            let config = account.appendingPathComponent("config/localconfig.vdf")
            guard let original = try? String(contentsOf: config, encoding: .utf8),
                  let updated = applyingSkipStartupAds(to: original),
                  updated != original else { continue }
            try? updated.write(to: config, atomically: true, encoding: .utf8)
        }
    }

    static func applyingSkipStartupAds(to localConfig: String) -> String? {
        guard let withHome = VDFNode.settingValues(
            [
                "ShowStoreContentOnHome": "0",
                "LibraryWhatsNewShowOnlyProductUpdates": "1",
            ],
            in: "UserLocalConfigStore",
            of: localConfig
        ) else { return nil }
        return VDFNode.settingValues(
            ["NotifyAvailableGames": "0"],
            in: ["UserLocalConfigStore", "news"],
            of: withHome,
            createLast: true
        ) ?? withHome
    }

    /// Steam reads launch options when the account loads. Apply Ranch's compatibility flags before starting
    /// Steam so the publisher launcher forwards them even when Play is clicked inside the client.
    static func prepareRanchLaunchOptions(steamDirectory: URL) {
        let accounts = steamDirectory.appendingPathComponent("userdata", isDirectory: true)
        for account in (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)) ?? []
            where UInt64(account.lastPathComponent) != nil {
            let config = account.appendingPathComponent("config/localconfig.vdf")
            guard let original = try? String(contentsOf: config, encoding: .utf8),
                  let updated = ranchLaunchOptions(in: original), updated != original else { continue }
            try? updated.write(to: config, atomically: true, encoding: .utf8)
        }
    }

    static func ranchLaunchOptions(in text: String) -> String? {
        let path = ["UserLocalConfigStore", "Software", "Valve", "Steam", "apps", "1119730"]
        let app = path.reduce(VDFNode.parse(text)) { $0?[$1] }
        let existing = app?["LaunchOptions"]?.string ?? ""
        let words = existing.lowercased().split(whereSeparator: \.isWhitespace)
        var additions = words.contains("-nocef") ? [] : ["-nocef"]
        if !words.contains(where: { ["-dx11", "-dx12", "-d3d11", "-d3d12", "-vulkan"].contains($0) }) {
            additions.insert("-dx11", at: 0)
        }
        guard !additions.isEmpty else { return text }
        let options = ([existing].filter { !$0.isEmpty } + additions).joined(separator: " ")
        return VDFNode.settingValues(["LaunchOptions": options], in: path, of: text, createLast: true)
    }

    /// Steam's Play button bypasses Cell's launch arguments. Install the startup workaround
    /// before the account reads its local configuration as well.
    static func prepareTrainSimWorldLaunchOptions(steamDirectory: URL) {
        let accounts = steamDirectory.appendingPathComponent("userdata", isDirectory: true)
        for account in (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)) ?? []
            where UInt64(account.lastPathComponent) != nil {
            let config = account.appendingPathComponent("config/localconfig.vdf")
            guard let original = try? String(contentsOf: config, encoding: .utf8),
                  let updated = trainSimWorldLaunchOptions(in: original), updated != original else { continue }
            try? updated.write(to: config, atomically: true, encoding: .utf8)
        }
    }

    static func trainSimWorldLaunchOptions(in text: String) -> String? {
        let path = ["UserLocalConfigStore", "Software", "Valve", "Steam", "apps", "2362300"]
        let app = path.reduce(VDFNode.parse(text)) { $0?[$1] }
        let existing = app?["LaunchOptions"]?.string ?? ""
        let words = existing.lowercased().split(whereSeparator: \.isWhitespace)
        var additions = ["-nosplash", "-norhithread"].filter { !words.contains(Substring($0)) }
        if !words.contains(where: { ["-dx11", "-dx12", "-d3d11", "-d3d12", "-vulkan"].contains($0) }) {
            additions.insert("-dx11", at: 0)
        }
        guard !additions.isEmpty else { return text }
        let options = ([existing].filter { !$0.isEmpty } + additions).joined(separator: " ")
        return VDFNode.settingValues(["LaunchOptions": options], in: path, of: text, createLast: true)
    }

    /// Steam loads each account's launch options before the Play button is available.
    static func prepareGTAEnhancedStoryMode(steamDirectory: URL) {
        let accounts = steamDirectory.appendingPathComponent("userdata", isDirectory: true)
        for account in (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)) ?? []
            where UInt64(account.lastPathComponent) != nil {
            let config = account.appendingPathComponent("config/localconfig.vdf")
            guard let original = try? String(contentsOf: config, encoding: .utf8),
                  let updated = gtaEnhancedStoryModeOptions(in: original), updated != original else { continue }
            try? updated.write(to: config, atomically: true, encoding: .utf8)
        }
    }

    static func gtaEnhancedStoryModeOptions(in text: String) -> String? {
        let path = ["UserLocalConfigStore", "Software", "Valve", "Steam", "apps", "3240220"]
        let existing = path.reduce(VDFNode.parse(text)) { $0?[$1] }?["LaunchOptions"]?.string ?? ""
        guard !existing.lowercased().split(whereSeparator: \.isWhitespace).contains("-nobattleye") else { return text }
        let options = existing.isEmpty ? "-nobattleye" : existing + " -nobattleye"
        return VDFNode.settingValues(["LaunchOptions": options], in: path, of: text, createLast: true)
    }

    /// Arguments for starting the Steam client under Wine on macOS.
    public static func clientArguments(settings: ContainerSettings, fixes: ResolvedFixes? = nil, silent: Bool) -> [String] {
        var arguments: [String] = []
        if silent { arguments.append("-silent") }
        if settings.steamStabilityMode {
            // Steam's web UI is drawn in-process through Cell's steamwebhelper launcher (SteamWebHelperWrapper);
            // Steam's own -cef-disable-gpu-compositing makes the window black, so it is not used. -noverifyfiles
            // keeps Steam from putting Valve's steamwebhelper.exe back at startup; the Chromium sandbox doesn't work in Wine.
            arguments += ["-no-cef-sandbox", "-noverifyfiles"]
        }
        if settings.steamSkipFriendsUI { arguments += ["-nochatui", "-nofriendsui"] }
        for argument in (fixes?.steamClientArguments ?? []) + settings.steamExtraArguments where !arguments.contains(argument) {
            arguments.append(argument)
        }
        return arguments
    }

    public static func libraryFolders(steamDirectory: URL, mapper: WinePathMapper) -> [URL] {
        var folders = [steamDirectory]
        let vdf = steamDirectory.appendingPathComponent("steamapps/libraryfolders.vdf")
        if let root = VDFNode.parse(contentsOf: vdf) {
            let container = root["libraryfolders"] ?? root
            for (_, value) in container.children {
                guard let path = value["path"]?.string ?? value.string,
                      let url = mapper.unixURL(forWindowsPath: path.replacingOccurrences(of: "\\\\", with: "\\")) else { continue }
                if !folders.contains(where: { $0.standardizedFileURL.path.lowercased() == url.standardizedFileURL.path.lowercased() }) {
                    folders.append(url)
                }
            }
        }
        return folders
    }

    public static func manifestDirectories(in container: Container) -> [URL] {
        guard let steam = steamDirectory(in: container) else { return [] }
        let mapper = WinePathMapper(prefix: container.prefixURL)
        return libraryFolders(steamDirectory: steam, mapper: mapper)
            .map { $0.appendingPathComponent("steamapps", isDirectory: true) }
    }

    public static func installedGames(in container: Container, includingPartial: Bool = false) -> [SteamGame] {
        var games: [SteamGame] = []
        for steamapps in manifestDirectories(in: container) {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: steamapps.path)) ?? []
            for file in files where file.hasPrefix("appmanifest_") && file.hasSuffix(".acf") {
                guard let root = VDFNode.parse(contentsOf: steamapps.appendingPathComponent(file)),
                      let state = root["AppState"] ?? root.children.first?.value,
                      let appID = state["appid"]?.string, let name = state["name"]?.string,
                      let installDir = state["installdir"]?.string else { continue }
                if ignoredAppIDs.contains(appID) || name.hasPrefix("Proton") || name.hasPrefix("Steam Linux Runtime")
                    || name.hasPrefix("Steamworks Common") { continue }
                let flags = Int(state["StateFlags"]?.string ?? "") ?? 0
                games.append(SteamGame(appID: appID, name: name,
                                       installDirectory: steamapps.appendingPathComponent("common").appendingPathComponent(installDir),
                                       libraryRoot: steamapps.deletingLastPathComponent(), sizeOnDisk: Int64(state["SizeOnDisk"]?.string ?? ""),
                                       isFullyInstalled: flags & 4 != 0))
            }
        }
        return games.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Restores Steam games put back from the macOS Trash when their `appmanifest_*.acf` is missing,
    /// using the backup manifest stored inside the folder or a valid game executable + App ID.
    public static func restorePutBackGames(in container: Container) {
        let fm = FileManager.default
        let manifestDirs = manifestDirectories(in: container)
        guard !manifestDirs.isEmpty else { return }

        var urlShortcuts: [String: String] = [:]
        var shortcutRoots = [
            container.driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs"),
            container.driveC.appendingPathComponent("users/Public/Desktop"),
        ]
        let users = container.driveC.appendingPathComponent("users")
        for user in (try? fm.contentsOfDirectory(atPath: users.path)) ?? [] {
            shortcutRoots.append(users.appendingPathComponent("\(user)/AppData/Roaming/Microsoft/Windows/Start Menu/Programs"))
            let desktop = users.appendingPathComponent("\(user)/Desktop")
            if (try? fm.destinationOfSymbolicLink(atPath: desktop.path)) == nil {
                shortcutRoots.append(desktop)
            }
        }
        for root in shortcutRoots {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in enumerator where file.pathExtension.lowercased() == "url" {
                if enumerator.level > 4 { enumerator.skipDescendants(); continue }
                guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for rawLine in content.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    let prefix = "url=steam://rungameid/"
                    guard line.lowercased().hasPrefix(prefix) else { continue }
                    let id = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !id.isEmpty, id.allSatisfy(\.isASCII), id.allSatisfy(\.isNumber) else { continue }
                    let nameKey = file.deletingPathExtension().lastPathComponent.lowercased()
                    if urlShortcuts[nameKey] == nil { urlShortcuts[nameKey] = id }
                    break
                }
            }
        }

        func isValidAppID(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber),
                  !ignoredAppIDs.contains(trimmed) else { return nil }
            return trimmed
        }

        func vdfEscaped(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }

        for steamapps in manifestDirs {
            let common = steamapps.appendingPathComponent("common", isDirectory: true)
            guard let commonDirs = try? fm.contentsOfDirectory(at: common, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }

            var existingInstallDirs = Set<String>()
            var existingAppIDs = Set<String>()
            for file in (try? fm.contentsOfDirectory(atPath: steamapps.path)) ?? []
                where file.hasPrefix("appmanifest_") && file.hasSuffix(".acf") {
                guard let root = VDFNode.parse(contentsOf: steamapps.appendingPathComponent(file)),
                      let state = root["AppState"] ?? root.children.first?.value else { continue }
                if let appID = state["appid"]?.string, !appID.isEmpty { existingAppIDs.insert(appID) }
                if let installDir = state["installdir"]?.string, !installDir.isEmpty { existingInstallDirs.insert(installDir.lowercased()) }
            }

            for dir in commonDirs where FileOps.isDirectory(dir) {
                let dirKey = dir.lastPathComponent.lowercased()
                let backup = dir.appendingPathComponent(restoredManifestFileName)
                if fm.fileExists(atPath: backup.path) {
                    if let root = VDFNode.parse(contentsOf: backup),
                       let state = root["AppState"] ?? root.children.first?.value,
                       let appID = isValidAppID(state["appid"]?.string) {
                        let dest = steamapps.appendingPathComponent("appmanifest_\(appID).acf")
                        if !fm.fileExists(atPath: dest.path) {
                            if (try? fm.moveItem(at: backup, to: dest)) == nil {
                                if (try? fm.copyItem(at: backup, to: dest)) != nil {
                                    try? fm.removeItem(at: backup)
                                }
                            }
                            existingAppIDs.insert(appID)
                            existingInstallDirs.insert(state["installdir"]?.string?.lowercased() ?? dirKey)
                        } else {
                            try? fm.removeItem(at: backup)
                        }
                    }
                    continue
                }

                guard !existingInstallDirs.contains(dirKey),
                      mainExecutable(in: dir, gameName: dir.lastPathComponent) != nil else { continue }

                let fromTxt = (try? String(contentsOf: dir.appendingPathComponent("steam_appid.txt"), encoding: .utf8))
                    .flatMap(isValidAppID)
                guard let appID = fromTxt ?? isValidAppID(urlShortcuts[dirKey]),
                      !existingAppIDs.contains(appID) else { continue }

                let dest = steamapps.appendingPathComponent("appmanifest_\(appID).acf")
                guard !fm.fileExists(atPath: dest.path) else { continue }

                var sizeOnDisk: Int64 = 0
                if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                    for case let file as URL in enumerator {
                        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        if values?.isRegularFile == true, let size = values?.fileSize {
                            sizeOnDisk += Int64(size)
                        }
                    }
                }

                let name = vdfEscaped(dir.lastPathComponent)
                let manifest = """
                "AppState"
                {
                \t"appid"\t\t"\(vdfEscaped(appID))"
                \t"Universe"\t\t"1"
                \t"name"\t\t"\(name)"
                \t"StateFlags"\t\t"4"
                \t"installdir"\t\t"\(name)"
                \t"SizeOnDisk"\t\t"\(sizeOnDisk)"
                }
                """
                if (try? manifest.write(to: dest, atomically: true, encoding: .utf8)) != nil {
                    existingAppIDs.insert(appID)
                    existingInstallDirs.insert(dirKey)
                }
            }
        }
    }

    public static func artwork(appID: String, in container: Container) -> SteamArtwork {
        guard let steam = steamDirectory(in: container) else { return SteamArtwork() }
        return artwork(appID: appID, steamDirectory: steam)
    }

    /// Finds artwork in both cache layouts: `librarycache/<appid>_header.jpg` (old) and
    /// `librarycache/<appid>/<hash>/library_600x900.jpg` (Steam 2024+).
    public static func artwork(appID: String, steamDirectory steam: URL) -> SteamArtwork {
        let fm = FileManager.default
        let cache = steam.appendingPathComponent("appcache/librarycache")
        let folder = cache.appendingPathComponent(appID, isDirectory: true)
        var files: [String: URL] = [:]
        var icon: URL?
        for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if FileOps.isDirectory(item) {
                for file in (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? [] {
                    files[file.lastPathComponent.lowercased()] = file
                }
            } else if item.pathExtension.lowercased() == "jpg", item.deletingPathExtension().lastPathComponent.count == 40 {
                icon = item
            } else {
                files[item.lastPathComponent.lowercased()] = item
            }
        }
        func pick(_ names: [String], legacy: [String]) -> URL? {
            names.compactMap { files[$0] }.first
                ?? legacy.map { cache.appendingPathComponent($0) }.first { fm.fileExists(atPath: $0.path) }
        }
        return SteamArtwork(
            portrait: pick(["library_600x900_2x.jpg", "library_600x900.jpg"], legacy: ["\(appID)_library_600x900_2x.jpg", "\(appID)_library_600x900.jpg"]),
            header: pick(["library_header_2x.jpg", "library_header.jpg", "header.jpg"], legacy: ["\(appID)_header.jpg"]),
            hero: pick(["library_hero.jpg"], legacy: ["\(appID)_library_hero.jpg"]),
            logo: pick(["logo.png"], legacy: ["\(appID)_logo.png"]),
            icon: icon ?? pick([], legacy: ["\(appID)_icon.jpg"]))
    }

    /// Picks the game's main executable inside its install folder.
    /// Whether a game folder carries Steam's API (steam_api.dll / steam_api64.dll, a few folders deep).
    public static func usesSteamworks(_ directory: URL) -> Bool {
        let fm = FileManager.default
        var queue: [(URL, Int)] = [(directory, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 200 {
            let (folder, depth) = queue.removeFirst()
            visited += 1
            for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
                let name = item.lastPathComponent.lowercased()
                if name == "steam_api.dll" || name == "steam_api64.dll" { return true }
                if depth < 4, FileOps.isDirectory(item) { queue.append((item, depth + 1)) }
            }
        }
        return false
    }

    public static func mainExecutable(in directory: URL, gameName: String) -> URL? {
        let fm = FileManager.default
        let skip = ["unitycrashhandler", "crashreport", "crashpad", "unins", "setup", "redist", "vcredist", "dxsetup",
                    "easyanticheat", "beservice", "battleye", "prereq", "dotnet", "cefprocess", "qtwebengine", "steamerrorreporter",
                    "installer", "uninstall", "update", "helper", "reporter", "unrealcefsubprocess", "epicwebhelper", "crs-"]
        let normalizedName = gameName.lowercased().filter { $0.isLetter || $0.isNumber }
        var best: (url: URL, score: Double)?
        var queue: [(URL, Int)] = [(directory, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 400 {
            let (dir, depth) = queue.removeFirst()
            visited += 1
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                let name = item.lastPathComponent.lowercased()
                if FileOps.isDirectory(item) {
                    if depth < 4, !["_commonredist", "commonredist", "redist", "directx", "support", "__installer", "engine", "jre", "mono", "monobleedingedge"].contains(name) {
                        queue.append((item, depth + 1))
                    }
                    continue
                }
                guard name.hasSuffix(".exe"), !skip.contains(where: { name.contains($0) }) else { continue }
                let base = item.deletingPathExtension().lastPathComponent.lowercased()
                let normalizedBase = base.filter { $0.isLetter || $0.isNumber }
                var score = 0.0
                if !normalizedName.isEmpty && (normalizedBase == normalizedName || normalizedName.hasPrefix(normalizedBase) || normalizedBase.hasPrefix(normalizedName)) { score += 50 }
                if dir.standardizedFileURL == directory.standardizedFileURL { score += 30 }
                if fm.fileExists(atPath: dir.appendingPathComponent("UnityPlayer.dll").path) { score += 25 }
                if FileOps.isDirectory(dir.appendingPathComponent("\(item.deletingPathExtension().lastPathComponent)_Data")) { score += 25 }
                if name.contains("-shipping") { score += 20 }
                if name.contains("launcher") { score -= 35 }
                if name.contains("server") || name.contains("editor") || name.contains("benchmark") || name.contains("config") { score -= 25 }
                let size = Double((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                score += log2(max(size, 1)) / 2
                score -= Double(depth) * 5
                if best == nil || score > best!.score { best = (item, score) }
            }
        }
        return best?.url
    }
}
