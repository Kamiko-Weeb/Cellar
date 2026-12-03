import Foundation
import Testing
@testable import CellarCore

/// Regression tests for findings from the adversarial verification of the corrective changes.
struct ModVerificationTests {
    func hasACL(_ file: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ls")
        process.arguments = ["-le", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.contains(" allow ")
    }

    /// Access-control lists carried in an archive's Mac metadata, or on a dropped folder, never reach the game.
    @Test func packagesCarryNoACLsIntoTheGame() throws {
        let fixture = try ModFixture()
        let folder = try fixture.package("acl", zip: false, ["dinput8.dll": text("x")])
        #expect(ModImport.run("/bin/chmod", ["+a", "everyone allow write,append,delete", folder.appending(path: "dinput8.dll").path]) == 0)
        #expect(hasACL(folder.appending(path: "dinput8.dll")))
        let archive = fixture.downloads.appending(path: "acl.zip")
        #expect(ModImport.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", folder.path, archive.path]) == 0)

        let staging = fixture.base.root.appending(path: "staging")
        try ModImport.stage(archive, into: staging.appending(path: "zip"))
        #expect(!hasACL(staging.appending(path: "zip/dinput8.dll")))
        try ModImport.stage(folder, into: staging.appending(path: "folder"))
        #expect(!hasACL(staging.appending(path: "folder/src-acl/dinput8.dll")))
    }

    /// A file named .zip must really be a ZIP: libarchive would otherwise read any format (a bzip2 tar
    /// that takes hours to list). And listing itself is bounded by the time limit.
    @Test func archivesMustBeWhatTheirNameSaysAndListQuickly() throws {
        let fixture = try ModFixture()
        let folder = try fixture.package("tar", zip: false, ["a.asi": text("1")])
        let fake = fixture.downloads.appending(path: "fake.zip")
        #expect(ModImport.tar(["-cjf", fake.path, "-C", folder.path, "a.asi"]).status == 0)
        let staging = fixture.base.root.appending(path: "staging")
        #expect(throws: ModError.unreadable("fake.zip")) { try ModImport.stage(fake, into: staging.appending(path: "1")) }

        let real = fixture.downloads.appending(path: "real.zip")
        #expect(ModImport.tar(["--format", "zip", "-cf", real.path, "-C", folder.path, "a.asi"]).status == 0)
        var hurried = ModImport.Limits()
        hurried.timeout = -1
        #expect(throws: ModError.timedOut("real.zip")) { try ModImport.checkContents(of: real, limits: hurried) }
    }

    /// A registry from the first test build (game originals kept in Mods/backups) is set aside untouched;
    /// one that just lacks fields added later still loads.
    @Test func olderRegistriesAreKeptOrLoaded() async throws {
        let fixture = try ModFixture()
        let root = fixture.manager.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let record = """
        {"id":"\(UUID().uuidString)","bottlePath":"\(fixture.base.bottle.url.path)","gameFolder":"\(fixture.game.folder.path)",
         "name":"Old","kind":"Files","importedFrom":"old.zip","files":[{"source":"a","target":"a","sha256":"x"}],
         "provides":[],"requires":[],"dependenciesKnown":true,"dllOverrides":[],"notes":[],"state":"disabled"%@}
        """
        try ("{\"mods\":[" + record.replacingOccurrences(of: "%@", with: ",\"backups\":[\"a\"]") + "],\"games\":[]}")
            .write(to: root.appending(path: "registry.json"), atomically: true, encoding: .utf8)
        #expect(await fixture.relaunch().rows(for: fixture.game).isEmpty)
        let kept = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(kept.contains { $0.hasPrefix("registry-unreadable-") })

        try ("{\"mods\":[" + record.replacingOccurrences(of: "%@", with: "") + "]}")
            .write(to: root.appending(path: "registry.json"), atomically: true, encoding: .utf8)
        #expect(await fixture.relaunch().rows(for: fixture.game).map(\.record.name) == ["Old"])
    }

    /// Startup recovery reports bottles whose interrupted change has to wait, so Cellar won't launch them.
    @Test func unfinishedChangesAreReportedPerBottle() async throws {
        let fixture = try gtaGame()
        await fixture.manager.crash(at: "after-place")
        _ = try await fixture.importAndInstall([try fixture.hook])
        let path = fixture.base.bottle.url.path
        // Why it waits is part of the answer: a running bottle, or a game drive that's unplugged.
        #expect(await fixture.relaunch(running: true).unfinishedBottles()[path]?.contains("is running") == true)
        let away = fixture.base.root.appending(path: "Unplugged")
        try FileManager.default.moveItem(at: fixture.game.folder, to: away)
        #expect(await fixture.relaunch().unfinishedBottles()[path]?.contains("isn't available") == true)
        try FileManager.default.moveItem(at: away, to: fixture.game.folder)
        #expect(await fixture.relaunch().unfinishedBottles().isEmpty)
    }

    /// After a crash, a file someone else put at a journaled target is theirs, even if it matches the mod byte for byte.
    @Test func identicalFileAddedAfterACrashIsKept() async throws {
        let fixture = try gtaGame()
        await fixture.manager.crash(at: "before-backup")
        _ = try await fixture.importAndInstall([try fixture.hook])
        try text("hook").write(to: fixture.game.folder.appending(path: "ScriptHookV.dll"))
        _ = await fixture.relaunch().rows(for: fixture.game)
        #expect(fixture.text("ScriptHookV.dll") == "hook")
    }

    /// Reinstalling a mod others need is refused, so they never run without it; nothing is changed.
    @Test func reinstallRefusesWhileOthersNeedIt() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook, try fixture.package("Menyoo", ["Menyoo.asi": text("m")])])
        let rows = await fixture.manager.rows(for: fixture.game)
        let hook = try #require(rows.first { $0.record.name == "Script Hook V" })
        await #expect(throws: ModError.neededBy("Script Hook V", ["Menyoo"])) { try await fixture.manager.reinstall(hook.id) }
        #expect(await fixture.manager.rows(for: fixture.game).map(\.record.state) == [.enabled, .enabled])
    }

    /// Stored packages no record points to (left by a crash) are cleaned up on the next launch.
    @Test func orphanedPackagesAreRemoved() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let orphan = fixture.manager.packagesFolder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        _ = await fixture.relaunch().rows(for: fixture.game)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.manager.packagesFolder.path).count == 1)
    }

    /// The preview catches what install would refuse: the same mod twice in one drop, and two files of one
    /// package landing on one path.
    @Test func previewMatchesInstall() async throws {
        let fixture = try gtaGame()
        let one = try fixture.package("SHVDN-3.6", ["ScriptHookVDotNet.asi": text("1"), "ScriptHookVDotNet3.dll": text("1")])
        let twin = try fixture.package("SHVDN-3.7", ["ScriptHookVDotNet.asi": text("2"), "ScriptHookVDotNet3.dll": text("2")])
        let doubled = try fixture.package("Scripts", ["Main/scripts/S.dll": text("ScriptHookVDotNet3"), "Optional/scripts/S.dll": text("ScriptHookVDotNet3")])
        let prepared = await fixture.manager.prepare([try fixture.hook, one, twin, doubled], for: fixture.game)
        #expect(prepared[1].error == nil)
        #expect(prepared[2].error?.contains("are the same mod") == true)
        #expect(prepared[3].error?.contains("same path") == true)
    }

    /// Only the packages in a dependency loop are refused; the loader in the same drop still installs.
    @Test func aLoopBlocksOnlyItsOwnPackages() async throws {
        let fixture = try ModFixture()
        try peFile(machine: 0x8664).write(to: fixture.game.folder.appending(path: "Game.exe"))
        try Data().write(to: fixture.game.folder.appending(path: "UnityPlayer.dll"))
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "Game_Data"), withIntermediateDirectories: true)
        let manifest = { (name: String, deps: [String]) in try JSONSerialization.data(withJSONObject: ["name": name, "version_number": "1.0.0", "dependencies": deps]) }
        let pack = try fixture.package("BepInEx_x64", ["winhttp.dll": peFile(machine: 0x8664), "doorstop_config.ini": text("")])
        let a = try fixture.package("Team-A-1.0.0", ["manifest.json": try manifest("A", ["Team-B-1.0.0"]), "A.dll": text("a")])
        let b = try fixture.package("Team-B-1.0.0", ["manifest.json": try manifest("B", ["Team-A-1.0.0"]), "B.dll": text("b")])
        let prepared = await fixture.manager.prepare([pack, a, b], for: fixture.game)
        #expect(prepared[0].error == nil)
        let outcomes = try await fixture.manager.install(prepared.map(\.id), for: fixture.game)
        #expect(outcomes.last == "Installed BepInEx.")
    }

    /// A loader with some files gone is reported as "reinstall it", not as something to install.
    @Test func brokenLoaderSaysReinstall() async throws {
        let fixture = try gtaGame()
        let hook = try fixture.package("ScriptHookV", ["ScriptHookV.dll": text("hook"), "dinput8.dll": text("loader"), "NativeTrainer.asi": text("t")])
        _ = try await fixture.importAndInstall([hook])
        try FileManager.default.removeItem(at: fixture.game.folder.appending(path: "NativeTrainer.asi"))
        let prepared = await fixture.manager.prepare([try fixture.package("Menyoo", ["Menyoo.asi": text("m")])], for: fixture.game)
        #expect(prepared[0].missing.first?.name == "Script Hook V, which is missing some of its files (reinstall it)")
    }

    /// Non-ASCII executable names are written the way wineserver writes them, so Wine sees the override.
    @Test func overridesForNonASCIIExecutables() async throws {
        #expect(WineRegistry.escaped("Café.exe") == #"Caf\xe9.exe"#)
        #expect(WineRegistry.escaped("Caféa.exe") == #"Caf\x00e9a.exe"#)
        let fixture = try ModFixture()
        try peFile(machine: 0x8664).write(to: fixture.game.folder.appending(path: "Café.exe"))
        try Data().write(to: fixture.game.folder.appending(path: "UnityPlayer.dll"))
        try FileManager.default.createDirectory(at: fixture.game.folder.appending(path: "Café_Data"), withIntermediateDirectories: true)
        let pack = try fixture.package("BepInEx_x64", ["winhttp.dll": peFile(machine: 0x8664), "doorstop_config.ini": text("")])
        _ = try await fixture.importAndInstall([pack])
        let reg = try String(contentsOf: fixture.userReg, encoding: .isoLatin1)
        #expect(reg.contains(#"[Software\\Wine\\AppDefaults\\Caf\xe9.exe\\DllOverrides]"#))
        #expect(try fixture.override("winhttp", exe: "Café.exe") == "native,builtin")
    }

    /// A registry that couldn't be read is never treated as an empty, trusted one: its packages survive
    /// later launches, and installing something new afterwards.
    @Test func setAsideRegistryKeepsItsPackages() async throws {
        let fixture = try gtaGame()
        let root = fixture.manager.root
        let old = fixture.manager.packagesFolder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try text("not json").write(to: root.appending(path: "registry.json"))
        _ = await fixture.relaunch().rows(for: fixture.game)
        _ = await fixture.relaunch().rows(for: fixture.game)
        let reopened = fixture.relaunch()
        let prepared = await reopened.prepare([try fixture.hook], for: fixture.game)
        _ = try await reopened.install(prepared.map(\.id), for: fixture.game)
        _ = await fixture.relaunch().rows(for: fixture.game)
        #expect(FileManager.default.fileExists(atPath: old.path))
    }

    /// Mods installed by the first Mods build (no override bookkeeping, no newer fields) are taken over:
    /// turning one off removes its files and the override it set.
    @Test func firstBuildRegistriesAreTakenOver() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let registry = fixture.manager.root.appending(path: "registry.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as! [String: Any]
        json["overrides"] = nil
        var mods = json["mods"] as! [[String: Any]]
        mods[0]["files"] = (mods[0]["files"] as! [[String: Any]]).map { ["source": $0["source"]!, "target": $0["target"]!, "sha256": $0["sha256"]!] }
        mods[0]["backups"] = [String]()
        json["mods"] = mods
        try JSONSerialization.data(withJSONObject: json).write(to: registry)

        let reopened = fixture.relaunch()
        let id = try #require(await reopened.rows(for: fixture.game).first?.id)
        #expect(try await reopened.setEnabled(id, false).isEmpty)
        #expect(try fixture.override() == nil)
        #expect(fixture.text("ScriptHookV.dll") == nil)
    }

    /// Mods on an unplugged drive still have a game to show under, even when Steam can't list it.
    @Test func gamesWithModsStayListed() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook, try fixture.package("Menyoo", ["Menyoo.asi": text("m")])])
        let away = fixture.base.root.appending(path: "Unplugged")
        try FileManager.default.moveItem(at: fixture.game.folder, to: away)
        let listed = await fixture.relaunch().customGames(in: fixture.base.bottle)
        #expect(listed.map(\.folder.path) == [fixture.game.folder.path])
        let rows = await fixture.relaunch().rows(for: listed[0])
        #expect(rows.map(\.gameAvailable) == [false, false])
        // Can't see the loader's files on an unplugged drive; that's not a reason to say "reinstall it".
        #expect(rows.allSatisfy { $0.missing.isEmpty })
    }

    /// A registry that exists but can't be read for a moment is never replaced by an empty one.
    @Test func unreadableRegistryIsNeverOverwritten() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let registry = fixture.manager.root.appending(path: "registry.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: registry.path)
        let blocked = fixture.relaunch()
        #expect(await blocked.rows(for: fixture.game).isEmpty)
        let prepared = await blocked.prepare([try fixture.package("Menyoo", ["Menyoo.asi": text("m")])], for: fixture.game)
        #expect(try await blocked.install(prepared.map(\.id), for: fixture.game).first?.contains("couldn't read its list") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: registry.path)
        #expect(await fixture.relaunch().rows(for: fixture.game).map(\.record.name) == ["Script Hook V"])
        #expect(fixture.text("Menyoo.asi") == nil)
    }

    /// A user.reg that can't be read for a moment isn't mistaken for an outside change: the saved
    /// original survives, and recovery finishes once the file is readable again.
    @Test func overrideReadFailureKeepsTheOriginal() async throws {
        let fixture = try gtaGame()
        try WineRegistry.setOverride("dinput8", for: "GTA5.exe", to: "builtin", prefix: fixture.base.bottle.prefix)
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.userReg.path)
        await #expect(throws: (any Error).self) { try await fixture.manager.setEnabled(id, false) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.userReg.path)

        #expect(await fixture.relaunch().rows(for: fixture.game).first?.record.state == .disabled)
        #expect(try fixture.override() == "builtin")
        #expect(fixture.text("dinput8.dll") == "ORIGINAL dinput8")
    }

    /// An override retyped outside Cellar into a value it can't read doesn't leave the mod stuck half-removed.
    @Test func unreadableOverrideDoesNotStickRemoval() async throws {
        let fixture = try gtaGame()
        _ = try await fixture.importAndInstall([try fixture.hook])
        let id = try #require(await fixture.manager.rows(for: fixture.game).first?.id)
        let text = try String(contentsOf: fixture.userReg, encoding: .utf8)
            .replacingOccurrences(of: "\"dinput8\"=\"native,builtin\"", with: "\"dinput8\"=str(2):\"native\"")
        try text.write(to: fixture.userReg, atomically: true, encoding: .utf8)
        let problems = try await fixture.manager.setEnabled(id, false)
        #expect(problems.first?.contains("changed outside Cellar") == true)
        #expect(await fixture.relaunch().rows(for: fixture.game).first?.record.state == .disabled)
        #expect(fixture.text("dinput8.dll") == "ORIGINAL dinput8")
    }

    /// An existing override that isn't a plain string isn't touched: the install is undone instead.
    @Test func unusualOverrideValuesAreLeftAlone() async throws {
        let fixture = try gtaGame()
        let before = snapshot(fixture.game.folder)
        let custom = "\n[Software\\\\Wine\\\\AppDefaults\\\\GTA5.exe\\\\DllOverrides] 1\n\"dinput8\"=str(2):\"builtin\"\n"
        try (try String(contentsOf: fixture.userReg, encoding: .utf8) + custom).write(to: fixture.userReg, atomically: true, encoding: .utf8)
        let outcome = try await fixture.importAndInstall([try fixture.hook])
        #expect(outcome.first?.contains("isn't a plain text value") == true)
        #expect(try String(contentsOf: fixture.userReg, encoding: .utf8).contains("\"dinput8\"=str(2):\"builtin\""))
        #expect(snapshot(fixture.game.folder) == before)
    }
}

