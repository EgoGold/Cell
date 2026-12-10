import Foundation

/// Horizon 4's Vulkan-based Direct3D 12 renderer. Its modules stay in the game's engine overlay.
enum Horizon4Vulkan {
    private static let release = URL(string: "https://github.com/metalsharp/VKD3D-Proton-MacOS/releases/download/v6.0/")!
    private static let dllArchive = "vkd3d-proton-v6.0-x86_64.tar.zst"
    private static let moltenVKArchive = "moltenvk-v6.0-universal.tar.zst"
    private static let releaseWindowsFolder = "vkd3d-proton-v6.0-x86_64/x86_64-windows"
    private static let releaseNativeFolder = "moltenvk-v6.0-universal"
    private static let releaseLicenseFolder = "vkd3d-proton-v6.0-x86_64"
    static let nativeReleaseFiles = ["libMoltenVK.dylib", "MoltenVK_icd.json", "LICENSE.MoltenVK"]
    private static let windowsLibraries = ["d3d10core", "d3d11", "d3d12core", "dxgi"]
    private static let folderName = "VKD3D-Proton-6.0"
    private static let legacyShaderConverterName = "libmetalirconverter.dylib"
    // In VKD3D-Proton v6.0 d3d12core.dll (vkd3d_msc_bridge_init at 0xb2e9a), unset METALSHARP_MSC
    // falls through and enables the MSC bridge, which leaks shadow heaps and retries missing converters
    // when launched via Steam's clean Windows environment. Default MSC to off unless METALSHARP_MSC=1.
    private static let mscDefaultOnCode = Data([
        0x84, 0xc0, 0x74, 0x0f, 0x66, 0x83, 0xbc, 0x24, 0x80, 0x00, 0x00, 0x00, 0x30, 0x0f, 0x84, 0x76, 0x02, 0x00, 0x00
    ])
    private static let mscDefaultOffCode = Data([
        0x84, 0xc0, 0x74, 0x0a, 0x80, 0xbc, 0x24, 0x80, 0x00, 0x00, 0x00, 0x31, 0x74, 0x05, 0xe9, 0x76, 0x02, 0x00, 0x00
    ])

