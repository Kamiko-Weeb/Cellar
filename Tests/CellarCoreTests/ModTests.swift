import Foundation
import Testing
@testable import CellarCore

/// A throwaway bottle with a game folder, a mod store and a download folder. Nothing touches real games.
struct ModFixture {
    let base: BottleFixture
    let game: ModGame
    let manager: ModManager
    let downloads: URL

    init(exe: String? = nil, running: Bool = false) throws {
        base = try BottleFixture()
        let folder = base.root.appending(path: "Games/Test Game")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let exe { try Data().write(to: folder.appending(path: exe)) }
        game = ModGame(name: "Test Game", folder: folder, bottle: base.bottle)
        manager = ModManager(root: base.root.appending(path: "Store"), isRunning: { _ in running })
        downloads = base.root.appending(path: "Downloads")
        try "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\DllOverrides] 1\n#time=1\n\n".write(to: userReg, atomically: true, encoding: .utf8)
    }

    var userReg: URL { base.bottle.prefix.appending(path: "user.reg") }

    /// A package folder in Downloads; zipped with libarchive when `zip` is true.
    func package(_ name: String, zip: Bool = true, _ files: [String: Data]) throws -> URL {
        let folder = downloads.appending(path: "src-\(name)")
        for (path, data) in files {
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        guard zip else { return folder }
        let archive = downloads.appending(path: "\(name).zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", archive.path, "-C", folder.path, "."]).status == 0)
        return archive
    }

    func text(_ path: String) -> String? { try? String(contentsOf: game.folder.appending(path: path), encoding: .utf8) }

    func importAndInstall(_ sources: [URL]) async throws -> [String] {
        let prepared = await manager.prepare(sources, for: game)
        for item in prepared { #expect(item.error == nil, "\(item.source): \(item.error ?? "")") }
        return try await manager.install(prepared.map(\.id), for: game)
    }
}

func text(_ string: String) -> Data { Data(string.utf8) }

/// The smallest PE header `ModRules.machine` reads: "MZ", the header offset, "PE\0\0", the CPU type.
func peFile(machine: UInt16) -> Data {
    var data = Data(count: 0x200)
    data[0] = 0x4D; data[1] = 0x5A; data[0x3C] = 0x80
    data.replaceSubrange(0x80..<0x84, with: [0x50, 0x45, 0, 0])
    data[0x84] = UInt8(machine & 0xFF); data[0x85] = UInt8(machine >> 8)
    return data
}

struct ModImportTests {
    @Test func refusesUnsafeAndOversizedPackages() throws {
        let fixture = try ModFixture()
        let source = try fixture.package("plain", zip: false, ["a file.txt": text("hi")])
        let staging = fixture.base.root.appending(path: "staging")

        // An entry that climbs out with "../" (libarchive refuses to write it).
        let evil = fixture.downloads.appending(path: "evil.zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", evil.path, "-s", ",^,../../,", "-C", source.path, "a file.txt"]).status == 0)
        #expect(throws: ModError.self) { try ModImport.stage(evil, into: staging.appending(path: "1")) }
        #expect(!FileManager.default.fileExists(atPath: fixture.base.root.appending(path: "a file.txt").path))

        // A symbolic link pointing anywhere at all.
        try FileManager.default.createSymbolicLink(at: source.appending(path: "link"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let linked = fixture.downloads.appending(path: "linked.zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", linked.path, "-C", source.path, "."]).status == 0)
        #expect(throws: ModError.unsafe("it contains a link or special file (./link).")) { try ModImport.stage(linked, into: staging.appending(path: "2")) }
        #expect(throws: ModError.unsafe("it contains a symbolic link (link).")) { try ModImport.stage(source, into: staging.appending(path: "3")) }
        try FileManager.default.removeItem(at: source.appending(path: "link"))

        // A "zip bomb": refused from its table of contents, before extracting.
        try Data(count: 4096).write(to: source.appending(path: "zeros.bin"))
        let bomb = fixture.downloads.appending(path: "bomb.zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", bomb.path, "-C", source.path, "."]).status == 0)
        var small = ModImport.Limits()
        small.maxBytes = 1000
        #expect(throws: ModError.tooLarge("bomb.zip")) { try ModImport.stage(bomb, into: staging.appending(path: "4"), limits: small) }

        #expect(throws: ModError.program("setup.exe")) {
            let exe = fixture.downloads.appending(path: "setup.exe")
            try Data().write(to: exe)
            try ModImport.stage(exe, into: staging.appending(path: "5"))
        }
        #expect(throws: ModError.unreadable("broken.zip")) {
            let broken = fixture.downloads.appending(path: "broken.zip")
            try text("not a zip").write(to: broken)
            try ModImport.stage(broken, into: staging.appending(path: "6"))
        }
    }

    @Test func extracts7zArchives() throws {
        let fixture = try ModFixture()
        let source = try fixture.package("seven", zip: false, ["mod/a.asi": text("asi")])
        let archive = fixture.downloads.appending(path: "mod.7z")
        #expect(ModImport.tar(["--format", "7zip", "-cf", archive.path, "-C", source.path, "mod"]).status == 0)
        let staging = fixture.base.root.appending(path: "staging")
        try ModImport.stage(archive, into: staging)
        #expect(ModImport.files(in: staging) == ["mod/a.asi"])
    }
}