/// GTA V add-on vehicle packs (a pack folder holding dlc.rpf): recognised and explained, never installed half-way,
/// since registering them means editing dlclist.xml inside GTA's encrypted update.rpf.
struct VehiclePackTests {
    let layout: [String: Data] = ["gemera/dlc.rpf": Data("RPF7 fake".utf8), "Koenigsegg Gemera [ADD-ON].txt": Data("readme".utf8)]

    func checkExplained(_ prepared: PreparedMod, folder: String = "gemera") throws {
        let plan = try #require(prepared.plan)
        #expect(prepared.error == nil)
        #expect(plan.kind == "Vehicle add-on (DLC pack)")
        #expect(!plan.needsDestination)
        #expect(!plan.canInstall)
        #expect(plan.files.map(\.target) == ["mods/update/x64/dlcpacks/\(folder)/dlc.rpf"])
        #expect(plan.unsupported?.contains("<Item>dlcpacks:/\(folder)/</Item>") == true)
        #expect(plan.unsupported?.contains("update.rpf") == true)
    }

    /// Drag-and-drop and Browse Files both hand Cellar file URLs for the same prepare(): an archive or a folder.
    @Test func archivesAndFoldersAreRecognisedTheSameWay() async throws {
        let fixture = try gtaGame()
        let zipped = try fixture.package("d22f37-Gemera", layout)
        let folder = fixture.downloads.appending(path: "src-d22f37-Gemera")
        let sevenZip = fixture.downloads.appending(path: "Gemera.7z")
        #expect(ModImport.tar(["--format", "7zip", "-cf", sevenZip.path, "-C", folder.path, "."]).status == 0)
        let wrapped = try fixture.package("Gemera wrapped", zip: false, ["Gemera HAMMER/gemera/dlc.rpf": Data("RPF7 fake".utf8)])

        let prepared = await fixture.manager.prepare([zipped, sevenZip, folder, wrapped], for: fixture.game)
        for item in prepared { try checkExplained(item) }
        // Nothing is installed, and nothing in the game changes.
        let before = snapshot(fixture.game.folder)
        #expect(try await fixture.manager.install(prepared.map(\.id), for: fixture.game).isEmpty)
        #expect(snapshot(fixture.game.folder) == before)
        #expect(await fixture.manager.rows(for: fixture.game).isEmpty)
    }

