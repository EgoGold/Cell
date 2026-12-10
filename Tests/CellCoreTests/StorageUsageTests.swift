import Foundation
import XCTest
@testable import CellCore

final class StorageUsageTests: XCTestCase {
    func testCleanupPreservesSavesInstallsDownloadsAndLinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let layer = root.appendingPathComponent("layer")
        let drive = layer.appendingPathComponent("prefix/drive_c")
        let steam = drive.appendingPathComponent("Program Files (x86)/Steam")
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        func file(_ url: URL, date: Date = old) throws -> URL {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 42, count: 4_096).write(to: url)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return url
        }
        let oldLog = try file(drive.appendingPathComponent("windows/temp/diagnostics.log"))
        let replaced = try file(drive.appendingPathComponent("windows/temp/old.tmp"))
        let fresh = try file(drive.appendingPathComponent("windows/temp/fresh.tmp"), date: old.addingTimeInterval(10 * 86_400))
        let installer = try file(drive.appendingPathComponent("windows/temp/setup.msi"))
        let save = try file(drive.appendingPathComponent("users/profile/Documents/save.tmp"))
        let download = try file(steam.appendingPathComponent("steamapps/downloading/10/pending.tmp"))
        let game = try file(steam.appendingPathComponent("steamapps/common/game/main.exe"))
        let data = try file(drive.appendingPathComponent("users/profile/AppData/Local/Steam/htmlcache/Default/Cookies"))
        let cache = try file(drive.appendingPathComponent("users/profile/AppData/Local/Steam/htmlcache/Default/GPUCache/cache"))
        let outside = try file(root.appendingPathComponent("external/outside.tmp"))
        try fm.createSymbolicLink(at: drive.appendingPathComponent("windows/temp/linked.tmp"), withDestinationURL: outside)
        let linkedProfile = drive.appendingPathComponent("users/linked")
        _ = try file(root.appendingPathComponent("external/AppData/Local/Temp/escape.tmp"))
        try fm.createSymbolicLink(at: linkedProfile, withDestinationURL: outside.deletingLastPathComponent())

        let plan = ContainerCleanup.plan(directory: layer, drive: drive, steam: steam, now: old.addingTimeInterval(10 * 86_400))
        XCTAssertEqual(Set(plan.candidates.map { $0.url.lastPathComponent }), Set([oldLog, replaced, cache].map(\.lastPathComponent)))

        try fm.removeItem(at: replaced)
        try fm.createSymbolicLink(at: replaced, withDestinationURL: outside)
        var moved: Set<String> = []
        let result = ContainerCleanup.moveReviewed(plan, directory: layer) { url in
            moved.insert(url.lastPathComponent)
            try fm.removeItem(at: url)
        }
        XCTAssertEqual(moved, Set([oldLog, cache].map(\.lastPathComponent)))
        XCTAssertEqual(result.skipped, 1)
        for protected in [fresh, installer, save, download, game, data, outside] {
            XCTAssertTrue(fm.fileExists(atPath: protected.path))
        }
    }

    func testClientSizeExcludesGameLibrariesAndUserData() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for file in ["steam.exe", "steamapps/common/sample/game.exe", "userdata/10/remote/save"] {
            let url = root.appendingPathComponent(file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 42, count: 16_384).write(to: url)
        }
        let client = FileOps.allocatedSize(of: root, excludingTopLevel: ["steamapps", "userdata"])
        XCTAssertGreaterThan(client, 0)
        XCTAssertGreaterThan(FileOps.allocatedSize(of: root), client)
    }

    func testEnhancedCleanupScopesCategoriesAndBoundaries() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let layer = root.appendingPathComponent("layer")
        let drive = layer.appendingPathComponent("prefix/drive_c")
        let steam = drive.appendingPathComponent("Program Files (x86)/Steam")
        let logsDir = root.appendingPathComponent("logs")
        let mvkDir = root.appendingPathComponent("moltenvk")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let recent = now.addingTimeInterval(-3600)
        let old = now.addingTimeInterval(-10 * 86_400)

        @discardableResult
        func file(_ url: URL, size: Int = 4_096, date: Date = recent) throws -> URL {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 42, count: size).write(to: url)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return url
        }

        // Cleanable items (recent, so AgeScope.all includes them and .olderThan7Days excludes them)
        let tempDir = try file(drive.appendingPathComponent("users/nico/AppData/Local/Temp/QMI123/blob.bin"))
        let cellBridgeFile = try file(drive.appendingPathComponent("windows/temp/cell-webviews.txt"))
        let webviewCache = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/webview2/EBWebView/Default/Cache/data_0"))
        let fh4CefCache = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon4/cef/cache/f_00001"))
        let steamLog = try file(steam.appendingPathComponent("logs/content_log.txt"))
        let containerLog = try file(logsDir.appendingPathComponent("Forza Horizon 4-latest.log"))
        let fh4Crash = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/PreCrashReport.xml"))
        let fh4ShaderCache = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon4/scratch/GraphicsCache/pso.bin"))
        let mvkFH4 = try file(mvkDir.appendingPathComponent("ForzaHorizon4.exe-abc.mvkpc"))
        let mvkMetallib = try file(mvkDir.appendingPathComponent("temp-pack.metallib"))
        let oldTemp = try file(drive.appendingPathComponent("windows/temp/old.tmp"), date: old)

        // Protected files that must NEVER be touched
        let webviewCookies = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/webview2/EBWebView/Default/Cookies"))
        let webviewPrefs = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/webview2/EBWebView/Default/Preferences"))
        let webviewLocalStorage = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/webview2/EBWebView/Default/Local Storage/leveldb.ldb"))
        let fh4CefUserData = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon4/cef/userdata/session.dat"))
        let fh5Save = try file(drive.appendingPathComponent("users/nico/AppData/Local/ForzaHorizon5/User_SteamLocalStorageDirectory/save.bin"))
        let fh4Game = try file(steam.appendingPathComponent("steamapps/common/ForzaHorizon4/ForzaHorizon4.exe"), size: 32_768)
        let otherGameMvk = try file(mvkDir.appendingPathComponent("OtherGame.exe-xyz.mvkpc"))
        let outside = try file(root.appendingPathComponent("outside/secret.log"))
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: logsDir.appendingPathComponent("escape.log"), withDestinationURL: outside)

        let executables: Set<String> = ["forzahorizon4.exe", "steam.exe"]
        let allPlan = ContainerCleanup.plan(
            directory: layer, drive: drive, steam: steam, logsDirectory: logsDir,
            moltenVKCacheDirectory: mvkDir, appExecutableNames: executables,
            ageScope: .all, now: now
        )
        let oldPlan = ContainerCleanup.plan(
            directory: layer, drive: drive, steam: steam, logsDirectory: logsDir,
            moltenVKCacheDirectory: mvkDir, appExecutableNames: executables,
            ageScope: .olderThan7Days, now: now
        )

        XCTAssertEqual(oldPlan.candidates.map { $0.url.lastPathComponent }, [oldTemp.lastPathComponent])
        XCTAssertFalse(ContainerCleanup.Category.shaderCache.defaultSelected)
        XCTAssertTrue(ContainerCleanup.Category.logsAndDumps.defaultSelected)

        let plannedPaths = Set(allPlan.candidates.map { $0.url.path })
        XCTAssertTrue(plannedPaths.contains(tempDir.deletingLastPathComponent().path))
        XCTAssertTrue(plannedPaths.contains(webviewCache.path))
        XCTAssertTrue(plannedPaths.contains(fh4CefCache.path))
        XCTAssertTrue(plannedPaths.contains(steamLog.path))
        XCTAssertTrue(plannedPaths.contains(containerLog.path))
        XCTAssertTrue(plannedPaths.contains(fh4Crash.path))
        XCTAssertTrue(plannedPaths.contains(fh4ShaderCache.path))
        XCTAssertTrue(plannedPaths.contains(mvkFH4.path))
        XCTAssertTrue(plannedPaths.contains(mvkMetallib.path))

        // Protected items must never appear
        for protected in [cellBridgeFile, webviewCookies, webviewPrefs, webviewLocalStorage,
                          fh4CefUserData, fh5Save, fh4Game, otherGameMvk, outside] {
            XCTAssertFalse(plannedPaths.contains(protected.path), "Should protect \(protected.path)")
        }

        // Default selection excludes opt-in shaderCache
        let safeCategories = Set(ContainerCleanup.Category.allCases.filter(\.defaultSelected))
        let safePlan = allPlan.filtered(categories: safeCategories)
        XCTAssertTrue(safePlan.candidates(in: .shaderCache).isEmpty)
        XCTAssertFalse(safePlan.candidates(in: .logsAndDumps).isEmpty)

        // Verify breakdown sums cleanly
        let breakdown = ContainerStorageBreakdown.measure(
            directory: layer, drive: drive, steam: steam, logsDirectory: logsDir, cleanupPlan: allPlan
        )
        XCTAssertGreaterThan(breakdown.gamesBytes, 0)
        XCTAssertGreaterThan(breakdown.logsAndCachesBytes, 0)
        XCTAssertGreaterThanOrEqual(breakdown.totalBytes, breakdown.gamesBytes + breakdown.logsAndCachesBytes)

        // Verify multi-root moveToTrash boundary (safePlan only)
        var removed: Set<String> = []
        let res = ContainerCleanup.moveReviewed(safePlan, allowedRoots: [layer, logsDir, mvkDir]) { url in
            removed.insert(url.lastPathComponent)
            try fm.removeItem(at: url)
        }
        XCTAssertGreaterThan(res.moved, 0)
        XCTAssertEqual(res.skipped, 0)
        XCTAssertTrue(removed.contains(containerLog.lastPathComponent))
        XCTAssertFalse(removed.contains(mvkFH4.lastPathComponent))
        for protected in [cellBridgeFile, webviewCookies, webviewPrefs, webviewLocalStorage,
                          fh4CefUserData, fh5Save, fh4Game, otherGameMvk, outside, mvkFH4] {
            XCTAssertTrue(fm.fileExists(atPath: protected.path))
        }
    }
}
