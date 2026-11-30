import CryptoKit
import Foundation
import os

/// An installed mod: what it is, which game it belongs to, and every file it put there.
public struct ModRecord: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case enabled, disabled
        /// Half-way through deploying or removing; finished or undone on the next launch.
        case deploying, removing
    }

    public let id: UUID
    public let bottlePath: String
    public let gameFolder: String
    /// The game's executable, which DLL overrides are scoped to.
    public let exe: String?
    public let name: String
    public let version: String?
    public let kind: String
    public let importedFrom: String
    public let files: [ModFile]
    public let provides: [String]
    public let requires: [ModRequirement]
    public let dependenciesKnown: Bool
    public let dllOverrides: [String]
    public let notes: [String]
    public var state: State
    /// Game files that were there before, moved to this mod's backup folder while it's deployed.
    public var backups: [String]
}

/// A game Cellar doesn't find through Steam, added by picking its folder.
public struct CustomGame: Codable, Hashable, Sendable {
    let bottlePath: String
    let name: String
    let folder: String
}

/// A mod plus what's wrong with it right now, for the Mods tab.
public struct ModRow: Identifiable, Sendable {
    public let record: ModRecord
    public let missing: [ModRequirement]
    public let problems: [String]
    public let gameAvailable: Bool
    public var id: UUID { record.id }
}

/// One dropped package after inspection, before anything in the game changes.
public struct PreparedMod: Identifiable, Sendable {
    public let id: UUID
    public let source: String
    public var plan: ModPlan?
    public var error: String?
    /// Existing game files that installing will move to a backup.
    public var replaces: [String] = []
    /// Requirements neither installed nor in the same drop.
    public var missing: [ModRequirement] = []
}