struct ModManagerTests {
    @Test func installsFilesWhereTheUserChoseAndRestoresOriginals() async throws {
        let fixture = try ModFixture()
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "data"), withIntermediateDirectories: true)
        try text("original").write(to: fixture.game.folder.appending(path: "data/config.ini"))
        let zip = try fixture.package("Tweaks", ["config.ini": text("modded"), "new.txt": text("new")])

        var prepared = await fixture.manager.prepare([zip], for: fixture.game)
        #expect(prepared[0].plan?.needsDestination == true)
        prepared = await fixture.manager.choose(destination: "data", for: prepared[0].id, among: prepared, game: fixture.game)
        #expect(prepared[0].replaces == ["data/config.ini"])
        #expect(prepared[0].plan?.dependenciesKnown == false)
        #expect(try await fixture.manager.install([prepared[0].id], for: fixture.game) == ["Installed Tweaks."])
        #expect(fixture.text("data/config.ini") == "modded")
        #expect(fixture.text("data/new.txt") == "new")

        let id = prepared[0].id
        #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        #expect(fixture.text("data/config.ini") == "original")
        #expect(fixture.text("data/new.txt") == nil)

        // Re-enabling needs no new download, and the registry survives a restart.
        #expect(try await fixture.manager.setEnabled(id, true).isEmpty)
        let reopened = ModManager(root: fixture.manager.root, isRunning: { _ in false })
        #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.enabled])

        #expect(try await reopened.uninstall(id).isEmpty)
        #expect(fixture.text("data/config.ini") == "original")
        #expect(await reopened.rows(for: fixture.game).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reopened.packagesFolder.appending(path: id.uuidString).path))
    }

    @Test func leavesFilesChangedSinceInstallingAlone() async throws {
        let fixture = try ModFixture()
        let zip = try fixture.package("Tweaks", ["new.txt": text("new")])
        var prepared = await fixture.manager.prepare([zip], for: fixture.game)
        prepared = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: fixture.game)
        _ = try await fixture.manager.install([prepared[0].id], for: fixture.game)

        try text("edited by hand").write(to: fixture.game.folder.appending(path: "new.txt"))
        let problems = try await fixture.manager.setEnabled(prepared[0].id, false)
        #expect(problems.count == 1)
        #expect(fixture.text("new.txt") == "edited by hand")
    }

    @Test func blocksFilesAnotherModOwnsAndChangesWhileRunning() async throws {
        let fixture = try ModFixture()
        let first = try fixture.package("First", ["shared.ini": text("1")])
        let second = try fixture.package("Second", ["shared.ini": text("2")])
        for zip in [first, second] {
            var prepared = await fixture.manager.prepare([zip], for: fixture.game)
            prepared = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: fixture.game)
            if zip == second {
                #expect(prepared[0].error?.contains("shared.ini belongs to First") == true)
            } else {
                _ = try await fixture.manager.install([prepared[0].id], for: fixture.game)
            }
        }
        #expect(fixture.text("shared.ini") == "1")

        let running = try ModFixture(running: true)
        let prepared = await running.manager.prepare([first], for: running.game)
        await #expect(throws: ModError.bottleRunning("Steam")) { try await running.manager.install([prepared[0].id], for: running.game) }
    }

    @Test func rollsBackWhenACopyFailsHalfway() async throws {
        let fixture = try ModFixture()
        let locked = fixture.game.folder.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try text("original").write(to: fixture.game.folder.appending(path: "a.txt"))
        let zip = try fixture.package("Half", ["a.txt": text("mod"), "locked/b.txt": text("mod")])
        var prepared = await fixture.manager.prepare([zip], for: fixture.game)
        prepared = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: fixture.game)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let outcome = try await fixture.manager.install([prepared[0].id], for: fixture.game)
        #expect(outcome.first?.hasPrefix("Half:") == true)
        #expect(fixture.text("a.txt") == "original")
        #expect(await fixture.manager.rows(for: fixture.game).map(\.record.state) == [.disabled])
    }

    @Test func undoesAnInterruptedDeployOnNextLaunch() async throws {
        let fixture = try ModFixture()
        try text("original").write(to: fixture.game.folder.appending(path: "a.txt"))
        let zip = try fixture.package("Crashy", ["a.txt": text("mod")])
        var prepared = await fixture.manager.prepare([zip], for: fixture.game)
        prepared = await fixture.manager.choose(destination: "", for: prepared[0].id, among: prepared, game: fixture.game)
        // Cellar stops dead after putting the mod's file in place, before recording it.
        await fixture.manager.crash(at: "after-place")
        _ = try await fixture.manager.install([prepared[0].id], for: fixture.game)
        #expect(fixture.text("a.txt") == "mod")

        let reopened = ModManager(root: fixture.manager.root, isRunning: { _ in false })
        #expect(await reopened.rows(for: fixture.game).map(\.record.state) == [.disabled])
        #expect(fixture.text("a.txt") == "original")
    }

    @Test func refusesTargetsOutsideTheGameFolder() async throws {
        let fixture = try ModFixture()
        try FileManager.default.createSymbolicLink(at: fixture.game.folder.appending(path: "escape"), withDestinationURL: fixture.base.root)
        for path in ["../x", "/etc/x", "a/./b", "escape/x", "escape"] {
            await #expect(throws: ModError.self) { try await fixture.manager.safeTarget(path, in: fixture.game.folder) }
        }
        #expect(try await fixture.manager.safeTarget("scripts/new/x.dll", in: fixture.game.folder).lastPathComponent == "x.dll")
    }
}

