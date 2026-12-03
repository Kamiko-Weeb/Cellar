import Foundation

/// A game that mods install into: a folder inside (or reachable from) one bottle.
public struct ModGame: Hashable, Sendable, Identifiable {
    public let name: String
    public let folder: URL
    public let bottle: Bottle

    public init(name: String, folder: URL, bottle: Bottle) {
        self.name = name
        // One spelling per folder (`/tmp` and `/private/tmp`, or a bottle's drive_c link), since mods are filed by path.
        // A missing folder (unplugged drive) keeps the spelling it was saved with: resolving it would change it.
        self.folder = FileManager.default.fileExists(atPath: folder.path) ? folder.resolvingSymlinksInPath() : folder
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
    /// The game had its own file at `target`, renamed aside while the mod is deployed.
    public var hadOriginal = false
    /// Folders Cellar created for this file (deepest first); only these are removed again, and only when empty.
    public var madeFolders: [String] = []
}

extension ModFile {
    /// Fields added later decode as their defaults, so a registry written by an older build still loads.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(source: try values.decode(String.self, forKey: .source), target: try values.decode(String.self, forKey: .target))
        sha256 = try values.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        hadOriginal = try values.decodeIfPresent(Bool.self, forKey: .hadOriginal) ?? false
        madeFolders = try values.decodeIfPresent([String].self, forKey: .madeFolders) ?? []
    }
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
    /// Recognised, but Cellar can't install it properly yet; says what's missing. Nothing is installed.
    public var unsupported: String?

    public var canInstall: Bool { !needsDestination && unsupported == nil }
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
    case interrupted(String)
    case managedElsewhere(String)
    case sessionMismatch
    case originalInTheWay(String)
    case timedOut(String)
    case notEnoughSpace(String)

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
        case .interrupted(let name):
            "An earlier change to \(name) didn't finish. Cellar finishes undoing it once the game folder is available and its bottle is stopped."
        case .managedElsewhere(let bottle):
            "This game folder's mods are managed from the \(bottle) bottle. Manage them there, so each bottle's Wine settings stay its own."
        case .sessionMismatch:
            "These packages were checked for a different game. Drop them again."
        case .originalInTheWay(let path):
            "A game file Cellar set aside earlier is still at \(path). It's the game's own file, so don't delete it: rename it back to its original name (first moving whatever file has that name now), then try again."
        case .timedOut(let name):
            "Unpacking \(name) took too long, so Cellar stopped."
        case .notEnoughSpace(let name):
            "There isn't enough free disk space to unpack \(name)."
        }
    }
}

/// Turns dropped files, folders and archives into a staged folder of plain files. Imported packages
/// are untrusted and nothing in them is run. Archives are unpacked by macOS's own libarchive
/// (`/usr/bin/tar`), which refuses absolute paths, `..` and writing through links; on top of that,
/// Cellar checks the table of contents first (failing closed on anything it can't read), checks
/// free space, stops an extraction that runs too long or writes more than it declared, and checks
/// the result again: only plain files and folders, no links of any kind, sane names, within limits.
public enum ModImport {
    static let archiveTypes: Set = ["zip", "7z", "rar"]
    static let programTypes: Set = ["exe", "msi", "bat", "cmd", "com", "scr", "ps1", "vbs"]

    public struct Limits: Sendable {
        public var maxBytes: Int64 = 16 << 30
        public var maxEntries = 100_000
        /// Free space to leave on the disk after unpacking.
        public var reserve: Int64 = 512 << 20
        public var timeout: TimeInterval = 600
        public init() {}
    }

