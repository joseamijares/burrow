import Foundation

// MARK: - Login items: everything that starts when you log in or the Mac starts up

/// One thing macOS starts on its own: an app that opens at login, a helper an app registered,
/// or a launchd agent or daemon.
public struct StartupItem: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// An app that opens when you log in (System Settings › Login Items › Open at Login).
        case app
        /// A helper inside an app that starts with your session (SMAppService login items and agents).
        case helper
        /// A launchd agent: runs in your session, from a .plist in a LaunchAgents folder.
        case agent
        /// A launchd daemon: runs as root from startup, for every user.
        case daemon
    }

    public var kind: Kind
    public var name: String
    /// The app it belongs to, when macOS knows ("1Password", "Grammarly Desktop").
    public var owner: String?
    /// The .app for apps and helpers, the .plist for agents and daemons.
    public var path: String
    /// What it runs: the executable, or the script a shell runs.
    public var program: String?
    /// The launchd label, for agents and daemons.
    public var label: String?
    /// False when you switched it off in System Settings: it's registered but doesn't run.
    public var allowed = true
    /// launchd starts it again when it quits (KeepAlive).
    public var restarts = false
    public var lastUse: Date?
    /// What it runs is gone (deleted, or in the Trash).
    public var missing = false
    public var inTrash = false

    public var id: String { "\(kind.rawValue):\(label ?? path)" }
    /// Only agents in your own ~/Library/LaunchAgents can be removed without an admin password.
    public var removable: Bool { kind == .agent && path.hasPrefix(Paths.home + "/Library/LaunchAgents/") && !(label ?? "").hasPrefix("com.jamak.burrow.") }
    /// Apps in "Open at Login" come off through System Events, which asks once for permission.
    public var isLoginApp: Bool { kind == .app }

    /// For what Burrow can't remove itself: the steps, in order.
    public var removalSteps: [String] {
        let gone = missing || inTrash
        switch kind {
        case .app:
            return ["Open Login Items in System Settings.",
                    "Under Open at Login, select \(name) and press the minus button."]
        case .helper:
            let app = owner ?? name
            return ["Open Login Items in System Settings.",
                    "In the list of apps allowed to run in the background, switch off \(app). That stops all of its helpers, not only this one.",
                    gone ? "To clear the entry too, reinstall \(app), then uninstall it from Burrow's Apps page or with its own uninstaller."
                         : "To remove it for good, uninstall \(app) from Burrow's Apps page or with its own uninstaller."]
        case .agent, .daemon:
            var steps: [String] = []
            if !gone { steps.append("If you still have \(owner ?? "the app that added it"), uninstall it instead: it can put this file back.") }
            steps.append("Press Show file. Finder opens with \((path as NSString).lastPathComponent) selected.")
            steps.append("Drag it to the Trash. \(forEveryone ? "It belongs to all users, so Finder asks for an administrator password." : "")".trimmingCharacters(in: .whitespaces))
            steps.append("Restart your Mac. Until then it may keep running.")
            return steps
        }
    }

    public var isBurrows: Bool { (label ?? "").hasPrefix("com.jamak.burrow.") }
    public var forEveryone: Bool { path.hasPrefix("/Library/") }
}

public struct StartupScan: Codable, Sendable {
    public var items: [StartupItem] = []
    public var at = Date()
    /// macOS's own list (the one System Settings shows) was read. When false, only the LaunchAgents
    /// and LaunchDaemons folders were, so apps that open at login and app helpers are missing.
    public var complete = true

    /// Older than this, the saved list is read again when you open the page: apps come and go.
    public static let lasts: TimeInterval = 10 * 60
    public func isOld(now: Date = Date()) -> Bool { now.timeIntervalSince(at) > Self.lasts }

    public func items(_ k: StartupItem.Kind) -> [StartupItem] { items.filter { $0.kind == k } }
    public var active: [StartupItem] { items.filter { $0.allowed && !$0.isBurrows } }
    /// Things that start at login but point to an app or program that's gone.
    public var broken: [StartupItem] { items.filter { $0.allowed && ($0.missing || $0.inTrash) } }

    // MARK: Reading `sfltool dumpbtm`

    /// The launchd job a .plist describes: its label, what it runs and whether it restarts.
    public struct Job: Sendable {
        public var label: String?
        public var program: String?
        public var restarts = false
        public var disabled = false
        public init(label: String? = nil, program: String? = nil, restarts: Bool = false, disabled: Bool = false) {
            self.label = label; self.program = program; self.restarts = restarts; self.disabled = disabled
        }
    }

