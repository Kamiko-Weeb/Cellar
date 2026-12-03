import CryptoKit
import Foundation
import os

/// An installed mod: what it is, which game it belongs to, and every file it put there.
public struct ModRecord: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case enabled, disabled
        /// Half-way through deploying or removing; undone on the next chance (see `ModManager.rollBack`).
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
    public var files: [ModFile]
    public let provides: [String]
    public let requires: [ModRequirement]
    public let dependenciesKnown: Bool
    public let dllOverrides: [String]
    public let notes: [String]
    public var state: State
}

/// A game Cellar doesn't find through Steam, added by picking its folder.
public struct CustomGame: Codable, Hashable, Sendable {
    let bottlePath: String
    let name: String
    let folder: String
}

/// A DLL override Cellar set in one bottle, with the value it replaced (nil: there was none),
/// so the last mod that needs it can put back exactly what was there.
struct WineOverride: Codable, Sendable {
    let bottlePath: String
    let exe: String
    let dll: String
    let original: String?
    var users: [UUID]
}

/// A mod plus what's wrong with it right now, for the Mods tab.
public struct ModRow: Identifiable, Sendable {
    public let record: ModRecord
    /// Requirements known to be missing; the mod can't be turned on until they're installed.
    public let missing: [ModRequirement]
    /// Things Cellar couldn't confirm (an unknown version, an unreadable registry). They don't block.
    public let warnings: [String]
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
    /// Existing game files that installing will set aside (and put back on removal).
    public var replaces: [String] = []
    /// Requirements neither installed nor provided by a usable package in the same drop.
    public var missing: [ModRequirement] = []
    public var warnings: [String] = []
}

