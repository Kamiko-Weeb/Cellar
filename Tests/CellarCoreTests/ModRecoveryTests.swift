import Foundation
import Testing
@testable import CellarCore

/// Every file under a folder (hidden ones too) with its contents, to compare before and after.
func snapshot(_ folder: URL) -> [String: Data] {
    let base = folder.resolvingSymlinksInPath().path + "/"
    var files: [String: Data] = [:]
    let enumerator = FileManager.default.enumerator(at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey])
    while let url = enumerator?.nextObject() as? URL {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
        files[String(url.resolvingSymlinksInPath().path.dropFirst(base.count))] = try? Data(contentsOf: url)
    }
    return files
}

/// A GTA V folder whose own dinput8.dll Script Hook V's loader replaces.
func gtaGame(dotNet: Bool = true, systemReg: Bool = true) throws -> ModFixture {
    let fixture = try ModFixture(exe: "GTA5.exe")
    try text("ORIGINAL dinput8").write(to: fixture.game.folder.appending(path: "dinput8.dll"))
    if systemReg {
        var system = "WINE REGISTRY Version 2\n\n[Software\\\\Microsoft\\\\VisualStudio\\\\14.0\\\\VC\\\\Runtimes\\\\x64] 1\n\"Installed\"=dword:00000001\n\n"
        if dotNet { system += "[Software\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full] 1\n\"Release\"=dword:00080ff4\n\n" }
        try system.write(to: fixture.base.bottle.prefix.appending(path: "system.reg"), atomically: true, encoding: .utf8)
    }
    return fixture
}

extension ModFixture {
    var hook: URL { get throws { try package("ScriptHookV", ["ScriptHookV.dll": Data("hook".utf8), "dinput8.dll": Data("loader".utf8)]) } }

    /// A relaunch: a fresh manager on the same store, which recovers anything left half-done.
    func relaunch(running: Bool = false) -> ModManager { ModManager(root: manager.root, isRunning: { _ in running }) }

    func override(_ dll: String = "dinput8", exe: String = "GTA5.exe") throws -> String? {
        try WineRegistry.override(dll, for: exe, prefix: base.bottle.prefix)
    }

    var journals: [String] { (try? FileManager.default.contentsOfDirectory(atPath: manager.root.appending(path: "journal").path)) ?? [] }
}

struct ModRecoveryTests {
    /// Per-file checkpoints run on pass 0 (ScriptHookV.dll, no game original) and pass 1 (dinput8.dll, which has one);
    /// the registry ones happen once per deploy.
    static let deployPoints: [(String, Int)] = ["before-backup", "after-backup", "after-copy", "after-place"].flatMap { [($0, 0), ($0, 1)] }
        + ["before-registry", "override-saved", "override-written"].map { ($0, 0) }

    /// Finding 1, 2, 3: a crash at any step of a deploy leaves the game exactly as it was once recovered,
    /// and recovering again changes nothing.
    @Test(arguments: deployPoints)
    func crashDuringDeployIsUndone(at point: String, afterPasses passes: Int) async throws {
        let fixture = try gtaGame()
        let before = snapshot(fixture.game.folder)
        await fixture.manager.crash(at: point, afterPasses: passes)
        _ = try await fixture.importAndInstall([try fixture.hook])

        for _ in 0..<2 {
            let reopened = fixture.relaunch()
            #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.disabled], "\(point)")
            #expect(snapshot(fixture.game.folder) == before, "\(point): game folder not restored")
            #expect(try fixture.override() == nil, "\(point): override left behind")
            #expect(fixture.journals.isEmpty, "\(point)")
        }
        // And the mod can still be turned on afterwards.
        let reopened = fixture.relaunch()
        let id = try #require(await reopened.rows(for: fixture.game).first?.id)
        #expect(try await reopened.setEnabled(id, true).isEmpty)
        #expect(fixture.text("dinput8.dll") == "loader")
    }

    @Test func crashAfterCommitKeepsTheMod() async throws {
        let fixture = try gtaGame()
        await fixture.manager.crash(at: "before-cleanup")
        _ = try await fixture.importAndInstall([try fixture.hook])
        let reopened = fixture.relaunch()
        #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.enabled])
        #expect(fixture.text("dinput8.dll") == "loader")
        #expect(fixture.journals.isEmpty)
    }