    /// Copies or extracts `source` into `folder`.
    public static func stage(_ source: URL, into folder: URL, limits: Limits = Limits()) throws {
        let fm = FileManager.default
        let name = source.lastPathComponent
        let ext = source.pathExtension.lowercased()
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw ModError.unsafe("\(name) is a symbolic link.") }
        if programTypes.contains(ext) { throw ModError.program(name) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if values.isDirectory == true || !archiveTypes.contains(ext) {
            let size = try inspect(source, name: name, limits: limits)
            try checkSpace(for: size, in: folder, name: name, limits: limits)
            try fm.copyItem(at: source, to: folder.appending(path: name))
        } else {
            // libarchive picks the format from the contents, so check the file really is what its name says.
            guard isArchive(source) else { throw ModError.unreadable(name) }
            let size = try checkContents(of: source, limits: limits)
            try checkSpace(for: size, in: folder, name: name, limits: limits)
            try extract(source, into: folder, declared: size, limits: limits)
        }
        // Drop access-control lists a package carried in, so nothing lands in the game with odd permissions.
        _ = run("/bin/chmod", ["-R", "-N", folder.path])
        _ = try inspect(folder, name: name, limits: limits)
        guard !files(in: folder).isEmpty else { throw ModError.empty(name) }
    }

    /// ZIP, 7z or RAR, judged by the file's first bytes.
    static func isArchive(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 7)) ?? Data())
        let signatures: [[UInt8]] = [
            [0x50, 0x4B, 0x03, 0x04], [0x50, 0x4B, 0x05, 0x06],  // ZIP, and an empty ZIP
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C],               // 7z
            [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07],               // RAR 4 and 5
        ]
        return signatures.contains { head.starts(with: $0) }
    }

    /// Walks a folder (or one file) as it is on disk: only plain files and folders, no links, no hard
    /// links, no names Windows or Cellar can't handle, no two names differing only in case. Returns its size.
    @discardableResult
    static func inspect(_ root: URL, name: String, limits: Limits) throws -> Int64 {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        var items = [root]
        if (try root.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys)
            while let url = enumerator?.nextObject() as? URL { items.append(url) }
        }
        var total: Int64 = 0
        var seen = Set<String>()
        let base = root.deletingLastPathComponent().standardizedFileURL.path + "/"
        for (count, url) in items.enumerated() {
            guard count <= limits.maxEntries else { throw ModError.tooLarge(name) }
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = String(url.standardizedFileURL.path.dropFirst(base.count))
            guard path.split(separator: "/").allSatisfy({ isValidName(String($0)) }) else {
                throw ModError.unsafe("it contains a file name Cellar can't handle safely (\(url.lastPathComponent)).")
            }
            guard seen.insert(path.lowercased()).inserted else {
                throw ModError.unsafe("two of its files have names that differ only in upper and lower case (\(url.lastPathComponent)).")
            }
            if values.isSymbolicLink == true { throw ModError.unsafe("it contains a symbolic link (\(url.lastPathComponent)).") }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { throw ModError.unsafe("it contains a special file (\(url.lastPathComponent)).") }
            let links = (try FileManager.default.attributesOfItem(atPath: url.path)[.referenceCount] as? Int) ?? 1
            guard links == 1 else { throw ModError.unsafe("it contains a hard link (\(url.lastPathComponent)).") }
            total += Int64(values.fileSize ?? 0)
            guard total <= limits.maxBytes else { throw ModError.tooLarge(name) }
        }
        return total
    }

    /// Reads the archive's table of contents before anything is unpacked, refusing it if any line
    /// can't be understood. Returns the declared unpacked size.
    static func checkContents(of archive: URL, limits: Limits) throws -> Int64 {
        let name = archive.lastPathComponent
        // Numeric owners, so a user or group name with a space can't shift the size column.
        let detailed = tar(["--numeric-owner", "-tvf", archive.path], timeout: limits.timeout)
        let plain = tar(["-tf", archive.path], timeout: limits.timeout)
        if detailed.status == timedOut || plain.status == timedOut { throw ModError.timedOut(name) }
        guard detailed.status == 0, plain.status == 0 else { throw ModError.unreadable(name) }
        let lines = detailed.output.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        let names = plain.output.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        // One name per line in both listings; a mismatch means a name with a line break, or something stranger.
        guard lines.count == names.count, lines.count <= limits.maxEntries else {
            throw lines.count > limits.maxEntries ? ModError.tooLarge(name) : ModError.unreadable(name)
        }
        var total: Int64 = 0
        var seen = Set<String>()
        for (line, entry) in zip(lines, names) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 9, Int(fields[2]) != nil, Int(fields[3]) != nil, let size = Int64(fields[4]), size >= 0,
                  let type = fields[0].first else { throw ModError.unreadable(name) }
            guard type == "-" || type == "d" else {
                throw ModError.unsafe("it contains a link or special file (\(entry)).")
            }
            var path = String(entry)
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasSuffix("/") { path.removeLast() }
            if path.isEmpty || path == "." { continue }
            guard !path.hasPrefix("/"), path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ isValidName(String($0)) }) else {
                throw ModError.unsafe("it contains a path Cellar can't handle safely (\(entry)).")
            }
            guard seen.insert(path.lowercased()).inserted else {
                throw ModError.unsafe("two of its files have names that differ only in upper and lower case (\(entry)).")
            }
            total += size
            guard total <= limits.maxBytes else { throw ModError.tooLarge(name) }
        }
        return total
    }

    static func checkSpace(for size: Int64, in folder: URL, name: String, limits: Limits) throws {
        guard let free = freeSpace(at: folder), free - size >= limits.reserve else { throw ModError.notEnoughSpace(name) }
    }

    static func freeSpace(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Unpacks with libarchive, stopping it if it runs past the time limit or uses noticeably more
    /// disk than the archive declared (a table of contents that lies).
    static func extract(_ archive: URL, into folder: URL, declared: Int64, limits: Limits) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // No Mac metadata, ACLs or extended attributes from the archive: only file contents.
        process.arguments = ["--no-mac-metadata", "--no-acls", "--no-xattrs", "-xf", archive.path, "-C", folder.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let before = freeSpace(at: folder)
        let started = Date()
        try process.run()
        while process.isRunning {
            usleep(100_000)
            var failure: ModError?
            if Date().timeIntervalSince(started) > limits.timeout {
                failure = .timedOut(archive.lastPathComponent)
            } else if let before, let now = freeSpace(at: folder), before - now > declared + declared / 10 + (256 << 20) {
                failure = .tooLarge(archive.lastPathComponent)
            }
            if let failure {
                process.terminate()
                process.waitUntilExit()
                throw failure
            }
        }
        guard Date().timeIntervalSince(started) <= limits.timeout else { throw ModError.timedOut(archive.lastPathComponent) }
        guard process.terminationStatus == 0 else { throw ModError.unreadable(archive.lastPathComponent) }
    }

    /// Names that are safe in a game folder under Wine: no control characters, no backslashes
    /// (Windows path separators), not "." or "..".
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("\\")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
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

    static let timedOut: Int32 = -2

    /// Runs tar, stopping it after `timeout` seconds (status `timedOut`). Output goes to a temporary file,
    /// so a long listing can't fill a pipe and stall.
    static func tar(_ arguments: [String], timeout: TimeInterval = .infinity) -> (status: Int32, output: String) {
        let output = FileManager.default.temporaryDirectory.appending(path: "cellar-tar-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: output.path, contents: nil), let handle = try? FileHandle(forWritingTo: output) else { return (-1, "") }
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: output)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        let started = Date()
        while process.isRunning {
            usleep(50_000)
            if Date().timeIntervalSince(started) > timeout {
                process.terminate()
                process.waitUntilExit()
                return (timedOut, "")
            }
        }
        if Date().timeIntervalSince(started) > timeout { return (timedOut, "") }
        let data = (try? Data(contentsOf: output)) ?? Data()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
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
        // Add-on vehicle packs: a folder named after the pack holding dlc.rpf, sometimes inside a wrapper folder.
        var packs = files.filter { fileName($0) == "dlc.rpf" }
        if !packs.isEmpty {
            // Packs made for both editions ship Legacy/ and Enhanced/ copies: keep the one for this game.
            let edition = exe.lowercased() == "gta5_enhanced.exe" ? "enhanced" : "legacy"
            let forThisGame = packs.filter { $0.lowercased().split(separator: "/").contains { $0.contains(edition) } }
            if !forThisGame.isEmpty { packs = forThisGame }
            let folders = packs.map { fileName(parent($0), keepCase: true) }
            var plan = ModPlan(name: name, kind: "Vehicle add-on (DLC pack)", files: zip(packs, folders).map {
                ModFile(source: $0, target: "mods/update/x64/dlcpacks/\($1)/dlc.rpf")
            })
            plan.dependenciesKnown = false
            if folders.contains("") {
                plan.unsupported = "Its dlc.rpf isn't inside a folder named after the pack, so Cellar can't tell what the pack is called."
            } else {
                var seen = Set<String>()
                let items = folders.filter { seen.insert($0).inserted }.map { "<Item>dlcpacks:/\($0)/</Item>" }.joined(separator: ", ")
                plan.unsupported = "It goes in mods/update/x64/dlcpacks/ and must also be added to GTA's dlclist.xml as \(items). That list is inside mods/update/update.rpf, an encrypted GTA archive Cellar can't edit, and the game only reads the mods folder with OpenIV.asi installed. Copying the files alone wouldn't add the vehicle, so Cellar doesn't install it. Install this pack with OpenIV for now."
            }
            return plan
        }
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
        // manifest.json has no author; Thunderstore's download name ("Team-Name-1.0.0") does.
        let packageID = thunderstoreID(fileName: name, manifestName: modName)
        let unknownAuthor = "Couldn't tell this package's author from its file name, so mods that depend on it won't find it. Import the file under the name Thunderstore gave it (Team-Name-1.0.0.zip)."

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
            plan.provides = [bepInEx.id] + (packageID.map { [$0] } ?? [])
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
        if let packageID {
            plan.provides = [packageID]
        } else if manifest != nil {
            plan.notes = [unknownAuthor]
        }
        if let dependencies = manifest?["dependencies"] as? [String] {
            plan.requires = dependencies.compactMap(thunderstoreRequirement)
            if !plan.requires.contains(where: { $0.id == bepInEx.id }) { plan.requires.append(bepInEx) }
        } else {
            plan.requires = [bepInEx]
            plan.dependenciesKnown = false
        }
        return plan
    }

    /// "Team-Name-1.2.3" → needs Team's Name, version 1.2.3 or later. BepInExPack variants all mean the loader.
    static func thunderstoreRequirement(_ text: String) -> ModRequirement? {
        let parts = text.split(separator: "-").map(String.init)
        guard parts.count >= 3 else { return nil }
        let name = parts[1...].dropLast().joined(separator: "-")
        if name.lowercased().hasPrefix("bepinexpack") {
            return ModRequirement(id: bepInEx.id, name: "BepInEx", minVersion: parts.last, url: bepInEx.url)
        }
        return ModRequirement(id: "ts:\(parts[0])-\(name)".lowercased(), name: "\(name) by \(parts[0])", minVersion: parts.last,
                              url: URL(string: "https://thunderstore.io/package/\(parts[0])/\(name)/"))
    }

    /// "ts:team-name" from a download named "Team-Name-1.2.3", when the name matches the manifest.
    static func thunderstoreID(fileName: String, manifestName: String) -> String? {
        let prefix = fileName.split(separator: "-").first.map(String.init) ?? ""
        let rest = fileName.dropFirst(prefix.count + 1)
        guard !prefix.isEmpty, rest.lowercased().hasPrefix(manifestName.lowercased() + "-") else { return nil }
        let version = rest.dropFirst(manifestName.count + 1)
        guard !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return "ts:\(prefix)-\(manifestName)".lowercased()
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
