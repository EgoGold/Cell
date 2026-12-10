import XCTest
@testable import CellCore

final class RequestedGameProfilesTests: XCTestCase {
    func testTrainSimWorldSteamOptionsPreserveUserFlagsAndAvoidDuplicateWorkaround() throws {
        let config = """
        "UserLocalConfigStore" {
            "Software" { "Valve" { "Steam" { "apps" {
                "2362300" { "LaunchOptions" "-windowed -dx11" }
                "1119730" { "LaunchOptions" "-custom" }
            } } } }
        }
        """
        let fixed = try XCTUnwrap(SteamIntegration.trainSimWorldLaunchOptions(in: config))
        let apps = VDFNode.parse(fixed)?["UserLocalConfigStore"]?["Software"]?["Valve"]?["Steam"]?["apps"]
        XCTAssertEqual(apps?["2362300"]?["LaunchOptions"]?.string, "-windowed -dx11 -nosplash -norhithread")
        XCTAssertEqual(apps?["1119730"]?["LaunchOptions"]?.string, "-custom")
        XCTAssertEqual(SteamIntegration.trainSimWorldLaunchOptions(in: fixed), fixed)
        let otherAPI = try XCTUnwrap(SteamIntegration.trainSimWorldLaunchOptions(in: config.replacingOccurrences(of: "-dx11", with: "-dx12")))
        XCTAssertFalse(otherAPI.contains("-dx11"))
        let previousOptions = config.replacingOccurrences(of: "-windowed -dx11", with: "-dx11 -norhithread")
        let upgraded = try XCTUnwrap(SteamIntegration.trainSimWorldLaunchOptions(in: previousOptions))
        XCTAssertTrue(upgraded.contains("-dx11 -norhithread -nosplash"))
        XCTAssertEqual(SteamIntegration.trainSimWorldLaunchOptions(in: upgraded), upgraded)
    }

    func testExclusiveDesktopRepair() throws {
        let input = "screenMode = \"FULLSCREEN\",\nfullscreenSize = { 1710, 1068, },\nwindowSize = { 1280, 768, },"
        let size = GameDisplayFixer.Size(width: 1470, height: 956)
        let fixed = try XCTUnwrap(GameDisplayFixer.transportDesktop(input, size: size))
        XCTAssertTrue(fixed.contains("WINDOWED"))
        XCTAssertEqual(fixed.components(separatedBy: "1470, 956").count, 2)
        XCTAssertNil(GameDisplayFixer.transportDesktop(fixed, size: size))
    }

    func testTransportFeverMigratesAutomaticBorderlessSizeOnly() throws {
        let original = """
        return {
            fullscreenSize = { 0, 0, },
            screenMode = "BORDERLESS",
            uiAutoScaling = true,
            windowSize = { 0, 0, },
            showReleaseNotes = true,
        }
        """
        let size = GameDisplayFixer.Size(width: 1280, height: 768)
        let repaired = try XCTUnwrap(GameDisplayFixer.fixTransportFeverDisplay(original, size: size))
        XCTAssertTrue(repaired.contains("screenMode = \"WINDOWED\""))
        XCTAssertTrue(repaired.contains("windowSize = { 1280, 768, }"))
        XCTAssertTrue(repaired.contains("uiAutoScaling = false"))
        XCTAssertTrue(repaired.contains("showReleaseNotes = true"))
        XCTAssertNil(GameDisplayFixer.fixTransportFeverDisplay(repaired, size: size))
        XCTAssertNil(GameDisplayFixer.fixTransportFeverDisplay(original.replacingOccurrences(of: "fullscreenSize = { 0, 0", with: "fullscreenSize = { 1920, 1080"), size: size))
    }

    private func profile(_ name: String) throws -> PluginManifest {
        let directory = try XCTUnwrap(PluginManager.builtinDirectory)
            .appendingPathComponent("\(name).cell", isDirectory: true)
        return try PluginManager.loadManifest(in: directory)
    }

