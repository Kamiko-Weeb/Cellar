import AppKit
import CellarCore
import SwiftUI
import UniformTypeIdentifiers

/// The Mods tab: pick a game, drop packages, and turn installed mods on and off.
struct ModsView: View {
    @Environment(BottleStore.self) private var store
    let bottle: Bottle
    @ViewState private var customGames: [ModGame] = []
    @ViewState private var gameID: String?
    @ViewState private var rows: [ModRow] = []
    @ViewState private var query = ""
    @ViewState private var filter = Filter.all
    @ViewState private var busy: String?
    @ViewState private var messages: [String] = []
    @ViewState private var review: [PreparedMod] = []
    /// The game the packages under review were checked for; installing always targets it.
    @ViewState private var reviewGame: ModGame?
    /// Another bottle that manages this game folder's mods, if any.
    @ViewState private var owner: String?
    @ViewState private var dropTargeted = false

    enum Filter: String, CaseIterable {
        case all = "All", enabled = "On", disabled = "Off", attention = "Needs attention"
    }

    private var games: [ModGame] {
        let steam = (store.games[bottle.id] ?? []).compactMap { game in game.folder.map { ModGame(name: game.name, folder: $0, bottle: bottle) } }
        return steam + customGames.filter { custom in !steam.contains { $0.folder == custom.folder } }
    }
    private var game: ModGame? { games.first { $0.id == gameID } ?? games.first }
    private var isRunning: Bool { store.running.contains(bottle.id) }
    private var locked: Bool { isRunning || busy != nil || owner != nil }

    private var visibleRows: [ModRow] {
        rows.filter { row in
            let matches = query.isEmpty || row.record.name.localizedCaseInsensitiveContains(query)
            switch filter {
            case .all: return matches
            case .enabled: return matches && row.record.state == .enabled
            case .disabled: return matches && row.record.state != .enabled
            case .attention: return matches && needsAttention(row)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Mods")
                    .font(.display(22))
                    .foregroundStyle(Theme.ink)
                Spacer()
                gameMenu
            }
            if let game {
                if isRunning { banner(["Stop \(bottle.name) to change its mods. Wine keeps the game's files open while it runs."]) }
                if let owner { banner([ModError.managedElsewhere(owner).localizedDescription]) }
                dropZone(for: game)
                if !messages.isEmpty { banner(messages) }
                installedList(for: game)
            } else {
                EmptyCard(
                    icon: "folder.badge.questionmark",
                    title: "No game to mod yet",
                    message: "Install a game through Steam in this bottle, or choose a game's folder from the menu above."
                )
            }
        }
        .task(id: game?.id) { await reload() }
        .task {
            store.setModWork(bottle, active: true)
            customGames = await store.mods.customGames(in: bottle)
            store.setModWork(bottle, active: false)
        }
        .sheet(isPresented: Binding(get: { !review.isEmpty }, set: { if !$0 { cancelReview() } })) {
            if let reviewGame {
                ModReviewSheet(game: reviewGame, prepared: $review, chooseFolder: { chooseDestination(for: $0, in: reviewGame) }, install: { install($0, into: reviewGame) })
            }
        }
    }

    // MARK: Header

