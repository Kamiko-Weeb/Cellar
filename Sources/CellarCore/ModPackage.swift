import Foundation

/// A game that mods install into: a folder inside (or reachable from) one bottle.
public struct ModGame: Hashable, Sendable, Identifiable {
    public let name: String
    public let folder: URL
    public let bottle: Bottle

    public init(name: String, folder: URL, bottle: Bottle) {
        self.name = name
        // One spelling per folder (`/tmp` and `/private/tmp`, or a bottle's drive_c link), since mods are filed by path.
        self.folder = folder.resolvingSymlinksInPath()
        self.bottle = bottle
    }

    public var id: String { folder.path }
}

/// Something a mod needs: another mod's capability (`provides`), or a Windows runtime (`runtime.…`).
public struct ModRequirement: Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public var minVersion: String?
    public var url: URL?

    public init(id: String, name: String, minVersion: String? = nil, url: URL? = nil) {
        self.id = id
        self.name = name
        self.minVersion = minVersion
        self.url = url
    }
}

/// One file of a mod: where it sits in the stored package, where it goes in the game folder,
/// and its SHA-256, which tells Cellar's files apart from ones changed later.
public struct ModFile: Codable, Hashable, Sendable {
    public let source: String
    public let target: String
    public var sha256 = ""
}

/// What installing one package would do, worked out from its files alone. Nothing is run.
public struct ModPlan: Sendable {
    public var name: String
    public var version: String?
    public var kind: String
    public var files: [ModFile]
    public var provides: [String] = []
    public var requires: [ModRequirement] = []
    /// False when nothing documents what the mod needs, so "no missing dependencies" isn't a promise.
    public var dependenciesKnown = true
    public var dllOverrides: [String] = []
    /// Shown before installing: online-only warnings, files left out, version caveats.
    public var notes: [String] = []
    /// No rule recognised the package, so the user has to pick a folder inside the game.
    public var needsDestination = false
}

public enum ModError: LocalizedError, Equatable {
    case program(String)
    case unreadable(String)
    case tooLarge(String)
    case unsafe(String)
    case empty(String)
    case wrongArchitecture(String)
    case bottleRunning(String)
    case gameMissing(String)
    case alreadyInstalled(String)
    case conflict([String])
    case missingDependencies(String, [String])
    case neededBy(String, [String])
    case circular([String])
    case packageMissing(String)
    case changedFiles([String])

    public var errorDescription: String? {
        switch self {
        case .program(let name):
            "\(name) is a Windows program. Cellar never runs imported files. To run an installer, use Run Program…, which runs it inside the bottle."
        case .unreadable(let name):
            "Couldn't open \(name). It may be damaged, password-protected, or in a format macOS can't read."
        case .tooLarge(let name):
            "\(name) unpacks to more than Cellar allows (16 GB or 100,000 files)."
        case .unsafe(let detail):
            "Refused an unsafe package: \(detail)"
        case .empty(let name):
            "\(name) has no files to install."
        case .wrongArchitecture(let detail):
            detail
        case .bottleRunning(let bottle):
            "\(bottle) is running. Stop it before changing mods, so Wine doesn't have the files open."
        case .gameMissing(let path):
            "The game folder isn't available (\(path)). If it's on an external drive, plug it in."
        case .alreadyInstalled(let name):
            "\(name) is already installed for this game. Uninstall it first to replace it."
        case .conflict(let lines):
            "Files clash with installed mods:\n" + lines.joined(separator: "\n")
        case .missingDependencies(let name, let needs):
            "\(name) needs " + needs.formatted(.list(type: .and)) + " first."
        case .neededBy(let name, let users):
            "\(users.formatted(.list(type: .and))) needs \(name). Turn \(users.count == 1 ? "it" : "them") off first."
        case .circular(let names):
            "These packages depend on each other in a loop: " + names.joined(separator: ", ")
        case .packageMissing(let name):
            "Cellar's stored copy of \(name) is missing or changed. Import it again."
        case .changedFiles(let lines):
            lines.joined(separator: "\n")
        }
    }
}