struct GTAModTests {
    func gtaFixture(dotNet: Bool) throws -> ModFixture {
        let fixture = try ModFixture(exe: "GTA5.exe")
        var system = "WINE REGISTRY Version 2\n\n[Software\\\\Microsoft\\\\VisualStudio\\\\14.0\\\\VC\\\\Runtimes\\\\x64] 1\n\"Installed\"=dword:00000001\n\n"
        if dotNet { system += "[Software\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full] 1\n\"Release\"=dword:00080ff4\n\n" }
        try system.write(to: fixture.base.bottle.prefix.appending(path: "system.reg"), atomically: true, encoding: .utf8)
        return fixture
    }

    @Test func installsLoadersBeforeTheModsInOneDrop() async throws {
        let fixture = try gtaFixture(dotNet: true)
        let hook = try fixture.package("ScriptHookV_3407", ["bin/ScriptHookV.dll": text("shv"), "bin/dinput8.dll": text("loader"), "bin/NativeTrainer.asi": text("trainer"), "readme.txt": text("r")])
        let dotNet = try fixture.package("ScriptHookVDotNet", [
            "ScriptHookVDotNet-Loader.asi": text("l"), "ScriptHookVDotNet.dll": text("d"), "ScriptHookVDotNet2.dll": text("2"),
            "ScriptHookVDotNet3.dll": text("3"), "README.txt": text("r"), "Docs/ScriptHookVDotNet3.xml": text("x"),
        ])
        let menyoo = try fixture.package("Menyoo", ["Menyoo/Menyoo.asi": text("m"), "Menyoo/menyooStuff/a.xml": text("a"), "Menyoo/Readme.txt": text("r")])
        let script = try fixture.package("Trainer", ["scripts/Trainer.dll": text("MZ...ScriptHookVDotNet3...")])

        let outcomes = try await fixture.importAndInstall([script, menyoo, dotNet, hook])
        #expect(outcomes == ["Installed Script Hook V.", "Installed Menyoo.", "Installed ScriptHookVDotNet.", "Installed Trainer."])
        for path in ["ScriptHookV.dll", "dinput8.dll", "NativeTrainer.asi", "ScriptHookVDotNet3.dll", "ScriptHookVDotNet-Loader.asi", "Menyoo.asi", "menyooStuff/a.xml", "scripts/Trainer.dll"] {
            #expect(fixture.text(path) != nil, "\(path) missing")
        }
        for path in ["readme.txt", "README.txt", "Docs", "Readme.txt", "Menyoo"] {
            #expect(!FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: path).path), "\(path) shouldn't be installed")
        }
        let reg = try String(contentsOf: fixture.userReg, encoding: .utf8)
        #expect(reg.contains("[Software\\\\Wine\\\\AppDefaults\\\\GTA5.exe\\\\DllOverrides]"))
        #expect(reg.contains("\"dinput8\"=\"native,builtin\""))

        let rows = await fixture.manager.rows(for: fixture.game)
        let hookID = try #require(rows.first { $0.record.name == "Script Hook V" }?.id)
        await #expect(throws: ModError.neededBy("Script Hook V", ["Menyoo", "ScriptHookVDotNet"])) { try await fixture.manager.setEnabled(hookID, false) }

        // Turning everything off in order removes the override too.
        for name in ["Trainer", "ScriptHookVDotNet", "Menyoo", "Script Hook V"] {
            let id = try #require(rows.first { $0.record.name == name }?.id)
            #expect(try await fixture.manager.setEnabled(id, false).isEmpty)
        }
        #expect(!(try String(contentsOf: fixture.userReg, encoding: .utf8)).contains("\"dinput8\""))
        #expect(fixture.text("dinput8.dll") == nil)
    }