/// Installs, enables, disables and removes mods, keeping a JSON registry of every file it deploys.
///
/// Deploying moves any existing game file to a backup, copies the mod's file in under a temporary
/// name, renames it into place and checks its hash. Each step is saved first, so an interrupted
/// run is undone on the next launch. Removing deletes only files whose hash still matches, then
/// moves the originals back.
public actor ModManager {
    public nonisolated static var defaultFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["CELLAR_MODS_DIR"] {
            return URL(fileURLWithPath: custom)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Cellar/Mods")
    }

    public nonisolated let root: URL
    public nonisolated var packagesFolder: URL { root.appending(path: "packages") }
    let isRunning: @Sendable (Bottle) -> Bool
    private var mods: [ModRecord] = []
    private var games: [CustomGame] = []
    private var loaded = false
    private var staged: [UUID: (folder: URL, source: String, plan: ModPlan?)] = [:]
    private let log = Logger(subsystem: "local.cellar", category: "mods")
    private let fm = FileManager.default

    private struct Registry: Codable {
        var mods: [ModRecord] = []
        var games: [CustomGame] = []
    }

    public init(root: URL = ModManager.defaultFolder, isRunning: @escaping @Sendable (Bottle) -> Bool = { Wine.isRunning($0, among: Wine.processCommands()) }) {
        self.root = root
        self.isRunning = isRunning
        // Staged packages from a previous run were never installed.
        try? FileManager.default.removeItem(at: root.appending(path: "staging"))
    }

    // MARK: Games

    public func customGames(in bottle: Bottle) -> [ModGame] {
        load()
        return games.filter { $0.bottlePath == bottle.url.path }.map {
            ModGame(name: $0.name, folder: URL(fileURLWithPath: $0.folder), bottle: bottle)
        }
    }

    public func addGame(named name: String, folder: URL, bottle: Bottle) throws -> ModGame {
        load()
        let game = ModGame(name: name, folder: folder, bottle: bottle)
        if !games.contains(where: { $0.folder == game.folder.path && $0.bottlePath == bottle.url.path }) {
            games.append(CustomGame(bottlePath: bottle.url.path, name: name, folder: game.folder.path))
            try save()
        }
        return game
    }

    // MARK: Listing

    public func rows(for game: ModGame) -> [ModRow] {
        load()
        let available = fm.fileExists(atPath: game.folder.path)
        return mods.filter { $0.gameFolder == game.folder.path }.map { record in
            var problems: [String] = []
            if !available {
                problems.append("Game folder not available. Plug in its drive.")
            } else if record.state == .enabled {
                let gone = record.files.filter { !fm.fileExists(atPath: game.folder.appending(path: $0.target).path) }
                if !gone.isEmpty { problems.append("\(gone.count) of its files are missing. Reinstall to put them back.") }
            }
            if record.state == .deploying || record.state == .removing {
                problems.append("A change was interrupted. Cellar undoes it next time the game folder is available.")
            }
            if !record.backups.isEmpty, record.state == .disabled {
                problems.append("An original file couldn't be put back. Its backup is in Cellar's mods folder.")
            }
            return ModRow(record: record, missing: missingRequirements(record), problems: problems, gameAvailable: available)
        }
    }

    // MARK: Importing

    /// Stages and inspects dropped packages. The game folder isn't touched.
    public func prepare(_ sources: [URL], for game: ModGame) -> [PreparedMod] {
        load()
        var prepared: [PreparedMod] = []
        for source in sources {
            let id = UUID()
            let folder = root.appending(path: "staging/\(id.uuidString)")
            do {
                try ModImport.stage(source, into: folder)
                let plan = try ModRules.plan(for: folder, named: source.deletingPathExtension().lastPathComponent, game: game)
                staged[id] = (folder, source.lastPathComponent, plan)
                prepared.append(PreparedMod(id: id, source: source.lastPathComponent, plan: plan))
                log.info("Imported \(source.lastPathComponent, privacy: .public) as \(plan.kind, privacy: .public)")
            } catch {
                try? fm.removeItem(at: folder)
                prepared.append(PreparedMod(id: id, source: source.lastPathComponent, error: error.localizedDescription))
                log.error("Import of \(source.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return review(prepared, game: game)
    }

    /// For a package no rule recognised: installs its files under `destination` inside the game folder.
    public func choose(destination: String, for id: UUID, among prepared: [PreparedMod], game: ModGame) -> [PreparedMod] {
        guard let folder = staged[id]?.folder, let index = prepared.firstIndex(where: { $0.id == id }) else { return prepared }
        var updated = prepared
        do {
            let plan = try ModRules.plan(for: folder, named: (prepared[index].source as NSString).deletingPathExtension, game: game, destination: destination)
            staged[id]?.plan = plan
            updated[index].plan = plan
            updated[index].error = nil
        } catch {
            updated[index].error = error.localizedDescription
        }
        return review(updated, game: game)
    }

    public func discard(_ ids: [UUID]) {
        for id in ids {
            if let folder = staged.removeValue(forKey: id)?.folder { try? fm.removeItem(at: folder) }
        }
    }

    /// Fills in what each package would replace and what it still needs, counting the rest of the drop.
    private func review(_ prepared: [PreparedMod], game: ModGame) -> [PreparedMod] {
        let owned = ownership(in: game.folder.path)
        let available = fm.fileExists(atPath: game.folder.path)
        return prepared.map { item in
            guard let plan = item.plan, item.error == nil, !plan.needsDestination else { return item }
            var item = item
            do {
                guard available else { throw ModError.gameMissing(game.folder.path) }
                try checkNotInstalled(plan, in: game)
                for file in plan.files { _ = try safeTarget(file.target, in: game.folder) }
                let clashes = plan.files.compactMap { file in owned[file.target.lowercased()].map { "\(file.target) belongs to \($0)" } }
                if !clashes.isEmpty { throw ModError.conflict(clashes) }
                item.replaces = plan.files.map(\.target).filter { fm.fileExists(atPath: game.folder.appending(path: $0).path) }
                let others = prepared.filter { $0.id != item.id }.compactMap(\.plan).flatMap(\.provides)
                item.missing = missingRequirements(plan.requires, for: game.folder.path, bottle: game.bottle).filter { !others.contains($0.id) }
            } catch {
                item.error = error.localizedDescription
            }
            return item
        }
    }

    /// Installs the chosen packages, loaders and dependencies first. Each one that has what it
    /// needs is deployed; the rest are stored and stay off. Returns one line per package.
    public func install(_ ids: [UUID], for game: ModGame) throws -> [String] {
        load()
        guard fm.fileExists(atPath: game.folder.path) else { throw ModError.gameMissing(game.folder.path) }
        guard !isRunning(game.bottle) else { throw ModError.bottleRunning(game.bottle.name) }
        finishInterrupted()
        let pending = ids.compactMap { id in staged[id]?.plan.map { (id: id, plan: $0) } }.filter { !$0.plan.needsDestination }
        var outcomes: [String] = []
        for (id, plan) in try Self.order(pending) {
            defer { discard([id]) }
            do {
                outcomes.append(try add(plan, id: id, game: game))
            } catch {
                outcomes.append("\(plan.name): \(error.localizedDescription)")
                log.error("Install of \(plan.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return outcomes
    }

    /// The same mod, or another that provides the same thing (a second ASI loader), can't be installed twice.
    private func checkNotInstalled(_ plan: ModPlan, in game: ModGame) throws {
        let existing = mods.filter { $0.gameFolder == game.folder.path }
        if let same = existing.first(where: { $0.name.lowercased() == plan.name.lowercased() || !Set($0.provides).isDisjoint(with: plan.provides) }) {
            throw ModError.alreadyInstalled(same.name)
        }
    }

    private func add(_ plan: ModPlan, id: UUID, game: ModGame) throws -> String {
        try checkNotInstalled(plan, in: game)
        guard Set(plan.files.map { $0.target.lowercased() }).count == plan.files.count else {
            throw ModError.unsafe("two of its files would land on the same path (macOS ignores upper and lower case).")
        }
        guard let folder = staged[id]?.folder, let source = staged[id]?.source else { throw ModError.packageMissing(plan.name) }
        let package = packagesFolder.appending(path: id.uuidString)
        try fm.createDirectory(at: packagesFolder, withIntermediateDirectories: true)
        try fm.moveItem(at: folder, to: package)
        var files = plan.files
        for index in files.indices {
            files[index].sha256 = try Self.sha256(of: package.appending(path: files[index].source))
        }
        let record = ModRecord(
            id: id, bottlePath: game.bottle.url.path, gameFolder: game.folder.path, exe: ModRules.executable(in: game.folder),
            name: plan.name, version: plan.version, kind: plan.kind, importedFrom: source,
            files: files, provides: plan.provides, requires: plan.requires, dependenciesKnown: plan.dependenciesKnown,
            dllOverrides: plan.dllOverrides, notes: plan.notes, state: .disabled, backups: []
        )
        mods.append(record)
        try save()
        let missing = missingRequirements(record)
        guard missing.isEmpty else {
            return "Added \(plan.name). It stays off until \(missing.map(Self.describe).formatted(.list(type: .and))) is installed."
        }
        try deploy(id)
        return "Installed \(plan.name)."
    }

    /// Loaders before the mods that need them. A loop can't be ordered, so it's refused.
    static func order(_ items: [(id: UUID, plan: ModPlan)]) throws -> [(id: UUID, plan: ModPlan)] {
        var remaining = items
        var ordered: [(id: UUID, plan: ModPlan)] = []
        while !remaining.isEmpty {
            let ready = remaining.filter { item in
                !item.plan.requires.contains { need in remaining.contains { $0.id != item.id && $0.plan.provides.contains(need.id) } }
            }
            guard !ready.isEmpty else { throw ModError.circular(remaining.map(\.plan.name)) }
            ordered += ready
            remaining.removeAll { item in ready.contains { $0.id == item.id } }
        }
        return ordered
    }

    // MARK: Enable, disable, reinstall, uninstall

    public func setEnabled(_ id: UUID, _ enabled: Bool) throws -> [String] {
        load()
        guard let record = mods.first(where: { $0.id == id }) else { return [] }
        try checkChangeable(record)
        if enabled {
            guard record.state != .enabled else { return [] }
            let missing = missingRequirements(record)
            guard missing.isEmpty else { throw ModError.missingDependencies(record.name, missing.map(Self.describe)) }
            try deploy(id)
            return []
        }
        guard record.state == .enabled else { return [] }
        let users = dependents(of: record)
        guard users.isEmpty else { throw ModError.neededBy(record.name, users.map(\.name)) }
        return try undeploy(id)
    }

    /// Puts back missing or broken files by removing the mod's files and deploying them again.
    public func reinstall(_ id: UUID) throws -> [String] {
        load()
        guard let record = mods.first(where: { $0.id == id }) else { return [] }
        try checkChangeable(record)
        let problems = try undeploy(id)
        guard problems.isEmpty else { throw ModError.changedFiles(problems) }
        try deploy(id)
        return []
    }

    public func uninstall(_ id: UUID) throws -> [String] {
        load()
        guard let record = mods.first(where: { $0.id == id }) else { return [] }
        var problems: [String] = []
        if record.state != .disabled || !record.backups.isEmpty {
            try checkChangeable(record)
            let users = dependents(of: record)
            guard users.isEmpty else { throw ModError.neededBy(record.name, users.map(\.name)) }
            problems = try undeploy(id)
            // Never delete the only copy of an original game file.
            if mods.first(where: { $0.id == id })?.backups.isEmpty == false { throw ModError.changedFiles(problems) }
        }
        try? fm.removeItem(at: packagesFolder.appending(path: id.uuidString))
        try? fm.removeItem(at: backupFolder(id))
        mods.removeAll { $0.id == id }
        try save()
        log.info("Uninstalled \(record.name, privacy: .public)")
        return problems
    }

    private func checkChangeable(_ record: ModRecord) throws {
        let bottle = Bottle(url: URL(fileURLWithPath: record.bottlePath))
        guard fm.fileExists(atPath: record.gameFolder) else { throw ModError.gameMissing(record.gameFolder) }
        guard !isRunning(bottle) else { throw ModError.bottleRunning(bottle.name) }
        finishInterrupted()
    }

    /// Undoes deploys or removals cut short (a crash, or the drive unplugged mid-way).
    private func finishInterrupted() {
        for record in mods where record.state == .deploying || record.state == .removing {
            log.info("Undoing interrupted change to \(record.name, privacy: .public)")
            _ = try? undeploy(record.id)
        }
    }

    // MARK: Deploying

    private func deploy(_ id: UUID) throws {
        guard var record = mods.first(where: { $0.id == id }) else { return }
        let game = URL(fileURLWithPath: record.gameFolder)
        let owned = ownership(in: record.gameFolder, excluding: id)
        let clashes = record.files.compactMap { file in owned[file.target.lowercased()].map { "\(file.target) belongs to \($0)" } }
        guard clashes.isEmpty else { throw ModError.conflict(clashes) }
        let package = packagesFolder.appending(path: id.uuidString)
        // A missing stored copy changes nothing in the game; a changed one fails the hash check after copying.
        for file in record.files where !fm.fileExists(atPath: package.appending(path: file.source).path) {
            throw ModError.packageMissing(record.name)
        }
        record.state = .deploying
        try update(record)
        do {
            for file in record.files {
                let target = try safeTarget(file.target, in: game)
                if fm.fileExists(atPath: target.path) {
                    let backup = backupFolder(id).appending(path: file.target)
                    try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: target, to: backup)
                    record.backups.append(file.target)
                    try update(record)
                }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let partial = target.appendingPathExtension("cellar-partial")
                try? fm.removeItem(at: partial)
                try fm.copyItem(at: package.appending(path: file.source), to: partial)
                try fm.moveItem(at: partial, to: target)
                // On exFAT drives macOS writes "._" metadata files; an ASI loader would try to load "._mod.asi".
                try? fm.removeItem(at: Self.appleDouble(of: target))
                guard try Self.sha256(of: target) == file.sha256 else {
                    throw ModError.changedFiles(["\(file.target) didn't copy correctly."])
                }
            }
            if let exe = record.exe {
                for dll in record.dllOverrides {
                    try WineRegistry.setOverride(dll, for: exe, enabled: true, prefix: Bottle(url: URL(fileURLWithPath: record.bottlePath)).prefix)
                }
            }
            record.state = .enabled
            try update(record)
            log.info("Deployed \(record.name, privacy: .public): \(record.files.count) files, \(record.backups.count) backed up")
        } catch {
            log.error("Deploy of \(record.name, privacy: .public) failed, rolling back: \(error.localizedDescription, privacy: .public)")
            try? update(record)
            _ = try? undeploy(id)
            throw error
        }
    }

    /// Removes the mod's files and restores what they replaced. Files changed since deploying are left alone.
    private func undeploy(_ id: UUID) throws -> [String] {
        guard var record = mods.first(where: { $0.id == id }) else { return [] }
        let game = URL(fileURLWithPath: record.gameFolder)
        guard fm.fileExists(atPath: game.path) else { throw ModError.gameMissing(record.gameFolder) }
        record.state = .removing
        try update(record)
        var problems: [String] = []
        for file in record.files {
            guard let target = try? safeTarget(file.target, in: game) else { continue }
            try? fm.removeItem(at: target.appendingPathExtension("cellar-partial"))
            guard fm.fileExists(atPath: target.path) else { continue }
            if (try? Self.sha256(of: target)) == file.sha256 {
                try fm.removeItem(at: target)
                try? fm.removeItem(at: Self.appleDouble(of: target))
            } else {
                problems.append("Left \(file.target) in place: it changed after Cellar installed it (a game update or another tool may have changed it).")
            }
        }
        var kept: [String] = []
        for path in record.backups {
            let backup = backupFolder(id).appending(path: path)
            guard fm.fileExists(atPath: backup.path) else { continue }
            guard let target = try? safeTarget(path, in: game), !fm.fileExists(atPath: target.path) else {
                kept.append(path)
                problems.append("Kept the original \(path) at \(backup.path), because a changed copy is in its place.")
                continue
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: backup, to: target)
        }
        removeEmptyFolders(record.files.map(\.target), in: game)
        if let exe = record.exe {
            let prefix = Bottle(url: URL(fileURLWithPath: record.bottlePath)).prefix
            for dll in record.dllOverrides where !mods.contains(where: {
                $0.id != id && $0.state == .enabled && $0.bottlePath == record.bottlePath && $0.exe?.lowercased() == exe.lowercased() && $0.dllOverrides.contains(dll)
            }) {
                try WineRegistry.setOverride(dll, for: exe, enabled: false, prefix: prefix)
            }
        }
        record.backups = kept
        record.state = .disabled
        try update(record)
        if kept.isEmpty { try? fm.removeItem(at: backupFolder(id)) }
        log.info("Removed \(record.name, privacy: .public) from the game folder")
        return problems
    }

    /// Folders the mod's files sat in, if nothing else is in them now. Stops at the game folder.
    private func removeEmptyFolders(_ targets: [String], in game: URL) {
        let folders = Set(targets.flatMap { target -> [String] in
            var parts = target.split(separator: "/").dropLast().map(String.init)
            var paths: [String] = []
            while !parts.isEmpty {
                paths.append(parts.joined(separator: "/"))
                parts.removeLast()
            }
            return paths
        })
        for folder in folders.sorted(by: { $0.count > $1.count }) {
            let url = game.appending(path: folder)
            if (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true { try? fm.removeItem(at: url) }
        }
    }

    /// A path inside the game folder, refusing anything that escapes it (`..`, absolute paths, links).
    func safeTarget(_ relative: String, in game: URL) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.contains("\0"), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw ModError.unsafe("\(relative) points outside the game folder.")
        }
        let target = game.appending(path: relative)
        let rootPath = game.resolvingSymlinksInPath().path
        var probe = target.deletingLastPathComponent()
        while !fm.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe = probe.deletingLastPathComponent() }
        let resolved = probe.resolvingSymlinksInPath().path
        guard resolved == rootPath || resolved.hasPrefix(rootPath + "/") else {
            throw ModError.unsafe("\(relative) would land outside the game folder through a link.")
        }
        if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            throw ModError.unsafe("\(relative) is a link in the game folder.")
        }
        return target
    }

    // MARK: Dependencies

    private func missingRequirements(_ record: ModRecord) -> [ModRequirement] {
        missingRequirements(record.requires, for: record.gameFolder, bottle: Bottle(url: URL(fileURLWithPath: record.bottlePath)), excluding: record.id)
    }

    private func missingRequirements(_ requires: [ModRequirement], for gameFolder: String, bottle: Bottle, excluding id: UUID? = nil) -> [ModRequirement] {
        requires.filter { need in
            if need.id.hasPrefix("runtime.") { return !WineRegistry.runtimeInstalled(need.id, prefix: bottle.prefix) }
            return !mods.contains {
                $0.id != id && $0.gameFolder == gameFolder && $0.state == .enabled && $0.provides.contains(need.id)
                    && Self.version($0.version, atLeast: need.minVersion)
            }
        }
    }

    /// Enabled mods that would lose something they need if `record` went away.
    private func dependents(of record: ModRecord) -> [ModRecord] {
        let others = mods.filter { $0.id != record.id && $0.gameFolder == record.gameFolder && $0.state == .enabled }
        return others.filter { user in
            user.requires.contains { need in
                record.provides.contains(need.id) && !others.contains { $0.id != user.id && $0.provides.contains(need.id) }
            }
        }
    }

    /// Lower-cased target path → owning mod's name, for enabled mods in one game folder.
    private func ownership(in gameFolder: String, excluding id: UUID? = nil) -> [String: String] {
        var owned: [String: String] = [:]
        for mod in mods where mod.gameFolder == gameFolder && mod.state == .enabled && mod.id != id {
            for file in mod.files { owned[file.target.lowercased()] = mod.name }
        }
        return owned
    }

    static func version(_ have: String?, atLeast need: String?) -> Bool {
        guard let need else { return true }
        guard let have else { return false }
        let a = have.split(separator: ".").map { Int($0) ?? 0 }
        let b = need.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return true
    }

    public static func describe(_ need: ModRequirement) -> String {
        need.name + (need.minVersion.map { " \($0) or later" } ?? "")
    }

    // MARK: Storage

    private func load() {
        guard !loaded else { return }
        loaded = true
        let file = root.appending(path: "registry.json")
        if let data = try? Data(contentsOf: file) {
            if let registry = try? JSONDecoder().decode(Registry.self, from: data) {
                mods = registry.mods
                games = registry.games
            } else {
                // Keep an unreadable registry rather than overwrite it with an empty one.
                try? fm.moveItem(at: file, to: root.appending(path: "registry-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
                log.error("Mod registry was unreadable; set aside")
            }
        }
        finishInterrupted()
    }

    private func update(_ record: ModRecord) throws {
        if let index = mods.firstIndex(where: { $0.id == record.id }) { mods[index] = record }
        try save()
    }

    private func save() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Registry(mods: mods, games: games)).write(to: root.appending(path: "registry.json"), options: .atomic)
    }

    private func backupFolder(_ id: UUID) -> URL { root.appending(path: "backups/\(id.uuidString)") }

    static func appleDouble(of file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: "._" + file.lastPathComponent)
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