    /// Finding 3: crashes while turning a mod off, and while uninstalling.
    @Test(arguments: ["restoring", "restored", "override-restored", "cleanup"])
    func crashDuringRemovalIsFinished(at point: String) async throws {
        let fixture = try gtaGame()
        let before = snapshot(fixture.game.folder)
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        await fixture.manager.crash(at: point)
        await #expect(throws: ModManager.Crash.self) { try await fixture.manager.setEnabled(id, false) }

        for _ in 0..<2 {
            let reopened = fixture.relaunch()
            #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.disabled], "\(point)")
            #expect(snapshot(fixture.game.folder) == before, "\(point)")
            #expect(try fixture.override() == nil, "\(point)")
        }
    }

    @Test func crashDuringUninstallKeepsTheRecord() async throws {
        let fixture = try gtaGame()
        let before = snapshot(fixture.game.folder)
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        await fixture.manager.crash(at: "uninstall-files-removed")
        await #expect(throws: ModManager.Crash.self) { try await fixture.manager.uninstall(id) }

        let reopened = fixture.relaunch()
        #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.disabled])
        #expect(snapshot(fixture.game.folder) == before)
        #expect(try await reopened.uninstall(id).isEmpty)
        #expect(await reopened.rows(for: fixture.game).isEmpty)
    }

