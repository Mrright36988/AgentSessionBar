import Foundation

/// The same bounded set of local Codex homes feeds both session discovery and usage.
public enum CodexHomes {
    public static func discover(userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                                environmentHome: String? = nil) -> [URL] {
        var homes = [userHome.appendingPathComponent(".codex")]
        func add(_ path: String) {
            if path.hasPrefix("~/") { homes.append(userHome.appendingPathComponent(String(path.dropFirst(2)))) }
            else if path.hasPrefix("/") { homes.append(URL(fileURLWithPath: path, isDirectory: true)) }
        }
        if let environmentHome { add(environmentHome) }
        else if userHome == FileManager.default.homeDirectoryForCurrentUser,
                let path = ProcessInfo.processInfo.environment["CODEX_HOME"] { add(path) }

        let settings = userHome.appendingPathComponent(".t3/userdata/settings.json")
        if let data = try? Data(contentsOf: settings),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let instances = object["providerInstances"] as? [String: Any] {
            for id in instances.keys.sorted() {
                guard let instance = instances[id] as? [String: Any],
                      instance["driver"] as? String == "codex", instance["enabled"] as? Bool == true,
                      let config = instance["config"] as? [String: Any], let path = config["homePath"] as? String else { continue }
                add(path)
            }
        }
        let orca = userHome.appendingPathComponent("Library/Application Support/orca/codex-runtime-home/home")
        if FileManager.default.fileExists(atPath: orca.path) { homes.append(orca) }
        var seen: Set<String> = []
        return homes.map { $0.resolvingSymlinksInPath() }.filter { seen.insert($0.path).inserted }
    }

    /// Shadow homes can link just `sessions`, not the home itself. Keep its first owner's index.
    static func directories(in homes: [URL], includingArchives: Bool = false) -> [(home: URL, directory: URL)] {
        var seen: Set<String> = []
        var roots: [(URL, URL)] = []
        for home in homes {
            for name in includingArchives ? ["sessions", "archived_sessions"] : ["sessions"] {
                let directory = home.appendingPathComponent(name).resolvingSymlinksInPath()
                guard directory.path != "/", !directory.pathComponents.contains("backups"),
                      !homes.contains(where: { $0.path == directory.path || $0.path.hasPrefix(directory.path + "/") }) else { continue }
                if seen.insert(directory.path).inserted { roots.append((home, directory)) }
            }
        }
        return roots
    }

    /// Missing roots are normal. Other I/O errors make usage incomplete without hiding readable files.
    @discardableResult
    static func forEachLog(in directory: URL, since cutoff: Date, _ visit: (URL, Date) -> Void) -> Bool {
        do {
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return false }
        } catch {
            let error = error as NSError
            return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        var complete = true
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
            complete = false
            return true
        }) else { return false }
        for case let file as URL in files {
            if file.lastPathComponent == "backups" { files.skipDescendants(); continue }
            guard file.pathExtension == "jsonl" else { continue }
            do {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true else { continue }
                guard let modified = values.contentModificationDate else { complete = false; continue }
                if modified >= cutoff { visit(file, modified) }
            } catch { complete = false }
        }
        return complete
    }
}