    @Test func keepsModsOffUntilTheirDependenciesArrive() async throws {
        let fixture = try gtaFixture(dotNet: false)
        let menyoo = try fixture.package("Menyoo", ["Menyoo.asi": text("m")])
        let outcome = try await fixture.importAndInstall([menyoo])
        #expect(outcome == ["Added Menyoo. It stays off until an ASI loader (comes with Script Hook V) is installed."])
        let row = try #require(await fixture.manager.rows(for: fixture.game).first)
        #expect(row.record.dependenciesKnown == false)
        await #expect(throws: ModError.self) { try await fixture.manager.setEnabled(row.id, true) }
        #expect(fixture.text("Menyoo.asi") == nil)

        // ScriptHookVDotNet needs .NET Framework 4.8, which this bottle lacks.
        let hook = try fixture.package("ScriptHookV", ["ScriptHookV.dll": text("s"), "dinput8.dll": text("d")])
        let dotNet = try fixture.package("SHVDN", ["ScriptHookVDotNet.asi": text("a"), "ScriptHookVDotNet3.dll": text("3")])
        let prepared = await fixture.manager.prepare([hook, dotNet], for: fixture.game)
        #expect(prepared[1].missing.map(\.name) == [".NET Framework 4.8"])
        #expect(try await fixture.manager.install(prepared.map(\.id), for: fixture.game)[1].contains(".NET Framework 4.8"))
        #expect(try await fixture.manager.setEnabled(row.id, true).isEmpty)
        #expect(fixture.text("Menyoo.asi") == "m")
    }

