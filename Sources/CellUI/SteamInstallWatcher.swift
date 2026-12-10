import Foundation

/// Steam can rewrite a manifest in place or replace it with a temporary file.
@MainActor
final class SteamInstallWatcher {
    private var sources: [URL: DispatchSourceFileSystemObject] = [:]

    func watch(_ directories: [URL], onChange: @escaping @MainActor () -> Void) {
        var paths = Set(directories)
        for directory in directories {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            paths.formUnion(files.filter {
                ($0.lastPathComponent.hasPrefix("appmanifest_") && $0.pathExtension == "acf")
                    || $0.lastPathComponent == "libraryfolders.vdf"
            })
        }
        for path in Set(sources.keys).subtracting(paths) {
            sources.removeValue(forKey: path)?.cancel()
        }
        for path in paths where sources[path] == nil {
            let descriptor = open(path.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .revoke], queue: .main)
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let current = self.sources[path] else { return }
                    if !current.data.intersection([.rename, .delete, .revoke]).isEmpty {
                        self.sources.removeValue(forKey: path)?.cancel()
                    }
                    onChange()
                }
            }
            sources[path] = source
            source.resume()
        }
    }
}