    /// A pack shipped for both editions (Legacy/ and Enhanced/ copies) shows only the copy for this game.
    @Test func picksTheCopyForThisEdition() async throws {
        let both: [String: Data] = ["Legacy/kja24/dlc.rpf": Data("legacy".utf8), "Enhanced/kja24/dlc.rpf": Data("enhanced".utf8)]
        for (exe, edition) in [("GTA5.exe", "Legacy"), ("GTA5_Enhanced.exe", "Enhanced")] {
            let fixture = try ModFixture(exe: exe)
            let pack = try fixture.package("60cfb9-Jesko", both)
            let plan = try #require(await fixture.manager.prepare([pack], for: fixture.game).first?.plan)
            #expect(plan.files.map(\.source) == ["\(edition)/kja24/dlc.rpf"])
            #expect(plan.files.map(\.target) == ["mods/update/x64/dlcpacks/kja24/dlc.rpf"])
            #expect(plan.unsupported?.components(separatedBy: "<Item>dlcpacks:/kja24/</Item>").count == 2)
        }
    }

    @Test func aLooseDlcRpfHasNoPackName() async throws {
        let fixture = try gtaGame()
        let loose = try fixture.package("loose", ["dlc.rpf": Data("RPF7 fake".utf8)])
        let plan = try #require(await fixture.manager.prepare([loose], for: fixture.game).first?.plan)
        #expect(plan.unsupported?.contains("isn't inside a folder named after the pack") == true)
        #expect(!plan.needsDestination)
    }

    /// Script Hook V and .asi mods in the same drop still install; the pack is left alone.
    @Test func loadersAndAsiModsStillInstallBesideAPack() async throws {
        let fixture = try gtaGame()
        let pack = try fixture.package("d22f37-Gemera", layout)
        let asi = try fixture.package("SwapMainRide", ["SwapMainRide.asi": text("s")])
        let prepared = await fixture.manager.prepare([try fixture.hook, asi, pack], for: fixture.game)
        try checkExplained(prepared[2])
        let outcomes = try await fixture.manager.install(prepared.filter { $0.plan?.canInstall == true }.map(\.id), for: fixture.game)
        #expect(outcomes == ["Installed Script Hook V.", "Installed SwapMainRide."])
        #expect(fixture.text("SwapMainRide.asi") == "s")
        #expect(!FileManager.default.fileExists(atPath: fixture.game.folder.appending(path: "mods").path))
    }
}
