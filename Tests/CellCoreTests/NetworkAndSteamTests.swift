import XCTest
@testable import CellCore

final class SteamDisplaySettingsTests: XCTestCase {
    func testVSyncIsForAppsByDefaultAndGamesCanOptIn() {
        let container = Container(name: "Display policies")
        let steam = AppEntry(containerID: container.id, name: "Steam", kind: .steamClient, source: .startMenu)
        var game = AppEntry(containerID: container.id, name: "Game", kind: .steamGame, source: .steam, steamAppID: "123")
        var appEnvironment: [String: String] = [:]
        var gameEnvironment: [String: String] = [:]
        WineEnvironment.applyVerticalSync(for: steam, in: container, backend: .d3dmetal, program: "steam.exe", to: &appEnvironment)
        WineEnvironment.applyVerticalSync(for: game, in: container, backend: .d3dmetal, program: "game.exe", to: &gameEnvironment)
        XCTAssertEqual(appEnvironment["CELL_METAL_VSYNC"], "1")
        XCTAssertTrue(gameEnvironment.isEmpty)
        game.settings.verticalSync = true
        WineEnvironment.applyVerticalSync(for: game, in: container, backend: .dxvk, program: "game.exe", to: &gameEnvironment)
        XCTAssertEqual(gameEnvironment["CELL_DXVK_VSYNC"], "1")
        XCTAssertEqual(gameEnvironment["CELL_DXVK_VSYNC_PROGRAM"], "game.exe")
    }

    func testSteamPerformanceSwitchesLeaveScalingAlone() {
        var settings = ContainerSettings()
        settings.steamSmoothScrolling = false
        settings.steamSkipFriendsUI = true
        let flags = SteamWebHelperWrapper.flags(existing: "--in-process-gpu --use-angle=d3d11", settings: settings, vsync: true)
        XCTAssertEqual(flags, "--in-process-gpu --use-angle=d3d11 --disable-smooth-scrolling")
        XCTAssertTrue(SteamIntegration.clientArguments(settings: settings, silent: true).contains("-silent"))
        XCTAssertTrue(SteamIntegration.clientArguments(settings: settings, silent: true).contains("-nofriendsui"))

        let defaultFlags = SteamWebHelperWrapper.flags(existing: nil, settings: ContainerSettings(), vsync: true)
        XCTAssertEqual(defaultFlags, SteamWebHelperWrapper.defaultFlags)
        let tokens = Set(defaultFlags.split(separator: " ").map(String.init))
        XCTAssertTrue(tokens.contains("--in-process-gpu"))
        XCTAssertTrue(tokens.contains("--use-gl=angle"))
        XCTAssertTrue(tokens.contains("--use-angle=d3d11"))
        XCTAssertTrue(tokens.contains("--ui-disable-partial-swap"))
        XCTAssertFalse(tokens.contains("--disable-gpu"))
        XCTAssertFalse(tokens.contains("--disable-gpu-rasterization"))
        XCTAssertFalse(tokens.contains(where: { $0.hasPrefix("--disable-features=") }),
                       "must never pass --disable-features= or Chromium discards Steam's own disabled features list")

        XCTAssertEqual(
            SteamWebHelperWrapper.flags(existing: nil, settings: ContainerSettings(), vsync: true, hardwareAcceleration: false),
            SteamWebHelperWrapper.softwareFlags
        )
        XCTAssertEqual(
            SteamWebHelperWrapper.flags(existing: nil, settings: ContainerSettings(), vsync: false, hardwareAcceleration: false),
            SteamWebHelperWrapper.softwareFlags
        )
    }

    func testLightLibraryUpdatesOnlyTheVerifiedSteamSettings() throws {
        let original = """
        "UserLocalConfigStore"
        {
            // Preserve unrelated settings and comments.
            "LibraryLowPerfMode" "0"
            "nested" { "LibraryLowBandwidthMode" "0" }
        }
        """
        let values = ["LibraryLowBandwidthMode": "1", "LibraryLowPerfMode": "1"]
        let updated = try XCTUnwrap(VDFNode.settingValues(values, in: "UserLocalConfigStore", of: original))
        let store = try XCTUnwrap(VDFNode.parse(updated)?["UserLocalConfigStore"])
        XCTAssertEqual(store["LibraryLowPerfMode"]?.string, "1")
        XCTAssertEqual(store["LibraryLowBandwidthMode"]?.string, "1")
        XCTAssertEqual(store["nested"]?["LibraryLowBandwidthMode"]?.string, "0")
        XCTAssertTrue(updated.contains("// Preserve unrelated settings and comments."))
        XCTAssertEqual(VDFNode.settingValues(values, in: "UserLocalConfigStore", of: updated), updated)
    }
}

final class SteamLauncherDiagnosticsTests: XCTestCase {
    func testManagedDirectoryDiagnosticRequiresTheFatalEnumerationStack() {
        let stack = "System.IO.IOException\r\n  at System.IO.LongDirectory+<EnumerateFileSystemIterator>d__15.MoveNext () [0x00165]"
        let detect: (String) -> Bool = { text in
            LogAnalyzer.analyze(text: text, rules: LogAnalyzer.builtinRules, source: "Player.log")
                .contains(where: { $0.id == "unity.directory-startup" })
        }
        XCTAssertTrue(detect("[SceneFlow] [FATAL]   " + stack))
        XCTAssertFalse(detect("[Steamworks] [ERROR]   " + stack))
        XCTAssertFalse(detect("[SceneFlow] [FATAL]   System.IO.IOException\n  at System.IO.FileStream.Read ()"))
    }

    func testRecentPublisherHandoffFailureIsScopedAndRedacted() {
        let log = """
        [2026-11-15 16:48:53] Failed running GameID 1222670: ""steam2ea://launchgame/1222670?token=private"" (OS Error 0)
        [2026-11-15 16:48:54] Failed running GameID 3404470: "C:\\Games\\AnimalSpa.exe" (OS Error 8)
        """
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let since = date.date(from: "2026-11-15 16:48:52")!
        let finding = LogAnalyzer.steamLauncherFailure(in: log, appID: "1222670", since: since)
        XCTAssertEqual(finding?.title, "Steam could not open the EA app")
        XCTAssertNil(finding?.excerpt)
        XCTAssertNil(LogAnalyzer.steamLauncherFailure(in: log, appID: "3404470", since: since))
        XCTAssertNil(LogAnalyzer.steamLauncherFailure(in: log, appID: "1222670", since: since.addingTimeInterval(10)))
    }
}

/// Downloads from several servers at once.
final class MultiSourceDownloadTests: XCTestCase {
    private func payload(megabytes: Int, seed: UInt32 = 0x1234_5678) -> Data {
        var data = Data(count: megabytes * 1024 * 1024)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt32.self)
            var state = seed
            for index in words.indices {
                state = state &* 1_664_525 &+ 1_013_904_223
                words[index] = state
            }
        }
        return data
    }

    private func destination() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cell-ms-\(UUID().uuidString).bin")
    }

    private func mirror(_ server: RangeServer, connections: Int = 4) -> DownloadSource {
        DownloadSource(url: server.url, maxConnections: connections, isMirror: true)
    }

    func testEveryServerContributes() async throws {
        let data = payload(megabytes: 24)
        let first = try RangeServer(payload: data, chunkDelay: 20_000)
        let second = try RangeServer(payload: data, chunkDelay: 20_000)
        let manager = DownloadManager()
        manager.connectionsPerDownload = 8
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        let result = try await manager.download(sources: [DownloadSource(url: first.url), mirror(second)], to: target,
                                                title: "two servers", sha256: DownloadManagerTestsHelper.sha256(data))
        XCTAssertEqual(try Data(contentsOf: result), data)
        XCTAssertGreaterThan(first.bytesSent, 1024 * 1024, "the official server sent part of the file")
        XCTAssertGreaterThan(second.bytesSent, 1024 * 1024, "the mirror sent part of the file")
    }

    func testFastServerDoesMostOfTheWork() async throws {
        let data = payload(megabytes: 32)
        let slow = try RangeServer(payload: data, chunkDelay: 60_000)   // ~1 MB/s per connection
        let fast = try RangeServer(payload: data, chunkDelay: 500)      // ~100 MB/s per connection
        let manager = DownloadManager()
        manager.connectionsPerDownload = 8
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        let started = Date()
        let result = try await manager.download(sources: [DownloadSource(url: slow.url), mirror(fast, connections: 8)], to: target,
                                                title: "slow and fast", sha256: DownloadManagerTestsHelper.sha256(data))
        XCTAssertEqual(try Data(contentsOf: result), data)
        XCTAssertGreaterThan(fast.bytesSent, slow.bytesSent * 3, "the fast server should carry most of the file")
        XCTAssertLessThan(Date().timeIntervalSince(started), 25, "the slow server must not hold the download back")
    }

    func testMirrorWithAnotherFileIsIgnored() async throws {
        let data = payload(megabytes: 8)
        let official = try RangeServer(payload: data, chunkDelay: 300)
        let wrong = try RangeServer(payload: payload(megabytes: 9, seed: 99))
        let manager = DownloadManager()
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        let result = try await manager.download(sources: [DownloadSource(url: official.url), mirror(wrong)], to: target,
                                                title: "size check", sha256: DownloadManagerTestsHelper.sha256(data))
        XCTAssertEqual(try Data(contentsOf: result), data)
        XCTAssertLessThanOrEqual(wrong.bytesSent, 1, "a server with a different file only answers the 1-byte probe")
    }

    func testCorruptMirrorFallsBackToTheOfficialServer() async throws {
        let data = payload(megabytes: 6)
        let official = try RangeServer(payload: data, chunkDelay: 3000)
        let bad = try RangeServer(payload: data)
        bad.corrupt = true
        let manager = DownloadManager()
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        let result = try await manager.download(sources: [DownloadSource(url: official.url), mirror(bad, connections: 8)], to: target,
                                                title: "corrupt mirror", sha256: DownloadManagerTestsHelper.sha256(data))
        XCTAssertEqual(try Data(contentsOf: result), data, "the checksum catches the mirror and the official server finishes the job")
        XCTAssertGreaterThan(bad.bytesSent, 0)
    }

    func testRateLimitedServerIsRested() async throws {
        let data = payload(megabytes: 8)
        let limited = try RangeServer(payload: data)
        limited.rateLimit = true
        let good = try RangeServer(payload: data, chunkDelay: 300)
        let manager = DownloadManager()
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        let result = try await manager.download(sources: [DownloadSource(url: limited.url), DownloadSource(url: good.url)], to: target,
                                                title: "429", sha256: DownloadManagerTestsHelper.sha256(data))
        XCTAssertEqual(try Data(contentsOf: result), data)
        XCTAssertLessThanOrEqual(limited.bytesSent, 1, "only the 1-byte probe got through")
    }

    func testMirrorsNeedAChecksum() async throws {
        let data = payload(megabytes: 4)
        let official = try RangeServer(payload: data)
        let unverified = try RangeServer(payload: data)
        let manager = DownloadManager()
        let target = destination()
        defer { try? FileManager.default.removeItem(at: target) }
        _ = try await manager.download(sources: [DownloadSource(url: official.url), mirror(unverified)], to: target, title: "no checksum")
        XCTAssertEqual(unverified.rangeRequests, 0, "without a checksum a mirror is never asked")
        XCTAssertEqual(manager.snapshots().first?.sources.count, 1)
    }

    func testGitHubMirrorsNeedAChecksum() async {
        let url = URL(string: "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz")!
        let asset = DownloadMirrors.GitHubAsset(url)
        XCTAssertEqual(asset?.owner, "3Shain")
        XCTAssertEqual(asset?.tag, "v0.80")
        XCTAssertEqual(asset?.name, "dxmt-v0.80-builtin.tar.gz")
        XCTAssertNil(DownloadMirrors.GitHubAsset(URL(string: "https://github.com/3Shain/dxmt")!))

        let plan = await DownloadMirrors.plan(for: url, sha256: String(repeating: "a", count: 64))
        XCTAssertEqual(plan.sources.first?.url, url, "the official server stays first")
        XCTAssertEqual(plan.sources.filter(\.isMirror).count, DownloadMirrors.githubProxies.count)
        XCTAssertTrue(plan.sources.filter(\.isMirror).allSatisfy { $0.url.absoluteString.hasSuffix(url.absoluteString) })

        let other = await DownloadMirrors.plan(for: URL(string: "https://example.com/file.zip")!, sha256: nil)
        XCTAssertEqual(other.sources.count, 1)

        let steam = await DownloadMirrors.plan(for: URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!, sha256: nil)
        XCTAssertGreaterThan(steam.sources.count, 3, "every Valve CDN serves the Steam installer")
        XCTAssertEqual(steam.sources.first?.url.host, "cdn.cloudflare.steamstatic.com")
        XCTAssertFalse(steam.sources.contains(where: \.isMirror))
    }
}

/// Steam: update pre-download, download settings, the web helper launcher.
final class SteamClientTests: XCTestCase {
    func testSteamStoreProxyUsesActiveTunnelAndRespectsManualRouting() throws {
        let shadowrocket = ["com.liguangming.Shadowrocket"]
        XCTAssertNil(SteamWebHelperWrapper.storeProxyArgument(vpnBundleIDs: [], flags: "", manualHosts: []))
        XCTAssertNil(SteamWebHelperWrapper.storeProxyArgument(vpnBundleIDs: shadowrocket, flags: "--no-proxy-server", manualHosts: []))
        let argument = try XCTUnwrap(SteamWebHelperWrapper.storeProxyArgument(
            vpnBundleIDs: shadowrocket, flags: "", manualHosts: ["store.steampowered.com"]))
        let encoded = try XCTUnwrap(argument.split(separator: ",").last)
        let data = try XCTUnwrap(Data(base64Encoded: String(encoded)))
        let script = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(script.contains("if (host === \"store.steampowered.com\") return \"DIRECT\";"))
        XCTAssertTrue(script.contains("dnsDomainIs(host, \".steamstatic.com\")"))
        XCTAssertTrue(script.contains("dnsResolve(host)"))
        XCTAssertTrue(script.contains("\"DIRECT; SOCKS5 127.0.0.1:1082; PROXY 127.0.0.1:1082\""))
        XCTAssertTrue(script.contains("\"SOCKS5 127.0.0.1:1082; DIRECT; PROXY 127.0.0.1:1082\""))
    }

    func testActiveLoginBelongsToCurrentSteamSession() {
        let loggedIn = "[Logged On, 4, 2] RecvMsgClientLogOnResponse() : processing complete"
        XCTAssertTrue(SteamIntegration.hasActiveLogin(in: "Client version: 1\n\(loggedIn)\n"))
        XCTAssertFalse(SteamIntegration.hasActiveLogin(in: "\(loggedIn)\nLogOff()\n"))
        XCTAssertFalse(SteamIntegration.hasActiveLogin(in: "\(loggedIn)\nClient version: 1\n"))
    }

