import Foundation

/// Reads and edits a bottle's Wine registry files (`user.reg`, `system.reg`) directly.
/// Only safe while the bottle is stopped: wineserver rewrites these files when it exits.
enum WineRegistry {
    /// Sets or clears an app-specific DLL override (`AppDefaults\<exe>\DllOverrides`), so the
    /// game's own copy of a DLL loads first without changing any other program in the bottle.
    static func setOverride(_ dll: String, for exe: String, enabled: Bool, prefix: URL) throws {
        let file = prefix.appending(path: "user.reg")
        var lines = try String(contentsOf: file, encoding: .isoLatin1).components(separatedBy: "\n")
        let header = #"[Software\\Wine\\AppDefaults\\"# + exe + #"\\DllOverrides]"#
        let value = "\"\(dll)\"=\"native,builtin\""
        if let start = lines.firstIndex(where: { $0.lowercased().hasPrefix(header.lowercased()) }) {
            var end = start + 1
            while end < lines.count, !lines[end].hasPrefix("[") { end += 1 }
            let section = lines[(start + 1)..<end]
            let kept = section.filter { !$0.lowercased().hasPrefix("\"\(dll.lowercased())\"=") }
            lines.replaceSubrange((start + 1)..<end, with: kept)
            if enabled {
                let insertAt = start + 1 + (lines.indices.contains(start + 1) && lines[start + 1].hasPrefix("#time=") ? 1 : 0)
                lines.insert(value, at: insertAt)
            }
        } else if enabled {
            while lines.last == "" { lines.removeLast() }
            lines += ["", "\(header) \(Int(Date().timeIntervalSince1970))", value, ""]
        } else {
            return
        }
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .isoLatin1)
    }

    /// Whether a Windows runtime a mod needs is installed in the bottle, from the keys its installer writes.
    static func runtimeInstalled(_ id: String, prefix: URL) -> Bool {
        let system = prefix.appending(path: "system.reg")
        switch id {
        case "runtime.dotnet48":
            // .NET Framework 4.8 or later reports Release 528040 or higher.
            return (dword("Release", in: #"Software\\Microsoft\\NET Framework Setup\\NDP\\v4\\Full"#, file: system) ?? 0) >= 528_040
        case "runtime.vc14x64":
            return dword("Installed", in: #"Software\\Microsoft\\VisualStudio\\14.0\\VC\\Runtimes\\x64"#, file: system) == 1
        default:
            return false
        }
    }

    static func dword(_ name: String, in key: String, file: URL) -> Int? {
        guard let text = try? String(contentsOf: file, encoding: .isoLatin1) else { return nil }
        let header = "[" + key.lowercased() + "]"
        var inKey = false
        for line in text.split(separator: "\n") {
            if line.hasPrefix("[") {
                inKey = line.lowercased().hasPrefix(header)
            } else if inKey, line.lowercased().hasPrefix("\"\(name.lowercased())\"=dword:") {
                return Int(line.split(separator: ":").last ?? "", radix: 16)
            }
        }
        return nil
    }
}