    /// Uninstalling needs the game folder, since set-aside originals may be on it even for a mod that's off.
    @Test func uninstallWaitsForTheDrive() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        let away = fixture.base.root.appending(path: "Unplugged")
        try FileManager.default.moveItem(at: fixture.game.folder, to: away)
        await #expect(throws: ModError.gameMissing(fixture.game.folder.path)) { try await fixture.manager.uninstall(id) }
        try FileManager.default.moveItem(at: away, to: fixture.game.folder)
        #expect(try await fixture.manager.uninstall(id).isEmpty)
    }

    /// Finding 2: a game file identical to the mod's is still the game's, and must survive.
    @Test func identicalGameFileSurvivesInterruptedChanges() async throws {
        let fixture = try gtaGame()
        try text("hook").write(to: fixture.game.folder.appending(path: "ScriptHookV.dll"))
        await fixture.manager.crash(at: "before-backup")
        _ = try await fixture.importAndInstall([try fixture.hook])
        _ = await fixture.relaunch().rows(for: fixture.game)
        #expect(fixture.text("ScriptHookV.dll") == "hook")

        // Turning it off restores the game's copy; a crash right after must not delete it again.
        let reopened = fixture.relaunch()
        let id = try #require(await reopened.rows(for: fixture.game).first?.id)
        #expect(try await reopened.setEnabled(id, true).isEmpty)
        await reopened.crash(at: "restored")
        await #expect(throws: ModManager.Crash.self) { try await reopened.setEnabled(id, false) }
        _ = await fixture.relaunch().rows(for: fixture.game)
        #expect(fixture.text("ScriptHookV.dll") == "hook")
        #expect(fixture.text("dinput8.dll") == "ORIGINAL dinput8")
    }

    /// Finding 2: temporary names are unique, so unrelated files with Cellar-looking names are never touched,
    /// including one in Cellar's own temporary-name format.
    @Test func unrelatedFilesWithCellarLikeNamesAreLeftAlone() async throws {
        let fixture = try gtaGame()
        try text("user data").write(to: fixture.game.folder.appending(path: "ScriptHookV.dll.cellar-partial"))
        try text("user data").write(to: fixture.game.folder.appending(path: ".ScriptHookV.dll.cellar-\(UUID().uuidString).partial"))
        let before = snapshot(fixture.game.folder)
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        #expect(snapshot(fixture.game.folder) == before)
    }

    /// Review finding 1: a stored package changed after install is refused before anything moves; and if a copy
    /// still comes out wrong mid-deploy, the inline undo removes it (it's Cellar's, whatever its hash).
    @Test func changedStoredPackageLeavesTheGameAlone() async throws {
        let fixture = try gtaGame()
        let before = snapshot(fixture.game.folder)
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        let stored = fixture.manager.packagesFolder.appending(path: "\(id.uuidString)/dinput8.dll")
        try text("tampered").write(to: stored)
        await #expect(throws: ModError.packageMissing("Script Hook V")) { try await fixture.manager.setEnabled(id, true) }
        #expect(snapshot(fixture.game.folder) == before)
        #expect(await fixture.manager.rows(for: fixture.game).first?.problems.isEmpty == true)
    }

    /// Review finding 2: folders that were already there stay, even when empty; folders Cellar made go.
    @Test func onlyFoldersCellarMadeAreRemoved() async throws {
        let fixture = try gtaGame()
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "scripts"), withIntermediateDirectories: true)
        let script = try fixture.package("Trainer", ["scripts/Trainer.dll": text("ScriptHookVDotNet3"), "scripts/data/cfg.ini": text("c")])
        let shvdn = try fixture.package("SHVDN", ["ScriptHookVDotNet.asi": text("a"), "ScriptHookVDotNet3.dll": text("3")])
        _ = try await fixture.importAndInstall([try fixture.hook, shvdn, script])
        let rows = await fixture.manager.rows(for: fixture.game)
        let id = try #require(rows.first { $0.record.name == "Trainer" }?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: "scripts").path, isDirectory: &isFolder) && isFolder.boolValue)
        #expect(!FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: "scripts/data").path))
    }

    /// Review finding 3: on APFS a "._" file is someone's real file; only ones a copy creates are removed.
    @Test func existingDotUnderscoreFilesAreKept() async throws {
        let fixture = try gtaGame()
        try text("someone's file").write(to: fixture.game.folder.appending(path: "._dinput8.dll"))
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        #expect(fixture.text("._dinput8.dll") == "someone's file")
    }

    /// Finding 5: recovery waits while the bottle runs or the drive is gone, says so, and blocks changes.
    @Test func recoveryWaitsForAStoppedBottleAndThePluggedInDrive() async throws {
        let fixture = try gtaGame()
        await fixture.manager.crash(at: "after-place", afterPasses: 1)
        _ = try await fixture.importAndInstall([try fixture.hook])

        let running = fixture.relaunch(running: true)
        let row = try #require(await running.rows(for: fixture.game).first)
        #expect(row.record.state == .deploying)
        #expect(row.problems.first?.contains("waiting to be undone") == true)
        #expect(fixture.text("dinput8.dll") == "loader")

        let away = fixture.base.root.appending(path: "Unplugged")
        try FileManager.default.moveItem(at: fixture.game.folder, to: away)
        let unplugged = fixture.relaunch()
        #expect(await unplugged.rows(for: fixture.game).first?.record.state == .deploying)
        try FileManager.default.moveItem(at: away, to: fixture.game.folder)

        #expect(await fixture.relaunch().rows(for: fixture.game).first?.record.state == .disabled)
        #expect(fixture.text("dinput8.dll") == "ORIGINAL dinput8")
    }
}

struct ModRegistryTests {
    /// Finding 4: the exact earlier override value comes back, and values changed outside Cellar are kept.
    @Test func keepsWineOverrideValuesItDidntSet() async throws {
        let fixture = try gtaGame()
        try WineRegistry.setOverride("dinput8", for: "GTA5.exe", to: "builtin", prefix: fixture.base.bottle.prefix)
        _ = try await fixture.importAndInstall([try fixture.hook])
        #expect(try fixture.override() == "native,builtin")
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        #expect(try fixture.override() == "builtin")

        #expect(try await fixture.manager.setEnabled(id, true).isEmpty)
        try WineRegistry.setOverride("dinput8", for: "GTA5.exe", to: "native", prefix: fixture.base.bottle.prefix)
        let problems = try await fixture.manager.setEnabled(id, false)
        #expect(problems.first?.contains("changed outside Cellar") == true)
        #expect(try fixture.override() == "native")
    }
}

