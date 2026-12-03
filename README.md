# Cellar

A native macOS front end for [Sikarugir](https://github.com/Sikarugir-App/Sikarugir) Wine wrappers ("bottles"). It lists your bottles, shows installed Steam games with their artwork, runs Windows programs and installers, and edits each bottle's graphics settings. Think CrossOver's bottle window, without the price.

Cellar does not include Wine. It drives the wrappers Sikarugir builds, which bring their own Wine engine, DXMT, D3DMetal and DXVK.

## Requirements

- Apple Silicon Mac, macOS 14 or later, Rosetta 2
- [Sikarugir](https://github.com/Sikarugir-App/Sikarugir), installed from its GitHub releases or `brew install --cask Sikarugir-App/sikarugir/sikarugir`
- Bottles in `~/Applications/Sikarugir`

## Install

Download `Cellar.dmg` from [Releases](https://github.com/Kamiko-Weeb/Cellar/releases) and drag Cellar into Applications.

The app is not notarized, so macOS blocks the first launch. Either right-click Cellar, choose Open, then Open again, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Cellar.app
```

## What it does

- **Bottles sidebar** with a running indicator. Cellar only checks for changes while it is the active app, so it stays out of the way while you play.
- **Games grid** read from each bottle's Steam libraries, including libraries on other drive letters (an external SSD mapped to `D:`, for example). Clicking a poster runs `steam.exe -applaunch <id>`, so Steam launch options such as `-nobattleye` still apply.
- **Programs** from the bottle's Start Menu shortcuts
- **Run Program…** for any `.exe`, `.msi`, `.bat` or `.lnk`
- **Settings** per bottle: renderer (D3DMetal, DXMT, DXVK), Metal FPS overlay, MSync, and Log Wine output
- **Logs** shows the newest Wine log for a bottle (with Log Wine output on), marks the lines that usually explain a crash (missing DLLs, d3d/vkd3d/DXMT errors, unimplemented functions, page faults) and sums them up at the top, for example "Missing DLL: xinput1_4.dll". Logs are capped at a few MB per bottle.
- **Mods** tab per bottle: drop mod archives, folders or files onto a game, and Cellar works out where they go, installs loaders before the mods that need them, and lets you turn each mod off or uninstall it without losing the original game files. See [Mods](#mods).
- **New Bottle** builds a wrapper from Sikarugir's Template 1.0.27 and the `WS12WineSikarugir11.0_1` engine (Wine 11, the first engine Rockstar's launcher runs on)

## Mods

Open a bottle, switch to **Mods**, pick the game, and drop packages (or use **Browse Files…**). Drop a mod together with its loader and Cellar installs them in the right order.

**Packages:** `.zip`, `.7z` and `.rar` archives (unpacked by macOS's own libarchive), folders, and single files such as `.dll`, `.asi` or `.ini`. Windows programs (`.exe`, `.msi`, …) are never run; to use an installer, run it with **Run Program…**.

**Games and loaders Cellar recognises:**

| Game | What Cellar knows | Where it goes |
| --- | --- | --- |
| GTA V (`GTA5.exe` or `GTA5_Enhanced.exe` in the folder) | Script Hook V and its ASI loader (`dinput8.dll`), a standalone `dinput8.dll` ASI loader, ScriptHookVDotNet, `.asi` mods, ScriptHookVDotNet scripts | Next to `GTA5.exe`; scripts in `scripts/` |
| GTA V add-on vehicles | Packs with a `dlc.rpf` in a folder named after the pack (also inside a wrapper folder). Shown with their destination (`mods/update/x64/dlcpacks/<pack>/`) and the `dlclist.xml` line they need, but not installed: that list is inside GTA's encrypted `update.rpf`, which Cellar can't edit, and the game only reads `mods` with OpenIV.asi | Install with OpenIV |
| Unity games (`UnityPlayer.dll` in the folder) | BepInEx (5.x layout with `winhttp.dll` and `doorstop_config.ini`), Thunderstore-style plugins with a `manifest.json` | Loader next to the game's `.exe`; plugins in `BepInEx/plugins/<name>/` |
| Anything else | Nothing game-specific | A folder inside the game you choose; files keep their structure |

Games come from each bottle's Steam libraries, including ones on external drives. For other games, choose **Choose Game Folder…** in the game menu.

**What Cellar does for you:**

- Checks every package before touching the game. An archive must really be a ZIP, 7z or RAR file (checked from its first bytes, not just its name). Archives are unpacked by libarchive, which refuses absolute paths, `..` and writing through links. Before unpacking, Cellar reads the archive's table of contents and refuses it if any entry can't be read, is a link or special file, has an unsafe name (control characters, a path that climbs out, including Windows-style `..\`), or collides with another name in upper/lower case, or if the total is over 16 GB or 100,000 files, or if the disk would be left with less than 512 MB free. Reading the table of contents and unpacking are each stopped after 10 minutes, and unpacking is also stopped if it writes noticeably more than the archive declared. The result is checked again: plain files and folders only, no symbolic or hard links. Mac metadata, ACLs and extended attributes from the archive aren't applied, and any ACLs on a dropped folder are removed. Dropped folders get the same checks before they're copied.
- Keeps mods off until what they need is installed: Script Hook V and an ASI loader for GTA mods, ScriptHookVDotNet for scripts, BepInEx and any Thunderstore dependencies (by author and name, with minimum versions) for Unity plugins, and for ScriptHookVDotNet the .NET Framework 4.8 and Visual C++ runtimes, read from the bottle's registry. A dependency only counts if it's turned on and its files are actually in the game folder. When Cellar can't tell (an unknown version, an unreadable registry) it says so instead of blocking or claiming it's fine. Missing pieces link to their official download page.
- Refuses a file another mod owns, a second copy of a loader, and dependency loops.
- Only removes folders it created itself, and only when they're empty again. Only removes the `._` files its own copies created, never ones that were already there.
- Renames game files a mod replaces beside themselves (`dinput8.dll.cellar-original-1A2B3C4D`), which is instant and stays on the same drive, and renames them back when the mod is turned off or uninstalled. Files changed since Cellar installed them (by a game update, say) are left alone and reported, and so is an original that can't go back because a changed file is in its place. Cellar won't forget a mod while one of its set-aside originals is still there.
- Sets the DLL override a loader needs (`dinput8` for Script Hook V, `winhttp` for BepInEx) for that game's `.exe` only. It saves the value that was there first and puts exactly that back with the last mod that needs it, unless something else changed the setting in the meantime, which it then leaves alone and reports.
- Journals every change before making it: which file, the uniquely named temporary copy, and whether the game had its own file there, flushed to disk first. If Cellar or macOS crashes partway, it undoes the half-done change the next time it can, using only what the journal says it did. A power cut or a drive pulled out mid-change is recovered on a best-effort basis (see Limits). After a crash, a file at a mod's path counts as Cellar's only if it's the very file Cellar copied (same file identity, same contents). Each copy is flushed to disk before it's renamed into place. It never deletes a file it didn't put there. Recovery runs when Cellar starts. It waits while the bottle is running or the drive is unplugged, says so on the mod, and refuses other changes to that game until it's done.
- Won't start anything (Launch, Play, Run Program…, Wine Configuration, Advanced Settings) while mods are being changed, or in a bottle with an interrupted change still waiting to be undone.
- Won't reinstall or turn off a mod that other installed mods need. In a drop, packages caught in a dependency loop are refused and the rest still install.
- Removes the `._` files macOS writes on exFAT drives next to each installed file, since an ASI loader would try to load `._mod.asi`.

Imported packages are kept in `~/Library/Application Support/Cellar/Mods` so turning a mod back on needs no new download (**Open Mods Folder** shows them). The registry of installed files is `registry.json` there (replaced atomically on every change), and the change journals are in `journal/`. Cellar's mod activity is logged to Console under the subsystem `local.cellar`.

**Limits:**

- Mods can't be changed while their bottle is running. Cellar checks for the bottle's Wine server before a change and again before editing Wine's registry, but it can't stop a game started outside Cellar (from Finder or the Dock) partway through a change. Don't start the bottle while the Mods tab says it's working.
- A game folder's mods are managed from one bottle. If two bottles reach the same folder (a shared Steam library), the second bottle's Mods tab says which bottle manages them, so each bottle's Wine settings stay its own.
- Journal entries are flushed with `fsync`, which survives Cellar or macOS crashing. It doesn't force the drive's own write cache, and renames in the game folder aren't flushed separately, so after a power cut or pulling the game's drive out mid-change, the last steps may not have reached the disk in order. Recovery is then best-effort: it still never deletes a file whose hash doesn't match what Cellar installed, so the worst case is a leftover file or a `.cellar-original-…` copy to rename back by hand, not a lost one.
- Registries written by the first test build of the Mods feature (which kept replaced game files in `Mods/backups`) aren't converted. They're set aside as `registry-unreadable-….json`, and `Mods/backups` is left untouched.
- Mods for GTA V work in story mode only; Script Hook V closes the game in GTA Online. Script Hook V also stops loading after a game update until a matching version is out.
- Cellar's checks only use documented layouts and metadata. A plain `.asi` mod may need more than an ASI loader (often Script Hook V); Cellar marks those requirements as unknown rather than guessing. OpenIV packages (`.oiv`), add-on vehicle packs that need `dlclist.xml` edits, and other tool-specific formats aren't installed by Cellar.
- Tested in a real game: Script Hook V (with its `dinput8` override) and an `.asi` mod work in GTA V Legacy under Wine 11 with DXMT. ScriptHookVDotNet and BepInEx haven't been tried in a real game; their setup follows their own documentation. The automated tests use temporary fake games.
- Moving or renaming a bottle disconnects its mods in Cellar (the files stay installed). Move it back to manage them again.

## Build from source

Only the Command Line Tools are needed, not Xcode.

```bash
./test.sh                  # unit tests
./build-app.sh --install   # builds build/Cellar.app and copies it to /Applications
./make-dmg.sh              # builds build/Cellar.dmg for a release
```

Two Command Line Tools workarounds live in the code: `test.sh` points the compiler at the Swift Testing macro plugin, and the views use a `ViewState` alias because the macOS 27 SDK's `@State` macro plugin ships only with Xcode.

`Cellar --snapshot out.png` renders every bottle, the Mods tab, and the settings, log and new-bottle sheets to PNGs in light and dark mode without opening a window. Set `CELLAR_BOTTLES_DIR` to point it at a folder of test bottles, and `CELLAR_MODS_DIR` at a test mod store.

## Sikarugir quirks Cellar works around

Found while getting GTA V running:

- The wrapper launcher speaks the old Wineskin command line and drops extra arguments, so Cellar runs anything that needs arguments through a small batch file in `drive_c/cellar`.
- The launcher never exits if the wrapper's path contains a space, so new bottles get space-free folder names; the display name is stored in `Info.plist` as `CellarName`.
- Creating a prefix waits until no `wineserver` runs anywhere on the Mac, so New Bottle asks you to stop running bottles first.
- The real Wine prefix is `Contents/SharedSupport/prefix`. Extra drive letters belong in its `dosdevices` folder, and should also be registered under `HKLM\Software\Wine\Drives`, or Wine drops them when the drive is unplugged.
- With `Symlinks In User Folder` on, the wrapper rebuilds the Windows user folders on every launch and removes the links if macOS denies folder access. Turning it off and keeping data inside the bottle avoids losing launcher logins.
- Bottles are opened through Launch Services, so they run under their own privacy permissions rather than Cellar's.

## Status

A personal project, tested on one machine. Expect rough edges.

## License

MIT. See [LICENSE](LICENSE).