    func testSteamStoreProbeHandlesSplitHeadersAndSmallResponses() {
        let host = "store.steampowered.com"
        func probe(_ reply: String, complete: Bool = false) -> Bool? {
            SteamNetworkOptimizer.probeHTTPResponse(Data(reply.utf8), host: host, minimumBody: 32_768, complete: complete)
        }
        XCTAssertNil(probe("HTTP/1.1 20"))
        XCTAssertNil(probe("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabc"))
        XCTAssertEqual(probe("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabc", complete: true), false)
        XCTAssertEqual(probe("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef"), true)
        XCTAssertEqual(probe("HTTP/1.1 302 Found\r\nLocation: /\r\n\r\n"), true)
        XCTAssertEqual(probe("HTTP/1.1 403 Forbidden\r\n\r\n"), false)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cell-steam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testManifestParsing() throws {
        let text = """
        "win64"
        {
        \t"version"\t\t"1792618285"
        \t"tenfoot_images_all"
        \t{
        \t\t"file"\t\t"tenfoot_images_all.zip.86419c7a56c12dd107b5e0d46f50c8a9b121f3cc"
        \t\t"size"\t\t"6582204"
        \t\t"sha2"\t\t"990676bc29d01736477c6b571b5048258a6156284ef242503112fc68567cbf01"
        \t\t"zipvz"\t\t"tenfoot_images_all.zip.vz.193cb8c4eb4446698ea2c0a9e8c4e6b6a623dac7_5572671"
        \t\t"sha2vz"\t\t"E1FEE3BEFFA9D08A415A35DDC7D3141AF6C44269C67E67AA0A3EEA6E56889BD7"
        \t}
        \t"steam_win64"
        \t{
        \t\t"file"\t\t"steam_win64.zip.4c1f"
        \t\t"size"\t\t"2902336"
        \t\t"zipvz"\t\t"steam_win64.zip.vz.e9430db5afee3e3932b6948af15ad0c4b4f19255_2166823"
        \t\t"sha2vz"\t\t"aa"
        \t\t"IsBootstrapperPackage"\t\t"1"
        \t\t"steamchina"
        \t\t{
        \t\t\t"file"\t\t"steam_win64_steamchina.zip.a645"
        \t\t\t"size"\t\t"2644089"
        \t\t}
        \t}
        \t"strings_en_all"
        \t{
        \t\t"file"\t\t"strings_en_all.zip.e716a67d7fa91ba70490a6417e25d45c5435e393"
        \t\t"size"\t\t"114150"
        \t\t"sha2"\t\t"0c56193fac4fa518eaaac0dc66ecd21a3cee510ece85594b6c308f8d31ee98a3"
        \t}
        }
        """
        let manifest = try XCTUnwrap(SteamClientUpdater.parseManifest(text, name: "steam_client_win64"))
        XCTAssertEqual(manifest.version, "1792618285")
        XCTAssertEqual(manifest.packages.count, 3)
        XCTAssertEqual(manifest.packages[1].fileName, "steam_win64_steamrow.zip.vz.e9430db5afee3e3932b6948af15ad0c4b4f19255_2166823",
                       "realm packages are stored with the global realm's name")
        XCTAssertEqual(manifest.packages[0].fileName, "tenfoot_images_all.zip.vz.193cb8c4eb4446698ea2c0a9e8c4e6b6a623dac7_5572671",
                       "the compressed file is what Steam downloads")
        XCTAssertEqual(manifest.packages[0].size, 5_572_671)
        XCTAssertEqual(manifest.packages[0].sha256, "e1fee3beffa9d08a415a35ddc7d3141af6c44269c67e67aa0a3eea6e56889bd7")
        XCTAssertEqual(manifest.packages[2].fileName, "strings_en_all.zip.e716a67d7fa91ba70490a6417e25d45c5435e393")
        XCTAssertEqual(manifest.packages[2].size, 114_150)
    }

    func testFreshInstallsNeedBothManifests() throws {
        let steam = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: steam) }
        XCTAssertEqual(SteamClientUpdater.manifestNames(steamDirectory: steam), ["steam_client_win32", "steam_client_win64"])
        try FileManager.default.createDirectory(at: steam.appendingPathComponent("package"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: steam.appendingPathComponent("package/steam_client_win64.installed").path, contents: Data())
        XCTAssertEqual(SteamClientUpdater.manifestNames(steamDirectory: steam), ["steam_client_win64"])
    }

    func testDownloadSettingsAreMergedIntoSteamDevCfg() throws {
        let steam = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: steam) }
        let file = steam.appendingPathComponent("steam_dev.cfg")
        try "@ShaderBackgroundProcessingThreads 4\r\n@nClientDownloadEnableHTTP2PlatformWindows 1\r\n@csecCSRequestProcessorTimeOut 60\r\n".write(to: file, atomically: true, encoding: .utf8)
        SteamClientUpdater.applyDownloadSettings(steamDirectory: steam)
        SteamClientUpdater.applyDownloadSettings(steamDirectory: steam)
        let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines, [
            "@ShaderBackgroundProcessingThreads 4",
            "@nClientDownloadEnableHTTP2PlatformWindows 0",
            "@bDisableDualStackDownloads 1",
            "@nClientEnableIPv6ForHTTPPlatformWindows 0",
            "@fDownloadRateImprovementToAddAnotherConnection 1.15",
            "@cCSClientMaxNumSocketsPerHost 8",
            "@csecCSRequestProcessorTimeOut 15",
            "@cMaxContentServersToRequest 20",
            "@bRefreshDownloadSourcesFrequently 1",
        ])
    }

    func testOnlyValidUpdateHostListsAreShared() throws {
        let fresh = try temporaryDirectory(), expired = try temporaryDirectory(), valid = try temporaryDirectory()
        defer { for url in [fresh, expired, valid] { try? FileManager.default.removeItem(at: url) } }
        func hosts(validUntil: Int) -> String {
            "\"\"\n{\n\t\"serverlist\"\n\t{\n\t}\n\t\"ClientInfo\"\n\t{\n\t\t\"valid_until\"\t\t\"\(validUntil)\"\n\t}\n}\n"
        }
        let now = Int(Date().timeIntervalSince1970)
        try hosts(validUntil: now - 10).write(to: expired.appendingPathComponent("update_hosts_cached.vdf"), atomically: true, encoding: .utf8)
        try hosts(validUntil: now + 3600).write(to: valid.appendingPathComponent("update_hosts_cached.vdf"), atomically: true, encoding: .utf8)
        SteamClientUpdater.shareUpdateHosts(to: fresh, from: [expired, valid])
        let copied = try String(contentsOf: fresh.appendingPathComponent("update_hosts_cached.vdf"), encoding: .utf8)
        XCTAssertTrue(copied.contains("\(now + 3600)"))
    }

    func testWebHelperLauncherIsAWindowsProgram() {
        let image = SteamWebHelperWrapper.image
        XCTAssertEqual(image.count, SteamWebHelperWrapper.size)
        XCTAssertEqual(Array(image.prefix(2)), Array("MZ".utf8))
        let peOffset = Int(image[0x3C]) | Int(image[0x3D]) << 8
        XCTAssertEqual(Array(image[peOffset..<(peOffset + 4)]), [0x50, 0x45, 0, 0], "PE signature")
        XCTAssertEqual(Int(image[peOffset + 4]) | Int(image[peOffset + 5]) << 8, 0x8664, "x86-64")
        XCTAssertTrue(FileOps.fileContains(writeTemporary(image), token: "CELL_WEBHELPER_FLAGS", includeUTF16: true))
    }

    private func writeTemporary(_ data: Data) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wrapper-\(UUID().uuidString).exe")
        try? data.write(to: url)
        return url
    }

    func testWebHelperLauncherInstallsSurvivesUpdatesAndUninstalls() throws {
        let steam = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: steam) }
        let folder = steam.appendingPathComponent("bin/cef/cef.win64", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let helper = folder.appendingPathComponent("steamwebhelper.exe")
        let real = folder.appendingPathComponent("steamwebhelper_real.exe")
        let valve = Data(repeating: 0x41, count: 120_000)
        try valve.write(to: helper)

        XCTAssertTrue(SteamWebHelperWrapper.install(steamDirectory: steam))
        XCTAssertTrue(SteamWebHelperWrapper.isWrapper(helper))
        XCTAssertEqual(FileOps.fileSize(helper), 120_000, "padded to the original size so Steam's size check passes")
        XCTAssertEqual(try Data(contentsOf: real), valve)
        XCTAssertTrue(SteamWebHelperWrapper.isInstalled(steamDirectory: steam))
        XCTAssertTrue(SteamWebHelperWrapper.install(steamDirectory: steam), "installing twice changes nothing")
        XCTAssertEqual(try Data(contentsOf: real), valve)

        // A Steam update puts a new Valve binary in place.
        let updated = Data(repeating: 0x42, count: 130_000)
        try updated.write(to: helper)
        XCTAssertFalse(SteamWebHelperWrapper.isInstalled(steamDirectory: steam))
        XCTAssertTrue(SteamWebHelperWrapper.install(steamDirectory: steam))
        XCTAssertEqual(try Data(contentsOf: real), updated, "the new version becomes the real one")
        XCTAssertEqual(FileOps.fileSize(helper), 130_000)

        SteamWebHelperWrapper.uninstall(steamDirectory: steam)
        XCTAssertEqual(try Data(contentsOf: helper), updated)
        XCTAssertFalse(FileOps.exists(real))
    }

    func testClientArgumentsDoNotForceSoftwareCompositing() {
        let arguments = SteamIntegration.clientArguments(settings: ContainerSettings(), silent: false)
        XCTAssertFalse(arguments.contains("-cef-disable-gpu-compositing"), "it turns Steam's window black under Wine")
        XCTAssertTrue(arguments.contains("-noverifyfiles"))
        XCTAssertTrue(arguments.contains("-no-cef-sandbox"))
    }
}

/// Firewall list and network parsers.
final class NetworkParsingTests: XCTestCase {
    func testFirewallListParsing() {
        let output = """
        Total number of apps = 3

        1 : /Applications/Spotify.app
                     (Allow incoming connections)

        2 : /Users/me/Library/Application Support/Cell/Runtimes/wine-11/wine/bin/wineserver
                     (Block incoming connections)

        3 : /Users/me/Library/Application Support/Cell/Runtimes/wine-11/wine/bin/wine
                     (Allow incoming connections)
        """
        let apps = FirewallHelper.parseAppList(output)
        XCTAssertEqual(apps.count, 3)
        XCTAssertEqual(apps["/Applications/Spotify.app"], true)
        XCTAssertEqual(apps["/Users/me/Library/Application Support/Cell/Runtimes/wine-11/wine/bin/wineserver"], false)
        XCTAssertEqual(apps["/Users/me/Library/Application Support/Cell/Runtimes/wine-11/wine/bin/wine"], true)
    }

    func testConnectedVPNIsNamed() {
        let output = """
        Available network connection services in the current set (*=enabled):
        * (Connected)      DBA32149-26D1-4D6D-9043-B225B46465A0 VPN (com.liguangming.Shadowrocket) "Shadowrocket"                   [VPN:com.liguangming.Shadowrocket]
        * (Disconnected)   11111111-26D1-4D6D-9043-B225B46465A0 VPN (com.wireguard.macos) "Work"                   [VPN:com.wireguard.macos]
        """
        let services = NetworkDiagnostics.parseServiceList(output)
        XCTAssertEqual(services.count, 1)
        XCTAssertEqual(services.first?.name, "Shadowrocket")
        XCTAssertEqual(services.first?.bundleIdentifier, "com.liguangming.Shadowrocket")
        XCTAssertTrue(NetworkDiagnostics.isTunnel("utun4"))
        XCTAssertTrue(NetworkDiagnostics.isPhysical("en0"))
        XCTAssertFalse(NetworkDiagnostics.isPhysical("bridge100"))
    }

    func testStunMappedAddress() {
        // Binding success response with XOR-MAPPED-ADDRESS 112.8.52.224:4513.
        var packet: [UInt8] = [0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42] + [UInt8](repeating: 7, count: 12)
        let port = UInt16(4513) ^ 0x2112
        let address: [UInt8] = [112, 8, 52, 224]
        let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
        packet += [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, UInt8(port >> 8), UInt8(port & 0xFF)]
        packet += (0..<4).map { address[$0] ^ cookie[$0] }
        let mapped = NetworkDiagnostics.mappedAddress(in: packet)
        XCTAssertEqual(mapped?.address, "112.8.52.224")
        XCTAssertEqual(mapped?.port, 4513)
    }

    func testDNSAnswerParsing() {
        // Response for stun.miwifi.com with one CNAME-free A record 111.206.174.2.
        var packet: [UInt8] = [0xAB, 0xCD, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]
        for label in ["stun", "miwifi", "com"] { packet.append(UInt8(label.count)); packet += Array(label.utf8) }
        packet += [0x00, 0x00, 0x01, 0x00, 0x01]
        packet += [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 111, 206, 174, 2]
        let address = NetworkDiagnostics.firstARecord(packet)
        XCTAssertEqual(address.map { String(cString: inet_ntoa($0)) }, "111.206.174.2")
    }

    func testVerdicts() {
        let nothing = NetworkDiagnostics.PathResult(replies: [], plainUDPWorks: false, nat: nil)
        let direct = NetworkDiagnostics.PathResult(replies: [("stun.miwifi.com", "112.8.52.224:4513")], plainUDPWorks: true, nat: .moderate)
        let vpn = NetworkDiagnostics.VPN(name: "Shadowrocket", bundleIdentifier: "com.liguangming.Shadowrocket", interface: "utun4")
        let blocked = NetworkDiagnostics.Report(vpn: vpn, physicalInterface: "en0", games: nothing, direct: direct)
        guard case .vpnBlocksUDP(.moderate) = blocked.verdict else { return XCTFail("\(blocked.verdict)") }
        let fine = NetworkDiagnostics.Report(vpn: nil, physicalInterface: "en0", games: direct, direct: nil)
        guard case .good(.moderate) = fine.verdict else { return XCTFail("\(fine.verdict)") }
        let dead = NetworkDiagnostics.Report(vpn: nil, physicalInterface: "en0", games: nothing, direct: nil)
        guard case .udpBlocked = dead.verdict else { return XCTFail("\(dead.verdict)") }
    }

}