struct ModSessionTests {
    /// Finding 7: packages checked for one game can't be installed into another.
    @Test func importsStayBoundToTheirGame() async throws {
        let fixture = try gtaGame()
        let other = ModGame(name: "Other", folder: fixture.base.root.appending(path: "Games"), bottle: fixture.base.bottle)
        let prepared = await fixture.manager.prepare([try fixture.hook], for: fixture.game)
        await #expect(throws: ModError.sessionMismatch) { try await fixture.manager.install(prepared.map(\.id), for: other) }
        let chosen = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: other)
        #expect(chosen[0].error == ModError.sessionMismatch.localizedDescription)
        #expect(fixture.text("dinput8.dll") == "ORIGINAL dinput8")
    }

    /// Review finding 7: two packages in one drop that write the same file are caught before installing.
    @Test func clashesInsideOneDropAreCaught() async throws {
        let fixture = try gtaGame()
        let first = try fixture.package("FirstTrainer", ["Trainer.asi": text("1")])
        let second = try fixture.package("SecondTrainer", ["Trainer.asi": text("2")])
        let prepared = await fixture.manager.prepare([try fixture.hook, first, second], for: fixture.game)
        #expect(prepared[1].error == nil)
        #expect(prepared[2].error?.contains("Trainer.asi is also in FirstTrainer, in this drop") == true)
    }

    /// Finding 8: one game folder reached from two bottles is managed from the first one only.
    @Test func oneBottleManagesAGameFolder() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let second = try BottleFixture(name: "Second")
        let shared = ModGame(name: "GTA", folder: fixture.game.folder, bottle: second.bottle)
        #expect(await fixture.manager.managingBottle(for: shared) == "Steam")
        #expect(await fixture.manager.rows(for: shared).isEmpty)
        let menyoo = try fixture.package("Menyoo", ["Menyoo.asi": text("m")])
        let prepared = await fixture.manager.prepare([menyoo], for: shared)
        #expect(prepared[0].error == ModError.managedElsewhere("Steam").localizedDescription)
    }
}

struct ModArchiveTests {
    func zip(_ fixture: ModFixture, _ name: String, rename: String, files: [String: Data]) throws -> URL {
        let source = try fixture.package(name, zip: false, files)
        let archive = fixture.downloads.appending(path: "\(name).zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", archive.path, "-s", rename, "-C", source.path] + files.keys.sorted()).status == 0)
        return archive
    }

    /// Finding 6: names that collide on a case-insensitive disk, and Windows-style backslash paths that climb out
    /// (libarchive reads zip backslashes as folder separators, so `..\..\x` must be refused before extracting).
    @Test func refusesCaseCollisionsAndBackslashNames() throws {
        let fixture = try ModFixture()
        let staging = fixture.base.root.appending(path: "staging")
        let collide = try zip(fixture, "collide", rename: ",^b.asi$,A.asi,", files: ["a.asi": text("1"), "b.asi": text("2")])
        #expect(throws: ModError.unsafe("two of its files have names that differ only in upper and lower case (A.asi).")) {
            try ModImport.stage(collide, into: staging.appending(path: "1"))
        }
        let slash = try zip(fixture, "slash", rename: ",^a.asi$,..\\\\..\\\\escaped.asi,", files: ["a.asi": text("1")])
        let refused = #expect(throws: ModError.self) { try ModImport.stage(slash, into: staging.appending(path: "2")) }
        #expect(refused?.errorDescription?.contains("path Cellar can't handle") == true)
        #expect(!FileManager.default.fileExists(atPath: fixture.base.root.appending(path: "escaped.asi").path))
    }

    /// Finding 6: folders get the same checks as archives: hard links, special files, size, space, time.
    @Test func checksFolderImportsAndEnforcesLimits() throws {
        let fixture = try ModFixture()
        let staging = fixture.base.root.appending(path: "staging")
        let folder = try fixture.package("folder", zip: false, ["a.asi": text("1")])
        try FileManager.default.linkItem(at: folder.appending(path: "a.asi"), to: folder.appending(path: "b.asi"))
        let linked = #expect(throws: ModError.self) { try ModImport.stage(folder, into: staging.appending(path: "1")) }
        #expect(linked?.errorDescription?.contains("hard link") == true)
        try FileManager.default.removeItem(at: folder.appending(path: "b.asi"))

        #expect(mkfifo(folder.appending(path: "pipe").path, 0o600) == 0)
        #expect(throws: ModError.unsafe("it contains a special file (pipe).")) { try ModImport.stage(folder, into: staging.appending(path: "2")) }
        try FileManager.default.removeItem(at: folder.appending(path: "pipe"))

        var tiny = ModImport.Limits()
        tiny.maxBytes = 0
        #expect(throws: ModError.tooLarge("src-folder")) { try ModImport.stage(folder, into: staging.appending(path: "3"), limits: tiny) }

        var full = ModImport.Limits()
        full.reserve = Int64.max / 2
        #expect(throws: ModError.notEnoughSpace("src-folder")) { try ModImport.stage(folder, into: staging.appending(path: "4"), limits: full) }

        let archive = fixture.downloads.appending(path: "slow.zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", archive.path, "-C", folder.path, "."]).status == 0)
        var hurried = ModImport.Limits()
        hurried.timeout = -1
        #expect(throws: ModError.timedOut("slow.zip")) { try ModImport.stage(archive, into: staging.appending(path: "5"), limits: hurried) }
    }
}