/// Installs, enables, disables and removes mods, keeping a JSON registry of every file it deploys.
///
/// Every change to a game folder is journaled first: before Cellar touches a file it appends a line
/// saying which file, the temporary name it will copy to, and whether the game had its own file there,
/// and flushes it to disk. The game's own file is renamed beside itself (`name.cellar-original-<id>`),
/// which is atomic and stays on the same drive. Undoing (after a failure, or on the next launch after
/// a crash) works only from that record: it deletes the temporary copy it named, deletes the mod's file
/// only where Cellar put it and its hash still matches, and renames the original back. It's safe to run
/// any number of times. Files Cellar didn't put there are never deleted.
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
    private var overrides: [WineOverride] = []
    private var loaded = false
    private var staged: [UUID: Staged] = [:]
    /// Why an interrupted change couldn't be undone yet, shown on the mod's row.
    private var recoveryProblems: [UUID: [String]] = [:]
    private let log = Logger(subsystem: "local.cellar", category: "mods")
    private let fm = FileManager.default

    private struct Staged {
        let folder: URL
        let source: String
        let game: ModGame
        var plan: ModPlan?
    }

    private struct Registry: Codable {
        var mods: [ModRecord] = []
        var games: [CustomGame] = []
        var overrides: [WineOverride] = []

        init(mods: [ModRecord], games: [CustomGame], overrides: [WineOverride]) {
            self.mods = mods
            self.games = games
            self.overrides = overrides
        }

        /// Lists added later decode as empty, so a registry written by an older build still loads.
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            mods = try values.decodeIfPresent([ModRecord].self, forKey: .mods) ?? []
            games = try values.decodeIfPresent([CustomGame].self, forKey: .games) ?? []
            overrides = try values.decodeIfPresent([WineOverride].self, forKey: .overrides) ?? []
        }
    }

    /// The first test build kept replaced game files in Mods/backups and listed them per mod. Those
    /// can't be put back safely by this version, so such a registry is set aside untouched.
    private struct LegacyCheck: Decodable {
        struct Mod: Decodable { let backups: [String]? }
        let mods: [Mod]?
    }

    /// One journal line: written and flushed before Cellar touches `target`.
    private struct JournalEntry: Codable {
        let target: String
        let temp: String
        let hadOriginal: Bool
        /// Folders that didn't exist yet and will be created for this file, deepest first.
        let madeFolders: [String]
        /// The file number of Cellar's copy (written in a second line once copied). A rename keeps it,
        /// so after a crash recovery can tell Cellar's copy from an identical file someone else put there.
        var inode: UInt64? = nil
    }

    /// Tests stop an operation dead at a named checkpoint, as if Cellar crashed there: no undo runs.
    struct Crash: Error {}
    private var crashPoint: String?
    private var passesLeft = 0
    /// Crash at `point` after letting it pass `afterPasses` times (one pass per file for per-file checkpoints).
    func crash(at point: String?, afterPasses: Int = 0) {
        crashPoint = point
        passesLeft = afterPasses
    }
    private func checkpoint(_ point: String) throws {
        guard crashPoint == point else { return }
        if passesLeft == 0 { throw Crash() }
        passesLeft -= 1
    }

    public init(root: URL = ModManager.defaultFolder, isRunning: @escaping @Sendable (Bottle) -> Bool = { Wine.isRunning($0, among: Wine.processCommands()) }) {
        self.root = root
        self.isRunning = isRunning
        // Staged packages from a previous run were never installed.
        try? FileManager.default.removeItem(at: root.appending(path: "staging"))
    }

    // MARK: Games

    /// Games added by folder, plus any game folder with mods recorded for this bottle, so mods on an
    /// unplugged drive still show (as "not available") when Steam can't list the game.
    public func customGames(in bottle: Bottle) -> [ModGame] {
        load()
        let added = games.filter { $0.bottlePath == bottle.url.path }.map {
            ModGame(name: $0.name, folder: URL(fileURLWithPath: $0.folder), bottle: bottle)
        }
        let recorded = Set(mods.filter { $0.bottlePath == bottle.url.path }.map(\.gameFolder))
            .subtracting(added.map(\.folder.path)).sorted()
            .map { ModGame(name: ($0 as NSString).lastPathComponent, folder: URL(fileURLWithPath: $0), bottle: bottle) }
        return added + recorded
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

    /// The bottle whose mods own this game folder, when it isn't `game.bottle`. One game folder can be
    /// reached from several bottles, but its mods and their Wine settings belong to one.
    public func managingBottle(for game: ModGame) -> String? {
        load()
        return mods.first { $0.gameFolder == game.folder.path && $0.bottlePath != game.bottle.url.path }
            .map { Bottle(url: URL(fileURLWithPath: $0.bottlePath)).name }
    }

    /// Bottles with a mod change still waiting to be undone, each with why it's waiting (its bottle is
    /// running, its game's drive is unplugged). Cellar won't start them until that's done. Also runs that recovery now.
    public func unfinishedBottles() -> [String: String] {
        load()
        finishInterrupted()
        var waiting: [String: String] = [:]
        for record in mods where record.state == .deploying || record.state == .removing {
            waiting[record.bottlePath] = recoveryProblems[record.id]?.first ?? ModError.interrupted(record.name).localizedDescription
        }
        return waiting
    }

    // MARK: Listing

    public func rows(for game: ModGame) -> [ModRow] {
        load()
        finishInterrupted()
        let available = fm.fileExists(atPath: game.folder.path)
        return mods.filter { $0.gameFolder == game.folder.path && $0.bottlePath == game.bottle.url.path }.map { record in
            var problems = recoveryProblems[record.id] ?? []
            if !available {
                problems.append("Game folder not available. Plug in its drive.")
            } else if record.state == .enabled {
                let gone = record.files.filter { !fm.fileExists(atPath: game.folder.appending(path: $0.target).path) }
                if !gone.isEmpty { problems.append("\(gone.count) of its files are missing. Reinstall to put them back.") }
            }
            if record.state == .deploying || record.state == .removing, recoveryProblems[record.id] == nil {
                problems.append("A change was interrupted. Cellar undoes it once the game folder is available and the bottle is stopped.")
            }
            if record.state == .disabled, available {
                let kept = record.files.filter { fm.fileExists(atPath: originalURL(of: game.folder.appending(path: $0.target), id: record.id).path) }
                if !kept.isEmpty {
                    problems.append("Original game files are still set aside: " + kept.map { $0.target + Self.originalSuffix(record.id) }.joined(separator: ", "))
                }
            }
            let needs = requirements(record.requires, gameFolder: record.gameFolder, bottle: game.bottle, excluding: record.id)
            return ModRow(record: record, missing: needs.missing, warnings: needs.warnings, problems: problems, gameAvailable: available)
        }
    }

    // MARK: Importing

    /// Stages and inspects dropped packages for one game. The game folder isn't touched.
    public func prepare(_ sources: [URL], for game: ModGame) -> [PreparedMod] {
        load()
        if let owner = managingBottle(for: game) {
            return sources.map { PreparedMod(id: UUID(), source: $0.lastPathComponent, error: ModError.managedElsewhere(owner).localizedDescription) }
        }
        var prepared: [PreparedMod] = []
        for source in sources {
            let id = UUID()
            let folder = root.appending(path: "staging/\(id.uuidString)")
            do {
                try ModImport.stage(source, into: folder)
                let plan = try ModRules.plan(for: folder, named: source.deletingPathExtension().lastPathComponent, game: game)
                staged[id] = Staged(folder: folder, source: source.lastPathComponent, game: game, plan: plan)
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
        guard let item = staged[id], let index = prepared.firstIndex(where: { $0.id == id }) else { return prepared }
        var updated = prepared
        guard item.game == game else {
            updated[index].error = ModError.sessionMismatch.localizedDescription
            return updated
        }
        do {
            let plan = try ModRules.plan(for: item.folder, named: (item.source as NSString).deletingPathExtension, game: game, destination: destination)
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

    /// Fills in what each package would replace and still needs. A package in the same drop only
    /// counts as provided if it will itself install cleanly and be turned on.
    private func review(_ prepared: [PreparedMod], game: ModGame) -> [PreparedMod] {
        let owned = ownership(in: game.folder.path)
        let available = fm.fileExists(atPath: game.folder.path)
        let usable = prepared.compactMap { item in item.plan.map { (id: item.id, plan: $0) } }
            .filter { item in prepared.first { $0.id == item.id }?.error == nil && !item.plan.needsDestination }
        let (ordered, loop) = Self.order(usable)
        var result = prepared
        for item in loop {
            if let index = result.firstIndex(where: { $0.id == item.id }) {
                result[index].error = ModError.circular(loop.map(\.plan.name)).localizedDescription
            }
        }
        var willEnable: [ModPlan] = []
        var accepted: [ModPlan] = []
        var batchOwned: [String: String] = [:]
        for (id, plan) in ordered {
            guard let index = result.firstIndex(where: { $0.id == id }) else { continue }
            do {
                guard available else { throw ModError.gameMissing(game.folder.path) }
                try checkInstallable(plan, in: game, alongside: accepted)
                for file in plan.files {
                    let target = try safeTarget(file.target, in: game.folder)
                    if fm.fileExists(atPath: originalURL(of: target, id: id).path) { throw ModError.originalInTheWay(file.target) }
                }
                let clashes = plan.files.compactMap { file in
                    owned[file.target.lowercased()].map { "\(file.target) belongs to \($0)" }
                        ?? batchOwned[file.target.lowercased()].map { "\(file.target) is also in \($0), in this drop" }
                }
                if !clashes.isEmpty { throw ModError.conflict(clashes) }
                for file in plan.files { batchOwned[file.target.lowercased()] = plan.name }
                accepted.append(plan)
                result[index].replaces = plan.files.map(\.target).filter { fm.fileExists(atPath: game.folder.appending(path: $0).path) }
                let needs = requirements(plan.requires, gameFolder: game.folder.path, bottle: game.bottle, staged: willEnable)
                result[index].missing = needs.missing
                result[index].warnings = needs.warnings
                if needs.missing.isEmpty { willEnable.append(plan) }
            } catch {
                result[index].error = error.localizedDescription
            }
        }
        return result
    }

    /// Installs the chosen packages, loaders and dependencies first. Each one that has what it
    /// needs is deployed; the rest are stored and stay off. Returns one line per package.
    public func install(_ ids: [UUID], for game: ModGame) throws -> [String] {
        load()
        guard ids.allSatisfy({ staged[$0]?.game == game }) else { throw ModError.sessionMismatch }
        if let owner = managingBottle(for: game) { throw ModError.managedElsewhere(owner) }
        try checkChangeable(bottle: game.bottle, gameFolder: game.folder.path)
        let pending = ids.compactMap { id in staged[id]?.plan.map { (id: id, plan: $0) } }.filter { !$0.plan.needsDestination }
        let (ordered, loop) = Self.order(pending)
        var outcomes = loop.map { "\($0.plan.name): " + ModError.circular(loop.map(\.plan.name)).localizedDescription }
        discard(loop.map(\.id))
        for (id, plan) in ordered {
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

    /// The same mod, or another that provides the same thing (a second ASI loader), can't be installed twice,
    /// whether it's already installed or earlier in the same drop; and no two of a package's files may share a path.
    private func checkInstallable(_ plan: ModPlan, in game: ModGame, alongside batch: [ModPlan] = []) throws {
        guard Set(plan.files.map { $0.target.lowercased() }).count == plan.files.count else {
            throw ModError.unsafe("two of its files would land on the same path (macOS ignores upper and lower case).")
        }
        let same = { (name: String, provides: [String]) in name.lowercased() == plan.name.lowercased() || !Set(provides).isDisjoint(with: plan.provides) }
        if let installed = mods.first(where: { $0.gameFolder == game.folder.path && same($0.name, $0.provides) }) {
            throw ModError.alreadyInstalled(installed.name)
        }
        if let twin = batch.first(where: { same($0.name, $0.provides) }) {
            throw ModError.conflict(["\(plan.name) and \(twin.name) are the same mod, or provide the same thing. Drop only one of them."])
        }
    }

    private func add(_ plan: ModPlan, id: UUID, game: ModGame) throws -> String {
        try checkInstallable(plan, in: game)
        guard let item = staged[id] else { throw ModError.packageMissing(plan.name) }
        let package = packagesFolder.appending(path: id.uuidString)
        try fm.createDirectory(at: packagesFolder, withIntermediateDirectories: true)
        try fm.moveItem(at: item.folder, to: package)
        var files = plan.files
        for index in files.indices {
            files[index].sha256 = try Self.sha256(of: package.appending(path: files[index].source))
        }
        let record = ModRecord(
            id: id, bottlePath: game.bottle.url.path, gameFolder: game.folder.path, exe: ModRules.executable(in: game.folder),
            name: plan.name, version: plan.version, kind: plan.kind, importedFrom: item.source,
            files: files, provides: plan.provides, requires: plan.requires, dependenciesKnown: plan.dependenciesKnown,
            dllOverrides: plan.dllOverrides, notes: plan.notes, state: .disabled
        )
        mods.append(record)
        try save()
        let missing = requirements(record.requires, gameFolder: record.gameFolder, bottle: game.bottle, excluding: id).missing
        guard missing.isEmpty else {
            return "Added \(plan.name). It stays off until \(missing.map(Self.describe).formatted(.list(type: .and))) is installed."
        }
        try deploy(id)
        return "Installed \(plan.name)."
    }

    /// Loaders before the mods that need them. Packages caught in a dependency loop (or waiting on one)
    /// can't be ordered and come back separately; everything else still installs.
    static func order(_ items: [(id: UUID, plan: ModPlan)]) -> (ordered: [(id: UUID, plan: ModPlan)], loop: [(id: UUID, plan: ModPlan)]) {
        var remaining = items
        var ordered: [(id: UUID, plan: ModPlan)] = []
        while !remaining.isEmpty {
            let ready = remaining.filter { item in
                !item.plan.requires.contains { need in remaining.contains { $0.id != item.id && $0.plan.provides.contains(need.id) } }
            }
            guard !ready.isEmpty else { break }
            ordered += ready
            remaining.removeAll { item in ready.contains { $0.id == item.id } }
        }
        return (ordered, remaining)
    }

    // MARK: Enable, disable, reinstall, uninstall

    public func setEnabled(_ id: UUID, _ enabled: Bool) throws -> [String] {
        load()
        guard let record = try changeable(id) else { return [] }
        if enabled {
            guard record.state != .enabled else { return [] }
            try checkRequirements(record)
            try deploy(id)
            return []
        }
        guard record.state == .enabled else { return [] }
        let users = dependents(of: record)
        guard users.isEmpty else { throw ModError.neededBy(record.name, users.map(\.name)) }
        return try rollBack(id)
    }

    /// Puts back missing or broken files by removing the mod's files and deploying them again.
    public func reinstall(_ id: UUID) throws -> [String] {
        load()
        guard let record = try changeable(id) else { return [] }
        try checkRequirements(record)
        try checkPackage(record)
        if record.state == .enabled {
            // It's out of the game for a moment; if putting it back failed, mods that need it would run without it.
            let users = dependents(of: record)
            guard users.isEmpty else { throw ModError.neededBy(record.name, users.map(\.name)) }
            let problems = try rollBack(id)
            guard problems.isEmpty else { throw ModError.changedFiles(problems) }
        }
        try deploy(id)
        return []
    }

    public func uninstall(_ id: UUID) throws -> [String] {
        load()
        guard let record = try changeable(id) else { return [] }
        var problems: [String] = []
        if record.state == .enabled {
            let users = dependents(of: record)
            guard users.isEmpty else { throw ModError.neededBy(record.name, users.map(\.name)) }
            problems = try rollBack(id)
        }
        // Never forget a mod while one of the game's own files is still set aside under its name.
        let game = URL(fileURLWithPath: record.gameFolder)
        let kept = record.files.map { originalURL(of: game.appending(path: $0.target), id: id) }.filter { fm.fileExists(atPath: $0.path) }
        if !kept.isEmpty {
            throw ModError.changedFiles(problems + ["Move these originals back by hand, then uninstall again: " + kept.map(\.path).joined(separator: ", ")])
        }
        try checkpoint("uninstall-files-removed")
        mods.removeAll { $0.id == id }
        try save()
        try? fm.removeItem(at: packagesFolder.appending(path: id.uuidString))
        log.info("Uninstalled \(record.name, privacy: .public)")
        return problems
    }

    /// The record, once its bottle is stopped, its game folder is there (set-aside originals may be
    /// on it, even for a disabled mod) and nothing for that game is half-done.
    private func changeable(_ id: UUID) throws -> ModRecord? {
        guard let record = mods.first(where: { $0.id == id }) else { return nil }
        try checkChangeable(bottle: Bottle(url: URL(fileURLWithPath: record.bottlePath)), gameFolder: record.gameFolder)
        return mods.first { $0.id == id }
    }

    private func checkChangeable(bottle: Bottle, gameFolder: String) throws {
        guard fm.fileExists(atPath: gameFolder) else { throw ModError.gameMissing(gameFolder) }
        guard !isRunning(bottle) else { throw ModError.bottleRunning(bottle.name) }
        finishInterrupted()
        if let stuck = mods.first(where: { $0.gameFolder == gameFolder && ($0.state == .deploying || $0.state == .removing) }) {
            throw ModError.interrupted(stuck.name)
        }
    }

    private func checkRequirements(_ record: ModRecord) throws {
        let missing = requirements(record.requires, gameFolder: record.gameFolder, bottle: Bottle(url: URL(fileURLWithPath: record.bottlePath)), excluding: record.id).missing
        guard missing.isEmpty else { throw ModError.missingDependencies(record.name, missing.map(Self.describe)) }
    }

    // MARK: Deploying and undoing

    private func deploy(_ id: UUID) throws {
        guard var record = mods.first(where: { $0.id == id }) else { return }
        let game = URL(fileURLWithPath: record.gameFolder)
        let bottle = Bottle(url: URL(fileURLWithPath: record.bottlePath))
        let owned = ownership(in: record.gameFolder, excluding: id)
        let clashes = record.files.compactMap { file in owned[file.target.lowercased()].map { "\(file.target) belongs to \($0)" } }
        guard clashes.isEmpty else { throw ModError.conflict(clashes) }
        let package = packagesFolder.appending(path: id.uuidString)
        // Everything is checked before the first change, so a refusal leaves the game untouched.
        var targets: [URL] = []
        try checkPackage(record)
        for file in record.files {
            let target = try safeTarget(file.target, in: game)
            guard !fm.fileExists(atPath: originalURL(of: target, id: id).path) else { throw ModError.originalInTheWay(originalURL(of: target, id: id).path) }
            targets.append(target)
        }
        guard !fm.fileExists(atPath: journalURL(id).path) else { throw ModError.interrupted(record.name) }

        record.state = .deploying
        try update(record)
        // Files this run put in place; if it fails, they're Cellar's even if a bad copy changed their hash.
        var placed: Set<String> = []
        do {
            for (index, target) in targets.enumerated() {
                let file = record.files[index]
                let hadOriginal = fm.fileExists(atPath: target.path)
                let temp = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).cellar-\(UUID().uuidString).partial")
                let madeFolders = missingFolders(above: file.target, in: game)
                try journal(id, JournalEntry(target: file.target, temp: temp.lastPathComponent, hadOriginal: hadOriginal, madeFolders: madeFolders))
                try checkpoint("before-backup")
                if hadOriginal { try fm.moveItem(at: target, to: originalURL(of: target, id: id)) }
                try checkpoint("after-backup")
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let hadAppleDouble = fm.fileExists(atPath: Self.appleDouble(of: target).path)
                try fm.copyItem(at: package.appending(path: file.source), to: temp)
                // Flushed before it's renamed into place, so a file at the target is Cellar's whole copy or nothing.
                let copy = try FileHandle(forUpdating: temp)
                try copy.synchronize()
                try copy.close()
                try journal(id, JournalEntry(target: file.target, temp: temp.lastPathComponent, hadOriginal: hadOriginal, madeFolders: madeFolders, inode: Self.fileNumber(temp)))
                try checkpoint("after-copy")
                try fm.moveItem(at: temp, to: target)
                placed.insert(file.target)
                // On exFAT drives macOS writes "._" files; an ASI loader would try to load "._mod.asi".
                // Only the ones this copy created go: on APFS a "._" file is someone's real file.
                if !hadAppleDouble { try? fm.removeItem(at: Self.appleDouble(of: target)) }
                try? fm.removeItem(at: Self.appleDouble(of: temp))
                try checkpoint("after-place")
                guard try Self.sha256(of: target) == file.sha256 else { throw ModError.changedFiles(["\(file.target) didn't copy correctly."]) }
                record.files[index].hadOriginal = hadOriginal
                record.files[index].madeFolders = madeFolders
            }
            try checkpoint("before-registry")
            if let exe = record.exe, !record.dllOverrides.isEmpty {
                // Wine rewrites its registry when the bottle stops, so check again right before editing it.
                guard !isRunning(bottle) else { throw ModError.bottleRunning(bottle.name) }
                for dll in record.dllOverrides { try applyOverride(dll, exe: exe, bottle: bottle, user: id) }
            }
            record.state = .enabled
            try update(record)
            try checkpoint("before-cleanup")
            try? fm.removeItem(at: journalURL(id))
            log.info("Deployed \(record.name, privacy: .public): \(record.files.count) files")
        } catch is Crash {
            throw Crash()
        } catch {
            log.error("Deploy of \(record.name, privacy: .public) failed, undoing: \(error.localizedDescription, privacy: .public)")
            do {
                let problems = try rollBack(id, placedThisRun: placed)
                if !problems.isEmpty { recoveryProblems[id] = problems }
            } catch is Crash {
                throw Crash()
            } catch {
                recoveryProblems[id] = ["Couldn't finish undoing: \(error.localizedDescription)"]
            }
            throw error
        }
    }

    /// Takes a mod back out of the game. For an interrupted deploy it works only on the files the
    /// journal says were started; for an enabled mod, on all of them. Idempotent.
    private func rollBack(_ id: UUID, placedThisRun: Set<String> = []) throws -> [String] {
        guard var record = mods.first(where: { $0.id == id }) else { return [] }
        let game = URL(fileURLWithPath: record.gameFolder)
        let bottle = Bottle(url: URL(fileURLWithPath: record.bottlePath))
        guard fm.fileExists(atPath: game.path) else { throw ModError.gameMissing(record.gameFolder) }
        guard !isRunning(bottle) else { throw ModError.bottleRunning(bottle.name) }

        let interrupted = record.state == .deploying
        let touched: [(file: ModFile, temp: String?, hadOriginal: Bool, madeFolders: [String], inode: UInt64?)]
        if interrupted {
            let entries = journalEntries(id)
            touched = record.files.compactMap { file in entries[file.target].map { (file, $0.temp, $0.hadOriginal, $0.madeFolders, $0.inode) } }
        } else {
            touched = record.files.map { ($0, nil, $0.hadOriginal, $0.madeFolders, nil) }
            record.state = .removing
            try update(record)
        }
        var problems: [String] = []
        for (file, temp, hadOriginal, _, inode) in touched {
            guard let target = try? safeTarget(file.target, in: game) else {
                problems.append("Skipped \(file.target): its folder is now a link out of the game folder.")
                continue
            }
            if let temp {
                let partial = target.deletingLastPathComponent().appending(path: temp)
                try? fm.removeItem(at: partial)
                try? fm.removeItem(at: Self.appleDouble(of: partial))
            }
            let original = originalURL(of: target, id: id)
            let isOurs = {
                if placedThisRun.contains(file.target) { return true }
                guard (try? Self.sha256(of: target)) == file.sha256 else { return false }
                // After a crash, a matching file counts as Cellar's only if it's the very file Cellar copied.
                return !interrupted || (inode != nil && Self.fileNumber(target) == inode)
            }
            if hadOriginal {
                // No saved original means it was never set aside or is already back: the file in place is the game's.
                guard fm.fileExists(atPath: original.path) else { continue }
                if fm.fileExists(atPath: target.path) {
                    guard isOurs() else {
                        problems.append("Kept the original \(file.target) as \(original.lastPathComponent): a changed copy is in its place.")
                        continue
                    }
                    try fm.removeItem(at: target)
                }
                try checkpoint("restoring")
                try fm.moveItem(at: original, to: target)
            } else if fm.fileExists(atPath: target.path) {
                if isOurs() {
                    try fm.removeItem(at: target)
                } else {
                    problems.append("Left \(file.target) in place: it changed after Cellar installed it (a game update or another tool may have changed it).")
                }
            }
        }
        try checkpoint("restored")
        removeEmptyFolders(touched.flatMap(\.madeFolders), in: game)
        problems += try releaseOverrides(of: id)
        record.state = .disabled
        try update(record)
        try checkpoint("cleanup")
        try? fm.removeItem(at: journalURL(id))
        recoveryProblems[id] = nil
        log.info("Removed \(record.name, privacy: .public) from the game folder")
        return problems
    }

    /// Undoes changes cut short by a crash or an unplugged drive, unless the bottle is running or the
    /// game folder is missing. Anything that can't be finished stays recorded and is shown on the mod.
    private func finishInterrupted() {
        for record in mods {
            let half = record.state == .deploying || record.state == .removing
            guard half else {
                // A journal left after the final state was saved (crash during cleanup) is finished business.
                try? fm.removeItem(at: journalURL(record.id))
                continue
            }
            do {
                let problems = try rollBack(record.id)
                recoveryProblems[record.id] = problems.isEmpty ? nil : problems
                log.info("Undid interrupted change to \(record.name, privacy: .public)")
            } catch {
                recoveryProblems[record.id] = ["An interrupted change is waiting to be undone: \(error.localizedDescription)"]
                log.error("Couldn't undo interrupted change to \(record.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Journal

    private func journalURL(_ id: UUID) -> URL { root.appending(path: "journal/\(id.uuidString).jsonl") }

    /// Appends an entry and flushes it to disk before the change it describes is made.
    private func journal(_ id: UUID, _ entry: JournalEntry) throws {
        let url = journalURL(id)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: try JSONEncoder().encode(entry) + Data("\n".utf8))
        try handle.synchronize()
    }

    /// Target → entry. A line cut off by a crash is skipped: its change hadn't started.
    private func journalEntries(_ id: UUID) -> [String: JournalEntry] {
        guard let data = try? Data(contentsOf: journalURL(id)) else { return [:] }
        var entries: [String: JournalEntry] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let entry = try? JSONDecoder().decode(JournalEntry.self, from: Data(line)) { entries[entry.target] = entry }
        }
        return entries
    }

    nonisolated static func originalSuffix(_ id: UUID) -> String { ".cellar-original-" + id.uuidString.prefix(8) }

    private func originalURL(of target: URL, id: UUID) -> URL {
        target.deletingLastPathComponent().appending(path: target.lastPathComponent + Self.originalSuffix(id))
    }

    // MARK: Wine overrides

    /// Saves the current value first (write-ahead), then sets the override.
    private func applyOverride(_ dll: String, exe: String, bottle: Bottle, user: UUID) throws {
        let matches = { (o: WineOverride) in o.bottlePath == bottle.url.path && o.exe.lowercased() == exe.lowercased() && o.dll.lowercased() == dll.lowercased() }
        if let index = overrides.firstIndex(where: matches) {
            if !overrides[index].users.contains(user) { overrides[index].users.append(user) }
            try save()
        } else {
            let current = try WineRegistry.override(dll, for: exe, prefix: bottle.prefix)
            overrides.append(WineOverride(bottlePath: bottle.url.path, exe: exe, dll: dll, original: current, users: [user]))
            try save()
        }
        try checkpoint("override-saved")
        if try WineRegistry.override(dll, for: exe, prefix: bottle.prefix) != WineRegistry.nativeFirst {
            try WineRegistry.setOverride(dll, for: exe, to: WineRegistry.nativeFirst, prefix: bottle.prefix)
        }
        try checkpoint("override-written")
    }

    /// When the last mod needing an override goes, puts back the exact earlier value, unless
    /// something outside Cellar changed it since.
    private func releaseOverrides(of user: UUID) throws -> [String] {
        var problems: [String] = []
        for index in overrides.indices.reversed() where overrides[index].users.contains(user) {
            let item = overrides[index]
            guard item.users.count == 1 else {
                overrides[index].users.removeAll { $0 == user }
                try save()
                continue
            }
            let prefix = Bottle(url: URL(fileURLWithPath: item.bottlePath)).prefix
            let current: String?
            do {
                current = try WineRegistry.override(item.dll, for: item.exe, prefix: prefix)
            } catch is ModError {
                // Retyped outside Cellar into a value it can't put back exactly: leave it, don't get stuck.
                // Any other error (user.reg unreadable for now) propagates, so the saved original is kept for a retry.
                problems.append("Left Wine's \(item.dll) setting for \(item.exe) as it is: it was changed outside Cellar.")
                overrides.remove(at: index)
                try save()
                continue
            }
            if current == WineRegistry.nativeFirst {
                if item.original != WineRegistry.nativeFirst {
                    try WineRegistry.setOverride(item.dll, for: item.exe, to: item.original, prefix: prefix)
                }
            } else if current != item.original {
                problems.append("Left Wine's \(item.dll) setting for \(item.exe) as \(current ?? "unset"): it was changed outside Cellar.")
            }
            try checkpoint("override-restored")
            overrides.remove(at: index)
            try save()
        }
        return problems
    }

    // MARK: Paths

    /// Folders Cellar created, if nothing else is in them now. Folders that were already there stay.
    private func removeEmptyFolders(_ folders: [String], in game: URL) {
        for folder in Set(folders).sorted(by: { $0.count > $1.count }) {
            guard let url = try? safeTarget(folder, in: game) else { continue }
            if (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true { try? fm.removeItem(at: url) }
        }
    }

    /// The parent folders of `target` that don't exist yet, deepest first.
    private func missingFolders(above target: String, in game: URL) -> [String] {
        var parts = target.split(separator: "/").dropLast().map(String.init)
        var missing: [String] = []
        while !parts.isEmpty, !fm.fileExists(atPath: game.appending(path: parts.joined(separator: "/")).path) {
            missing.append(parts.joined(separator: "/"))
            parts.removeLast()
        }
        return missing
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

    /// Splits requirements into ones known to be missing (blocking) and ones Cellar can't confirm (warnings).
    /// A provider counts only if it's enabled for the same game and its files are actually there;
    /// `staged` adds packages from the same drop that will be turned on.
    private func requirements(_ requires: [ModRequirement], gameFolder: String, bottle: Bottle, excluding id: UUID? = nil, staged: [ModPlan] = []) -> (missing: [ModRequirement], warnings: [String]) {
        var missing: [ModRequirement] = []
        var warnings: [String] = []
        for need in requires {
            if need.id.hasPrefix("runtime.") {
                switch WineRegistry.runtimeInstalled(need.id, prefix: bottle.prefix) {
                case true?: break
                case false?: missing.append(need)
                case nil: warnings.append("Couldn't read this bottle's registry to check for \(need.name).")
                }
                continue
            }
            let enabled = mods.filter { $0.id != id && $0.gameFolder == gameFolder && $0.state == .enabled && $0.provides.contains(need.id) }
            // On an unplugged drive nothing can be checked, and nothing is broken either.
            let reachable = fm.fileExists(atPath: gameFolder)
            let installed = enabled.filter { !reachable || filesPresent($0) }.map(\.version)
            let versions = installed + staged.filter { $0.provides.contains(need.id) }.map(\.version)
            guard !versions.isEmpty else {
                // Installed but with files gone: say to reinstall it, not to install it again.
                if let broken = enabled.first {
                    missing.append(ModRequirement(id: need.id, name: "\(broken.name), which is missing some of its files (reinstall it)", minVersion: need.minVersion))
                } else {
                    missing.append(need)
                }
                continue
            }
            guard let minimum = need.minVersion, !versions.contains(where: { Self.version($0, atLeast: minimum) }) else { continue }
            if versions.contains(where: { $0 == nil }) {
                warnings.append("Needs \(Self.describe(need)); the installed version is unknown.")
            } else {
                missing.append(need)
            }
        }
        return (missing, warnings)
    }

    private func filesPresent(_ record: ModRecord) -> Bool {
        record.files.allSatisfy { fm.fileExists(atPath: URL(fileURLWithPath: record.gameFolder).appending(path: $0.target).path) }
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

    /// Lower-cased target path → owning mod's name, for mods deployed (or part-way) in one game folder.
    private func ownership(in gameFolder: String, excluding id: UUID? = nil) -> [String: String] {
        var owned: [String: String] = [:]
        for mod in mods where mod.gameFolder == gameFolder && mod.state != .disabled && mod.id != id {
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
        let file = root.appending(path: "registry.json")
        var data: Data?
        if fm.fileExists(atPath: file.path) {
            // There but unreadable right now (permissions, a disk error): try again next time, and
            // stay unloaded so save() can't write an empty list over it.
            guard let read = try? Data(contentsOf: file) else {
                log.error("Mod registry exists but couldn't be read; not loading it yet")
                return
            }
            data = read
        }
        loaded = true
        // Only a registry actually read from disk, with none set aside, can say which packages are orphans.
        var trusted = false
        if let data {
            let legacy = (try? JSONDecoder().decode(LegacyCheck.self, from: data))?.mods?.contains { !($0.backups ?? []).isEmpty } == true
            if !legacy, let registry = try? JSONDecoder().decode(Registry.self, from: data) {
                mods = registry.mods
                games = registry.games
                overrides = registry.overrides
                trusted = true
            } else {
                // Keep an unreadable or old-format registry rather than overwrite it with an empty one.
                try? fm.moveItem(at: file, to: root.appending(path: "registry-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
                log.error("Mod registry was unreadable or from an old test build; set aside")
            }
        }
        // The first Mods build set DLL overrides without recording them. Adopt those that are still Cellar's
        // value, so turning the mod off undoes them; that build kept no earlier value, so none comes back.
        var adopted = false
        for record in mods where record.state == .enabled {
            guard let exe = record.exe else { continue }
            let prefix = Bottle(url: URL(fileURLWithPath: record.bottlePath)).prefix
            for dll in record.dllOverrides where !overrides.contains(where: {
                $0.bottlePath == record.bottlePath && $0.exe.lowercased() == exe.lowercased() && $0.dll.lowercased() == dll.lowercased()
            }) {
                guard (try? WineRegistry.override(dll, for: exe, prefix: prefix)) == WineRegistry.nativeFirst else { continue }
                overrides.append(WineOverride(bottlePath: record.bottlePath, exe: exe, dll: dll, original: nil, users: [record.id]))
                adopted = true
            }
        }
        if adopted { try? save() }
        let setAside = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).contains { $0.hasPrefix("registry-unreadable-") }
        if trusted, !setAside {
            // Stored packages no record points to: a crash between storing one and saving its record, or mid-uninstall.
            for name in (try? fm.contentsOfDirectory(atPath: packagesFolder.path)) ?? [] {
                guard let id = UUID(uuidString: name), !mods.contains(where: { $0.id == id }) else { continue }
                try? fm.removeItem(at: packagesFolder.appending(path: name))
            }
        }
        finishInterrupted()
    }

    private func update(_ record: ModRecord) throws {
        if let index = mods.firstIndex(where: { $0.id == record.id }) { mods[index] = record }
        try save()
    }

    /// The registry is replaced in one atomic write, so it's either the old or the new version, never half.
    private func save() throws {
        guard loaded else { throw ModError.changedFiles(["Cellar couldn't read its list of installed mods (\(root.appending(path: "registry.json").path)), so it won't change anything until it can."]) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Registry(mods: mods, games: games, overrides: overrides)).write(to: root.appending(path: "registry.json"), options: .atomic)
    }

    /// A stored copy that's gone or changed (a disk error, antivirus, an edit) is refused before anything moves.
    private func checkPackage(_ record: ModRecord) throws {
        let package = packagesFolder.appending(path: record.id.uuidString)
        for file in record.files where (try? Self.sha256(of: package.appending(path: file.source))) != file.sha256 {
            throw ModError.packageMissing(record.name)
        }
    }

    static func fileNumber(_ file: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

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