    func testUnrealGameProfilesKeepD3DMetalWithoutAnEnginePreference() throws {
        for name in ["subwaysim-2"] {
            let fixes = try XCTUnwrap(profile(name).fixes)
            XCTAssertNil(fixes.engine, name)
            XCTAssertEqual(fixes.graphics?.prefer, ["d3dmetal", "dxvk"], name)
            XCTAssertEqual(fixes.graphics?.avoid, ["dxmt"], name)
            XCTAssertEqual(fixes.environment?.set?["CELL_UNREAL_RHI"], "dx12", name)
            XCTAssertEqual(fixes.steam?.keepRunningClient, true, name)
        }

        let ranch = try XCTUnwrap(profile("ranch-simulator").fixes)
        XCTAssertEqual(ranch.graphics?.prefer, ["d3dmetal", "dxmt"])
        XCTAssertEqual(ranch.steam?.keepRunningClient, true)
        XCTAssertEqual(ranch.steam?.preferGameExecutable, true)
        XCTAssertEqual(ranch.steam?.requireSignedInClient, true)
        XCTAssertEqual(ranch.steam?.overlay, "disabled")
        let edit = try XCTUnwrap(ranch.ini?.first)
        XCTAssertEqual(edit.file, "{localAppData}/Ranch_Simulator/Saved/Config/Windows/Engine.ini")
        XCTAssertEqual(edit.section, "SystemSettings")
        XCTAssertEqual(edit.create, true)
        XCTAssertEqual(edit.prepareForSteam, true)
        for setting in ["r.Lumen.HardwareRayTracing", "r.Lumen.DiffuseIndirect.Allow", "r.Lumen.Reflections.Allow",
                        "r.Shadow.Virtual.Enable", "r.VolumetricCloud", "r.VolumetricFog"] {
            XCTAssertEqual(edit.set[setting], "0", setting)
        }
        XCTAssertEqual(ranch.environment?.whenBackend?["d3dmetal"]?["D3DM_ENABLE_METALFX"], "1")
    }

    func testRanchSteamOptionsPreserveExistingFlagsAndAreIdempotent() throws {
        let config = """
        "UserLocalConfigStore" {
            "Software" { "Valve" { "Steam" { "apps" {
                "1119730" { "LaunchOptions" "-dx11 -windowed" }
                "2707070" { "LaunchOptions" "-dx12" }
            } } } }
        }
        """
        let updated = try XCTUnwrap(SteamIntegration.ranchLaunchOptions(in: config))
        XCTAssertTrue(updated.contains("\"-dx11 -windowed -nocef\""))
        XCTAssertTrue(updated.contains("\"2707070\" { \"LaunchOptions\" \"-dx12\" }"))
        XCTAssertEqual(SteamIntegration.ranchLaunchOptions(in: updated), updated)
        let missing = config.replacingOccurrences(of: "\"1119730\" { \"LaunchOptions\" \"-dx11 -windowed\" }", with: "")
        let created = try XCTUnwrap(SteamIntegration.ranchLaunchOptions(in: missing))
        let newApp = VDFNode.parse(created)?["UserLocalConfigStore"]?["Software"]?["Valve"]?["Steam"]?["apps"]?["1119730"]
        XCTAssertEqual(newApp?["LaunchOptions"]?.string, "-dx11 -nocef")
    }

    func testGTAEnhancedSteamOptionsPreserveExistingFlagsAndAreIdempotent() throws {
        let config = """
        "UserLocalConfigStore" {
            "Software" { "Valve" { "Steam" { "apps" {
                "3240220" { "LaunchOptions" "-windowed" }
                "271590" { "LaunchOptions" "-fullscreen" }
            } } } }
        }
        """
        let updated = try XCTUnwrap(SteamIntegration.gtaEnhancedStoryModeOptions(in: config))
        let apps = VDFNode.parse(updated)?["UserLocalConfigStore"]?["Software"]?["Valve"]?["Steam"]?["apps"]
        XCTAssertEqual(apps?["3240220"]?["LaunchOptions"]?.string, "-windowed -nobattleye")
        XCTAssertEqual(apps?["271590"]?["LaunchOptions"]?.string, "-fullscreen")
        XCTAssertEqual(SteamIntegration.gtaEnhancedStoryModeOptions(in: updated), updated)
    }