    @Test func refusesASecondCopyOfALoader() async throws {
        let fixture = try gtaFixture(dotNet: true)
        let hook = try fixture.package("ScriptHookV", ["ScriptHookV.dll": text("s"), "dinput8.dll": text("d")])
        let loader = try fixture.package("UltimateASILoader", ["dinput8.dll": text("other")])
        _ = try await fixture.importAndInstall([hook])
        let prepared = await fixture.manager.prepare([loader], for: fixture.game)
        #expect(prepared[0].error == "Script Hook V is already installed for this game. Uninstall it first to replace it.")
        #expect(try await fixture.manager.install(prepared.map(\.id), for: fixture.game).first?.contains("already installed") == true)
        #expect(fixture.text("dinput8.dll") == "d")
    }
}

struct BepInExModTests {
    func unityFixture(machine: UInt16 = 0x8664) throws -> ModFixture {
        let fixture = try ModFixture()
        try peFile(machine: machine).write(to: fixture.game.folder.appending(path: "Game.exe"))
        try Data().write(to: fixture.game.folder.appending(path: "UnityPlayer.dll"))
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "Game_Data"), withIntermediateDirectories: true)
        return fixture
    }

    func manifest(_ name: String, _ version: String, _ dependencies: [String] = []) -> Data {
        try! JSONSerialization.data(withJSONObject: ["name": name, "version_number": version, "dependencies": dependencies])
    }

    @Test func installsTheLoaderAndThunderstorePlugins() async throws {
        let fixture = try unityFixture()
        let pack = try fixture.package("BepInEx-BepInExPack-5.4.2100", [
            "manifest.json": manifest("BepInExPack", "5.4.2100"), "icon.png": Data(),
            "BepInExPack/winhttp.dll": peFile(machine: 0x8664), "BepInExPack/doorstop_config.ini": text("[General]"),
            "BepInExPack/BepInEx/core/BepInEx.dll": text("core"),
        ])
        let cool = try fixture.package("Team-Cool-1.2.0", [
            "manifest.json": manifest("Cool", "1.2.0", ["BepInEx-BepInExPack-5.4.2100", "Team-Lib-2.0.0"]),
            "README.md": text("r"), "plugins/Cool.dll": text("cool"), "config/cool.cfg": text("cfg"),
        ])
        let lib = try fixture.package("Team-Lib-1.0.0", ["manifest.json": manifest("Lib", "1.0.0"), "Lib.dll": text("lib")])

        let outcomes = try await fixture.importAndInstall([cool, lib, pack])
        #expect(outcomes == ["Installed BepInEx.", "Installed Lib.", "Added Cool. It stays off until Lib by Team 2.0.0 or later is installed."])
        for path in ["winhttp.dll", "doorstop_config.ini", "BepInEx/core/BepInEx.dll", "BepInEx/plugins/Lib/Lib.dll"] {
            #expect(FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: path).path), "\(path) missing")
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: "manifest.json").path))
        #expect(fixture.text("BepInEx/plugins/Cool/Cool.dll") == nil)
        #expect(try String(contentsOf: fixture.userReg, encoding: .utf8).contains("[Software\\\\Wine\\\\AppDefaults\\\\Game.exe\\\\DllOverrides]"))
    }

    @Test func refusesTheWrongArchitectureAndDependencyLoops() async throws {
        let fixture = try unityFixture(machine: 0x14c)
        let pack = try fixture.package("BepInEx_x64", ["winhttp.dll": peFile(machine: 0x8664), "doorstop_config.ini": text("")])
        let prepared = await fixture.manager.prepare([pack], for: fixture.game)
        #expect(prepared[0].error == "This BepInEx build is 64-bit, but Game.exe is 32-bit. Download the 32-bit build.")

        let a = try fixture.package("Team-A-1.0.0", ["manifest.json": manifest("A", "1.0.0", ["Team-B-1.0.0"]), "A.dll": text("a")])
        let b = try fixture.package("Team-B-1.0.0", ["manifest.json": manifest("B", "1.0.0", ["Team-A-1.0.0"]), "B.dll": text("b")])
        let loop = await fixture.manager.prepare([a, b], for: fixture.game)
        let circular = ModError.circular(["A", "B"]).localizedDescription
        #expect(loop.map(\.error) == [circular, circular])
        #expect(try await fixture.manager.install(loop.map(\.id), for: fixture.game) == ["A: \(circular)", "B: \(circular)"])
        #expect(await fixture.manager.rows(for: fixture.game).isEmpty)
    }
}