/// Round 3: engines, running programs, uninstalling, language, Steam's game log.
final class RoundThreeTests: XCTestCase {
    func testDXMTNeedsAMatchingWine() {
        let dxmt = GraphicsComponent(kind: .dxmt, version: "0.80", origin: "test", has32Bit: false)
        let wine10 = WineRuntime(id: "sik", name: "Sikarugir", version: "10.0", origin: .imported, originDescription: "/tmp/sik")
        let wine11 = WineRuntime(id: "gcenx", name: "Gcenx", version: "11.21", origin: .catalog, originDescription: "/tmp/g")
        XCTAssertFalse(dxmt.isCompatible(with: wine10), "DXMT 0.80 crashes games on Wine 10")
        XCTAssertTrue(dxmt.isCompatible(with: wine11))
        XCTAssertFalse(GraphicsComponent(kind: .dxmt, version: "bundled", origin: "test", has32Bit: false).isCompatible(with: wine10))
        XCTAssertTrue(GraphicsComponent(kind: .d3dmetal, version: "2.1", origin: "test", has32Bit: false).isCompatible(with: wine10))
    }

    func testWindowsProgramIsFoundInWineArguments() {
        XCTAssertEqual(WineProcessScanner.windowsExecutable(in: ["/x/lib/wine/x86_64-unix/wine", "C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\PEAK.exe", "-force-d3d11"]),
                       "C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\PEAK.exe")
        XCTAssertEqual(WineProcessScanner.windowsExecutable(in: ["C:\\Program Files (x86)\\Steam\\steam.exe -no-cef-sandbox"]),
                       "C:\\Program Files (x86)\\Steam\\steam.exe")
        XCTAssertNil(WineProcessScanner.windowsExecutable(in: ["/usr/bin/zsh", "-c", "echo"]))
        let drive = "/layer/prefix/drive_c"
        XCTAssertEqual(WineProcessScanner.windowsExecutable(in: [drive + "/Program Files (x86)/Steam/steam.exe"], driveC: drive),
                       "C:\\Program Files (x86)\\Steam\\steam.exe")
        XCTAssertNil(WineProcessScanner.windowsExecutable(in: [drive + "-other/steam.exe"], driveC: drive))
    }

    func testRunningProgramsMatchTheirLibraryEntries() {
        let container = UUID()
        var steam = AppEntry(containerID: container, name: "Steam", kind: .steamClient, source: .startMenu)
        steam.windowsPath = "C:\\Program Files (x86)\\Steam\\steam.exe"
        var peak = AppEntry(containerID: container, name: "PEAK", kind: .steamGame, source: .steam, steamAppID: "3527290")
        peak.windowsPath = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\PEAK.exe"
        var other = AppEntry(containerID: UUID(), name: "PEAK elsewhere", kind: .steamGame, source: .steam, steamAppID: "3527290")
        other.windowsPath = peak.windowsPath
        let processes = [
            WineProcess(pid: 10, containerID: container, executable: "C:\\Program Files (x86)\\Steam\\steam.exe"),
            WineProcess(pid: 11, containerID: container, executable: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\PEAK.exe"),
        ]
        let running = WineProcessScanner.runningApps(processes, apps: [steam, peak, other])
        XCTAssertEqual(running[steam.id], [10])
        XCTAssertEqual(running[peak.id], [11])
        XCTAssertNil(running[other.id], "the same path in another container is another program")
    }

    func testSteamGameLogCrashesAreFound() {
        let log = """
        [2026-11-08 13:52:18] AppID 3527290 adding PID 1720 as a tracked process ""C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\PEAK.exe""
        [2026-11-08 13:52:19] AppID 3527290 adding PID 1732 as a tracked process ""C:\\Program Files (x86)\\Steam\\steamapps\\common\\PEAK\\UnityCrashHandler64.exe" --attach 1720 38014"
        [2026-11-08 13:52:24] AppID 3527290 no longer tracking PID 1732, exit code 0
        [2026-11-08 13:52:24] AppID 3527290 no longer tracking PID 1720, exit code -1073741819
        [2026-11-08 13:49:47] AppID 1943950 adding PID 1444 as a tracked process ""C:\\Games\\Backrooms.exe""
        [2026-11-08 13:50:35] AppID 1943950 no longer tracking PID 1444, exit code 0
        [2026-11-08 14:00:00] AppID 42 adding PID 7 as a tracked process ""C:\\Games\\Long.exe""
        [2026-11-08 14:10:00] AppID 42 no longer tracking PID 7, exit code 1
        [2026-11-08 14:20:00] AppID 1267540 adding PID 9 as a tracked process ""C:\\Games\\WRC9.exe""
        [2026-11-08 14:20:12] AppID 1267540 no longer tracking PID 9, exit code 1
        """
        XCTAssertEqual(Launcher.earlySteamGameCrashes(in: log), ["3527290"], "only early, failing crash exits count")
    }

    func testUninstallHelpers() throws {
        XCTAssertEqual(CellServices.executablePath(in: "\"C:\\Games\\X\\unins000.exe\" /SILENT"), "C:\\Games\\X\\unins000.exe")
        XCTAssertEqual(CellServices.executablePath(in: "C:\\Games\\X\\game.exe,0"), "C:\\Games\\X\\game.exe")
        XCTAssertEqual(CellServices.normalizedFolder("C:/Games/X/"), "c:\\games\\x")

        // Path checks only: nothing is read or written.
        let container = Container(name: "Test", platform: .windows)
        let driveC = container.driveC
        XCTAssertTrue(CellServices.isSafeToTrash(driveC.appendingPathComponent("Games/X"), container: container))
        XCTAssertTrue(CellServices.isSafeToTrash(driveC.appendingPathComponent("Program Files/Tool"), container: container))
        XCTAssertFalse(CellServices.isSafeToTrash(driveC.appendingPathComponent("Program Files"), container: container))
        XCTAssertFalse(CellServices.isSafeToTrash(driveC.appendingPathComponent("windows/system32"), container: container))
        XCTAssertFalse(CellServices.isSafeToTrash(driveC.appendingPathComponent("Program Files (x86)/Steam"), container: container))
        XCTAssertFalse(CellServices.isSafeToTrash(driveC.appendingPathComponent("Program Files (x86)/Steam/steamapps/common/PEAK"), container: container))
    }

    func testLanguageSplitKeepsDisplayAndTypingApart() {
        XCTAssertEqual(LanguageResolver.resolve(.english).language, .english)
        XCTAssertEqual(LanguageResolver.textLanguage(for: .japanese).language, .japanese, "a CJK display language types itself")
        let runtime = WineRuntime(id: "w", name: "w", version: "11.21", origin: .catalog, originDescription: "/tmp/w")
        var container = Container(name: "Lang", platform: .windows)
        container.settings.language = .english
        let env = WineEnvironment.build(container: container, runtime: runtime, flavorRoot: runtime.wineRoot, backend: nil,
                                        fixes: nil, app: nil, dllOverrides: [:])
        XCTAssertNil(env["LC_ALL"], "LC_ALL would override the split")
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")
        XCTAssertEqual(env["LC_MESSAGES"], "en_US.UTF-8")
        XCTAssertNotNil(env["LC_CTYPE"])
    }

    func testOlderLauncherIsUpgradedWithoutLosingValvesProgram() throws {
        let steam = FileManager.default.temporaryDirectory.appendingPathComponent("cell-wrapper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: steam) }
        let folder = steam.appendingPathComponent("bin/cef/cef.win64")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let valve = Data(repeating: 0x56, count: 90_000)
        try valve.write(to: folder.appendingPathComponent("steamwebhelper_real.exe"))
        // An older launcher: different code, same marker.
        var old = Data("MZ".utf8) + Data(repeating: 0, count: 200) + SteamWebHelperWrapper.marker
        old.append(Data(count: 90_000 - old.count))
        try old.write(to: folder.appendingPathComponent("steamwebhelper.exe"))
        XCTAssertTrue(SteamWebHelperWrapper.isWrapper(folder.appendingPathComponent("steamwebhelper.exe")))
        XCTAssertFalse(SteamWebHelperWrapper.isInstalled(steamDirectory: steam))
        XCTAssertTrue(SteamWebHelperWrapper.install(steamDirectory: steam))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("steamwebhelper_real.exe")), valve, "Valve's program is kept")
        XCTAssertTrue(SteamWebHelperWrapper.isInstalled(steamDirectory: steam))
    }

    func testStoreBlocksMissingRouteUntilReplacement() throws {
        let host = "store.steampowered.com"
        var rules = HostRewrites()
        let blocked = try rules.storeRules([:], enabled: true)
        XCTAssertTrue(try HostRewrites.renderedContents(for: rules, autoRules: blocked).contains(host + "\t0.0.0.0"))
        XCTAssertTrue(HostRewrites.renderedWindowsHosts(existing: "", merged: blocked).contains("0.0.0.0\t" + host))
        XCTAssertEqual(try rules.storeRules([host: "192.0.2.1"], enabled: true)[host], "192.0.2.1")
        XCTAssertNil(try rules.storeRules([:], enabled: false)[host])
        rules.rules[host] = "192.0.2.2"
        XCTAssertNil(try rules.storeRules([:], enabled: true)[host])
    }

    func testHostRewritesPreserveManualRulesAgainstAutoScan() throws {
        var rewrites = HostRewrites()
        rewrites.rules = ["Store.Steampowered.com.": "1.2.3.4", "example.com": "5.6.7.8"]
        XCTAssertEqual(SteamNetworkOptimizer.conflictingManualHosts(in: rewrites), ["store.steampowered.com"])

        let merged = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: ["store.steampowered.com": "9.9.9.9", "steamcommunity.com": "23.201.4.12"])
        XCTAssertTrue(merged.contains("store.steampowered.com\t1.2.3.4\n"), "manual rule must never be overwritten")
        XCTAssertFalse(merged.contains("9.9.9.9"))
        XCTAssertTrue(merged.contains("steamcommunity.com\t23.201.4.12\n"), "non-conflicting auto rule is added")

        let manualOnly = try HostRewrites.renderedContents(for: rewrites, autoRules: [:])
        XCTAssertFalse(manualOnly.contains("steamcommunity.com"), "clearing autoRules removes auto entries")
        XCTAssertTrue(manualOnly.contains("store.steampowered.com\t1.2.3.4\n"))