/// Turns dropped files, folders and archives into a staged folder of plain files, then works out
/// where they belong. Imported packages are untrusted: nothing is run, links are refused, and
/// archives are size-checked before macOS's own libarchive (`/usr/bin/tar`) unpacks them.
public enum ModImport {
    static let archiveTypes: Set = ["zip", "7z", "rar"]
    static let programTypes: Set = ["exe", "msi", "bat", "cmd", "com", "scr", "ps1", "vbs"]
    static let maxEntries = 100_000

    /// Copies or extracts `source` into `folder`.
    public static func stage(_ source: URL, into folder: URL, maxBytes: Int64 = 16 << 30) throws {
        let fm = FileManager.default
        let name = source.lastPathComponent
        let ext = source.pathExtension.lowercased()
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw ModError.unsafe("\(name) is a symbolic link.") }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if values.isDirectory == true {
            try rejectLinks(in: source)
            try fm.copyItem(at: source, to: folder.appending(path: name))
        } else if archiveTypes.contains(ext) {
            try checkSize(of: source, maxBytes: maxBytes)
            // libarchive refuses absolute paths and "..", and won't write through links it extracted.
            guard tar(["-xf", source.path, "-C", folder.path]).status == 0 else { throw ModError.unreadable(name) }
        } else if programTypes.contains(ext) {
            throw ModError.program(name)
        } else {
            try fm.copyItem(at: source, to: folder.appending(path: name))
        }
        try rejectLinks(in: folder)
        guard !files(in: folder).isEmpty else { throw ModError.empty(name) }
    }

    /// Reads the archive's table of contents first, so a "zip bomb" is refused before it fills the disk.
    static func checkSize(of archive: URL, maxBytes: Int64) throws {
        let listing = tar(["-tvf", archive.path])
        guard listing.status == 0 else { throw ModError.unreadable(archive.lastPathComponent) }
        var total: Int64 = 0
        var count = 0
        // Lines look like `ls -l`: mode, links, owner, group, size, date…, name.
        for line in listing.output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard fields.count > 4, let size = Int64(fields[4]) else { continue }
            total += size
            count += 1
        }
        guard total <= maxBytes, count <= maxEntries else { throw ModError.tooLarge(archive.lastPathComponent) }
    }

    static func rejectLinks(in folder: URL) throws {
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey])
        while let url = enumerator?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                throw ModError.unsafe("it contains a symbolic link (\(url.lastPathComponent)).")
            }
        }
    }

    /// Regular files under `folder`, as sorted relative paths.
    static func files(in folder: URL) -> [String] {
        let base = folder.standardizedFileURL.path + "/"
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        var paths: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            let relative = String(path.dropFirst(base.count))
            // macOS metadata, never part of a mod.
            guard !relative.split(separator: "/").contains(where: { $0 == ".DS_Store" || $0.hasPrefix("._") || $0 == "__MACOSX" }) else { continue }
            paths.append(relative)
        }
        return paths.sorted()
    }

    static func tar(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// Where a staged package's files go. Recognised layouts follow each loader's own documentation;
/// anything else waits for the user to pick a folder (`destination`), relative to the game folder.
public enum ModRules {
    static let scriptHookV = ModRequirement(id: "gta5.scripthookv", name: "Script Hook V", url: URL(string: "https://www.dev-c.com/gtav/scripthookv/"))
    static let asiLoader = ModRequirement(id: "gta5.asiloader", name: "an ASI loader (comes with Script Hook V)", url: URL(string: "https://www.dev-c.com/gtav/scripthookv/"))
    static let scriptHookVDotNet = ModRequirement(id: "gta5.shvdn", name: "ScriptHookVDotNet", url: URL(string: "https://github.com/scripthookvdotnet/scripthookvdotnet/releases"))
    static let dotNet48 = ModRequirement(id: "runtime.dotnet48", name: ".NET Framework 4.8", url: URL(string: "https://dotnet.microsoft.com/download/dotnet-framework/net48"))
    static let vcRuntime = ModRequirement(id: "runtime.vc14x64", name: "the Visual C++ Redistributable (x64)", url: URL(string: "https://learn.microsoft.com/cpp/windows/latest-supported-vc-redist"))
    static let bepInEx = ModRequirement(id: "bepinex", name: "BepInEx", url: URL(string: "https://github.com/BepInEx/BepInEx/releases"))

    public static func plan(for root: URL, named name: String, game: ModGame, destination: String? = nil) throws -> ModPlan {
        let files = ModImport.files(in: root)
        if let destination {
            let prefix = destination.isEmpty ? "" : destination + "/"
            var plan = ModPlan(name: name, kind: "Files", files: files.map { ModFile(source: $0, target: prefix + $0) })
            plan.dependenciesKnown = false
            return plan
        }
        if let exe = gtaExecutable(in: game.folder), let plan = gtaPlan(files, root: root, name: name, exe: exe) {
            return plan
        }
        if let exe = unityExecutable(in: game.folder), let plan = try bepInExPlan(files, root: root, name: name, game: game.folder, exe: exe) {
            return plan
        }
        var plan = ModPlan(name: name, kind: "Files", files: [])
        plan.needsDestination = true
        plan.dependenciesKnown = false
        return plan
    }

    /// The executable a DLL override is scoped to, so overrides never touch other programs in the bottle.
    public static func executable(in folder: URL) -> String? {
        gtaExecutable(in: folder) ?? unityExecutable(in: folder)
    }

    // MARK: GTA V (Script Hook V, ASI loader, ScriptHookVDotNet)

    static func gtaExecutable(in folder: URL) -> String? {
        ["GTA5.exe", "GTA5_Enhanced.exe"].first { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
    }

    static func gtaPlan(_ files: [String], root: URL, name: String, exe: String) -> ModPlan? {
        let online = "Single-player only. Script Hook V closes the game if you join GTA Online."
        if let hook = files.first(where: { fileName($0) == "scripthookv.dll" }) {
            var plan = ModPlan(name: "Script Hook V", kind: "Mod loader", files: topLevel(files, in: parent(hook)))
            plan.provides = [scriptHookV.id]
            if plan.files.contains(where: { $0.target.lowercased() == "dinput8.dll" }) {
                plan.provides.append(asiLoader.id)
                // Wine uses its own dinput8 first; the ASI loader only runs as a native override.
                plan.dllOverrides = ["dinput8"]
            }
            plan.notes = [online, "Script Hook V only loads on the game version it was built for. After a game update, update Script Hook V too."]
            return plan
        }
        if let loader = files.first(where: { ["scripthookvdotnet.asi", "scripthookvdotnet-loader.asi"].contains(fileName($0)) }) {
            // Its readme: copy the zip's root files next to GTA5.exe, but not README.txt or the folders.
            var plan = ModPlan(name: "ScriptHookVDotNet", kind: "Dependency", files: topLevel(files, in: parent(loader)))
            plan.provides = [scriptHookVDotNet.id]
            plan.requires = [scriptHookV, asiLoader, dotNet48, vcRuntime]
            plan.notes = [online]
            return plan
        }
        let asiFolders = Set(files.filter { fileExtension($0) == "asi" }.map(parent))
        if asiFolders.isEmpty, let loader = files.first(where: { fileName($0) == "dinput8.dll" }) {
            var plan = ModPlan(name: "ASI Loader", kind: "Mod loader", files: topLevel(files, in: parent(loader)))
            plan.provides = [asiLoader.id]
            plan.dllOverrides = ["dinput8"]
            return plan
        }
        if asiFolders.count == 1, let folder = asiFolders.first {
            // An ASI mod goes next to GTA5.exe together with whatever sits beside it (its .ini, data folders).
            let inside = files.filter { isInside($0, folder) && !isReadme($0) }
            var plan = ModPlan(name: name, kind: "ASI mod", files: inside.map { ModFile(source: $0, target: relative($0, to: folder)) })
            plan.requires = [asiLoader]
            plan.dependenciesKnown = false
            return plan
        }
        if asiFolders.isEmpty {
            // ScriptHookVDotNet scripts: a `scripts` folder, or loose .cs/.vb files and .NET DLLs built against it.
            let scripts = files.compactMap { path -> (String, String)? in
                let parts = path.split(separator: "/").map(String.init)
                guard let index = parts.firstIndex(where: { $0.lowercased() == "scripts" }), index < parts.count - 1 else { return nil }
                return (path, "scripts/" + parts[(index + 1)...].joined(separator: "/"))
            }
            let loose = files.filter {
                ["cs", "vb"].contains(fileExtension($0)) || (fileExtension($0) == "dll" && references("ScriptHookVDotNet", in: root.appending(path: $0)))
            }
            let mapped = scripts.isEmpty ? loose.map { ($0, "scripts/" + fileName($0, keepCase: true)) } : scripts
            guard !mapped.isEmpty else { return nil }
            var plan = ModPlan(name: name, kind: "Script", files: mapped.map { ModFile(source: $0.0, target: $0.1) })
            plan.requires = [scriptHookVDotNet]
            plan.dependenciesKnown = false
            let skipped = Set(files).subtracting(mapped.map(\.0)).filter { !isReadme($0) }.sorted()
            if !skipped.isEmpty {
                plan.notes = ["Not installed, because their place isn't documented: " + skipped.joined(separator: ", ")]
            }
            return plan
        }
        return nil
    }

    /// .NET assemblies name the assemblies they reference in plain text, so this finds
    /// ScriptHookVDotNet scripts without loading or running them.
    static func references(_ assembly: String, in file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16 << 20)) ?? Data()
        return data.range(of: Data(assembly.utf8)) != nil
    }

    // MARK: BepInEx (Unity games)

    static func unityExecutable(in folder: URL) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appending(path: "UnityPlayer.dll").path) else { return nil }
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.first { $0.lowercased().hasSuffix(".exe") && names.contains(($0 as NSString).deletingPathExtension + "_Data") }
    }

    static func bepInExPlan(_ files: [String], root: URL, name: String, game: URL, exe: String) throws -> ModPlan? {
        let manifestPath = files.filter { fileName($0) == "manifest.json" }.min { $0.count < $1.count }
        let manifest = manifestPath.flatMap { try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: $0))) as? [String: Any] }
        let modName = manifest?["name"] as? String ?? name
        let version = manifest?["version_number"] as? String

        if let proxy = files.first(where: { fileName($0) == "winhttp.dll" }),
           files.contains(where: { fileName($0) == "doorstop_config.ini" && parent($0) == parent(proxy) }) {
            let folder = parent(proxy)
            let gameMachine = machine(of: game.appending(path: exe))
            let proxyMachine = machine(of: root.appending(path: proxy))
            if let gameMachine, let proxyMachine, gameMachine != proxyMachine {
                throw ModError.wrongArchitecture("This BepInEx build is \(bits(proxyMachine)), but \(exe) is \(bits(gameMachine)). Download the \(bits(gameMachine)) build.")
            }
            let inside = files.filter { isInside($0, folder) && !isPackageMetadata(relative($0, to: folder)) }
            var plan = ModPlan(name: "BepInEx", version: version, kind: "Mod loader", files: inside.map { ModFile(source: $0, target: relative($0, to: folder)) })
            plan.provides = [bepInEx.id, "ts:" + modName.lowercased()]
            // BepInEx's Proton/Wine guide: it loads through a winhttp proxy that Wine only uses as a native override.
            plan.dllOverrides = ["winhttp"]
            return plan
        }

        let base = manifestPath.map(parent)
        guard base != nil || files.contains(where: { fileExtension($0) == "dll" }) else { return nil }
        let pluginFolder = modName.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        var mapped: [ModFile] = []
        for path in files {
            let inner = base.map { relative(path, to: $0) } ?? path
            guard base.map({ isInside(path, $0) }) ?? true else { continue }
            if isPackageMetadata(inner) { continue }
            let parts = inner.split(separator: "/", maxSplits: 1).map(String.init)
            let target: String
            switch parts.count > 1 ? parts[0].lowercased() : "" {
            case "bepinex": target = "BepInEx/" + parts[1]
            case "plugins", "patchers": target = "BepInEx/\(parts[0].lowercased())/\(pluginFolder)/" + parts[1]
            case "config": target = "BepInEx/config/" + parts[1]
            default: target = "BepInEx/plugins/\(pluginFolder)/" + inner
            }
            mapped.append(ModFile(source: path, target: target))
        }
        guard !mapped.isEmpty else { return nil }
        var plan = ModPlan(name: modName, version: version, kind: "BepInEx plugin", files: mapped)
        plan.provides = ["ts:" + modName.lowercased()]
        if let dependencies = manifest?["dependencies"] as? [String] {
            plan.requires = dependencies.compactMap(thunderstoreRequirement)
            if !plan.requires.contains(where: { $0.id == bepInEx.id }) { plan.requires.append(bepInEx) }
        } else {
            plan.requires = [bepInEx]
            plan.dependenciesKnown = false
        }
        return plan
    }

    /// "Team-Name-1.2.3" → needs Name, version 1.2.3 or later. BepInExPack variants all mean the loader.
    static func thunderstoreRequirement(_ text: String) -> ModRequirement? {
        let parts = text.split(separator: "-").map(String.init)
        guard parts.count >= 3 else { return nil }
        let name = parts[1...].dropLast().joined(separator: "-")
        if name.lowercased().hasPrefix("bepinexpack") {
            return ModRequirement(id: bepInEx.id, name: "BepInEx", minVersion: nil, url: bepInEx.url)
        }
        return ModRequirement(id: "ts:" + name.lowercased(), name: name, minVersion: parts.last,
                              url: URL(string: "https://thunderstore.io/package/\(parts[0])/\(name)/"))
    }

    /// The CPU a Windows executable or DLL was built for, from its PE header: 0x8664 is x64, 0x14c is x86.
    static func machine(of file: URL) -> UInt16? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), data.count > 0x40, data.prefix(2) == Data("MZ".utf8) else { return nil }
        let offset = Int(data[0x3C]) | Int(data[0x3D]) << 8 | Int(data[0x3E]) << 16 | Int(data[0x3F]) << 24
        guard offset + 6 <= data.count, data[offset..<offset + 4] == Data([0x50, 0x45, 0, 0]) else { return nil }
        return UInt16(data[offset + 4]) | UInt16(data[offset + 5]) << 8
    }

    static func bits(_ machine: UInt16) -> String { machine == 0x8664 ? "64-bit" : "32-bit" }

    // MARK: Paths

    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    static func fileName(_ path: String, keepCase: Bool = false) -> String {
        let name = (path as NSString).lastPathComponent
        return keepCase ? name : name.lowercased()
    }
    static func fileExtension(_ path: String) -> String { (path as NSString).pathExtension.lowercased() }
    static func relative(_ path: String, to folder: String) -> String { folder.isEmpty ? path : String(path.dropFirst(folder.count + 1)) }
    static func isInside(_ path: String, _ folder: String) -> Bool { folder.isEmpty || path.hasPrefix(folder + "/") }
    static func isReadme(_ path: String) -> Bool {
        let name = fileName(path)
        return ["readme", "changelog", "license"].contains { name.hasPrefix($0) }
    }
    static func isPackageMetadata(_ path: String) -> Bool {
        !path.contains("/") && (["manifest.json", "icon.png"].contains(path.lowercased()) || isReadme(path))
    }

    /// Files sitting directly in `folder` (not in its subfolders), minus readmes, installed next to the game's executable.
    static func topLevel(_ files: [String], in folder: String) -> [ModFile] {
        files.filter { parent($0) == folder && !isReadme($0) }.map { ModFile(source: $0, target: fileName($0, keepCase: true)) }
    }
}
