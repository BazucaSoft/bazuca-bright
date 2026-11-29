import Foundation

let home = String(cString: getenv("HOME"))
let configDir = home + "/.config/bright"
let configPath = configDir + "/config"
let lockPath = configDir + "/lock"

/// Brightness pair (Mac %, external %) chosen by hand; sync keeps this proportion.
struct Ref { var mac: Double; var ext: Double }

struct Config {
    var sync = false
    var refs: [String: Ref] = [:]  // external display key → proportion

    static func load() -> Config {
        var c = Config()
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else { return c }
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") { continue }
            let kv = l.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            if kv[0] == "sync" { c.sync = kv[1] == "on" }
            if kv[0].hasPrefix("ref ") {
                let v = kv[1].split(separator: " ").compactMap { Double($0) }
                if v.count == 2 { c.refs[String(kv[0].dropFirst(4))] = Ref(mac: v[0], ext: v[1]) }
            }
        }
        return c
    }

    func save() {
        try? FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
        var out = "# bright — written by the menu bar icon (can also be edited by hand)\n"
        out += "sync = \(sync ? "on" : "off")\n"
        for (k, r) in refs.sorted(by: { $0.key < $1.key }) {
            out += "ref \(k) = \(String(format: "%.1f %.1f", r.mac, r.ext))\n"
        }
        try? out.write(toFile: configPath, atomically: true, encoding: .utf8)
    }
}

var config = Config()
private var saveWork: DispatchWorkItem?

/// Coalesces saves: holding a brightness key would otherwise write the file on every step.
func saveSoon() {
    saveWork?.cancel()
    let w = DispatchWorkItem { config.save() }
    saveWork = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
}
