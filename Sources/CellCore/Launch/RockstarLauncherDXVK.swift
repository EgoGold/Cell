import Foundation

/// A Vulkan renderer for the Rockstar launcher and sign-in windows. Keep the Wine
/// loader used by Steam so its child processes retain the same wineserver connection.
enum RockstarLauncherDXVK {
    static let programs = ["launcher.exe", "launcherpatcher.exe", "socialclubhelper.exe"]
    private static let modules = ["d3d10core", "d3d11", "dxgi", "d3d12", "d3d12core"]

    static var overlayRoot: URL {
        CellPaths.root.appendingPathComponent("Support/Rockstar-Vulkan-6.0", isDirectory: true)
    }

    static var wineDirectory: URL {
        overlayRoot.appendingPathComponent("wine", isDirectory: true)
    }

    static func isLauncherProgram(_ name: String) -> Bool {
        programs.contains(name.lowercased())
    }

    static func applies(to app: AppEntry, fixes: ResolvedFixes) -> Bool {
        guard ProgramSettings.programs(of: app).contains(where: isLauncherProgram) else { return false }
        if fixes.plugins.contains(where: { $0.id == "dev.cell.app.rockstar-games-launcher" }) { return true }
        let path = (app.analysis?.analyzedExecutable ?? app.windowsPath ?? "").lowercased()
        return path.contains("rockstar games")
    }

    static func isNeeded(in container: Container, apps: [AppEntry]) -> Bool {
        for app in apps {
            if app.steamAppID == "3240220" { return true }
            let programs = ProgramSettings.programs(of: app)
            if programs.contains("gta5_enhanced.exe") { return true }
            if programs.contains(where: isLauncherProgram) {
                let path = (app.analysis?.analyzedExecutable ?? app.windowsPath ?? "").lowercased()
                if path.contains("rockstar games") { return true }
            }
        }
        return FileManager.default.fileExists(
            atPath: container.driveC.appendingPathComponent("Program Files/Rockstar Games/Launcher/Launcher.exe").path
        )
    }

    static var isPrepared: Bool {
        let required = modules.map { "wine/x86_64-windows/\($0).dll" }
            + Horizon4Vulkan.nativeReleaseFiles
            + ["LICENSE.dxvk", "LICENSE.vkd3d-proton"]
        return required.allSatisfy { FileManager.default.fileExists(atPath: overlayRoot.appendingPathComponent($0).path) }
    }

    static func prepare(runtimes: [WineRuntime], status: Launcher.StatusHandler?) async throws {
        guard !isPrepared else { return }
        status?("Preparing Rockstar Games Launcher’s Direct3D renderer…")
        let scratch = try CellPaths.makeScratchDirectory(prefix: "rockstar-dxvk")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: scratch) }

        let staging = scratch.appendingPathComponent("Rockstar-Vulkan-6.0", isDirectory: true)
        let stagingWindows = staging.appendingPathComponent("wine/x86_64-windows", isDirectory: true)
        try fm.createDirectory(at: stagingWindows, withIntermediateDirectories: true)

        let licenses = ["LICENSE.dxvk", "LICENSE.vkd3d-proton"]
        if let installed = runtimes.first(where: Horizon4Vulkan.isPrepared).map(Horizon4Vulkan.directory) {
            let sourceWindows = installed.appendingPathComponent("wine/x86_64-windows", isDirectory: true)
            for module in modules {
                let dll = module + ".dll"
                try FileOps.cloneItem(at: sourceWindows.appendingPathComponent(dll),
                                      to: stagingWindows.appendingPathComponent(dll))
            }
            for name in Horizon4Vulkan.nativeReleaseFiles + licenses + ["avk12.dll"] {
                try FileOps.cloneItem(at: installed.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
        } else {
            let (windows, native, licenseFiles) = try await Horizon4Vulkan.extractRelease(
                in: scratch, dllNames: modules, title: "Rockstar Games Launcher"
            )
            for module in modules {
                let dll = module + ".dll"
                let raw = try Data(contentsOf: windows.appendingPathComponent(dll))
                let builtin = try Horizon4Vulkan.builtinModule(raw)
                let data = module == "d3d12core" ? try Horizon4Vulkan.disableShaderConverterBridge(builtin) : builtin
                try data.write(to: stagingWindows.appendingPathComponent(dll), options: .atomic)
            }
            for name in Horizon4Vulkan.nativeReleaseFiles {
                try FileOps.cloneItem(at: native.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
            for name in licenses {
                try FileOps.cloneItem(at: licenseFiles.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
        }

        try fm.createDirectory(at: overlayRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try withFileLock(overlayRoot) {
            guard !isPrepared else { return }
            if fm.fileExists(atPath: overlayRoot.path) { try fm.removeItem(at: overlayRoot) }
            try fm.moveItem(at: staging, to: overlayRoot)
        }
    }

    /// A reused Horizon overlay has a proxy that loads avk12.dll from System32.
    /// An overlay built directly from the public release needs no extra DLL.
    static func installForwarderIfNeeded(in container: Container) throws {
        let name = "avk12.dll"
        let source = overlayRoot.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let target = container.driveC.appendingPathComponent("windows/system32/" + name)
        // Horizon uses the same provider. Do not take ownership away from its marker.
        if (try? FileOps.sha256(of: target)) == (try FileOps.sha256(of: source)) { return }
        try HorizonCompatibility.installDLL(source, at: target,
            marker: container.directory.appendingPathComponent("rockstar-vulkan-avk12.sha256"),
            title: "Rockstar Games Launcher")
    }

    static func environment(settings: ContainerSettings) -> [String: String] {
        let moltenVK = overlayRoot.appendingPathComponent("libMoltenVK.dylib").path
        let icd = overlayRoot.appendingPathComponent("MoltenVK_icd.json").path
        var dlls = Dictionary(uniqueKeysWithValues: modules.map { ($0, "b") })
        let usesProxy = FileManager.default.fileExists(atPath: overlayRoot.appendingPathComponent("avk12.dll").path)
        if usesProxy { dlls["avk12"] = "n" }
        var environment = [
            "WINEDLLPATH_PREPEND": wineDirectory.path,
            "WINEDLLOVERRIDES": WineEnvironment.dllOverrideList(settings: settings, appOverrides: dlls),
            "CELL_GRAPHICS": GraphicsBackend.dxvk.rawValue,
            "CELL_VULKAN_GPU": "apple",
            "CELL_MOLTENVK_OVERRIDE": moltenVK,
            "CX_GRAPHICS_BACKEND": "wined3d",
            "CX_ACTIVE_GRAPHICS_BACKEND": "wined3d",
            "CX_LIBVULKAN": moltenVK,
            "VK_DRIVER_FILES": icd,
            "VK_ICD_FILENAMES": icd,
            "METALSHARP_MSC": "0",
            "MVK_CONFIG_BINARY_ARCHIVE": "0",
            "MVK_CONFIG_USE_COMMAND_POOLING": "0",
            "DXVK_LOG_LEVEL": "none",
        ]
        if usesProxy {
            environment["HB_D3D12_REAL"] = "avk12.dll"
            environment["HB_D3D12_TSSHIM"] = "0"
        }
        return environment
    }
}