    private var gameMenu: some View {
        Menu {
            ForEach(games) { item in
                Button {
                    gameID = item.id
                } label: {
                    if item.id == game?.id { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                }
            }
            if !games.isEmpty { Divider() }
            Button("Choose Game Folder…", action: addGameFolder)
        } label: {
            Text(game?.name ?? "Choose a Game")
        }
        .menuStyle(.button)
        .fixedSize()
        .disabled(busy != nil || !review.isEmpty)
        .accessibilityLabel("Game")
    }

    // MARK: Drop zone

    private func dropZone(for game: ModGame) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "shippingbox")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("Drag and drop mods here")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.ink)
            Text("Drop mod archives, folders, loaders and dependencies to install them.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.inkMuted)
            if let busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.system(size: 12)).foregroundStyle(Theme.inkMuted)
                }
                .padding(.top, 4)
            } else {
                Button("Browse Files…", action: browse)
                    .buttonStyle(QuietButtonStyle())
                    .disabled(locked)
                    .padding(.top, 4)
            }
            Text("Mods can contain code that runs with your Mac account's access. Wine doesn't sandbox it, so only install mods you trust.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.inkMuted)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(dropTargeted ? Theme.accentPale : Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                .strokeBorder(dropTargeted ? Theme.accent : Theme.inkMuted.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
        .dropDestination(for: URL.self) { urls, _ in
            guard !locked else { return false }
            importMods(urls, into: game)
            return true
        } isTargeted: { dropTargeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mod drop area")
    }

    // MARK: Installed list

    private func installedList(for game: ModGame) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Installed mods")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Text(rows.count == 1 ? "1 package" : "\(rows.count) packages")
                    .font(.meta)
                    .foregroundStyle(Theme.inkMuted)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.inkMuted)
                    TextField("Search", text: $query)
                        .textFieldStyle(.plain)
                        .frame(width: 140)
                }
                .font(.system(size: 12))
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Filter mods")
            }
            VStack(spacing: 0) {
                if visibleRows.isEmpty {
                    Text(rows.isEmpty ? "No mods installed for \(game.name) yet." : "No mods match.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.inkMuted)
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(visibleRows) { row in
                    ModRowView(row: row, locked: locked, toggle: { toggle(row, $0) }, reinstall: { reinstall(row) }, uninstall: { uninstall(row) })
                    if row.id != visibleRows.last?.id { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 52) }
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
            HStack {
                let enabled = rows.filter { $0.record.state == .enabled }.count
                let attention = rows.filter(needsAttention).count
                Text("\(enabled) enabled" + (attention > 0 ? " · \(attention) need\(attention == 1 ? "s" : "") attention" : ""))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.inkMuted)
                Spacer()
                Button {
                    try? FileManager.default.createDirectory(at: store.mods.packagesFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(store.mods.packagesFolder)
                } label: {
                    Label("Open Mods Folder", systemImage: "folder")
                }
                .help("Cellar's stored copies of imported mods")
                Button {
                    NSWorkspace.shared.open(game.folder)
                } label: {
                    Label("Open Game Folder", systemImage: "folder")
                }
                .disabled(!FileManager.default.fileExists(atPath: game.folder.path))
            }
            .buttonStyle(QuietButtonStyle())
        }
    }

    private func banner(_ lines: [String]) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.ink)
            .textSelection(.enabled)
            Spacer(minLength: 0)
            if lines == messages {
                Button {
                    messages = []
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.inkMuted)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(Theme.accentPale, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }

    // MARK: Actions

    private func reload() async {
        guard let game else { return }
        // Listing can finish undoing an interrupted change, which edits game files, so it counts as mod work.
        store.setModWork(game.bottle, active: true)
        let loaded = await store.mods.rows(for: game)
        let managedBy = await store.mods.managingBottle(for: game)
        store.setModWork(game.bottle, active: false)
        await store.refreshUnfinished()
        // Another game may have been picked while this one loaded.
        guard game.id == self.game?.id else { return }
        rows = loaded
        owner = managedBy
    }

    private func browse() {
        guard let game else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose mod archives (.zip, .7z, .rar), folders or files to install into \(game.name)."
        panel.prompt = "Import"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        importMods(panel.urls, into: game)
    }

    private func importMods(_ urls: [URL], into game: ModGame) {
        busy = urls.count == 1 ? "Checking \(urls[0].lastPathComponent)…" : "Checking \(urls.count) packages…"
        messages = []
        Task {
            let prepared = await store.mods.prepare(urls, for: game)
            busy = nil
            let needsReview = prepared.contains {
                $0.error != nil || !$0.missing.isEmpty || !$0.replaces.isEmpty || !$0.warnings.isEmpty
                    || $0.plan.map { !$0.canInstall || !$0.dllOverrides.isEmpty || !$0.notes.isEmpty } ?? true
            }
            if needsReview {
                reviewGame = game
                review = prepared
            } else {
                install(prepared.map(\.id), into: game)
            }
        }
    }

    private func chooseDestination(for id: UUID, in game: ModGame) {
        let panel = NSOpenPanel()
        panel.message = "Choose the folder inside \(game.name) these files belong in."
        panel.prompt = "Install Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = game.folder
        guard panel.runModal() == .OK, let url = panel.url?.standardizedFileURL else { return }
        let root = game.folder.path
        guard url.path == root || url.path.hasPrefix(root + "/") else {
            messages = ["Pick a folder inside \(game.name)'s folder."]
            return
        }
        let relative = url.path == root ? "" : String(url.path.dropFirst(root.count + 1))
        Task {
            let updated = await store.mods.choose(destination: relative, for: id, among: review, game: game)
            // The review may have been installed or cancelled meanwhile.
            if reviewGame == game, review.contains(where: { $0.id == id }) { review = updated }
        }
    }

    private func install(_ ids: [UUID], into game: ModGame) {
        let all = review.map(\.id)
        review = []
        reviewGame = nil
        busy = "Installing…"
        store.setModWork(game.bottle, active: true)
        Task {
            do {
                messages = try await store.mods.install(ids, for: game)
            } catch {
                messages = [error.localizedDescription]
            }
            await store.mods.discard(all)
            store.setModWork(game.bottle, active: false)
            busy = nil
            await reload()
        }
    }

    private func cancelReview() {
        let ids = review.map(\.id)
        review = []
        reviewGame = nil
        Task { await store.mods.discard(ids) }
    }

    private func toggle(_ row: ModRow, _ on: Bool) {
        run(on ? "Turning on \(row.record.name)…" : "Turning off \(row.record.name)…") { try await store.mods.setEnabled(row.id, on) }
    }

    private func reinstall(_ row: ModRow) {
        run("Reinstalling \(row.record.name)…") { try await store.mods.reinstall(row.id) }
    }

    private func uninstall(_ row: ModRow) {
        let alert = NSAlert()
        alert.messageText = "Uninstall \(row.record.name)?"
        alert.informativeText = "Cellar removes its files from the game folder, puts back any game files it replaced, and deletes its stored copy. Game saves aren't touched."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run("Uninstalling \(row.record.name)…") { try await store.mods.uninstall(row.id) }
    }

    private func run(_ label: String, _ action: @escaping () async throws -> [String]) {
        busy = label
        messages = []
        store.setModWork(bottle, active: true)
        Task {
            do {
                messages = try await action()
            } catch {
                messages = [error.localizedDescription]
            }
            store.setModWork(bottle, active: false)
            busy = nil
            await reload()
        }
    }

    private func addGameFolder() {
        let panel = NSOpenPanel()
        panel.message = "Choose the folder a Windows game is installed in (the one with its .exe)."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = bottle.driveC
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let added = try await store.mods.addGame(named: url.lastPathComponent, folder: url, bottle: bottle)
                customGames = await store.mods.customGames(in: bottle)
                gameID = added.id
            } catch {
                messages = [error.localizedDescription]
            }
        }
    }
}

