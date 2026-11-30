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
| Unity games (`UnityPlayer.dll` in the folder) | BepInEx (5.x layout with `winhttp.dll` and `doorstop_config.ini`), Thunderstore-style plugins with a `manifest.json` | Loader next to the game's `.exe`; plugins in `BepInEx/plugins/<name>/` |
| Anything else | Nothing game-specific | A folder inside the game you choose; files keep their structure |

Games come from each bottle's Steam libraries, including ones on external drives. For other games, choose **Choose Game Folder…** in the game menu.

**What Cellar does for you:**

- Checks every package before touching the game: no links, no paths that leave the game folder, no archives that unpack to more than 16 GB.
- Keeps mods off until what they need is installed: Script Hook V and an ASI loader for GTA mods, ScriptHookVDotNet for scripts, BepInEx and any Thunderstore dependencies (with versions) for Unity plugins, and for ScriptHookVDotNet the .NET Framework 4.8 and Visual C++ runtimes, read from the bottle's registry. Missing pieces link to their official download page.
- Refuses a file another mod owns, a second copy of a loader, and dependency loops.
- Moves game files a mod replaces into a backup and puts them back when the mod is turned off or uninstalled. Files changed since Cellar installed them (by a game update, say) are left alone and reported.
- Sets the DLL override a loader needs (`dinput8` for Script Hook V, `winhttp` for BepInEx) for that game's `.exe` only, and removes it with the last mod that needs it.
- Finishes or undoes an install that was interrupted, the next time Cellar opens.
- Removes the `._` files macOS writes on exFAT drives next to each installed file, since an ASI loader would try to load `._mod.asi`.

Imported packages are kept in `~/Library/Application Support/Cellar/Mods` so turning a mod back on needs no new download (**Open Mods Folder** shows them). The registry of installed files is `registry.json` there. Cellar's mod activity is logged to Console under the subsystem `local.cellar`.

**Limits:**

- Mods can't be changed while their bottle is running.
- Mods for GTA V work in story mode only; Script Hook V closes the game in GTA Online. Script Hook V also stops loading after a game update until a matching version is out.
- Cellar's checks only use documented layouts and metadata. A plain `.asi` mod may need more than an ASI loader (often Script Hook V); Cellar marks those requirements as unknown rather than guessing. OpenIV packages (`.oiv`) and other tool-specific formats aren't supported.
- The tests run against temporary fake games. Script Hook V, ScriptHookVDotNet and BepInEx haven't been tested in a real game under Wine by Cellar's author; the DLL overrides follow their own Wine documentation.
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
