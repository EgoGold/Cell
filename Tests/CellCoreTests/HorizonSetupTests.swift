import CoreAudio
import Foundation
import XCTest
@testable import CellCore

final class HorizonSetupTests: XCTestCase {
    func testEachSteamEditionUsesItsOwnBuiltinProfile() {
        let manager = PluginManager()
        let container = Container(name: "Games & Apps")
        for (game, other) in [(HorizonCompatibility.Game.four, HorizonCompatibility.Game.five), (.five, .four)] {
            var app = AppEntry(containerID: container.id, name: "Forza Horizon", kind: .steamGame, source: .steam)
            app.steamAppID = game.rawValue
            let context = MatchContext(app: app, container: container)
            let fixes = FixResolver.resolve(plugins: manager.plugins, context: context, disabled: [])
            XCTAssertEqual(HorizonCompatibility.profile(for: app, fixes: fixes), game)
            XCTAssertEqual(fixes.environment["HB_TSSHIM_EXPLICIT_INPUT_OFFSETS"], game == .four ? "1" : nil)
            let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
            let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
            XCTAssertEqual(Horizon4Vulkan.selected(for: game, fixes: fixes, system: macOS27), game == .four)
            XCTAssertFalse(Horizon4Vulkan.selected(for: game, fixes: fixes, system: macOS26))
            XCTAssertFalse(fixes.plugins.contains(where: { $0.id == other.pluginID }))
            let disabled = FixResolver.resolve(plugins: manager.plugins, context: context, disabled: [game.pluginID])
            XCTAssertNil(HorizonCompatibility.profile(for: app, fixes: disabled))
        }
        XCTAssertNotEqual(HorizonCompatibility.Game.four.forwardingDLL, HorizonCompatibility.Game.five.forwardingDLL)
    }

    func testVulkanOverlayMarksOnlyTheExpectedDOSStub() throws {
        var input = Data(repeating: 0, count: 96)
        input.replaceSubrange(64..<81, with: [0x0e, 0x1f, 0xba, 0x0e, 0x00, 0xb4, 0x09, 0xcd, 0x21, 0xb8, 0x01, 0x4c, 0xcd, 0x21, 0x54, 0x68, 0x69])
        let builtin = try Horizon4Vulkan.builtinModule(input)
        XCTAssertEqual(builtin.prefix(64), input.prefix(64))
        XCTAssertEqual(builtin[64..<81], Data("Wine builtin DLL\0".utf8))
        XCTAssertEqual(builtin.suffix(15), input.suffix(15))
        XCTAssertThrowsError(try Horizon4Vulkan.builtinModule(Data()))
    }

    func testHorizon4SteamProxyDefaultsToVulkanAlias() throws {
        let original = Data([1, 2, 3]) + "apd12.dll\0".data(using: .utf16LittleEndian)! + Data([4, 5])
        let expected = Data([1, 2, 3]) + "avk12.dll\0".data(using: .utf16LittleEndian)! + Data([4, 5])
        XCTAssertEqual(try Horizon4Vulkan.steamProxy(original), expected)
        XCTAssertThrowsError(try Horizon4Vulkan.steamProxy(original + original))
    }

    func testForwardingLibraryOnlyRenamesTheExportModule() throws {
        let source = Data("d3d12.dll\0dxgi.dll\0d3d12.dll\0D3D12CreateDevice\0".utf8)
        let result = try HorizonCompatibility.forwardingLibrary(source, name: "a5d12")
        XCTAssertEqual(result, Data("d3d12.dll\0dxgi.dll\0a5d12.dll\0D3D12CreateDevice\0".utf8))
        XCTAssertThrowsError(try HorizonCompatibility.forwardingLibrary(Data(), name: "a5d12"))
    }