struct ModDependencyTests {
    func unity(_ manifestVersion: String?) throws -> (ModFixture, URL) {
        let fixture = try ModFixture()
        try peFile(machine: 0x8664).write(to: fixture.game.folder.appending(path: "Game.exe"))
        try Data().write(to: fixture.game.folder.appending(path: "UnityPlayer.dll"))
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "Game_Data"), withIntermediateDirectories: true)
        var files: [String: Data] = ["winhttp.dll": peFile(machine: 0x8664), "doorstop_config.ini": text("")]
        if let manifestVersion { files["manifest.json"] = manifest("BepInExPack", manifestVersion) }
        let pack = try fixture.package(manifestVersion.map { "BepInEx-BepInExPack-\($0)" } ?? "BepInEx_x64", files)
        return (fixture, pack)
    }

    func manifest(_ name: String, _ version: String, _ dependencies: [String] = []) -> Data {
        try! JSONSerialization.data(withJSONObject: ["name": name, "version_number": version, "dependencies": dependencies])
    }

    /// Finding 10: Thunderstore dependencies name an author, and another author's package of the same name doesn't count.
    @Test func thunderstoreDependenciesKeepTheirAuthor() async throws {
        let (fixture, pack) = try unity("5.4.2100")
        let wrongLib = try fixture.package("TeamB-Lib-1.0.0", ["manifest.json": manifest("Lib", "1.0.0"), "Lib.dll": text("b")])
        let cool = try fixture.package("Team-Cool-1.0.0", ["manifest.json": manifest("Cool", "1.0.0", ["TeamA-Lib-1.0.0"]), "Cool.dll": text("c")])
        let outcomes = try await fixture.importAndInstall([pack, wrongLib, cool])
        #expect(outcomes.last == "Added Cool. It stays off until Lib by TeamA 1.0.0 or later is installed.")
    }

    /// Finding 10: BepInEx version requirements are kept; an unknown loader version warns instead of blocking.
    @Test func bepInExVersionsAreChecked() async throws {
        let (old, oldPack) = try unity("5.4.2000")
        let plugin = { (fixture: ModFixture) in
            try fixture.package("Team-Cool-1.0.0", ["manifest.json": self.manifest("Cool", "1.0.0", ["BepInEx-BepInExPack-5.4.2100"]), "Cool.dll": text("c")])
        }
        #expect(try await old.importAndInstall([oldPack, plugin(old)]).last == "Added Cool. It stays off until BepInEx 5.4.2100 or later is installed.")

        let (unknown, unknownPack) = try unity(nil)
        let prepared = await unknown.manager.prepare([unknownPack, try plugin(unknown)], for: unknown.game)
        #expect(prepared[1].missing.isEmpty)
        #expect(prepared[1].warnings == ["Needs BepInEx 5.4.2100 or later; the installed version is unknown."])
    }

    /// Finding 10: a dependency in the same drop that can't install doesn't count, and neither does
    /// an installed one whose files are gone (also when reinstalling).
    @Test func onlyWorkingProvidersCount() async throws {
        let fixture = try gtaGame()
        let squatter = try fixture.package("Squatter", ["dinput8.dll": text("someone else's")])
        var prepared = await fixture.manager.prepare([squatter], for: fixture.game)
        prepared = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: fixture.game)
        _ = try await fixture.manager.install(prepared.map(\.id), for: fixture.game)

        let menyoo = try fixture.package("Menyoo", ["Menyoo.asi": text("m")])
        let drop = await fixture.manager.prepare([try fixture.hook, menyoo], for: fixture.game)
        #expect(drop[0].error?.contains("belongs to Squatter") == true)
        #expect(drop[1].missing.map(\.id) == ["gta5.asiloader"])

        let clean = try gtaGame()
        _ = try await clean.importAndInstall([try clean.hook, try clean.package("Menyoo", ["Menyoo.asi": text("m")])])
        let rows = await clean.manager.rows(for: clean.game)
        let menyooID = try #require(rows.first { $0.record.name == "Menyoo" }?.id)
        try FileManager.default.removeItem(at: clean.game.folder.appending(path: "dinput8.dll"))
        #expect(await clean.manager.rows(for: clean.game).first { $0.id == menyooID }?.missing.map(\.id) == ["gta5.asiloader"])
        await #expect(throws: ModError.self) { try await clean.manager.reinstall(menyooID) }
    }

    /// Finding 10: an unreadable registry means "unknown", not "missing".
    @Test func unreadableRegistryIsUnknownNotMissing() async throws {
        let fixture = try gtaGame(systemReg: false)
        let dotNet = try fixture.package("SHVDN", ["ScriptHookVDotNet.asi": text("a"), "ScriptHookVDotNet3.dll": text("3")])
        let prepared = await fixture.manager.prepare([try fixture.hook, dotNet], for: fixture.game)
        #expect(prepared[1].missing.isEmpty)
        #expect(prepared[1].warnings.count == 2)
        #expect(try await fixture.manager.install(prepared.map(\.id), for: fixture.game) == ["Installed Script Hook V.", "Installed ScriptHookVDotNet."])
    }
}