        let settingsDecoded = try JSONDecoder().decode(ContainerSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(settingsDecoded.steamAutoBestHost)
        XCTAssertTrue(settingsDecoded.steamScanBeforeLaunch)
        XCTAssertTrue(settingsDecoded.steamRealtimeAutoSwitch)
        XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 200 OK\r\nContent-Length: 0", for: "store.steampowered.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 302 Found\r\nLocation: /", for: "login.steampowered.com"))
        XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 403 Forbidden\r\n", for: "store.steampowered.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 403 Forbidden\r\n", for: "store.akamai.steamstatic.com"))
        XCTAssertEqual(SteamNetworkOptimizer.probePath(for: "api.steampowered.com"), "/ISteamWebAPIUtil/GetServerInfo/v1/")
        XCTAssertEqual(SteamNetworkOptimizer.probePath(for: "store.steampowered.com"), "/")
        XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 200 OK\r\n", for: "api.steampowered.com"))
        XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/2 404 \r\n", for: "api.steampowered.com"))
        XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 502 Bad Gateway\r\n", for: "store.akamai.steamstatic.com"))
        XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("garbage", for: "store.steampowered.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isNetworkServiceArguments([
            "steamwebhelper_real.exe", "--type=utility", "--utility-sub-type=network.mojom.NetworkService"
        ]))
        XCTAssertFalse(SteamNetworkOptimizer.isNetworkServiceArguments([
            "steamwebhelper_real.exe", "--type=renderer", "--lang=en-US"
        ]))
        XCTAssertFalse(SteamNetworkOptimizer.isNetworkServiceArguments([
            "steamwebhelper.exe", "-nocrashdialog", "-uimode=7"
        ]))
        let now = Date()
        XCTAssertTrue(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"], lastRecycledAt: nil, now: now
        ))
        XCTAssertFalse(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["api.steampowered.com", "help.steampowered.com"], lastRecycledAt: nil, now: now
        ))
        XCTAssertFalse(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"], lastRecycledAt: now.addingTimeInterval(-30), now: now
        ))
        XCTAssertTrue(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["steamcommunity.com"], lastRecycledAt: now.addingTimeInterval(-120), now: now
        ))
        XCTAssertFalse(SteamNetworkOptimizer.shouldPreferSystemRouteFirst(for: "store.steampowered.com", vpnActive: true))
        XCTAssertTrue(SteamNetworkOptimizer.shouldPreferSystemRouteFirst(for: "steamcommunity.com", vpnActive: true))
        XCTAssertFalse(SteamNetworkOptimizer.shouldPreferSystemRouteFirst(for: "api.steampowered.com", vpnActive: true))
        XCTAssertFalse(SteamNetworkOptimizer.shouldPreferSystemRouteFirst(for: "store.steampowered.com", vpnActive: false))
        XCTAssertFalse(SteamNetworkOptimizer.allowDirectPhysicalProbe(for: "steamcommunity.com", vpnActive: true))
        XCTAssertTrue(SteamNetworkOptimizer.allowDirectPhysicalProbe(for: "steamcommunity.com", vpnActive: false))
        XCTAssertTrue(SteamNetworkOptimizer.allowDirectPhysicalProbe(for: "store.steampowered.com", vpnActive: true))
        let renderedHosts = HostRewrites.renderedWindowsHosts(
            existing: "# 127.0.0.1 localhost\r\n",
            merged: ["store.steampowered.com": "23.35.102.114,2.21.165.187", "alias.example": "target.example"]
        )
        XCTAssertTrue(renderedHosts.contains("23.35.102.114\tstore.steampowered.com"))
        XCTAssertTrue(renderedHosts.contains("2.21.165.187\tstore.steampowered.com"))
        XCTAssertFalse(renderedHosts.contains("alias.example"))

        let directRendered = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: ["store.steampowered.com": "9.9.9.9", "steamcommunity.com": "23.45.136.230", "help.steampowered.com": "184.50.180.79,2.21.165.187"],
            directHosts: ["store.steampowered.com", "help.steampowered.com"],
            directInterface: "en0"
        )
        XCTAssertTrue(directRendered.contains("#direct-if\ten0\n"))
        XCTAssertFalse(directRendered.contains("#direct-steam-http"))
        XCTAssertTrue(directRendered.contains("help.steampowered.com\t184.50.180.79,2.21.165.187\tdirect\n"))
        XCTAssertTrue(directRendered.contains("steamcommunity.com\t23.45.136.230\n"))
        XCTAssertFalse(directRendered.contains("store.steampowered.com\t1.2.3.4\tdirect"), "manual rules must not be tagged direct")

        let directHTTPRendered = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: ["st.dl.eccdnx.com": "120.220.38.67,36.163.72.168"],
            directHosts: ["st.dl.eccdnx.com"],
            directInterface: "en0",
            directSteamHTTP: true
        )
        XCTAssertTrue(directHTTPRendered.contains("#direct-if\ten0\n"))
        XCTAssertTrue(directHTTPRendered.contains("#direct-steam-http\t1\n"))
        XCTAssertTrue(directHTTPRendered.contains("st.dl.eccdnx.com\t120.220.38.67,36.163.72.168\tdirect\n"))

        let noActiveDirectHTTP = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: ["steamcommunity.com": "23.45.136.230"],
            directHosts: ["st.dl.eccdnx.com"],
            directInterface: "en0",
            directSteamHTTP: true
        )
        XCTAssertFalse(noActiveDirectHTTP.contains("#direct-steam-http"))

        for cdn in SteamNetworkOptimizer.httpDownloadCDNHosts {
            XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains(cdn), "\(cdn) must be in managedHosts")
            XCTAssertTrue(SteamNetworkOptimizer.isHTTPDownloadCDNHost(cdn.uppercased()))
        }
        XCTAssertFalse(SteamNetworkOptimizer.isHTTPDownloadCDNHost("store.steampowered.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isFakeIPv4("198.18.2.199"))
        XCTAssertTrue(SteamNetworkOptimizer.isFakeIPv4("198.19.0.1"))
        XCTAssertFalse(SteamNetworkOptimizer.isFakeIPv4("36.137.30.182"))
        XCTAssertFalse(SteamNetworkOptimizer.isFakeIPv4("192.168.1.1"))
        for cdnHost in ["st.dl.eccdnx.com", "dl.steam.clngaa.com"] {
            XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 200 OK\r\n", for: cdnHost))
            XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 302 Moved Temporarily\r\n", for: cdnHost))
            XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 403 Forbidden\r\n", for: cdnHost))
            XCTAssertTrue(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 404 Not Found\r\n", for: cdnHost))
            XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 502 Bad Gateway\r\n", for: cdnHost))
            XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("HTTP/1.1 503 Service Unavailable\r\n", for: cdnHost))
            XCTAssertFalse(SteamNetworkOptimizer.isAcceptableHTTPStatusLine("garbage", for: cdnHost))
        }

        let stateDecoded = try JSONDecoder().decode(ContainerState.self, from: Data("{}".utf8))
        XCTAssertTrue(stateDecoded.steamAutoHostRules.isEmpty)
        XCTAssertTrue(stateDecoded.steamAutoHostDirectHosts.isEmpty)
        XCTAssertNil(stateDecoded.steamAutoHostScannedAt)

        XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains("store.fastly.steamstatic.com"))
        XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains("clientconfig.akamai.steamstatic.com"))
        XCTAssertFalse(SteamNetworkOptimizer.managedHosts.contains("cloud.steampowered.com"))
        XCTAssertFalse(SteamNetworkOptimizer.managedHosts.contains("steamusercontent.com"))
        XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains("store.cloudflare.steamstatic.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isUsablePublicIPv4("23.201.4.12"))
        XCTAssertFalse(SteamNetworkOptimizer.isUsablePublicIPv4("127.0.0.1"))
        XCTAssertFalse(SteamNetworkOptimizer.isUsablePublicIPv4("198.18.0.5"))
        XCTAssertFalse(SteamNetworkOptimizer.isUsablePublicIPv4("10.0.0.1"))
        XCTAssertFalse(SteamNetworkOptimizer.isUsablePublicIPv4("192.168.1.1"))
        XCTAssertEqual(Array(SteamNetworkOptimizer.tlsClientHello(serverName: "store.steampowered.com").prefix(2)), [0x16, 0x03])

        XCTAssertTrue(WebView2.downloadCDNHosts.contains("msedge.f.tlu.dl.delivery.mp.microsoft.com"))
        let cdnMerged = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: ["store.steampowered.com": "9.9.9.9", "msedge.f.tlu.dl.delivery.mp.microsoft.com": "58.58.78.90"])
        XCTAssertTrue(cdnMerged.contains("store.steampowered.com\t1.2.3.4\n"))
        XCTAssertTrue(cdnMerged.contains("msedge.f.tlu.dl.delivery.mp.microsoft.com\t58.58.78.90\n"))
    }

    func testLegacyContainerStateDefaultsToNoInitializedRuntimes() throws {
        let json = Data(#"{"activeRuntimeID":"wine-10"}"#.utf8)
        let state = try JSONDecoder().decode(ContainerState.self, from: json)
        XCTAssertEqual(state.activeRuntimeID, "wine-10")
        XCTAssertEqual(state.initializedRuntimeIDs, [])
    }

    func testBuiltinGamePluginsValidateCleanly() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Plugins", isDirectory: true)
        let expected = [
            "shawarma-legend.cell", "endless-legend.cell", "supermarket-simulator.cell",
            "cafemart-simulator.cell", "cooking-simulator-2.cell", "subwaysim-2.cell",
            "islands-of-insight.cell", "planet-coaster.cell", "raft.cell",
            "happys-humble-burger-farm.cell", "powerwash-simulator.cell", "zusi-3.cell",
            "train-sim-world-3.cell", "train-sim-world-4.cell", "ranch-simulator.cell", "thief-simulator.cell",
            "pc-building-simulator.cell", "wrc-9.cell", "transport-fever-2.cell",
            "epic-games-launcher.cell", "unreal-engine.cell", "grand-theft-auto-v-enhanced.cell",
            "rockstar-games-launcher.cell",
        ]
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("memory-leak-guard.cell").path))
        var loaded: [InstalledPlugin] = []
        for folderName in expected {
            let dir = root.appendingPathComponent(folderName, isDirectory: true)
            let manifest = try PluginManager.loadManifest(in: dir)
            loaded.append(InstalledPlugin(manifest: manifest, directory: dir, isBuiltin: true))
        }
        let gta = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "3240220"))
        XCTAssertEqual(gta.requiresSystemText, true)
        XCTAssertEqual(gta.preferBackends, [.d3dmetal])
        XCTAssertEqual(gta.steamLaunchArguments, ["-nobattleye"])
        XCTAssertTrue(gta.steamCompatibilityLaunchers.contains("Rockstar-Games-Launcher.exe"))
        XCTAssertTrue(gta.steamCompatibilityLaunchers.contains("LauncherPatcher.exe"))
        XCTAssertTrue(gta.steamCompatibilityLaunchers.contains("Launcher.exe"))

        let rglMatch = FixResolver.resolve(
            plugins: loaded,
            context: .init(
                executableName: "LauncherPatcher.exe",
                executablePath: #"C:\Program Files\Rockstar Games\Launcher\LauncherPatcher.exe"#
            )
        )
        XCTAssertTrue(rglMatch.plugins.contains { $0.id == "dev.cell.app.rockstar-games-launcher" })

        let nonRgl = FixResolver.resolve(
            plugins: loaded,
            context: .init(
                executableName: "Launcher.exe",
                executablePath: #"C:\Games\Other\Launcher.exe"#
            )
        )
        XCTAssertFalse(nonRgl.plugins.contains { $0.id == "dev.cell.app.rockstar-games-launcher" })
        let shawarma = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "3036080"))
        XCTAssertEqual(shawarma.preferBackends, [.dxmt])
        XCTAssertEqual(shawarma.avoidBackends, [.d3dmetal])
        let raft = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "648800"))
        XCTAssertEqual(raft.cursorCapture, .confinement)
        XCTAssertEqual(raft.lockWindowWhenCaptured, false)
        XCTAssertEqual(raft.mouseWarp, .force)
        XCTAssertEqual(raft.recoverInputOnFocus, true)
        let powerwash = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1290000"))
        XCTAssertEqual(powerwash.mouseWarp, .enable)
        XCTAssertEqual(powerwash.cursorCapture, .confinement)
        let cooking2 = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "2455360"))
        XCTAssertEqual(cooking2.cursorCapture, .confinement)
        XCTAssertEqual(cooking2.mouseWarp, .force)
        XCTAssertEqual(cooking2.recoverInputOnFocus, true)
        let ranch = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1119730"))
        XCTAssertEqual(ranch.preferBackends, [.d3dmetal, .dxmt])
        XCTAssertEqual(ranch.highResolution, false)
        XCTAssertEqual(ranch.nativeResolution, false)
        let thief = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "704850"))
        XCTAssertEqual(thief.preferBackends, [.dxmt, .d3dmetal])
        XCTAssertEqual(thief.highResolution, false)
        XCTAssertEqual(thief.nativeResolution, false)
        let pcbs = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "621060"))
        XCTAssertEqual(pcbs.preferBackends, [.dxmt, .d3dmetal])
        XCTAssertEqual(pcbs.highResolution, false)
        XCTAssertEqual(pcbs.nativeResolution, false)
        let wrc9 = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1267540"))
        XCTAssertEqual(wrc9.preferBackends, [.dxmt])
        XCTAssertEqual(wrc9.avoidBackends, [.d3dmetal])
        XCTAssertEqual(wrc9.dllOverrides["nvapi64"], "")
        XCTAssertNil(wrc9.dllOverrides["d3d12"])
        XCTAssertEqual(wrc9.highResolution, true)
        XCTAssertEqual(wrc9.nativeResolution, true)
        let tf2 = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1066780"))
        XCTAssertEqual(tf2.dllOverrides["GFSDK_Aftermath_Lib.x64"], "native")
        XCTAssertEqual(tf2.cursorCapture, .confinement)
        XCTAssertEqual(tf2.recoverInputOnFocus, true)
        XCTAssertFalse(loaded.contains { $0.manifest.id == "dev.cell.memory-leak-guard" })
        let subway = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "2707070"))
        XCTAssertEqual(subway.preferBackends, [.d3dmetal, .dxvk])
        XCTAssertEqual(subway.avoidBackends, [.dxmt])
        XCTAssertEqual(subway.highResolution, false)
        XCTAssertEqual(subway.nativeResolution, false)
        let zusi = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1040730"))
        XCTAssertEqual(zusi.requiresSystemText, true)
        XCTAssertEqual(zusi.enginePreference, ["crossover"])
        let trainSimWorld3 = FixResolver.resolve(plugins: loaded, context: .init(steamAppID: "1944790"))
        XCTAssertEqual(trainSimWorld3.enginePreference, ["crossover"])
        XCTAssertEqual(trainSimWorld3.preferBackends, [.d3dmetal, .dxmt])
        XCTAssertEqual(trainSimWorld3.highResolution, false)
        XCTAssertEqual(trainSimWorld3.nativeResolution, false)
        XCTAssertEqual(trainSimWorld3.windowsVersion, .win10)
        let trainExecutable = FixResolver.resolve(plugins: loaded, context: .init(executableName: "TS2Prototype-Win64-Shipping.exe"))
        XCTAssertEqual(trainExecutable.enginePreference, ["crossover"])
        var epicAnalysis = AppAnalysis(architecture: .x64)
        epicAnalysis.engine = .unreal
        for tsw4Context in [
            MatchContext(steamAppID: "2362300"),
            MatchContext(executableName: "TrainSimWorld.exe", analysis: epicAnalysis)
        ] {
            let tsw4 = FixResolver.resolve(plugins: loaded, context: tsw4Context)
            XCTAssertEqual(tsw4.preferBackends, [.dxmt, .d3dmetal])
            XCTAssertEqual(tsw4.highResolution, false)
            XCTAssertEqual(tsw4.nativeResolution, false)
            XCTAssertEqual(tsw4.startFullscreen, false)
            XCTAssertEqual(tsw4.cursorCapture, .confinement)
            XCTAssertEqual(tsw4.lockWindowWhenCaptured, false)
            XCTAssertEqual(tsw4.mouseWarp, .enable)
            XCTAssertEqual(tsw4.recoverInputOnFocus, true)
            XCTAssertEqual(tsw4.dllOverrides["nvapi64"], "")
            XCTAssertTrue(tsw4.arguments.contains("-norhithread"))
            XCTAssertTrue(tsw4.arguments.contains("-nosplash"))
        }
        let epic = FixResolver.resolve(plugins: loaded, context: .init(executableName: "EpicGamesLauncher.exe", analysis: epicAnalysis))
        XCTAssertEqual(epic.scrollMode, .smooth)
        XCTAssertEqual(epic.preferBackends, [.dxmt, .dxvk])
    }

    func testBackgroundProcessesAllowCompatibilityEngineSwitch() {
        let background = ["MicrosoftEdgeUpdate.exe", "MicrosoftEdgeUpdateCore.exe", "MicrosoftEdgeUpdateBroker.exe",
                          "MicrosoftEdgeUpdateOnDemand.exe", "cell-webview-bridge.exe", "cell-game-hotkey.exe", "EABackgroundService.exe"]
        let containerID = UUID()
        for name in background {
            let process = WineProcess(pid: 1, containerID: containerID, executable: "C:\\Program Files\\\(name)")
            XCTAssertFalse(Launcher.blocksCompatibilityEngineSwitch(process), name)
        }
        let game = WineProcess(pid: 2, containerID: containerID, executable: #"C:\Games\PowerWashSimulator.exe"#)
        XCTAssertTrue(Launcher.blocksCompatibilityEngineSwitch(game))
    }

    func testVisualCppRuntimesRequireVersionedDLLs() throws {
        let container = Container(name: "Visual C++ detection")
        XCTAssertFalse(CellServices.hasVisualCppRuntimes(container))
        XCTAssertFalse(CellServices.visualCppNeedsInstall(container))

        let fm = FileManager.default
        let system32 = container.driveC.appendingPathComponent("windows/system32")
        let syswow64 = container.driveC.appendingPathComponent("windows/syswow64")
        defer { try? fm.removeItem(at: container.directory) }
        try fm.createDirectory(at: system32, withIntermediateDirectories: true)
        try fm.createDirectory(at: syswow64, withIntermediateDirectories: true)
        let hive = container.prefixURL.appendingPathComponent("system.reg")
        try "WINE REGISTRY Version 2\n".write(to: hive, atomically: true, encoding: .utf8)
        XCTAssertFalse(CellServices.hasVisualCppRuntimes(container))
        XCTAssertTrue(CellServices.visualCppNeedsInstall(container))
        XCTAssertFalse(WebView2.hasVisualCpp("x64", in: container))

        let x64 = PEFixture.make(imports: [], withVersion: true)
        let x86 = PEFixture.make(machine: 0x014C, imports: [], withVersion: true)
        for name in CellServices.visualCppFiles {
            try x64.write(to: system32.appendingPathComponent(name))
            try x86.write(to: syswow64.appendingPathComponent(name))
        }
        try x64.write(to: system32.appendingPathComponent("vcruntime140_1.dll"))
        XCTAssertTrue(CellServices.hasVisualCppRuntimes(container))
        XCTAssertFalse(CellServices.visualCppNeedsInstall(container))
        XCTAssertTrue(WebView2.hasVisualCpp("x64", in: container))
        XCTAssertTrue(WebView2.hasVisualCpp("x86", in: container))

        try PEFixture.make(machine: 0x014C, imports: []).write(to: syswow64.appendingPathComponent("msvcp140.dll"))
        XCTAssertFalse(CellServices.hasVisualCppRuntimes(container))
        XCTAssertTrue(CellServices.visualCppNeedsInstall(container))
        XCTAssertTrue(WebView2.hasVisualCpp("x64", in: container))
        XCTAssertFalse(WebView2.hasVisualCpp("x86", in: container))
    }

    func testSteamHostScanProgressSkipsManualHosts() async {
        let manual = Dictionary(uniqueKeysWithValues: SteamNetworkOptimizer.managedHosts.map { ($0, "1.2.3.4") })
        let progress: @Sendable (Int, Int, String, Int) -> Void = { _, _, host, _ in
            XCTFail("Manually mapped host should never be scanned: \(host)")
        }
        let result = await SteamNetworkOptimizer.scanBestHosts(excluding: manual, timeout: 2.5, progress: progress)
        XCTAssertEqual(result.skippedManualHosts, SteamNetworkOptimizer.managedHosts.sorted())
        XCTAssertTrue(result.bestRules.isEmpty)
        XCTAssertTrue(result.unreachableHosts.isEmpty)
    }

    func testRestorePutBackSteamGamesRecoversManifestsWithoutEmptyLeftovers() throws {
        let fm = FileManager.default
        let container = Container(name: "SteamRestoreTest-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: container.directory) }
        let steam = container.driveC.appendingPathComponent("Program Files (x86)/Steam")
        let steamapps = steam.appendingPathComponent("steamapps")
        let common = steamapps.appendingPathComponent("common")
        try fm.createDirectory(at: common, withIntermediateDirectories: true)
        try Data("MZ".utf8).write(to: steam.appendingPathComponent("steam.exe"))

        // Case A: backed-up manifest inside put-back game directory.
        let backedUpDir = common.appendingPathComponent("BackedUpGame")
        try fm.createDirectory(at: backedUpDir, withIntermediateDirectories: true)
        let backupManifest = """
        "AppState"
        {
        \t"appid"\t\t"12345"
        \t"Universe"\t\t"1"
        \t"name"\t\t"Backed Up Game"
        \t"StateFlags"\t\t"4"
        \t"installdir"\t\t"BackedUpGame"
        }
        """
        try backupManifest.write(to: backedUpDir.appendingPathComponent(".cell-steam-manifest.acf"), atomically: true, encoding: .utf8)

        // Case B: already put back without backup, has exe + steam_appid.txt (e.g. Iron Lung).
        let putBackDir = common.appendingPathComponent("PutBackGame")
        try fm.createDirectory(at: putBackDir, withIntermediateDirectories: true)
        try PEFixture.make(imports: []).write(to: putBackDir.appendingPathComponent("PutBackGame.exe"))
        try "1846170\n".write(to: putBackDir.appendingPathComponent("steam_appid.txt"), atomically: true, encoding: .utf8)

        // Leftover folder with steam_appid.txt but NO executable must NOT be resurrected.
        let leftoverDir = common.appendingPathComponent("LeftoverGame")
        try fm.createDirectory(at: leftoverDir, withIntermediateDirectories: true)
        try "999999\n".write(to: leftoverDir.appendingPathComponent("steam_appid.txt"), atomically: true, encoding: .utf8)

        SteamIntegration.restorePutBackGames(in: container)

        let restoredA = steamapps.appendingPathComponent("appmanifest_12345.acf")
        let restoredB = steamapps.appendingPathComponent("appmanifest_1846170.acf")
        let ignoredC = steamapps.appendingPathComponent("appmanifest_999999.acf")
        XCTAssertTrue(fm.fileExists(atPath: restoredA.path))
        XCTAssertFalse(fm.fileExists(atPath: backedUpDir.appendingPathComponent(".cell-steam-manifest.acf").path))
        XCTAssertTrue(fm.fileExists(atPath: restoredB.path))
        XCTAssertFalse(fm.fileExists(atPath: ignoredC.path))
        let games = SteamIntegration.installedGames(in: container)
        XCTAssertEqual(Set(games.map(\SteamGame.appID)), ["12345", "1846170"])
    }

    func testDiscoverAppsPrunesUninstalledDriveCAppsAndSkipsUninstallers() throws {
        let fm = FileManager.default
        let services = CellServices()
        let container = try services.library.createContainer(name: "PruneTest-\(UUID().uuidString)")
        defer { try? services.library.deleteContainer(container) }
        try fm.createDirectory(at: container.driveC.appendingPathComponent("windows/system32"), withIntermediateDirectories: true)
        try "WINE REGISTRY Version 2\n".write(to: container.prefixURL.appendingPathComponent("system.reg"), atomically: true, encoding: .utf8)
        try "WINE REGISTRY Version 2\n".write(to: container.prefixURL.appendingPathComponent("user.reg"), atomically: true, encoding: .utf8)

        // Create an installed uninstaller shortcut (卸载Foo.lnk -> uninst.exe) + missing C:\ app + existing Z:\ app.
        let uninstDir = container.driveC.appendingPathComponent("Program Files (x86)/ACLOS")
        try fm.createDirectory(at: uninstDir, withIntermediateDirectories: true)
        try PEFixture.make(imports: []).write(to: uninstDir.appendingPathComponent("uninst.exe"))
        let startPrograms = container.driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs")
        try fm.createDirectory(at: startPrograms, withIntermediateDirectories: true)
        var lnkData = Data(count: 76)
        lnkData[0] = 0x4C
        let lnkFlags: UInt32 = 0x2 // HasLinkInfo
        for i in 0..<4 { lnkData[20 + i] = UInt8((lnkFlags >> (8 * UInt32(i))) & 0xFF) }
        let targetBytes = Array(#"C:\Program Files (x86)\ACLOS\uninst.exe"#.utf8) + [0]
        let hdrSize = 28
        let infoSize = hdrSize + targetBytes.count
        var info = Data(count: hdrSize)
        func put32(_ value: UInt32, _ off: Int) { for i in 0..<4 { info[off + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) } }
        put32(UInt32(infoSize), 0); put32(UInt32(hdrSize), 4); put32(1, 8); put32(UInt32(hdrSize), 16)
        info.append(contentsOf: targetBytes)
        lnkData.append(info)
        try lnkData.write(to: startPrograms.appendingPathComponent("卸载无畏契约.lnk"))

        var missingApp = AppEntry(containerID: container.id, name: "Missing App", kind: .windowsExecutable, source: .startMenu,
                                  windowsPath: #"C:\Program Files (x86)\Gone\gone.exe"#)
        missingApp.id = UUID()
        let externalDir = fm.temporaryDirectory.appendingPathComponent("cell-ext-\(UUID().uuidString)")
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: externalDir) }
        let externalExe = externalDir.appendingPathComponent("tool.exe")
        try PEFixture.make(imports: []).write(to: externalExe)
        let externalApp = AppEntry(containerID: container.id, name: "External App", kind: .windowsExecutable, source: .manual,
                                   windowsPath: "Z:" + externalExe.path.replacingOccurrences(of: "/", with: "\\"))
        try services.library.save(missingApp)
        try services.library.save(externalApp)

        XCTAssertEqual(services.uninstallPlan(for: missingApp).method, .removeEntry)
        XCTAssertEqual(services.uninstallPlan(for: missingApp).explanation, "Removes this app from Cell.")

        _ = try services.discoverApps(in: container)
        let remaining = services.library.apps(in: container.id)
        XCTAssertFalse(remaining.contains { $0.id == missingApp.id }, "Deleted C:\\ app must be pruned")
        XCTAssertFalse(remaining.contains { $0.name.contains("卸载") || $0.windowsPath?.hasSuffix("uninst.exe") == true }, "Uninstallers must be skipped")
        XCTAssertTrue(remaining.contains { $0.id == externalApp.id }, "Z:\\ external app must stay")
    }

    func testMaltesePluginEnablesTransparentWindowOverlay() {
        let services = CellServices()
        let container = Container(name: "Maltese test")
        var game = AppEntry(containerID: container.id, name: "Maltese's Fluffy Onsen", kind: .steamGame,
                            source: .steam,
                            windowsPath: #"C:\Program Files (x86)\Steam\steamapps\common\Animal Spa\AnimalSpa.exe"#,
                            steamAppID: "3404470")
        game.analysis = AppAnalysis(architecture: .x64)
        let fixes = services.planner.fixes(for: game, container: container)
        XCTAssertEqual(fixes.environment["CELL_TRANSPARENT_WINDOW"], "1")
        XCTAssertEqual(fixes.environment["CELL_TRANSPARENT_PROGRAM"], "animalspa.exe")
        XCTAssertEqual(fixes.startFullscreen, false)
        XCTAssertEqual(fixes.preferBorderlessFullscreen, false)
    }

    func testWebView2DownloadCDNOverridesPreserveManualRules() throws {
        XCTAssertTrue(WebView2.downloadCDNHosts.contains("msedge.f.tlu.dl.delivery.mp.microsoft.com"))
        var rewrites = HostRewrites()
        rewrites.rules = ["msedge.b.tlu.dl.delivery.mp.microsoft.com": "9.9.9.9"]
        let rendered = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: [
                "msedge.f.tlu.dl.delivery.mp.microsoft.com": "58.58.78.90",
                "msedge.b.tlu.dl.delivery.mp.microsoft.com": "1.2.3.4",
            ])
        XCTAssertTrue(rendered.contains("msedge.f.tlu.dl.delivery.mp.microsoft.com\t58.58.78.90\n"))
        XCTAssertTrue(rendered.contains("msedge.b.tlu.dl.delivery.mp.microsoft.com\t9.9.9.9\n"))
        XCTAssertFalse(rendered.contains("1.2.3.4"))
    }

    func testInitialSteamHostSetupDetection() {
        var emptyState = ContainerState()
        XCTAssertTrue(SteamNetworkOptimizer.isInitialHostSetup(state: emptyState, manualRules: [:]))

        emptyState.steamAutoHostRules["store.steampowered.com"] = "23.35.102.114"
        XCTAssertFalse(SteamNetworkOptimizer.isInitialHostSetup(state: emptyState, manualRules: [:]))

        // A manual rule for the only configured auto host means unmanaged hosts are still uninitialized.
        XCTAssertTrue(SteamNetworkOptimizer.isInitialHostSetup(
            state: emptyState,
            manualRules: ["store.steampowered.com": "1.2.3.4"]
        ))
    }

    func testHostRewriteHistoryAndPermanentPromotion() {
        var state = ContainerState()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let sessionStart = base.addingTimeInterval(-300)

        // Old (>2 hours) entry for another host and entries before session start must be pruned.
        state.steamHostRewriteHistory["old.example.com"] = [base.addingTimeInterval(-3 * 3600)]
        state.steamHostRewriteHistory["store.steampowered.com"] = [
            base.addingTimeInterval(-3 * 3600),
            sessionStart.addingTimeInterval(-60),
        ]

        // 1st trigger within the continuous 2-hour session does NOT promote yet.
        let first = SteamNetworkOptimizer.recordHostRewrite(
            host: "Store.Steampowered.com",
            at: base,
            sessionStartedAt: sessionStart,
            in: &state
        )
        XCTAssertEqual(first.recentCount, 1)
        XCTAssertFalse(first.promotedToPermanent)
        XCTAssertTrue(state.steamPermanentWatchHosts.isEmpty)
        XCTAssertNil(state.steamHostRewriteHistory["old.example.com"])

        // 2nd trigger within 2 hours in the same continuous session promotes host to permanent monitoring.
        let second = SteamNetworkOptimizer.recordHostRewrite(
            host: "store.steampowered.com",
            at: base.addingTimeInterval(600),
            sessionStartedAt: sessionStart,
            in: &state
        )
        XCTAssertEqual(second.recentCount, 2)
        XCTAssertTrue(second.promotedToPermanent)
        XCTAssertEqual(state.steamPermanentWatchHosts, ["store.steampowered.com"])
        XCTAssertEqual(
            SteamNetworkOptimizer.recentRewriteCounts(
                in: state,
                sessionStartedAt: sessionStart,
                now: base.addingTimeInterval(700)
            )["store.steampowered.com"],
            2
        )

        // Triggers 3..30 cap history at 25 timestamps per host.
        for step in 3...30 {
            _ = SteamNetworkOptimizer.recordHostRewrite(
                host: "store.steampowered.com",
                at: base.addingTimeInterval(600 + TimeInterval(step)),
                sessionStartedAt: sessionStart,
                in: &state
            )
        }
        XCTAssertEqual(state.steamHostRewriteHistory["store.steampowered.com"]?.count, 25)

        // Starting a new continuous session resets prior-session triggers so 1 trigger does not promote.
        let nextSessionStart = base.addingTimeInterval(1200)
        let afterRestart = SteamNetworkOptimizer.recordHostRewrite(
            host: "api.steampowered.com",
            at: nextSessionStart.addingTimeInterval(-10),
            sessionStartedAt: sessionStart,
            in: &state
        )
        XCTAssertEqual(afterRestart.recentCount, 1)
        XCTAssertFalse(afterRestart.promotedToPermanent)

        let singleInNewSession = SteamNetworkOptimizer.recordHostRewrite(
            host: "api.steampowered.com",
            at: nextSessionStart.addingTimeInterval(30),
            sessionStartedAt: nextSessionStart,
            in: &state
        )
        XCTAssertEqual(singleInNewSession.recentCount, 1)
        XCTAssertFalse(singleInNewSession.promotedToPermanent)
        XCTAssertFalse(state.steamPermanentWatchHosts.contains("api.steampowered.com"))
    }

    func testInstantSwitchFromStandbyUpdatesHostConfigTempListAndClearsOnExit() async throws {
        let services = CellServices()
        var container = try services.library.createContainer(name: "HostMonitorTest-\(UUID().uuidString)")
        defer { try? services.library.deleteContainer(container) }
        try FileManager.default.createDirectory(
            at: container.driveC.appendingPathComponent("windows/system32/drivers/etc"),
            withIntermediateDirectories: true
        )

        // Manual rule on `login.steampowered.com` must never be overwritten.
        container.settings.hostRewrites.rules["login.steampowered.com"] = "203.0.113.10"
        try services.library.save(container)

        var state = services.library.state(for: container)
        state.steamAutoHostRules["steamcommunity.com"] = "23.200.224.216,184.31.113.9,23.62.176.223"
        state.steamAutoHostRules["api.steampowered.com"] = "23.33.126.44"
        state.steamStoreRecentIPs = ["23.35.102.114", "23.41.38.92"]
        services.library.saveState(state, for: container)

        let now = Date()
        let monitor = SteamHostMonitor()
        await monitor.beginSession(for: container, library: services.library, now: now)

        // beginSession must never place untested backups/recentStore IPs into standbyPool.
        let initialSnap = await monitor.snapshot(for: container, library: services.library, now: now)
        XCTAssertTrue(initialSnap.standbyPool.isEmpty)

        await monitor.seedStandbyCandidates([
            "steamcommunity.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "104.84.150.191", rttMs: 32, isDirect: false, verifiedAt: now),
                SteamNetworkOptimizer.StandbyIP(ip: "184.50.180.79", rttMs: 55, isDirect: false, verifiedAt: now),
            ],
            "login.steampowered.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "198.51.100.2", rttMs: 12, isDirect: true, verifiedAt: now),
            ],
        ], for: container.id)

        // Manual host must be refused.
        let manualDenied = await monitor.applyInstantSwitchFromStandby(
            host: "login.steampowered.com", container: container, library: services.library, reason: "test", now: now
        )
        XCTAssertNil(manualDenied)

        // First pre-warmed trigger adds host to temporaryHosts only (not yet permanent).
        let switched = await monitor.applyInstantSwitchFromStandby(
            host: "steamcommunity.com", container: container, library: services.library, reason: "network error", now: now
        )
        XCTAssertEqual(switched?.newIP, "104.84.150.191")
        XCTAssertEqual(switched?.promotedToPermanent, false)

        let updatedState = services.library.state(for: container)
        let ruleParts = updatedState.steamAutoHostRules["steamcommunity.com"]?.split(separator: ",").map(String.init) ?? []
        XCTAssertEqual(ruleParts.first, "104.84.150.191")
        XCTAssertGreaterThan(ruleParts.count, 1)
        XCTAssertTrue(ruleParts.contains("184.50.180.79"))
        XCTAssertTrue(ruleParts.contains("184.31.113.9"))
        let hostRewrites = try String(contentsOf: HostRewrites.url(for: container), encoding: .utf8)
        XCTAssertTrue(hostRewrites.contains("steamcommunity.com\t104.84.150.191"))
        let etcHosts = try String(contentsOf: HostRewrites.windowsHostsURL(for: container), encoding: .utf8)
        XCTAssertTrue(etcHosts.contains("104.84.150.191\tsteamcommunity.com"))

        // 2nd trigger within 2 hours in the same continuous session promotes to permanent monitoring.
        let secondAt = now.addingTimeInterval(15)
        await monitor.seedStandbyCandidates([
            "steamcommunity.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "23.35.102.101", rttMs: 25, isDirect: false, verifiedAt: secondAt),
            ]
        ], for: container.id)
        let secondSwitch = await monitor.applyInstantSwitchFromStandby(
            host: "steamcommunity.com", container: container, library: services.library, reason: "unreachable", now: secondAt
        )
        XCTAssertEqual(secondSwitch?.promotedToPermanent, true)

        let activeSnap = await monitor.snapshot(for: container, library: services.library, now: now.addingTimeInterval(30))
        XCTAssertTrue(activeSnap.sessionActive)
        XCTAssertEqual(activeSnap.temporaryHosts, ["steamcommunity.com"])
        XCTAssertEqual(activeSnap.permanentHosts, ["steamcommunity.com"])
        XCTAssertEqual(activeSnap.recentRewriteCounts["steamcommunity.com"], 2)

        // 1 trigger on api.steampowered.com before exit stays non-permanent.
        await monitor.seedStandbyCandidates([
            "api.steampowered.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "23.35.148.163", rttMs: 40, isDirect: true, verifiedAt: secondAt),
            ]
        ], for: container.id)
        let apiBeforeExit = await monitor.applyInstantSwitchFromStandby(
            host: "api.steampowered.com", container: container, library: services.library, reason: "network error", now: now.addingTimeInterval(40)
        )
        XCTAssertEqual(apiBeforeExit?.promotedToPermanent, false)

        // Exiting Steam clears session priority hosts & active session counts while preserving permanent hosts and saved config.
        await monitor.endSession(for: container.id, containerDirectory: container.directory)
        let exitedSnap = await monitor.snapshot(for: container, library: services.library, now: now.addingTimeInterval(50))
        XCTAssertFalse(exitedSnap.sessionActive)
        XCTAssertTrue(exitedSnap.temporaryHosts.isEmpty)
        XCTAssertEqual(exitedSnap.permanentHosts, ["steamcommunity.com"])
        XCTAssertTrue(exitedSnap.recentRewriteCounts.isEmpty)
        XCTAssertNotNil(services.library.state(for: container).steamAutoHostRules["steamcommunity.com"])

        // New session resets rewrite history so 1 switch of api.steampowered.com does not promote.
        let restartAt = now.addingTimeInterval(100)
        await monitor.beginSession(for: container, library: services.library, now: restartAt)
        await monitor.seedStandbyCandidates([
            "api.steampowered.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "23.50.118.165", rttMs: 35, isDirect: true, verifiedAt: restartAt),
            ]
        ], for: container.id)
        let apiAfterRestart = await monitor.applyInstantSwitchFromStandby(
            host: "api.steampowered.com", container: container, library: services.library, reason: "network error", now: restartAt.addingTimeInterval(10)
        )
        XCTAssertEqual(apiAfterRestart?.promotedToPermanent, false)
    }

    func testSteamNetworkErrorParserDetectsLogsAndSocketErrors() {
        let contentSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 14:41:33] HTTP (CDN,33) - xz.pphimalayanrt.com (182.40.47.57:80): Connection is idle, have 12 chunk download failures, closing\n",
            logName: "content_log.txt"
        )
        XCTAssertEqual(contentSig.explicitHosts, ["xz.pphimalayanrt.com"])
        XCTAssertFalse(contentSig.genericWebError)

        let cefSig = SteamNetworkErrorParser.parseLogChunk(
            "[1820:800:1206/173028.295:ERROR:ssl_client_socket_impl.cc(878)] handshake failed; returned -1, SSL error code 1, net_error -100\n",
            logName: "cef_log.txt"
        )
        XCTAssertTrue(cefSig.genericWebError)

        let jsSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 17:30:32] SteamUI: INFO: Error calling GetBestEventsForCurrentUser Generic: AxiosError: Network Error\n",
            logName: "webhelper_js.txt"
        )
        XCTAssertTrue(jsSig.genericWebError)

        let cloudSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 17:30:43] [AppID 1119730] BYieldingBuildFileListToSync Failed for 'up,AC Exit,'\n",
            logName: "cloud_log.txt"
        )
        XCTAssertTrue(cloudSig.genericCloudError)

        let sockSig = SteamNetworkErrorParser.parseSocketErrors(
            "1796550000\tapi.steampowered.com\t23.35.148.137\t60\n1796550001\tunrelated.example.com\t1.2.3.4\t61\n"
        )
        XCTAssertEqual(sockSig.explicitHosts, ["api.steampowered.com"])
        XCTAssertEqual(sockSig.explicitHostIPs["api.steampowered.com"], "23.35.148.137")
    }

    func testContainerStateDecodesNewHostWatchFieldsBackwardCompatibly() throws {
        let legacyDecoded = try JSONDecoder().decode(ContainerState.self, from: Data("{}".utf8))
        XCTAssertTrue(legacyDecoded.steamPermanentWatchHosts.isEmpty)
        XCTAssertTrue(legacyDecoded.steamHostRewriteHistory.isEmpty)

        var original = ContainerState()
        original.steamPermanentWatchHosts = ["store.steampowered.com"]
        original.steamHostRewriteHistory = ["store.steampowered.com": [Date(timeIntervalSince1970: 1_800_000_000)]]
        let encoded = try JSONEncoder().encode(original)
        let roundTripped = try JSONDecoder().decode(ContainerState.self, from: encoded)
        XCTAssertEqual(roundTripped, original)
    }

    func testBlockRouteBackBlocksAllMissingManagedHostsAndDisablesProxyFallback() throws {
        var rules = HostRewrites()
        rules.rules["store.steampowered.com"] = "1.2.3.4"
        let blocked = try rules.storeRules(["api.steampowered.com": "23.35.148.137"], enabled: true)
        XCTAssertNil(blocked["store.steampowered.com"])
        XCTAssertEqual(blocked["api.steampowered.com"], "23.35.148.137")
        for host in SteamNetworkOptimizer.managedHosts where host != "store.steampowered.com" && host != "api.steampowered.com" {
            XCTAssertEqual(blocked[host], "0.0.0.0", "\(host) must be blocked when unmapped")
        }

        let rendered = try HostRewrites.renderedContents(
            for: rules,
            autoRules: ["api.steampowered.com": "23.35.148.137"],
            directHosts: ["api.steampowered.com"],
            directInterface: "en0",
            blockRouteBack: true
        )
        XCTAssertTrue(rendered.contains("#retry-original\t0\n"))
        XCTAssertTrue(rendered.contains("#block-route-back\t1\n"))
        XCTAssertEqual(SteamWebHelperWrapper.noProxyArgument(flags: "--in-process-gpu"), "--no-proxy-server")
        XCTAssertNil(SteamWebHelperWrapper.noProxyArgument(flags: "--no-proxy-server"))
    }

    func testErrorParserIgnoresWinsock10045AndDetectsSlowStoreLoadAndCMFailure() {
        let benignWinsock10045 = SteamNetworkErrorParser.parseLogChunk(
            "[376:556:1206/191240.231:WARNING:net_errors_win.cc(119)] Unknown error 10045 mapped to net::ERR_FAILED\n",
            logName: "cef_log.txt"
        )
        XCTAssertFalse(benignWinsock10045.genericWebError)

        let cefTimeoutSig = SteamNetworkErrorParser.parseLogChunk(
            "[1044:1080:1206/215727.445:ERROR:ssl_client_socket_impl.cc(878)] net::ERR_CONNECTION_TIMED_OUT\n",
            logName: "cef_log.txt"
        )
        XCTAssertTrue(cefTimeoutSig.genericWebError)

        let cmSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 21:57:09] GetCMListForConnect -- web API call failed (status = 0)\n",
            logName: "connection_log.txt"
        )
        XCTAssertEqual(cmSig.explicitHosts, ["api.steampowered.com"])

        let slowStoreSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 19:15:06] SteamBrowser-'store.stea': STARTUP LoadEnd t=153.414 +87273.6ms from create\n",
            logName: "webhelper.txt"
        )
        XCTAssertTrue(slowStoreSig.genericWebError)

        let fastStoreSig = SteamNetworkErrorParser.parseLogChunk(
            "[2026-12-06 19:15:06] SteamBrowser-'store.stea': STARTUP LoadEnd t=1.4 +450.0ms from create\n",
            logName: "webhelper.txt"
        )
        XCTAssertFalse(fastStoreSig.genericWebError)
    }

    func testFastErrorRecycleCooldownAllowsQuickRecovery() {
        let now = Date()
        let fifteenSecondsAgo = now.addingTimeInterval(-15)
        XCTAssertFalse(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"], lastRecycledAt: fifteenSecondsAgo, now: now
        ))
        XCTAssertTrue(SteamNetworkOptimizer.shouldRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"], lastRecycledAt: fifteenSecondsAgo, now: now, cooldown: 10
        ))
    }

    func testAutoRecycleGuardrailsPreventStartupAndNonStoreCrashes() {
        let now = Date()
        let sessionOlderThanGrace = now.addingTimeInterval(-(SteamHostMonitor.startupRecycleGracePeriod + 10))
        let sessionWithinGrace = now.addingTimeInterval(-10)
        let recycledWithinCooldown = now.addingTimeInterval(-30)
        let recycledPastCooldown = now.addingTimeInterval(-(SteamHostMonitor.automaticRecycleCooldown + 5))

        // During startup grace period: never recycle.
        XCTAssertFalse(SteamHostMonitor.shouldAutoRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"],
            errorTriggered: true,
            sessionStartedAt: sessionWithinGrace,
            lastRecycledAt: nil,
            now: now
        ))

        // Proactive switch without active error: never recycle.
        XCTAssertFalse(SteamHostMonitor.shouldAutoRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"],
            errorTriggered: false,
            sessionStartedAt: sessionOlderThanGrace,
            lastRecycledAt: nil,
            now: now
        ))

        // Non-store host switch (community/api only): never recycle.
        XCTAssertFalse(SteamHostMonitor.shouldAutoRecycleNetworkService(
            switchedHosts: ["steamcommunity.com", "api.steampowered.com"],
            errorTriggered: true,
            sessionStartedAt: sessionOlderThanGrace,
            lastRecycledAt: nil,
            now: now
        ))

        // Within 90s cooldown: never recycle.
        XCTAssertFalse(SteamHostMonitor.shouldAutoRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"],
            errorTriggered: true,
            sessionStartedAt: sessionOlderThanGrace,
            lastRecycledAt: recycledWithinCooldown,
            now: now
        ))

        // Error-triggered Store switch past grace period and past 90s cooldown: allow recycle.
        XCTAssertTrue(SteamHostMonitor.shouldAutoRecycleNetworkService(
            switchedHosts: ["store.steampowered.com"],
            errorTriggered: true,
            sessionStartedAt: sessionOlderThanGrace,
            lastRecycledAt: recycledPastCooldown,
            now: now
        ))
    }

    func testSteamSkipStartupAdsDefaultsVDFAndRegistry() throws {
        XCTAssertTrue(ContainerSettings().steamSkipStartupAds)
        let legacyDecoded = try JSONDecoder().decode(ContainerSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(legacyDecoded.steamSkipStartupAds)

        let sampleVDF = """
        "UserLocalConfigStore"
        {
        \t"Broadcast"
        \t{
        \t\t"Permissions"\t\t"1"
        \t}
        \t"ShowStoreContentOnHome"\t\t"1"
        }
        """
        let updatedVDF = try XCTUnwrap(SteamIntegration.applyingSkipStartupAds(to: sampleVDF))
        let parsed = try XCTUnwrap(VDFNode.parse(updatedVDF))
        let root = parsed["UserLocalConfigStore"]
        XCTAssertEqual(root?["Broadcast"]?["Permissions"]?.string, "1")
        XCTAssertEqual(root?["ShowStoreContentOnHome"]?.string, "0")
        XCTAssertEqual(root?["LibraryWhatsNewShowOnlyProductUpdates"]?.string, "1")
        XCTAssertEqual(root?["news"]?["NotifyAvailableGames"]?.string, "0")

        let services = CellServices()
        var container = Container(name: "SteamAdsTest")
        let enabledEdits = services.planner.registryConfiguration(for: container)
        XCTAssertTrue(enabledEdits.contains {
            $0.key == "Software\\Valve\\Steam" &&
                $0.name == "SteamDefaultDialog" &&
                $0.value == .string("#app_games")
        })

        container.settings.steamSkipStartupAds = false
        let disabledEdits = services.planner.registryConfiguration(for: container)
        XCTAssertFalse(disabledEdits.contains {
            $0.key == "Software\\Valve\\Steam" &&
                $0.name == "SteamDefaultDialog"
        })
    }

    func testSteamCommunityUnsupportedStateAndPromotion() throws {
        let legacyDecoded = try JSONDecoder().decode(ContainerState.self, from: Data("{}".utf8))
        XCTAssertFalse(legacyDecoded.steamCommunityUnsupported)

        var state = ContainerState()
        state.steamAutoHostRules = [
            "store.steampowered.com": "23.35.102.114",
            "steamcommunity.com": "104.84.150.191",
            "api.steampowered.com": "23.35.148.137",
        ]
        state.steamAutoHostDirectHosts = ["api.steampowered.com", "steamcommunity.com", "store.steampowered.com"]
        state.steamPermanentWatchHosts = ["steamcommunity.com", "store.steampowered.com"]

        SteamNetworkOptimizer.applyCommunityUnsupported(true, to: &state)
        XCTAssertTrue(state.steamCommunityUnsupported)
        XCTAssertNil(state.steamAutoHostRules["steamcommunity.com"])
        XCTAssertEqual(state.steamAutoHostRules["store.steampowered.com"], "23.35.102.114")
        XCTAssertEqual(state.steamAutoHostRules["api.steampowered.com"], "23.35.148.137")
        XCTAssertEqual(state.steamAutoHostDirectHosts, ["api.steampowered.com", "store.steampowered.com"])
        XCTAssertEqual(state.steamPermanentWatchHosts, ["store.steampowered.com"])

        // While unsupported, rewrites for steamcommunity.com must not record or promote to permanent monitoring.
        let base = Date()
        for step in 0..<12 {
            let result = SteamNetworkOptimizer.recordHostRewrite(
                host: "steamcommunity.com",
                at: base.addingTimeInterval(TimeInterval(step * 60)),
                in: &state
            )
            XCTAssertEqual(result.recentCount, 0)
            XCTAssertFalse(result.promotedToPermanent)
        }
        XCTAssertEqual(state.steamPermanentWatchHosts, ["store.steampowered.com"])
        XCTAssertNil(state.steamHostRewriteHistory["steamcommunity.com"])

        SteamNetworkOptimizer.applyCommunityUnsupported(false, to: &state)
        XCTAssertFalse(state.steamCommunityUnsupported)
    }

    func testSteamHostMonitorDisablesUnsupportedCommunity() async throws {
        let services = CellServices()
        let container = try services.library.createContainer(name: "CommunityUnsupported-\(UUID().uuidString)")
        defer { try? services.library.deleteContainer(container) }
        try FileManager.default.createDirectory(
            at: container.driveC.appendingPathComponent("windows/system32/drivers/etc"),
            withIntermediateDirectories: true
        )

        var state = services.library.state(for: container)
        state.steamAutoHostRules["store.steampowered.com"] = "23.35.102.114"
        state.steamPermanentWatchHosts = ["steamcommunity.com", "store.steampowered.com"]
        services.library.saveState(state, for: container)

        let monitor = SteamHostMonitor()
        await monitor.beginSession(for: container, library: services.library)
        let now = Date()
        await monitor.seedStandbyCandidates([
            "steamcommunity.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "104.84.150.191", rttMs: 32, isDirect: false, verifiedAt: now),
            ],
            "store.steampowered.com": [
                SteamNetworkOptimizer.StandbyIP(ip: "23.41.38.92", rttMs: 25, isDirect: false, verifiedAt: now),
            ],
        ], for: container.id)

        // Marking community unsupported clears temporary/standby entries and blocks instant switching.
        var unsupportedState = services.library.state(for: container)
        SteamNetworkOptimizer.applyCommunityUnsupported(true, to: &unsupportedState)
        services.library.saveState(unsupportedState, for: container)
        await monitor.setCommunityUnsupported(true, for: container.id)

        let snap = await monitor.snapshot(for: container, library: services.library, now: now)
        XCTAssertTrue(snap.communityUnsupported)
        XCTAssertEqual(snap.permanentHosts, ["store.steampowered.com"])
        XCTAssertNil(snap.standbyPool["steamcommunity.com"])
        XCTAssertNotNil(snap.standbyPool["store.steampowered.com"])

        let denied = await monitor.applyInstantSwitchFromStandby(
            host: "steamcommunity.com",
            container: container,
            library: services.library,
            reason: "test",
            now: now
        )
        XCTAssertNil(denied)
    }

    func testKnownInstallersRecognizesEpicGamesLauncherMSI() {
        XCTAssertTrue(KnownInstallers.isEpicGamesLauncherMSI(URL(fileURLWithPath: "/tmp/EpicGamesLauncherInstaller.msi")))
        XCTAssertTrue(KnownInstallers.isEpicGamesLauncherMSI(URL(fileURLWithPath: "/tmp/EpicInstaller-15.17.1.msi")))
        XCTAssertFalse(KnownInstallers.isEpicGamesLauncherMSI(URL(fileURLWithPath: "/tmp/EpicGamesLauncherSetup.exe")))
        XCTAssertFalse(KnownInstallers.isEpicGamesLauncherMSI(URL(fileURLWithPath: "/tmp/SomeOtherInstaller.msi")))
    }

    func testDownloadManagerContentRangeAndMD5ETagParsing() {
        let valid = DownloadManager.parseContentRange("bytes 1024-2047/4096")
        XCTAssertEqual(valid?.start, 1024)
        XCTAssertEqual(valid?.end, 2047)
        XCTAssertEqual(valid?.total, 4096)

        XCTAssertNil(DownloadManager.parseContentRange("bytes */4096"))
        XCTAssertNil(DownloadManager.parseContentRange("bytes 2048-1024/4096"))
        XCTAssertNil(DownloadManager.parseContentRange("bytes 0-4096/4096"))
        XCTAssertNil(DownloadManager.parseContentRange(nil))

        XCTAssertEqual(
            DownloadManager.strongMD5ETag("\"A86098481773C23970FDE44C1932F259\""),
            "a86098481773c23970fde44c1932f259"
        )
        XCTAssertNil(DownloadManager.strongMD5ETag("W/\"a86098481773c23970fde44c1932f259\""))
        XCTAssertNil(DownloadManager.strongMD5ETag("\"a86098481773c23970fde44c1932f259-16\""))
        XCTAssertNil(DownloadManager.strongMD5ETag("\"not-md5\""))
    }

    func testEpicGamesLauncherTreatedAsSmoothDesktopLauncher() throws {
        let services = CellServices()
        let container = try services.library.createContainer(name: "EpicLauncherTest-\(UUID().uuidString)")
        defer { try? services.library.deleteContainer(container) }

        var epic = AppEntry(
            containerID: container.id,
            name: "Epic Games Launcher",
            kind: .windowsExecutable,
            source: .startMenu
        )
        epic.windowsPath = "C:\\Program Files\\Epic Games\\Launcher\\Portal\\Binaries\\Win64\\EpicGamesLauncher.exe"
        var analysis = AppAnalysis(architecture: .x64)
        analysis.isGUI = true
        analysis.isInstaller = false
        analysis.declaresDPIAwareness = false
        analysis.engine = .unreal
        analysis.graphicsAPIs = [.d3d12, .d3d11, .opengl]
        epic.analysis = analysis
        try services.library.save(epic)

        XCTAssertTrue(epic.isLauncherApp)
        XCTAssertFalse(epic.isGame)
        XCTAssertTrue(services.planner.drawsAtFullPixels(epic, container: container))

        let edits = services.planner.registryConfiguration(for: container)
        for program in ["EpicGamesLauncher.exe", "EpicWebHelper.exe"] {
            let macDriver = "Software\\Wine\\AppDefaults\\\(program)\\Mac Driver"
            XCTAssertTrue(edits.contains {
                $0.key == macDriver && $0.name == "UsePreciseScrolling" && $0.value == .string("y")
            })
            XCTAssertTrue(edits.contains {
                $0.key == macDriver && $0.name == "AllowVerticalSync" && $0.value == .string("y")
            })
            XCTAssertTrue(edits.contains {
                $0.key == LaunchPlanner.appCompatLayers && $0.name == program && $0.value == .string("~ HIGHDPIAWARE")
            })
        }

        var limitedSettings = container.settings
        limitedSettings.frameRateLimit = 60
        let launcherEnv = WineEnvironment.backendEnvironment(settings: limitedSettings, backend: .dxmt, isGame: epic.isGame)
        XCTAssertFalse((launcherEnv["DXMT_CONFIG"] ?? "").contains("d3d11.preferredMaxFrameRate"))

        let gameEnv = WineEnvironment.backendEnvironment(settings: limitedSettings, backend: .dxmt, isGame: true)
        XCTAssertTrue((gameEnv["DXMT_CONFIG"] ?? "").contains("d3d11.preferredMaxFrameRate=60"))
    }

    func testEpicGamesLauncherPluginPrefersDXMTAndSmoothScrolling() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Plugins", isDirectory: true)
        let epicDir = root.appendingPathComponent("epic-games-launcher.cell", isDirectory: true)
        let unrealDir = root.appendingPathComponent("unreal-engine.cell", isDirectory: true)
        let epicPlugin = InstalledPlugin(
            manifest: try PluginManager.loadManifest(in: epicDir),
            directory: epicDir,
            isBuiltin: true
        )
        let unrealPlugin = InstalledPlugin(
            manifest: try PluginManager.loadManifest(in: unrealDir),
            directory: unrealDir,
            isBuiltin: true
        )

        var analysis = AppAnalysis(architecture: .x64)
        analysis.isGUI = true
        analysis.engine = .unreal
        analysis.engineVersion = "5"
        analysis.graphicsAPIs = [.d3d12, .d3d11, .opengl]
        analysis.hasD3D12AgilitySDK = true

        let resolved = FixResolver.resolve(
            plugins: [epicPlugin, unrealPlugin],
            context: .init(executableName: "EpicGamesLauncher.exe", analysis: analysis)
        )
        XCTAssertEqual(resolved.preferBackends.first, .dxmt)
        XCTAssertTrue(resolved.avoidBackends.contains(.d3dmetal))
        XCTAssertTrue(resolved.arguments.contains("-dx11"))
        XCTAssertTrue(resolved.arguments.contains("-SkipBuildPatchPrereq"))
        XCTAssertTrue(resolved.arguments.contains("-browserframerate=60"))
        XCTAssertEqual(resolved.scrollMode, .smooth)
    }

    func testSteamManagedHostsIncludesClientConfigAndRegionalHTTPSCDNs() {
        XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains("clientconfig.queniuqe.com"))
        XCTAssertTrue(SteamNetworkOptimizer.httpDownloadCDNHosts.contains("clientconfig.queniuqe.com"))
        XCTAssertEqual(SteamHostMonitor.startupRecycleGracePeriod, 15)

        XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains("dl1.steam.clngaa.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isHTTPDownloadCDNHost("dl1.steam.clngaa.com"))
        XCTAssertTrue(SteamNetworkOptimizer.isHTTPDownloadCDNHost("dl2.steam.clngaa.com"))

        let regionalHTTPSHosts = [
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
        ]
        for host in regionalHTTPSHosts {
            XCTAssertTrue(SteamNetworkOptimizer.managedHosts.contains(host), "Missing \(host) in managedHosts")
            XCTAssertFalse(SteamNetworkOptimizer.isHTTPDownloadCDNHost(host), "\(host) must use HTTPS, not HTTP download CDN")
        }

        let socketSignal = SteamNetworkErrorParser.parseSocketErrors("1796580000\tcdn2.st.dl.eccdnx.com\t0.0.0.0\t65\n")
        XCTAssertTrue(socketSignal.explicitHosts.contains("cdn2.st.dl.eccdnx.com"))
        XCTAssertTrue(SteamNetworkErrorParser.parseSocketErrors("1796731450\tlancache.steamcontent.com\t0.0.0.0\t65\n").isEmpty)
    }

    func testSteamHostMonitorRefreshesCandidatesWhenCachedPoolFails() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var gatherCalls = 0
            var probedPools: [[String]] = []
        }
        let recorder = Recorder()
        let deadCached = ["23.221.254.112", "23.217.66.123"]
        let freshGathered = ["184.84.59.37", "23.36.22.171"]

        let result = await SteamHostMonitor.probeSingleHostReplacement(
            host: "store.steampowered.com",
            cachedCandidates: deadCached,
            recentStoreIPs: ["23.221.254.112"],
            oldPrimary: "23.221.254.112",
            interfaceIndex: 0,
            physicalDNS: [],
            physicalInterface: nil,
            vpnActive: false,
            gatherCandidates: { _, _, _ in
                recorder.gatherCalls += 1
                return freshGathered
            },
            probeFastest: { _, pool, _, _, _, _ in
                recorder.probedPools.append(pool)
                if pool.contains("184.84.59.37") {
                    return (
                        ip: "184.84.59.37,23.36.22.171",
                        rttMs: 42,
                        isDirect: true,
                        standbys: [SteamNetworkOptimizer.StandbyIP(ip: "23.36.22.171", rttMs: 55, isDirect: true)]
                    )
                }
                return nil
            }
        )

        XCTAssertEqual(recorder.gatherCalls, 1)
        XCTAssertEqual(recorder.probedPools.count, 2)
        XCTAssertEqual(recorder.probedPools.first, ["23.217.66.123"])
        XCTAssertEqual(recorder.probedPools.last, freshGathered)
        XCTAssertEqual(result?.primary, "184.84.59.37")
        XCTAssertEqual(result?.freshCandidates, freshGathered)
    }

    func testStoreDirectUsesSNIFreeTCPProbeAndCapsWarmPicks() async {
        // Primary Store liveness uses real HTTPS even when direct; only standby re-verification is SNI-free TCP-443.
        XCTAssertFalse(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.steampowered.com",
            hasDirectInterface: true,
            errorTriggered: false,
            replacingExistingStandby: false
        ))
        XCTAssertFalse(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.steampowered.com",
            hasDirectInterface: true,
            errorTriggered: true,
            replacingExistingStandby: false
        ))
        XCTAssertTrue(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.steampowered.com",
            hasDirectInterface: true,
            errorTriggered: false,
            replacingExistingStandby: true
        ))
        XCTAssertTrue(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.steampowered.com",
            hasDirectInterface: true,
            errorTriggered: true,
            replacingExistingStandby: true
        ))
        XCTAssertFalse(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.steampowered.com",
            hasDirectInterface: false,
            errorTriggered: false,
            replacingExistingStandby: true
        ))
        XCTAssertFalse(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "api.steampowered.com",
            hasDirectInterface: true,
            errorTriggered: false,
            replacingExistingStandby: false
        ))
        XCTAssertFalse(SteamHostMonitor.shouldUseSNIFreeTCPProbe(
            host: "store.st.dl.eccdnx.com",
            hasDirectInterface: true,
            errorTriggered: false,
            replacingExistingStandby: false
        ))

        // Direct Store stops picking extra unverified candidates once >= 2 standbys exist.
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "store.steampowered.com", hasDirectInterface: true, existingStandbyCount: 0, freshStandbyCount: 0), 2)
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "store.steampowered.com", hasDirectInterface: true, existingStandbyCount: 1, freshStandbyCount: 1), 1)
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "store.steampowered.com", hasDirectInterface: true, existingStandbyCount: 2, freshStandbyCount: 2), 0)
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "store.steampowered.com", hasDirectInterface: true, existingStandbyCount: 4, freshStandbyCount: 4), 0)
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "api.steampowered.com", hasDirectInterface: true, existingStandbyCount: 1, freshStandbyCount: 1), 4)
        XCTAssertEqual(SteamHostMonitor.warmCandidatePickLimit(for: "api.steampowered.com", hasDirectInterface: true, existingStandbyCount: 3, freshStandbyCount: 3), 3)

        let invalid = await SteamNetworkOptimizer.probeTCPConnect(ip: "not-an-ip", port: 443, interface: nil, timeout: 0.5)
        XCTAssertNil(invalid)

        XCTAssertTrue(SteamHostMonitor.shouldEvictPrimaryOnSocketError(primary: "199.232.215.52", socketErrorIP: "199.232.215.52"))
        XCTAssertFalse(SteamHostMonitor.shouldEvictPrimaryOnSocketError(primary: "146.75.47.52", socketErrorIP: "199.232.215.52"))
        XCTAssertFalse(SteamHostMonitor.shouldEvictPrimaryOnSocketError(primary: "0.0.0.0", socketErrorIP: "0.0.0.0"))
        XCTAssertFalse(SteamHostMonitor.shouldEvictPrimaryOnSocketError(primary: "199.232.215.52", socketErrorIP: nil))
        XCTAssertFalse(SteamHostMonitor.shouldEvictPrimaryOnSocketError(primary: nil, socketErrorIP: "199.232.215.52"))
    }

    func testHostRewritesPassthroughTarget() throws {
        var rewrites = HostRewrites()
        let auto: [String: String] = ["store.steampowered.com": HostRewrites.passthroughTarget]

        let rendered = try HostRewrites.renderedContents(
            for: rewrites,
            autoRules: auto,
            directHosts: ["store.steampowered.com"],
            directInterface: "en0",
            blockRouteBack: true
        )
        XCTAssertTrue(rendered.contains("store.steampowered.com\tpassthrough\n"))
        XCTAssertFalse(rendered.contains("store.steampowered.com\tpassthrough\tdirect"))

        let stored = try rewrites.storeRules(auto, enabled: true)
        XCTAssertEqual(stored["store.steampowered.com"], HostRewrites.passthroughTarget)

        let merged = try HostRewrites.mergedRules(for: rewrites, autoRules: auto).merged
        let hostsFile = HostRewrites.renderedWindowsHosts(existing: "127.0.0.1\tlocalhost\r\n", merged: merged)
        XCTAssertFalse(hostsFile.contains("store.steampowered.com"))
        XCTAssertFalse(hostsFile.contains("passthrough"))

        rewrites.rules["store.steampowered.com"] = "1.2.3.4"
        let manualWins = try HostRewrites.renderedContents(for: rewrites, autoRules: auto)
        XCTAssertTrue(manualWins.contains("store.steampowered.com\t1.2.3.4\n"))
        XCTAssertFalse(manualWins.contains("passthrough"))
    }

    func testStoreReplacementPrefersDirectIPv4OverPassthroughWhenVPNActive() async {
        let freshStoreIPs = ["184.28.184.117", "23.15.142.182"]
        let result = await SteamHostMonitor.probeSingleHostReplacement(
            host: "store.steampowered.com",
            cachedCandidates: [],
            recentStoreIPs: [],
            oldPrimary: "passthrough",
            interfaceIndex: 0,
            physicalDNS: [],
            physicalInterface: nil,
            vpnActive: true,
            gatherCandidates: { _, _, _ in freshStoreIPs },
            probeFastest: { _, pool, _, _, _, _ in
                XCTAssertEqual(pool, freshStoreIPs)
                return (
                    ip: "184.28.184.117,23.15.142.182",
                    rttMs: 48,
                    isDirect: true,
                    standbys: [SteamNetworkOptimizer.StandbyIP(ip: "23.15.142.182", rttMs: 52, isDirect: true)]
                )
            }
        )
        XCTAssertEqual(result?.primary, "184.28.184.117")
        XCTAssertEqual(result?.value, "184.28.184.117,23.15.142.182")
        XCTAssertNotEqual(result?.value, HostRewrites.passthroughTarget)
        XCTAssertEqual(result?.isDirect, true)
    }

    func testBundledD3DMetalUpgradesWhenNewerComponentInstalled() throws {
        let fm = FileManager.default
        let idSuffix = UUID().uuidString
        var runtime = WineRuntime(id: "test-highball-\(idSuffix)", name: "Highball Test", version: "11.0",
                                  origin: .imported, originDescription: "Test fixture")
        runtime.baseBackend = .d3dmetal
        runtime.bundledComponents = [.init(kind: .d3dmetal, version: "3.0")]
        var component = GraphicsComponent(kind: .d3dmetal, version: "99.0", origin: "Test", has32Bit: false)
        component.id = "d3dmetal-99.0-\(idSuffix)"
        defer {
            try? fm.removeItem(at: runtime.directory)
            try? fm.removeItem(at: component.directory)
        }
        try JSONStore.save(runtime, to: runtime.metadataURL)
        try fm.createDirectory(at: runtime.wineRoot.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: runtime.wineRoot.appendingPathComponent("share"), withIntermediateDirectories: true)
        try Data().write(to: runtime.wineRoot.appendingPathComponent(runtime.loaderRelativePath))

        try JSONStore.save(component, to: component.metadataURL)
        try fm.createDirectory(at: component.libDirectory.appendingPathComponent("wine/x86_64-windows"), withIntermediateDirectories: true)
        try fm.createDirectory(at: component.libDirectory.appendingPathComponent("wine/x86_64-unix"), withIntermediateDirectories: true)
        try fm.createDirectory(at: component.libDirectory.appendingPathComponent("external/D3DMetal.framework"), withIntermediateDirectories: true)
        try Data().write(to: component.libDirectory.appendingPathComponent("wine/x86_64-windows/d3d12.dll"))
        try Data().write(to: component.libDirectory.appendingPathComponent("wine/x86_64-unix/d3d11.so"))
        try Data().write(to: component.libDirectory.appendingPathComponent("external/D3DMetal.framework/D3DMetal"))

        let services = CellServices()
        let key = services.runtimes.flavorKey(for: runtime, backend: .d3dmetal, components: services.components)
        let root = try services.runtimes.flavorRoot(for: runtime, backend: .d3dmetal, components: services.components)
        XCTAssertEqual(key, component.id)
        XCTAssertTrue(root.path.contains(component.id))

        let libEnv = WineEnvironment.libraryEnvironment(runtime: runtime, flavorRoot: root)
        XCTAssertEqual(libEnv["D3DMETAL_FRAMEWORK_PATH"],
                       root.appendingPathComponent("lib/external/D3DMetal.framework/D3DMetal").path)
    }

    func testRockstarLauncherDXVKProgramSettingsAndGTAIsolation() throws {
        let fm = FileManager.default
        let idSuffix = UUID().uuidString
        let createdOverlay = !RockstarLauncherDXVK.isPrepared
        if createdOverlay {
            let winDir = RockstarLauncherDXVK.wineDirectory.appendingPathComponent("x86_64-windows", isDirectory: true)
            try fm.createDirectory(at: winDir, withIntermediateDirectories: true)
            for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "d3d12.dll", "d3d12core.dll"] {
                try Data().write(to: winDir.appendingPathComponent(name))
            }
            for name in Horizon4Vulkan.nativeReleaseFiles + ["LICENSE.dxvk", "LICENSE.vkd3d-proton"] {
                try Data().write(to: RockstarLauncherDXVK.overlayRoot.appendingPathComponent(name))
            }
        }
        var runtime = WineRuntime(id: "test-rgl-wine-\(idSuffix)", name: "Highball RGL Test", version: "11.0",
                                  origin: .imported, originDescription: "Test fixture")
        runtime.baseBackend = .d3dmetal
        runtime.supportsD3DMetal = true
        runtime.bundledComponents = [.init(kind: .d3dmetal, version: "3.0")]

        var container = Container(name: "GTA RGL Test \(idSuffix)")
        container.runtimeID = runtime.id

        defer {
            if createdOverlay { try? fm.removeItem(at: RockstarLauncherDXVK.overlayRoot) }
            try? fm.removeItem(at: runtime.directory)
            try? fm.removeItem(at: container.directory)
        }

        try JSONStore.save(runtime, to: runtime.metadataURL)
        let unixDir = runtime.wineRoot.appendingPathComponent("lib/wine/x86_64-unix", isDirectory: true)
        try fm.createDirectory(at: unixDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: runtime.wineRoot.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: runtime.wineRoot.appendingPathComponent("share"), withIntermediateDirectories: true)
        try Data().write(to: runtime.wineRoot.appendingPathComponent(runtime.loaderRelativePath))
        try Data().write(to: unixDir.appendingPathComponent("ntdll.so"))

        let services = CellServices()
        try services.library.save(container)
        var gta = AppEntry(
            containerID: container.id,
            name: "Grand Theft Auto V Enhanced",
            kind: .steamGame,
            source: .steam,
            windowsPath: #"C:\Program Files (x86)\Steam\steamapps\common\Grand Theft Auto V Enhanced\GTA5_Enhanced.exe"#,
            steamAppID: "3240220"
        )
        var gtaAnalysis = AppAnalysis(architecture: .x64)
        gtaAnalysis.hasD3D12AgilitySDK = true
        gta.analysis = gtaAnalysis
        try services.library.save(gta)

        let entries = services.planner.programSettings(for: container, overrides: [:], launchingWith: runtime)
        for program in ["launcher.exe", "launcherpatcher.exe", "socialclubhelper.exe"] {
            let entry = try XCTUnwrap(entries.first { $0.program == program }, "Missing entry for \(program)")
            XCTAssertEqual(entry.variables["CELL_GRAPHICS"], "dxvk")
            XCTAssertEqual(entry.variables["WINEDLLPATH_PREPEND"], RockstarLauncherDXVK.wineDirectory.path)
            XCTAssertEqual(entry.variables["CELL_MOLTENVK_OVERRIDE"],
                           RockstarLauncherDXVK.overlayRoot.appendingPathComponent("libMoltenVK.dylib").path)
            XCTAssertTrue(entry.variables["WINEDLLOVERRIDES"]?.contains("d3d10core=b") == true)
            XCTAssertTrue(entry.variables["WINEDLLOVERRIDES"]?.contains("d3d11=b") == true)
            XCTAssertTrue(entry.variables["WINEDLLOVERRIDES"]?.contains("dxgi=b") == true)
            XCTAssertTrue(entry.variables["WINEDLLOVERRIDES"]?.contains("d3d12core=b") == true)
            XCTAssertNil(entry.variables["CELL_WINE_NTDLL"])
            XCTAssertNil(entry.variables["D3DMETAL_FRAMEWORK_PATH"])
        }

        let gtaEntry = try XCTUnwrap(entries.first { $0.program == "gta5_enhanced.exe" })
        XCTAssertEqual(gtaEntry.variables["CELL_GRAPHICS"], "d3dmetal")
        let flavor = services.runtimes.flavorKey(for: runtime, backend: .d3dmetal, components: services.components)
        let graphicsDLLs = services.components.components.first { $0.id == flavor }?.libDirectory.appendingPathComponent("wine").path
        XCTAssertEqual(gtaEntry.variables["WINEDLLPATH_PREPEND"], graphicsDLLs ?? "")
        XCTAssertNil(gtaEntry.variables["CELL_WINE_NTDLL"])
        XCTAssertEqual(gtaEntry.variables["CELL_MOLTENVK_OVERRIDE"], "")
        XCTAssertEqual(gtaEntry.variables["WINEDLLOVERRIDES"], "winemenubuilder.exe=d")

        runtime.originDescription = "https://github.com/gauthierpiarrette/highball-engine/releases/tag/engine-wine-11.0-fixture"
        XCTAssertFalse(RockstarLauncherDXMT.applies(to: runtime, apps: []))
        let createdDXMT = !RockstarLauncherDXMT.isPrepared && !fm.fileExists(atPath: RockstarLauncherDXMT.overlay.path)
        defer { if createdDXMT { try? fm.removeItem(at: RockstarLauncherDXMT.overlay) } }
        if createdDXMT {
            for file in ["x86_64-windows/d3d10core.dll", "x86_64-windows/d3d11.dll", "x86_64-windows/dxgi.dll",
                         "x86_64-windows/winemetal.dll", "x86_64-unix/winemetal.so"] {
                let url = RockstarLauncherDXMT.overlay.appendingPathComponent(file)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
        }
        let dxmtEntries = services.planner.programSettings(for: container, overrides: [:], launchingWith: runtime)
        for program in RockstarLauncherDXVK.programs {
            let entry = try XCTUnwrap(dxmtEntries.first { $0.program == program })
            XCTAssertEqual(entry.variables["CELL_GRAPHICS"], "dxmt")
            XCTAssertEqual(entry.variables["WINEDLLPATH_PREPEND"], RockstarLauncherDXMT.overlay.path)
            XCTAssertEqual(entry.variables["DXMT_ALLOW_CROSS_PROCESS_SWAPCHAIN"], "1")
            XCTAssertTrue(entry.variables["WINEDLLOVERRIDES"]?.contains("winemetal=b") == true)
            XCTAssertNil(entry.variables["CELL_WINE_NTDLL"])
            XCTAssertNil(entry.variables["CELL_MOLTENVK_OVERRIDE"])
        }
        XCTAssertEqual(dxmtEntries.first { $0.program == "gta5_enhanced.exe" }, gtaEntry)
    }
}