    func testInterfaceLanguageDefaultsAndFollowsSystem() throws {
        let oldSettings = try JSONDecoder().decode(CellSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(oldSettings.interfaceLanguage, .automatic)
        XCTAssertEqual(InterfaceLanguage.automatic.locale(preferredLanguages: ["fr", "es-MX"]).language.languageCode?.identifier, "es")
        XCTAssertEqual(InterfaceLanguage.automatic.locale(preferredLanguages: ["zh-TW", "en"]).identifier, "zh-Hans")
        XCTAssertEqual(InterfaceLanguage.english.locale(preferredLanguages: ["es"]).identifier, "en")
    }

    func testHorizon4VulkanDisablesMSCByDefaultAndOptimizesMoltenVK() throws {
        let orig = Data([0x90, 0x90])
            + Data([0x84, 0xc0, 0x74, 0x0f, 0x66, 0x83, 0xbc, 0x24, 0x80, 0x00, 0x00, 0x00, 0x30, 0x0f, 0x84, 0x76, 0x02, 0x00, 0x00])
            + Data([0xcc])
        let patched = try Horizon4Vulkan.disableShaderConverterBridge(orig)
        XCTAssertNotEqual(patched, orig)
        XCTAssertEqual(
            patched,
            Data([0x90, 0x90])
                + Data([0x84, 0xc0, 0x74, 0x0a, 0x80, 0xbc, 0x24, 0x80, 0x00, 0x00, 0x00, 0x31, 0x74, 0x05, 0xe9, 0x76, 0x02, 0x00, 0x00])
                + Data([0xcc])
        )
        // Idempotent when already patched
        XCTAssertEqual(try Horizon4Vulkan.disableShaderConverterBridge(patched), patched)
        // Rejects corrupt / missing / duplicate signatures
        XCTAssertThrowsError(try Horizon4Vulkan.disableShaderConverterBridge(Data([0x90, 0x90])))
        XCTAssertThrowsError(try Horizon4Vulkan.disableShaderConverterBridge(orig + orig))

        let container = Container(name: "Test")
        let runtime = WineRuntime(id: "highball-r30-test", name: "Highball", version: "11.0",
                                  origin: .catalog, originDescription: "https://example.com")
        let env = Horizon4Vulkan.environment(in: runtime, container: container)
        XCTAssertEqual(env["CELL_METAL_DUAL_SRC_MRT_FIX"], "1")
        XCTAssertEqual(env["METALSHARP_MSC"], "0")
        XCTAssertEqual(env["MVK_CONFIG_BINARY_ARCHIVE"], "0")
        XCTAssertNil(env["MVK_CONFIG_PIPELINE_CACHE_PATH"])
        XCTAssertNil(env["MVK_CONFIG_CACHE_COMPILED_SHADERS"])
        XCTAssertEqual(env["MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM"], "3")
        XCTAssertEqual(env["MVK_CONFIG_USE_COMMAND_POOLING"], "0")
        XCTAssertNil(env["MVK_CONFIG_PIPELINE_CACHE_SAVE_INTERVAL"])

        let expected = Horizon4Vulkan.recommendedMemoryBudgetsMB()
        XCTAssertEqual(env["CELL_VULKAN_VRAM_BUDGET_MB"], "\(expected.vramMB)")
        XCTAssertEqual(env["DXVK_CONFIG"], "dxgi.maxDeviceMemory = \(expected.vramMB); dxgi.maxSharedMemory = \(expected.sharedMB)")

        XCTAssertEqual(Horizon4Vulkan.recommendedMemoryBudgetsMB(physicalMemoryBytes: 16 * 1024 * 1024 * 1024).vramMB, 4096)
        XCTAssertEqual(Horizon4Vulkan.recommendedMemoryBudgetsMB(physicalMemoryBytes: 24 * 1024 * 1024 * 1024).vramMB, 6144)
        XCTAssertEqual(Horizon4Vulkan.recommendedMemoryBudgetsMB(physicalMemoryBytes: 32 * 1024 * 1024 * 1024).vramMB, 8192)
        XCTAssertGreaterThan(Horizon4Vulkan.recommendedMemoryBudgetsMB(physicalMemoryBytes: 64 * 1024 * 1024 * 1024).vramMB, 8192)
    }

    func testMoltenVKTempBufferPoolPatchBoundsPoolsIdempotently() throws {
        let allocatorOrig = Data([
            0x48, 0x81, 0xfb, 0x00, 0x00, 0x04, 0x00, 0x77, 0x0e, 0xf3, 0x0f, 0xbc, 0xcb,
            0xb8, 0x00, 0x00, 0x08, 0x00, 0xd3, 0xe8, 0x0f, 0x1f, 0x00, 0x48, 0x0f, 0xaf, 0xc3,
            0x49, 0x89, 0x84, 0x24, 0x98, 0x00, 0x00, 0x00, 0x48, 0x8b, 0x4d, 0x98,
            0x49, 0x89, 0x8c, 0x24, 0xa0, 0x00, 0x00, 0x00,
            0x48, 0x81, 0xfb, 0x00, 0x00, 0x00, 0x01, 0x41, 0x0f, 0x93, 0x84, 0x24, 0xa8, 0x00, 0x00, 0x00
        ])
        let allocatorPatched = Data([
            0x48, 0x81, 0xfb, 0x00, 0x80, 0x00, 0x00, 0x77, 0x0e, 0xf3, 0x0f, 0xbc, 0xcb,
            0xb8, 0x00, 0x00, 0x01, 0x00, 0xd3, 0xe8, 0x0f, 0x1f, 0x00, 0x48, 0x0f, 0xaf, 0xc3,
            0x49, 0x89, 0x84, 0x24, 0x98, 0x00, 0x00, 0x00, 0x48, 0x8b, 0x4d, 0x98,
            0x49, 0x89, 0x8c, 0x24, 0xa0, 0x00, 0x00, 0x00,
            0x48, 0x81, 0xfb, 0x00, 0x00, 0x01, 0x00, 0x41, 0x0f, 0x93, 0x84, 0x24, 0xa8, 0x00, 0x00, 0x00
        ])
        let ctorOrig = Data([
            0x48, 0x81, 0xfa, 0x00, 0x00, 0x04, 0x00, 0x77, 0x0f, 0xb8, 0x00, 0x00, 0x08, 0x00,
            0x48, 0x89, 0xd1, 0x31, 0xd2, 0xf7, 0xf1, 0x48, 0x89, 0xca, 0x48, 0x0f, 0xaf, 0xc2,
            0x48, 0x89, 0x87, 0x98, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x8f, 0xa0, 0x00, 0x00, 0x00,
            0x48, 0x81, 0xfa, 0x00, 0x00, 0x00, 0x01, 0x0f, 0x93, 0x87, 0xa8, 0x00, 0x00, 0x00
        ])
        let ctorPatched = Data([
            0x48, 0x81, 0xfa, 0x00, 0x80, 0x00, 0x00, 0x77, 0x0f, 0xb8, 0x00, 0x00, 0x01, 0x00,
            0x48, 0x89, 0xd1, 0x31, 0xd2, 0xf7, 0xf1, 0x48, 0x89, 0xca, 0x48, 0x0f, 0xaf, 0xc2,
            0x48, 0x89, 0x87, 0x98, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x8f, 0xa0, 0x00, 0x00, 0x00,
            0x48, 0x81, 0xfa, 0x00, 0x00, 0x01, 0x00, 0x0f, 0x93, 0x87, 0xa8, 0x00, 0x00, 0x00
        ])
        let calcOrig = Data([
            0x48, 0x81, 0xf9, 0x00, 0x00, 0x04, 0x00, 0x77, 0x09, 0xb8, 0x00, 0x00, 0x08, 0x00, 0x31, 0xd2, 0xf7, 0xf1
        ])
        let calcPatched = Data([
            0x48, 0x81, 0xf9, 0x00, 0x80, 0x00, 0x00, 0x77, 0x09, 0xb8, 0x00, 0x00, 0x01, 0x00, 0x31, 0xd2, 0xf7, 0xf1
        ])
        let capOrig = Data([
            0x48, 0x3d, 0x00, 0x00, 0x00, 0x20, 0x0f, 0x87, 0xaa, 0x00, 0x00, 0x00, 0x49, 0x8b, 0x86, 0x80, 0x00, 0x00, 0x00
        ])
        let capPatched = Data([
            0x48, 0x3d, 0x00, 0x00, 0x00, 0x04, 0x0f, 0x87, 0xaa, 0x00, 0x00, 0x00, 0x49, 0x8b, 0x86, 0x80, 0x00, 0x00, 0x00
        ])

        var binary = Data([0x90, 0x90])
        for piece in [allocatorOrig, capOrig, ctorOrig, calcOrig] {
            binary.append(piece)
            binary.append(0xcc)
        }
        var expected = Data([0x90, 0x90])
        for piece in [allocatorPatched, capPatched, ctorPatched, calcPatched] {
            expected.append(piece)
            expected.append(0xcc)
        }

        let patched = try Horizon4Vulkan.boundTempBufferPools(binary)
        XCTAssertEqual(patched, expected)
        XCTAssertEqual(try Horizon4Vulkan.boundTempBufferPools(patched), expected)

        XCTAssertThrowsError(try Horizon4Vulkan.boundTempBufferPools(Data([0x90])))
        XCTAssertThrowsError(try Horizon4Vulkan.boundTempBufferPools(binary + capOrig))
        XCTAssertThrowsError(try Horizon4Vulkan.boundTempBufferPools(binary + allocatorOrig))
        XCTAssertThrowsError(try Horizon4Vulkan.boundTempBufferPools(Data([0x90]) + capOrig + ctorOrig + calcOrig))
    }

    func testHorizon5SetsD3DMetalVRAMBudgetEnvironment() throws {
        let container = Container(name: "Test")
        let runtime = WineRuntime(
            id: "highball-r30-forza-test-\(UUID().uuidString)",
            name: "Highball",
            version: "11.0",
            origin: .catalog,
            originDescription: Catalog.horizonWine.url.absoluteString
        )
        defer { try? FileManager.default.removeItem(at: runtime.directory) }
        let renderer = HorizonCompatibility.overlay(in: runtime, for: .five)
        try FileManager.default.createDirectory(at: renderer, withIntermediateDirectories: true)
        try "3:test".write(to: renderer.appendingPathComponent("provider.sha256"), atomically: true, encoding: .utf8)

        let env = HorizonCompatibility.environment(game: .five, in: container, runtime: runtime)
        let expected = HorizonCompatibility.recommendedD3DMetalBudgetsMB()
        XCTAssertEqual(env["CELL_D3DMETAL_HDR"], "auto")
        XCTAssertEqual(env["D3DM_FLUSH_POS_INF_TO_NAN"], "0")
        XCTAssertEqual(env["D3DM_SUPPORT_DXR"], "0")
        XCTAssertEqual(env["HB_SPATIAL"], "0")
        XCTAssertEqual(env["CELL_AUDIO_DOWNMIX"], "1")
        XCTAssertEqual(env["CELL_D3DMETAL_SPARSE_SMALL_BC_FIX"], "1")
        XCTAssertEqual(env["CELL_D3DMETAL_VRAM_BUDGET_MB"], "\(expected.vramMB)")
        XCTAssertEqual(env["CELL_D3DMETAL_SHARED_BUDGET_MB"], "\(expected.sharedMB)")
        XCTAssertEqual(HorizonCompatibility.recommendedD3DMetalBudgetsMB(physicalMemoryBytes: 16 * 1024 * 1024 * 1024).vramMB, 3072)
        XCTAssertEqual(HorizonCompatibility.recommendedD3DMetalBudgetsMB(physicalMemoryBytes: 16 * 1024 * 1024 * 1024).sharedMB, 1536)
        XCTAssertEqual(HorizonCompatibility.recommendedD3DMetalBudgetsMB(physicalMemoryBytes: 24 * 1024 * 1024 * 1024).vramMB, 5120)
        let overrides = env["WINEDLLOVERRIDES"] ?? ""
        XCTAssertTrue(overrides.contains("gameoverlayrenderer64=d"))
        XCTAssertTrue(overrides.contains("gameoverlayrenderer=d"))
    }

    func testAudioOutputSwitcherSettingsAndDeviceSelection() throws {
        let defaults = try JSONDecoder().decode(CellSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(defaults.autoSwitchAudioOutput)
        var disabled = defaults
        disabled.autoSwitchAudioOutput = false
        let encoded = try JSONEncoder().encode(disabled)
        let decoded = try JSONDecoder().decode(CellSettings.self, from: encoded)
        XCTAssertFalse(decoded.autoSwitchAudioOutput)

        let builtInSpeaker = AudioOutputDevice(
            id: 70, uid: "BuiltInSpeakerDevice", name: "MacBook Air Speakers",
            transportType: kAudioDeviceTransportTypeBuiltIn, outputChannels: 2, isAlive: true,
            hasJackProperty: false, isJackConnected: false, dataSource: 0x6973706b // 'ispk'
        )
        let virtualDevice = AudioOutputDevice(
            id: 71, uid: "CADefaultDeviceAggregate-1", name: "BlackHole Virtual",
            transportType: kAudioDeviceTransportTypeVirtual, outputChannels: 2, isAlive: true,
            hasJackProperty: false, isJackConnected: false, dataSource: nil
        )
        let airplayDevice = AudioOutputDevice(
            id: 72, uid: "AirPlay-LivingRoom", name: "Living Room TV",
            transportType: kAudioDeviceTransportTypeAirPlay, outputChannels: 2, isAlive: true,
            hasJackProperty: false, isJackConnected: false, dataSource: nil
        )
        let headphones = AudioOutputDevice(
            id: 82, uid: "BuiltInHeadphoneOutputDevice", name: "External Headphones",
            transportType: kAudioDeviceTransportTypeBuiltIn, outputChannels: 2, isAlive: true,
            hasJackProperty: false, isJackConnected: false, dataSource: 0x6864706e // 'hdpn'
        )
        let usbDAC = AudioOutputDevice(
            id: 95, uid: "USB-Audio-DAC", name: "FiiO USB DAC",
            transportType: kAudioDeviceTransportTypeUSB, outputChannels: 2, isAlive: true,
            hasJackProperty: false, isJackConnected: false, dataSource: nil
        )
        let jackedUSBUnplugged = AudioOutputDevice(
            id: 96, uid: "USB-Hub-Audio", name: "CalDigit Front Audio",
            transportType: kAudioDeviceTransportTypeUSB, outputChannels: 2, isAlive: true,
            hasJackProperty: true, isJackConnected: false, dataSource: nil
        )
        let jackedUSBPlugged = AudioOutputDevice(
            id: 96, uid: "USB-Hub-Audio", name: "CalDigit Front Audio",
            transportType: kAudioDeviceTransportTypeUSB, outputChannels: 2, isAlive: true,
            hasJackProperty: true, isJackConnected: true, dataSource: nil
        )

        XCTAssertFalse(builtInSpeaker.isPhysicalExternalCandidate)
        XCTAssertFalse(virtualDevice.isPhysicalExternalCandidate)
        XCTAssertFalse(airplayDevice.isPhysicalExternalCandidate)
        XCTAssertFalse(jackedUSBUnplugged.isPhysicalExternalCandidate)
        XCTAssertTrue(headphones.isPhysicalExternalCandidate)
        XCTAssertTrue(usbDAC.isPhysicalExternalCandidate)
        XCTAssertTrue(jackedUSBPlugged.isPhysicalExternalCandidate)

        let baselineKeys: Set<String> = []
        XCTAssertNil(AudioOutputSwitcher.newlyConnectedDevice(previousKeys: baselineKeys, current: [builtInSpeaker, virtualDevice, airplayDevice, jackedUSBUnplugged]))
        XCTAssertEqual(AudioOutputSwitcher.newlyConnectedDevice(previousKeys: baselineKeys, current: [builtInSpeaker, headphones])?.id, 82)
        XCTAssertEqual(
            AudioOutputSwitcher.newlyConnectedDevice(previousKeys: [headphones.connectionKey], current: [builtInSpeaker, headphones, usbDAC])?.id,
            95
        )
        XCTAssertEqual(
            AudioOutputSwitcher.newlyConnectedDevice(previousKeys: [headphones.connectionKey], current: [builtInSpeaker, headphones, jackedUSBPlugged])?.id,
            96
        )
    }
}