    /// Parses `sfltool dumpbtm`, macOS's background-items database (what System Settings › Login Items shows).
    /// - Parameters:
    ///   - uid: your user id; records for other users are skipped (the -2 records, for every user, are kept).
    ///   - job: reads an agent's or daemon's .plist.
    ///   - exists: whether a path is there.
    public static func parse(_ text: String, uid: UInt32 = getuid(), home: String = Paths.home,
                             job: (String) -> Job? = { _ in nil }, exists: (String) -> Bool = { _ in true }) -> StartupScan {
        var out: [StartupItem] = []
        var seen = Set<String>()
        let sections = text.components(separatedBy: "Records for UID ").dropFirst()
        for sec in sections {
            let who = sec.prefix { $0 != " " }
            guard who == "\(uid)" || who == "-2" else { continue }
            let records = sec.components(separatedBy: .newlines).split { $0.range(of: #"^\s*#\d+:\s*$"#, options: .regularExpression) != nil }
                .dropFirst().map(fields)
            var byId: [String: [String: String]] = [:]
            for r in records { if let i = r["Identifier"] { byId[i] = r } }
            for r in records {
                guard let type = r["Type"], let disp = r["Disposition"] else { continue }
                // "[enabled, allowed, notified]": registered by the app; "disallowed" is switched off in Settings.
                guard disp.contains("enabled") && !disp.contains("disabled") else { continue }
                let allowed = !disp.contains("disallowed")
                let parent = r["Parent Identifier"].flatMap { byId[$0] }
                let parentURL = parent?["URL"].flatMap(clean).map { fix($0, uid: who, home: home) }
                func absolute(_ s: String?) -> String? {
                    guard let s = s.flatMap(clean) else { return nil }
                    if s.hasPrefix("/") { return fix(s, uid: who, home: home) }
                    return parentURL.map { $0 + "/" + s }
                }
                var item: StartupItem
                let name = clean(r["Name"] ?? "") ?? ""
                if type.hasPrefix("app ") {
                    guard let url = absolute(r["URL"]), url.hasSuffix(".app") else { continue }
                    item = StartupItem(kind: .app, name: name.isEmpty ? appName(url) : name, path: url)
                } else if type.hasPrefix("login item") || type.hasPrefix("agent ") {
                    guard let url = absolute(r["URL"]) else { continue }
                    item = StartupItem(kind: .helper, name: name.isEmpty ? appName(url) : name, owner: parent.flatMap { clean($0["Name"] ?? "") },
                                       path: url, program: absolute(r["Executable Path"]))
                } else if type.hasPrefix("legacy agent") || type.hasPrefix("legacy daemon") || type.hasPrefix("daemon ") {
                    guard let url = absolute(r["URL"]), url.hasSuffix(".plist") else { continue }
                    let j = job(url)
                    let label = j?.label ?? ((url as NSString).lastPathComponent as NSString).deletingPathExtension
                    item = StartupItem(kind: type.contains("daemon") ? .daemon : .agent, name: "",
                                       owner: parent.flatMap { clean($0["Name"] ?? "") } ?? clean(r["Developer Name"] ?? ""),
                                       path: url, program: j?.program ?? absolute(r["Executable Path"]), label: label, restarts: j?.restarts ?? false)
                    item.name = displayName(name, label: label, owner: item.owner)
                } else {
                    continue  // developer groups, background-task switches, Quick Look, Spotlight, Dock tiles
                }
                item.allowed = allowed
                item.lastUse = r["Last Use"].flatMap(date)
                check(&item, exists: exists)
                if seen.insert(item.id).inserted { out.append(item) }
            }
        }
        return StartupScan(items: out)
    }

    /// Without macOS's list: every .plist in the LaunchAgents and LaunchDaemons folders.
    public static func fromFolders(_ files: [(folder: String, file: String)], job: (String) -> Job?, exists: (String) -> Bool) -> StartupScan {
        var out: [StartupItem] = []
        for (folder, file) in files where file.hasSuffix(".plist") {
            let path = folder + "/" + file
            let j = job(path)
            let label = j?.label ?? (file as NSString).deletingPathExtension
            var item = StartupItem(kind: folder.hasSuffix("LaunchDaemons") ? .daemon : .agent, name: displayName("", label: label, owner: nil),
                                   path: path, program: j?.program, label: label, allowed: !(j?.disabled ?? false), restarts: j?.restarts ?? false)
            check(&item, exists: exists)
            out.append(item)
        }
        return StartupScan(items: out, complete: false)
    }

    static func check(_ item: inout StartupItem, exists: (String) -> Bool) {
        let target = item.kind == .app || item.kind == .helper ? item.path : item.program
        guard let t = target, t.hasPrefix("/") else { return }
        item.inTrash = t.contains("/.Trash/")
        item.missing = !exists(t)
    }

    /// "  Name: x" lines into a dictionary; the first value of each key wins.
    static func fields(_ lines: ArraySlice<String>) -> [String: String] {
        var d: [String: String] = [:]
        for l in lines {
            guard let r = l.range(of: ": ") else { continue }
            let k = l[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty, k.first?.isLetter == true, d[k] == nil else { continue }
            d[k] = String(l[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return d
    }

    static func clean(_ s: String) -> String? { s.isEmpty || s == "(null)" ? nil : s }

    /// The database writes your home as /Users/<uid>.
    static func fix(_ path: String, uid: Substring, home: String) -> String {
        let p = "/Users/\(uid)/"
        return path.hasPrefix(p) ? home + "/" + path.dropFirst(p.count) : path
    }

    static func appName(_ path: String) -> String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }

    /// An agent's Name is often its program (bash, postgres, true); the label says more then.
    static func displayName(_ name: String, label: String, owner: String?) -> String {
        let generic: Set<String> = ["", "bash", "sh", "zsh", "true", "node", "python", "python3", "ruby", "perl", "osascript", "open", "env"]
        if !generic.contains(name.lowercased()) && !name.hasSuffix(".sh") { return name }
        if let o = owner, !o.isEmpty { return o }
        let parts = label.split(separator: ".")
        // homebrew.mxcl.postgresql@14 → postgresql@14; com.example.daily-review → daily-review
        return parts.last.map(String.init) ?? label
    }

    static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ssZZZZZ"
        return f.date(from: s)
    }

    /// Reads a launchd .plist.
    public static func readJob(_ path: String) -> Job? {
        guard let d = NSDictionary(contentsOfFile: path) as? [String: Any] else { return nil }
        let args = d["ProgramArguments"] as? [String] ?? []
        var program = d["Program"] as? String ?? args.first
        // A shell or interpreter running a script: the script is what matters.
        if let p = program, ["sh", "bash", "zsh", "env", "python3", "python", "node", "ruby", "perl"].contains((p as NSString).lastPathComponent),
           let script = args.dropFirst().first(where: { $0.hasPrefix("/") || $0.hasPrefix("~") }) {
            program = (script as NSString).expandingTildeInPath
        }
        let keep = d["KeepAlive"]
        let restarts = (keep as? Bool) == true || keep is [String: Any]
        return Job(label: d["Label"] as? String, program: program, restarts: restarts, disabled: d["Disabled"] as? Bool ?? false)
    }
}

/// Takes an app off "Open at Login".
public enum LoginItems {
    public enum Answer: Equatable, Sendable {
        case removed, gone, several, stillThere
        /// An app with that name is listed from another place: it moved, or it's a different app.
        case moved
        /// Burrow isn't allowed to control System Events (Privacy & Security › Automation).
        case notAllowed
        case failed(String)
    }

    /// The name and path are arguments, never part of the script.
    static func command(_ item: StartupItem) -> String {
        let script = Paths.scripts.appendingPathComponent("remove-login-item.applescript").path
        return "/usr/bin/osascript \(Shell.quote(script)) \(Shell.quote(item.name)) \(Shell.quote(item.path))"
    }

    static func answer(_ r: Shell.Result) -> Answer {
        if r.ok {
            switch r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "removed": return .removed
            case "gone": return .gone
            case "several": return .several
            case "moved": return .moved
            case "still there": return .stillThere
            default: return .failed(r.tail)
            }
        }
        if r.stderr.contains("-1743") { return .notAllowed }
        return .failed(r.timedOut ? "macOS didn't answer in time" : r.tail)
    }
}

extension Scanners {
    /// Everything that starts at login. macOS's list takes a while (about 15 seconds), so this runs on request.
    public static func startup() async -> StartupScan {
        let r = await Shell.run("/usr/bin/sfltool", ["dumpbtm"], timeout: 60)
        let fm = FileManager.default
        if r.stdout.contains("Records for UID") {
            var s = StartupScan.parse(r.stdout, job: StartupScan.readJob, exists: { fm.fileExists(atPath: $0) })
            if !s.items.isEmpty { s.at = Date(); return s }
        }
        var files: [(String, String)] = []
        for dir in [Paths.home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] { files.append((dir, f)) }
        }
        return StartupScan.fromFolders(files, job: StartupScan.readJob, exists: { fm.fileExists(atPath: $0) })
    }
}