func needsAttention(_ row: ModRow) -> Bool { !row.gameAvailable || !row.problems.isEmpty || !row.missing.isEmpty }

private struct ModRowView: View {
    let row: ModRow
    let locked: Bool
    let toggle: (Bool) -> Void
    let reinstall: () -> Void
    let uninstall: () -> Void

    private var record: ModRecord { row.record }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    if let version = record.version {
                        Text(version).font(.meta).foregroundStyle(Theme.inkMuted)
                    }
                }
                Text(record.kind + (record.dependenciesKnown ? "" : " · other requirements unknown, see its readme"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.inkMuted)
                ForEach(row.problems, id: \.self) { problem in
                    Text(problem).font(.system(size: 12)).foregroundStyle(Theme.accent)
                }
                ForEach(row.missing, id: \.self) { need in
                    HStack(spacing: 6) {
                        Text("Needs \(ModManager.describe(need)).")
                        if let url = need.url { Link("Get it", destination: url) }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.accent)
                }
                ForEach(row.warnings, id: \.self) { warning in
                    Text(warning).font(.system(size: 12)).foregroundStyle(Theme.inkMuted)
                }
            }
            Spacer()
            Text(status.text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(status.color)
            Toggle("", isOn: Binding(get: { record.state == .enabled }, set: toggle))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .tint(Theme.ok)
                .disabled(locked || !row.gameAvailable)
                .accessibilityLabel("\(record.name) enabled")
            Menu {
                Button("Reinstall", action: reinstall).disabled(record.state != .enabled)
                Divider()
                Button("Uninstall…", role: .destructive, action: uninstall)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(locked)
            .accessibilityLabel("More actions for \(record.name)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var icon: String {
        switch record.kind {
        case "Mod loader": "chevron.left.forwardslash.chevron.right"
        case "Dependency": "square.stack.3d.up"
        case "Files": "doc.on.doc"
        default: "shippingbox"
        }
    }

    private var status: (text: String, color: Color) {
        if !row.gameAvailable { return ("Drive not connected", Theme.inkMuted) }
        if !row.problems.isEmpty { return ("Needs attention", Theme.accent) }
        if !row.missing.isEmpty { return ("Missing dependency", Theme.accent) }
        return record.state == .enabled ? ("Installed", Theme.ok) : ("Off", Theme.inkMuted)
    }
}

/// Shown before installing when a drop needs a decision: a folder to pick, files to replace,
/// Wine settings to change, missing dependencies, or warnings.
private struct ModReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let game: ModGame
    @Binding var prepared: [PreparedMod]
    let chooseFolder: (UUID) -> Void
    let install: ([UUID]) -> Void

    private var ready: [PreparedMod] { prepared.filter { $0.error == nil && $0.plan?.canInstall == true } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Install into \(game.name)")
                .font(.display(24))
                .foregroundStyle(Theme.ink)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(prepared) { item in card(item) }
                }
            }
            .frame(maxHeight: 420)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(ready.count == prepared.count ? "Install" : "Install \(ready.count) of \(prepared.count)") { install(ready.map(\.id)) }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(ready.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 580)
        .background(Theme.canvas)
    }

    private func card(_ item: PreparedMod) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.plan?.name ?? item.source)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                if let kind = item.plan?.kind { Text(kind).font(.meta).foregroundStyle(Theme.inkMuted) }
                Spacer()
                Text(item.source).font(.meta).foregroundStyle(Theme.inkMuted).lineLimit(1).truncationMode(.middle)
            }
            Group {
                if let error = item.error {
                    Label(error, systemImage: "xmark.octagon").foregroundStyle(Theme.accent)
                } else if let plan = item.plan {
                    if let reason = plan.unsupported {
                        Text(fileSummary(plan))
                        Label("Can't install yet. " + reason, systemImage: "xmark.octagon").foregroundStyle(Theme.accent)
                    } else if plan.needsDestination {
                        Text("Cellar doesn't recognise this package's layout. Choose where in \(game.name) its files go; they keep their folder structure.")
                        Button("Choose Folder…") { chooseFolder(item.id) }
                            .buttonStyle(QuietButtonStyle())
                    } else {
                        Text(fileSummary(plan))
                    }
                    if !item.replaces.isEmpty {
                        Label("Replaces \(item.replaces.joined(separator: ", ")). Each original is renamed beside itself (…cellar-original-…) and put back when the mod is turned off or uninstalled.", systemImage: "arrow.triangle.2.circlepath")
                    }
                    ForEach(plan.dllOverrides, id: \.self) { dll in
                        Label("Tells Wine to load the game's own \(dll).dll for \(ModRules.executable(in: game.folder) ?? "the game") only. Undone when you uninstall.", systemImage: "gearshape")
                    }
                    ForEach(item.missing, id: \.self) { need in
                        HStack(spacing: 6) {
                            Label("Needs \(ModManager.describe(need)). It stays off until that's installed.", systemImage: "exclamationmark.triangle")
                            if let url = need.url { Link("Get it", destination: url) }
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    ForEach(item.warnings, id: \.self) { Label($0, systemImage: "questionmark.circle") }
                    ForEach(plan.notes, id: \.self) { Label($0, systemImage: "info.circle") }
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.ink)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
    }

    private func fileSummary(_ plan: ModPlan) -> String {
        let shown = plan.files.prefix(6).map(\.target).joined(separator: ", ")
        let more = plan.files.count > 6 ? " and \(plan.files.count - 6) more" : ""
        return "\(plan.files.count) file\(plan.files.count == 1 ? "" : "s"): \(shown)\(more)"
    }
}
