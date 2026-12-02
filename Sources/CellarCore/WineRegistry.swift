import Foundation

/// Reads and edits a bottle's Wine registry files (`user.reg`, `system.reg`) directly.
/// Only safe while the bottle is stopped: wineserver rewrites these files when it exits.
enum WineRegistry {
    /// The override value that makes Wine load a game's own copy of a DLL first.
    static let nativeFirst = "native,builtin"

    static func overrideKey(for exe: String) -> String {
        #"Software\\Wine\\AppDefaults\\"# + escaped(exe) + #"\\DllOverrides"#
    }

    /// A key name the way wineserver writes it (dump_strW): UTF-16 units outside printable ASCII as
    /// `\x..` (4 digits when a hex digit follows), and `[` `]` escaped. So "Café.exe" is "Caf\xe9.exe".
    static func escaped(_ name: String) -> String {
        // macOS hands back file names decomposed ("e" + accent); Wine uses the composed form.
        let units = Array(name.precomposedStringWithCanonicalMapping.utf16)
        var out = ""
        for (index, unit) in units.enumerated() {
            if unit == 0x5B || unit == 0x5D {
                out += "\\" + String(UnicodeScalar(UInt8(unit)))
            } else if unit < 0x20 || unit > 0x7E {
                let hex = String(unit, radix: 16)
                let nextIsHex = index + 1 < units.count && UnicodeScalar(units[index + 1]).map { $0.properties.isASCIIHexDigit } == true
                out += "\\x" + (nextIsHex ? String(repeating: "0", count: 4 - hex.count) : "") + hex
            } else {
                out.unicodeScalars.append(UnicodeScalar(UInt8(unit)))
            }
        }
        return out
    }

    /// The app-specific override for `dll`, or nil when there is none. Anything but a plain quoted string
    /// is refused, since Cellar couldn't put it back exactly.
    static func override(_ dll: String, for exe: String, prefix: URL) throws -> String? {
        let lines = try String(contentsOf: prefix.appending(path: "user.reg"), encoding: .isoLatin1).components(separatedBy: "\n")
        guard let section = section(overrideKey(for: exe), in: lines) else { return nil }
        let name = "\"\(dll.lowercased())\"="
        guard var line = lines[section].first(where: { $0.lowercased().hasPrefix(name) }) else { return nil }
        if line.hasSuffix("\r") { line.removeLast() }
        let value = line.dropFirst(name.count)
        let inner = value.dropFirst().dropLast()
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\""), !inner.contains("\""), !inner.contains("\\") else {
            throw ModError.changedFiles(["Wine's \(dll) setting for \(exe) isn't a plain text value, so Cellar won't change it. Remove that setting in Wine Configuration if you want Cellar to manage it."])
        }
        return String(inner)
    }

    /// Sets an app-specific override (`AppDefaults\<exe>\DllOverrides`) to `value`, or removes it when `value` is nil,
    /// so a game's own DLL can load first without changing any other program in the bottle.
    static func setOverride(_ dll: String, for exe: String, to value: String?, prefix: URL) throws {
        let file = prefix.appending(path: "user.reg")
        var lines = try String(contentsOf: file, encoding: .isoLatin1).components(separatedBy: "\n")
        let key = overrideKey(for: exe)
        let line = value.map { "\"\(dll)\"=\"\($0)\"" }
        if let section = section(key, in: lines) {
            var kept = lines[section].filter { !$0.lowercased().hasPrefix("\"\(dll.lowercased())\"=") }
            if let line {
                kept.insert(line, at: kept.first?.hasPrefix("#time=") == true ? 1 : 0)
            }
            lines.replaceSubrange(section, with: kept)
        } else if let line {
            while lines.last == "" { lines.removeLast() }
            lines += ["", "[\(key)] \(Int(Date().timeIntervalSince1970))", line, ""]
        } else {
            return
        }
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .isoLatin1)
    }

    /// The lines after a key's `[header]`, up to the next header.
    private static func section(_ key: String, in lines: [String]) -> Range<Int>? {
        let header = "[" + key.lowercased() + "]"
        guard let start = lines.firstIndex(where: { $0.lowercased().hasPrefix(header) }) else { return nil }
        var end = start + 1
        while end < lines.count, !lines[end].hasPrefix("[") { end += 1 }
        return (start + 1)..<end
    }

    /// Whether a Windows runtime a mod needs is installed, from the keys its installer writes.
    /// Nil when the bottle's registry can't be read, which is different from "not installed".
    static func runtimeInstalled(_ id: String, prefix: URL) -> Bool? {
        guard let text = try? String(contentsOf: prefix.appending(path: "system.reg"), encoding: .isoLatin1) else { return nil }
        switch id {
        case "runtime.dotnet48":
            // .NET Framework 4.8 or later reports Release 528040 or higher.
            return (dword("Release", in: #"Software\\Microsoft\\NET Framework Setup\\NDP\\v4\\Full"#, text: text) ?? 0) >= 528_040
        case "runtime.vc14x64":
            return dword("Installed", in: #"Software\\Microsoft\\VisualStudio\\14.0\\VC\\Runtimes\\x64"#, text: text) == 1
        default:
            return nil
        }
    }

    static func dword(_ name: String, in key: String, text: String) -> Int? {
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