    // In MoltenVK v6.0 libMoltenVK.dylib (x86_64):
    // 1) MVKMTLBufferAllocationPool stores temp MTLBuffers per VkCommandPool for sizes < 16 MiB (0x1000000)
    //    and chunks <= 256 KiB allocations into 512 KiB MTLBuffers per pool. VKD3D-Proton resets command pools
    //    without VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT and keeps ~237 command pools alive, leaking >4 GiB.
    //    Lower the chunked threshold to 32 KiB (0x8000) in 64 KiB (0x10000) chunks and route >= 64 KiB
    //    allocations through the device-wide shared reserve (_mvkTempBufferReserve), capped at 64 MiB (0x04000000).
    private static let allocatorCtorOriginal = Data([
        0x48, 0x81, 0xfb, 0x00, 0x00, 0x04, 0x00, 0x77, 0x0e, 0xf3, 0x0f, 0xbc, 0xcb,
        0xb8, 0x00, 0x00, 0x08, 0x00, 0xd3, 0xe8, 0x0f, 0x1f, 0x00, 0x48, 0x0f, 0xaf, 0xc3,
        0x49, 0x89, 0x84, 0x24, 0x98, 0x00, 0x00, 0x00, 0x48, 0x8b, 0x4d, 0x98,
        0x49, 0x89, 0x8c, 0x24, 0xa0, 0x00, 0x00, 0x00,
        0x48, 0x81, 0xfb, 0x00, 0x00, 0x00, 0x01, 0x41, 0x0f, 0x93, 0x84, 0x24, 0xa8, 0x00, 0x00, 0x00
    ])
    private static let allocatorCtorPatched = Data([
        0x48, 0x81, 0xfb, 0x00, 0x80, 0x00, 0x00, 0x77, 0x0e, 0xf3, 0x0f, 0xbc, 0xcb,
        0xb8, 0x00, 0x00, 0x01, 0x00, 0xd3, 0xe8, 0x0f, 0x1f, 0x00, 0x48, 0x0f, 0xaf, 0xc3,
        0x49, 0x89, 0x84, 0x24, 0x98, 0x00, 0x00, 0x00, 0x48, 0x8b, 0x4d, 0x98,
        0x49, 0x89, 0x8c, 0x24, 0xa0, 0x00, 0x00, 0x00,
        0x48, 0x81, 0xfb, 0x00, 0x00, 0x01, 0x00, 0x41, 0x0f, 0x93, 0x84, 0x24, 0xa8, 0x00, 0x00, 0x00
    ])
    private static let poolCtorOriginal = Data([
        0x48, 0x81, 0xfa, 0x00, 0x00, 0x04, 0x00, 0x77, 0x0f, 0xb8, 0x00, 0x00, 0x08, 0x00,
        0x48, 0x89, 0xd1, 0x31, 0xd2, 0xf7, 0xf1, 0x48, 0x89, 0xca, 0x48, 0x0f, 0xaf, 0xc2,
        0x48, 0x89, 0x87, 0x98, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x8f, 0xa0, 0x00, 0x00, 0x00,
        0x48, 0x81, 0xfa, 0x00, 0x00, 0x00, 0x01, 0x0f, 0x93, 0x87, 0xa8, 0x00, 0x00, 0x00
    ])
    private static let poolCtorPatched = Data([
        0x48, 0x81, 0xfa, 0x00, 0x80, 0x00, 0x00, 0x77, 0x0f, 0xb8, 0x00, 0x00, 0x01, 0x00,
        0x48, 0x89, 0xd1, 0x31, 0xd2, 0xf7, 0xf1, 0x48, 0x89, 0xca, 0x48, 0x0f, 0xaf, 0xc2,
        0x48, 0x89, 0x87, 0x98, 0x00, 0x00, 0x00, 0x4c, 0x89, 0x8f, 0xa0, 0x00, 0x00, 0x00,
        0x48, 0x81, 0xfa, 0x00, 0x00, 0x01, 0x00, 0x0f, 0x93, 0x87, 0xa8, 0x00, 0x00, 0x00
    ])
    private static let poolCalcOriginal = Data([
        0x48, 0x81, 0xf9, 0x00, 0x00, 0x04, 0x00, 0x77, 0x09, 0xb8, 0x00, 0x00, 0x08, 0x00, 0x31, 0xd2, 0xf7, 0xf1
    ])
    private static let poolCalcPatched = Data([
        0x48, 0x81, 0xf9, 0x00, 0x80, 0x00, 0x00, 0x77, 0x09, 0xb8, 0x00, 0x00, 0x01, 0x00, 0x31, 0xd2, 0xf7, 0xf1
    ])
    private static let reserveCapOriginal = Data([
        0x48, 0x3d, 0x00, 0x00, 0x00, 0x20, 0x0f, 0x87, 0xaa, 0x00, 0x00, 0x00, 0x49, 0x8b, 0x86, 0x80, 0x00, 0x00, 0x00
    ])
    private static let reserveCapPatched = Data([
        0x48, 0x3d, 0x00, 0x00, 0x00, 0x04, 0x0f, 0x87, 0xaa, 0x00, 0x00, 0x00, 0x49, 0x8b, 0x86, 0x80, 0x00, 0x00, 0x00
    ])

    static func selected(for game: HorizonCompatibility.Game, fixes: ResolvedFixes,
                         system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        game == .four && system.majorVersion >= 27 && fixes.environment["CELL_HORIZON4_VULKAN"] == "1"
    }

    static func directory(in runtime: WineRuntime) -> URL {
        HorizonCompatibility.overlay(in: runtime, for: .four).appendingPathComponent(folderName)
    }

    static func isPrepared(in runtime: WineRuntime) -> Bool {
        let root = directory(in: runtime)
        let files = windowsLibraries.map { "wine/x86_64-windows/\($0).dll" } + [
            "wine/x86_64-windows/d3d12.dll", "avk12.dll", "libMoltenVK.dylib",
            "MoltenVK_icd.json", "libvulkan.dylib", "libvulkan.1.dylib"
        ]
        return files.allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
    }

