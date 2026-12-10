import Foundation

/// The pinned Wine build links some address-wait records to a thread's stack.
/// Horizon 5 can leave those records behind when a worker exits. Its loader
/// uses the same wineserver and prefix with a process-owned address-wait queue.
enum Horizon5AddressWait {
    private static let patchedDLL = "lib/wine/x86_64-windows/ntdll.dll"
    private static let localFiles = ["bin/wine", "lib/wine/x86_64-unix/ntdll.so",
                                     "lib/wine/x86_64-unix/wine", patchedDLL]

    private static func directory(in runtime: WineRuntime) -> URL {
        HorizonCompatibility.overlay(in: runtime, for: .five).appendingPathComponent("AddressWait-v1")
    }

    static func loader(in runtime: WineRuntime) -> URL? {
        let root = directory(in: runtime)
        let loader = root.appendingPathComponent(runtime.loaderRelativePath)
        guard FileManager.default.isExecutableFile(atPath: loader.path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent(patchedDLL).path) else { return nil }
        return loader
    }

    static func prepare(in runtime: WineRuntime) throws {
        let source = runtime.wineRoot.appendingPathComponent(patchedDLL)
        guard (try? FileOps.sha256(of: source)) == sourceDigest else { return }
        let root = directory(in: runtime)
        try withFileLock(root) {
            if loader(in: runtime) != nil,
               (try? FileOps.sha256(of: root.appendingPathComponent(patchedDLL))) == resultDigest {
                removeStaleLoaderAliases(in: root, sourceRoot: runtime.wineRoot)
                return
            }

            let data = try Data(contentsOf: source)
            let image = try repairedImage(data)
            let staging = try CellPaths.makeScratchDirectory(prefix: "horizon5-address-wait")
            let fm = FileManager.default
            defer { try? fm.removeItem(at: staging) }
            try linkRuntime(runtime.wineRoot, into: staging)
            let stagedDLL = staging.appendingPathComponent(patchedDLL)
            try image.write(to: stagedDLL, options: .atomic)
            guard try FileOps.sha256(of: stagedDLL) == resultDigest else { throw CocoaError(.fileWriteUnknown) }
            if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
            try fm.moveItem(at: staging, to: root)
        }
    }

    private static func fileInode(at url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return number.uint64Value
    }

    /// Process-name aliases created by libdockname are hard links to the base Wine loader.
    /// Remove symlinks to those aliases inside AddressWait-v1 so libdockname can link its own loader.
    private static func removeStaleLoaderAliases(in overlayRoot: URL, sourceRoot: URL) {
        let fm = FileManager.default
        for directory in ["bin", "lib/wine/x86_64-unix"] {
            let sourceDir = sourceRoot.appendingPathComponent(directory)
            let overlayDir = overlayRoot.appendingPathComponent(directory)
            let loaderInodes = Set(["wine", "wine64"].compactMap { fileInode(at: sourceDir.appendingPathComponent($0)) })
            guard !loaderInodes.isEmpty,
                  let items = try? fm.contentsOfDirectory(at: overlayDir, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
                continue
            }
            for item in items {
                guard (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true else { continue }
                let resolved = item.resolvingSymlinksInPath()
                if let inode = fileInode(at: resolved), loaderInodes.contains(inode) {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    /// Stage only the loader and its paired ntdll files locally. Keep the original
    /// Wine engine available to other games in the layer.
    private static func linkRuntime(_ source: URL, into destination: URL, subpath: String = "") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let loaderInodes: Set<UInt64>
        if subpath == "bin/" || subpath == "lib/wine/x86_64-unix/" {
            loaderInodes = Set(["wine", "wine64"].compactMap { fileInode(at: source.appendingPathComponent($0)) })
        } else {
            loaderInodes = []
        }
        for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let name = item.lastPathComponent
            let path = subpath + name
            let target = destination.appendingPathComponent(name)
            if path == patchedDLL { continue }
            if localFiles.contains(path) {
                try FileOps.cloneItem(at: item, to: target)
            } else if localFiles.contains(where: { $0.hasPrefix(path + "/") }) {
                try linkRuntime(item, into: target, subpath: path + "/")
            } else if !loaderInodes.isEmpty, let inode = fileInode(at: item), loaderInodes.contains(inode) {
                continue
            } else {
                try fm.createSymbolicLink(at: target, withDestinationURL: item)
            }
        }
    }

    private static func repairedImage(_ original: Data) throws -> Data {
        guard let code = Data(base64Encoded: sectionData, options: .ignoreUnknownCharacters),
              let unwind = Data(base64Encoded: newUnwind), original.count == originalSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var image = original
        for (offset, bytes) in headerAndEntryEdits {
            image.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        image.append(Data(repeating: 0, count: newSectionOffset - image.count))
        image.append(code)
        image.append(original[originalUnwindRange])
        image.append(unwind)
        image.append(Data(repeating: 0, count: repairedSize - image.count))
        return image
    }
}