/// Real disk images: a deploy onto a separate exFAT volume (cross-volume copy, "._" files) and recovery there.
/// Slow and needs hdiutil, so it runs only with CELLAR_DISK_TESTS=1.
struct ModDiskImageTests {
    static let enabled = ProcessInfo.processInfo.environment["CELLAR_DISK_TESTS"] == "1"

    @Test(.enabled(if: enabled))
    func deploysAndRecoversOnAnExFATDrive() async throws {
        let fixture = try gtaGame()
        let image = fixture.base.root.appending(path: "drive.dmg")
        let mount = fixture.base.root.appending(path: "Drive")
        #expect(ModImport.run("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", "ExFAT", "-volname", "CellarTest", image.path]) == 0)
        #expect(ModImport.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", mount.path, image.path]) == 0)
        defer { _ = ModImport.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        let folder = mount.appending(path: "GTA V")
        try FileManager.default.copyItem(at: fixture.game.folder, to: folder)
        _ = ModImport.run("/usr/sbin/dot_clean", ["-m", mount.path])
        let game = ModGame(name: "GTA V", folder: folder, bottle: fixture.base.bottle)
        let before = snapshot(folder)

        await fixture.manager.crash(at: "after-place")
        let prepared = await fixture.manager.prepare([try fixture.hook], for: game)
        _ = try await fixture.manager.install(prepared.map(\.id), for: game)
        _ = await fixture.relaunch().rows(for: game)
        #expect(snapshot(folder).filter { !$0.key.hasPrefix("._") && !$0.key.contains("/._") } == before)

        let reopened = fixture.relaunch()
        let id = try #require(await reopened.rows(for: game).first?.id)
        #expect(try await reopened.setEnabled(id, true).isEmpty)
        #expect(try String(contentsOf: folder.appending(path: "dinput8.dll"), encoding: .utf8) == "loader")
        let dots = snapshot(folder).keys.filter { $0.hasPrefix("._") }
        #expect(dots.isEmpty, "AppleDouble files left: \(dots)")
        #expect(try await reopened.setEnabled(id, false).isEmpty)
        #expect(try String(contentsOf: folder.appending(path: "dinput8.dll"), encoding: .utf8) == "ORIGINAL dinput8")
    }
}