    static func steamProxy(_ original: Data) throws -> Data {
        // Steam builds the Windows environment before Cell's Unix helper runs. The
        // Vulkan proxy must default to avk12.dll even without HB_D3D12_REAL.
        let originalName = Data("apd12.dll\0".utf8.flatMap { [$0, 0] })
        guard let name = original.range(of: originalName),
              original.range(of: originalName, in: name.upperBound..<original.endIndex) == nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var patched = original
        patched.replaceSubrange(name, with: "avk12.dll\0".utf8.flatMap { [$0, 0] })
        return patched
    }

    private static func removeLegacyShaderConverterLink(in runtime: WineRuntime) {
        let link = directory(in: runtime).appendingPathComponent(legacyShaderConverterName)
        let fm = FileManager.default
        if FileOps.isSymlink(link) || fm.fileExists(atPath: link.path) {
            try? fm.removeItem(at: link)
        }
    }

    private static func applyIdempotentPatch(to data: inout Data, original: Data, patched: Data) throws {
        if let already = data.range(of: patched) {
            guard data.range(of: patched, in: already.upperBound..<data.endIndex) == nil,
                  data.range(of: original) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return
        }
        guard let range = data.range(of: original),
              data.range(of: original, in: range.upperBound..<data.endIndex) == nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data.replaceSubrange(range, with: patched)
    }

    static func disableShaderConverterBridge(_ original: Data) throws -> Data {
        var copy = original
        try applyIdempotentPatch(to: &copy, original: mscDefaultOnCode, patched: mscDefaultOffCode)
        return copy
    }

    static func boundTempBufferPools(_ original: Data) throws -> Data {
        var copy = original
        for (source, replacement) in [
            (allocatorCtorOriginal, allocatorCtorPatched),
            (poolCtorOriginal, poolCtorPatched),
            (poolCalcOriginal, poolCalcPatched),
            (reserveCapOriginal, reserveCapPatched)
        ] {
            try applyIdempotentPatch(to: &copy, original: source, patched: replacement)
        }
        return copy
    }