    func testWRC9ProfilePreservesStaticImportsAndDisablesOverlay() throws {
        let fixes = try XCTUnwrap(profile("wrc-9").fixes)
        XCTAssertEqual(fixes.engine?.minimumWineVersion, "11.0")
        XCTAssertEqual(fixes.engine?.prefer, ["bundled-dxmt"])
        XCTAssertEqual(fixes.graphics?.prefer, ["dxmt"])
        XCTAssertEqual(fixes.graphics?.avoid, ["d3dmetal"])
        XCTAssertEqual(fixes.graphics?.retryOnUpdate, true)
        XCTAssertEqual(fixes.steam?.overlay, "disabled")
        for dll in ["gameoverlayrenderer64", "nvapi", "nvapi64", #"{windowsAppDirectory}\UWP\xinput1_3"#] {
            XCTAssertEqual(fixes.dllOverrides?[dll], "", dll)
        }
        XCTAssertNil(fixes.dllOverrides?["d3d12"])
        XCTAssertNil(fixes.dllOverrides?["AnselSDK64"])
    }

    func testWriteSteamCompatibilityRoutesSendsWRC9FromWine10ToUncheckedWine11DXMT() throws {
        let fm = FileManager.default
        var container = Container(name: "WRC 9 routing test")
        var wine10 = WineRuntime(id: "test-wine10-\(container.id)", name: "Wine 10", version: "10.0",
                                 origin: .imported, originDescription: "Test fixture")
        wine10.containerScope = container.id
        wine10.baseBackend = .d3dmetal
        wine10.bundledComponents = [.init(kind: .d3dmetal, version: "4.0b3")]
        var wine11 = wine10
        wine11.id = "test-wine11-\(container.id)"
        wine11.name = "Wine 11"
        wine11.version = "11.0"
        wine11.baseBackend = .dxmt
        wine11.bundledComponents = [.init(kind: .dxmt, version: nil)]
        container.runtimeID = wine10.id
        container.initializedRuntimeID = wine11.id
        defer {
            for directory in [container.directory, wine10.directory, wine11.directory] {
                try? fm.removeItem(at: directory)
            }
        }
        for runtime in [wine10, wine11] {
            try JSONStore.save(runtime, to: runtime.metadataURL)
            let loader = runtime.wineRoot.appendingPathComponent(runtime.loaderRelativePath)
            try fm.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: loader)
        }

        let services = CellServices()
        let planner = services.planner
        try services.library.save(container)
        var game = AppEntry(containerID: container.id, name: "WRC 9", kind: .steamGame, source: .steam,
                            windowsPath: #"C:\Games\WRC 9\WRC9.exe"#, steamAppID: "1267540")
        var analysis = AppAnalysis(architecture: .x64)
        analysis.graphicsAPIs = [.d3d11, .d3d12]
        game.analysis = analysis
        game.learned.failedBackends = [.dxmt]
        game.learned.failedCombinations = ["\(wine11.id)|dxmt"]
        try services.library.save(game)
        var state = ContainerState()
        state.steamRuntimeID = wine10.id
        state.steamPID = ProcessInfo.processInfo.processIdentifier
        services.library.saveState(state, for: container)

        XCTAssertEqual(services.verifier.verdict(runtime: wine11, backend: .dxmt, need: .direct3D11), .unchecked)
        XCTAssertEqual(planner.engineChoice(for: game, container: container)?.runtime.id, wine11.id)
        let helper = URL(fileURLWithPath: "/test/cell")
        planner.writeSteamCompatibilityRoutes(for: container, helper: helper)
        let routes = try String(contentsOf: ProgramSettings.compatibilityURL(for: container), encoding: .utf8)
        let rows = routes.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        XCTAssertEqual(rows.first, ["#\(helper.path)"])
        let route = try XCTUnwrap(rows.first { $0.first == wine10.id })
        XCTAssertEqual(Array(route.prefix(4)), [wine10.id, "1267540", "wrc9.exe", game.id.uuidString])
        XCTAssertEqual(route.last, "11.0")
        XCTAssertFalse(rows.contains { $0.first == wine11.id })

        let onWine10 = try XCTUnwrap(planner.programSettings(for: container).first { $0.program == "wrc9.exe" })
        XCTAssertNil(onWine10.variables["CELL_GRAPHICS"])
        let onWine11 = try XCTUnwrap(planner.programSettings(for: container, overrides: [:], launchingWith: wine11)
            .first { $0.program == "wrc9.exe" })
        XCTAssertEqual(onWine11.variables["CELL_GRAPHICS"], "dxmt")
        let overrides = try XCTUnwrap(onWine11.variables["WINEDLLOVERRIDES"])
        XCTAssertTrue(overrides.contains(#"C:\Games\WRC 9\UWP\xinput1_3=d"#))
        XCTAssertTrue(overrides.contains("gameoverlayrenderer64=d"))
    }
}