    static func refreshInstalledOverlay(in runtime: WineRuntime) throws {
        removeLegacyShaderConverterLink(in: runtime)
        let root = directory(in: runtime)
        let d3d12core = root.appendingPathComponent("wine/x86_64-windows/d3d12core.dll")
        if FileManager.default.fileExists(atPath: d3d12core.path) {
            let original = try Data(contentsOf: d3d12core)
            let updated = try disableShaderConverterBridge(original)
            if updated != original {
                try updated.write(to: d3d12core, options: .atomic)
            }
        }
        let moltenVK = root.appendingPathComponent("libMoltenVK.dylib")
        if FileManager.default.fileExists(atPath: moltenVK.path) {
            let original = try Data(contentsOf: moltenVK)
            let updated = try boundTempBufferPools(original)
            if updated != original {
                let staged = root.appendingPathComponent("libMoltenVK.dylib.cell-tmp-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: staged) }
                try updated.write(to: staged, options: .atomic)
                try ProcessRunner.runChecked(URL(fileURLWithPath: "/usr/bin/codesign"),
                                             arguments: ["--force", "--sign", "-", staged.path])
                _ = try FileManager.default.replaceItemAt(moltenVK, withItemAt: staged)
            }
        }
    }

    static func prepareSteamProxy(in runtime: WineRuntime) throws {
        let source = HorizonCompatibility.overlay(in: runtime, for: .four)
            .appendingPathComponent("wine/x86_64-windows/d3d12.dll")
        let original = try Data(contentsOf: source)
        let patched = try steamProxy(original)
        let target = directory(in: runtime).appendingPathComponent("wine/x86_64-windows/d3d12.dll")
        if (try? Data(contentsOf: target)) != patched { try patched.write(to: target, options: .atomic) }
        try refreshInstalledOverlay(in: runtime)
    }

    static func prepare(in runtime: WineRuntime, proxy: URL, status: Launcher.StatusHandler?) async throws {
        if isPrepared(in: runtime) {
            try? refreshInstalledOverlay(in: runtime)
            return
        }
        let scratch = try CellPaths.makeScratchDirectory(prefix: "horizon4-vulkan")
        defer { try? FileManager.default.removeItem(at: scratch) }
        status?("Downloading Forza Horizon 4’s Vulkan renderer…")
        let (windows, native, licenses) = try await extractRelease(in: scratch,
            dllNames: windowsLibraries + ["d3d12"], title: "Forza Horizon 4")

        let staging = scratch.appendingPathComponent(folderName)
        let overlay = staging.appendingPathComponent("wine/x86_64-windows")
        let fm = FileManager.default
        try fm.createDirectory(at: overlay, withIntermediateDirectories: true)
        try steamProxy(Data(contentsOf: proxy)).write(to: overlay.appendingPathComponent("d3d12.dll"))
        for library in windowsLibraries {
            let name = library + ".dll"
            let raw = try Data(contentsOf: windows.appendingPathComponent(name))
            let builtin = try builtinModule(raw)
            let prepared = library == "d3d12core" ? try disableShaderConverterBridge(builtin) : builtin
            try prepared.write(to: overlay.appendingPathComponent(name))
        }
        let d3d12 = try Data(contentsOf: windows.appendingPathComponent("d3d12.dll"))
        try forwardingModule(d3d12).write(to: staging.appendingPathComponent("avk12.dll"))
        for name in nativeReleaseFiles {
            try FileOps.cloneItem(at: native.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        for license in ["LICENSE.vkd3d-proton", "LICENSE.dxvk"] {
            try FileOps.cloneItem(at: licenses.appendingPathComponent(license),
                                  to: staging.appendingPathComponent(license))
        }
        for name in ["libvulkan.dylib", "libvulkan.1.dylib"] {
            try fm.createSymbolicLink(atPath: staging.appendingPathComponent(name).path, withDestinationPath: "libMoltenVK.dylib")
        }
        let target = directory(in: runtime)
        try withFileLock(target) {
            if !isPrepared(in: runtime) {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: staging, to: target)
            }
            try? refreshInstalledOverlay(in: runtime)
        }
    }

    static func extractRelease(in scratch: URL, dllNames: [String], title: String) async throws -> (URL, URL, URL) {
        let dlls = scratch.appendingPathComponent(dllArchive)
        let moltenVK = scratch.appendingPathComponent(moltenVKArchive)
        async let dllDownload = Downloader.download(release.appendingPathComponent(dllArchive), to: dlls,
            title: "\(title) Vulkan libraries", sha256: "ed989ab699c7fa24734c63c678a9595a65c1c150dfaf7e98683858e493239267",
            expectedSize: 3_541_210)
        async let vulkanDownload = Downloader.download(release.appendingPathComponent(moltenVKArchive), to: moltenVK,
            title: "\(title) MoltenVK", sha256: "b9b1fe1bcea6f1005e9856473ee755afca2c343d8148cb1bf6e06006bccfc5eb",
            expectedSize: 17_863_743)
        _ = try await (dllDownload, vulkanDownload)
        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        try ProcessRunner.runChecked(tar, arguments: ["-xf", dlls.path, "-C", scratch.path]
            + dllNames.map { "\(releaseWindowsFolder)/\($0).dll" }
            + ["LICENSE.vkd3d-proton", "LICENSE.dxvk"].map { "\(releaseLicenseFolder)/\($0)" })
        // The archive also contains Apple's shader converter. Extract only the open-source renderer and its license.
        try ProcessRunner.runChecked(tar, arguments: ["-xf", moltenVK.path, "-C", scratch.path]
            + nativeReleaseFiles.map { "\(releaseNativeFolder)/\($0)" })
        return (scratch.appendingPathComponent(releaseWindowsFolder), scratch.appendingPathComponent(releaseNativeFolder),
                scratch.appendingPathComponent(releaseLicenseFolder))
    }

    /// Wine looks for this marker in the PE's DOS stub when loading DLLs from its builtin search path.
    private static let dosStub = Data([0x0e, 0x1f, 0xba, 0x0e, 0x00, 0xb4, 0x09, 0xcd, 0x21, 0xb8, 0x01, 0x4c, 0xcd, 0x21, 0x54, 0x68, 0x69])
    private static let builtinMarker = Data("Wine builtin DLL\0".utf8)

    static func builtinModule(_ original: Data) throws -> Data {
        try changeModuleStub(original, from: dosStub, to: builtinMarker)
    }

    static func nativeModule(_ original: Data) throws -> Data {
        try changeModuleStub(original, from: builtinMarker, to: dosStub)
    }

    private static func changeModuleStub(_ original: Data, from: Data, to: Data) throws -> Data {
        let range = 64..<(64 + from.count)
        guard original.count >= range.upperBound, original[range] == from else { throw CocoaError(.fileReadCorruptFile) }
        var data = original
        data.replaceSubrange(range, with: to)
        return data
    }

    private static func forwardingModule(_ original: Data) throws -> Data {
        let name = Data("\0d3d12.dll\0".utf8)
        guard let range = original.range(of: name),
              original.range(of: name, in: range.upperBound..<original.endIndex) == nil else { throw CocoaError(.fileReadCorruptFile) }
        var data = original
        data.replaceSubrange(range, with: Data("\0avk12.dll\0".utf8))
        return data
    }

    static func recommendedMemoryBudgetsMB(physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> (vramMB: Int, sharedMB: Int) {
        let mib = Int(physicalMemoryBytes / (1024 * 1024))
        if mib <= 16_384 { return (4096, 2048) }
        if mib <= 24_576 { return (6144, 3072) }
        if mib <= 32_768 { return (8192, 4096) }
        return (min(16_384, max(8192, (mib * 45) / 100)), min(8192, max(4096, (mib * 25) / 100)))
    }

    static func environment(in runtime: WineRuntime, container: Container) -> [String: String] {
        let root = directory(in: runtime)
        let mapper = WinePathMapper(prefix: container.prefixURL)
        let budgets = recommendedMemoryBudgetsMB()
        var dlls = container.settings.dllOverrides
        for name in windowsLibraries { dlls[name] = "b" }
        dlls["avk12"] = "n"
        dlls["targethardwareprofiler"] = "d"
        dlls["winemenubuilder.exe"] = "d"
        return [
            "CELL_HORIZON4_VULKAN_ACTIVE": "1",
            "CELL_METAL_DUAL_SRC_MRT_FIX": "1",
            "CELL_VULKAN_GPU": "apple",
            "CELL_VULKAN_VRAM_BUDGET_MB": "\(budgets.vramMB)",
            "WINEDLLPATH_PREPEND": root.appendingPathComponent("wine").path,
            "HB_D3D12_REAL": "avk12.dll",
            "HB_D3D12_TSSHIM": "0",
            "WINEDLLOVERRIDES": dlls.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";"),
            "DYLD_LIBRARY_PATH": root.path,
            "CX_GRAPHICS_BACKEND": "wined3d",
            "CX_ACTIVE_GRAPHICS_BACKEND": "wined3d",
            "CX_LIBVULKAN": root.appendingPathComponent("libMoltenVK.dylib").path,
            "VK_DRIVER_FILES": root.appendingPathComponent("MoltenVK_icd.json").path,
            "VK_ICD_FILENAMES": root.appendingPathComponent("MoltenVK_icd.json").path,
            "VKD3D_SHADER_CACHE_PATH": mapper.windowsPath(for: root),
            "WINEDEBUG": "-all",
            "DXVK_LOG_LEVEL": "none",
            "DXVK_CONFIG": "dxgi.maxDeviceMemory = \(budgets.vramMB); dxgi.maxSharedMemory = \(budgets.sharedMB)",
            "METALSHARP_MSC": "0",
            "MVK_CONFIG_BINARY_ARCHIVE": "0",
            "MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM": "3",
            "MVK_CONFIG_USE_COMMAND_POOLING": "0"
        ]
    }
}
