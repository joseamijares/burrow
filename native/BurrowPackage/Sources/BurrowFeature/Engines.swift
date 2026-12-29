import AppKit
import Foundation

/// One clean at a time: Burrow's and the weekly one both swap Mole's whitelist. The weekly script
/// takes the same lock with /usr/bin/lockf. macOS drops it when its holder quits, even in a crash.
final class CleanLock: @unchecked Sendable {
    private var fd: Int32
    private init(_ fd: Int32) { self.fd = fd }

    static func take() throws -> CleanLock {
        try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        let fd = open(Paths.cleanLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Mole.Refusal(why: "Burrow couldn't write to its own folder, so nothing was changed. \(String(cString: strerror(errno)))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Mole.Refusal(why: "Another clean is running. Try again when it's done.")
        }
        return CleanLock(fd)
    }

    func release() { if fd >= 0 { close(fd); fd = -1 } }
    deinit { release() }
}

/// Mole, run as a separate program (the user's installed `mo`; Burrow doesn't bundle it).
public enum Mole {
    public static func executable() async -> String? {
        let r = await Shell.sh("command -v mo", timeout: 15)
        let p = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    public static func version() async -> (version: String, viaBrew: Bool) {
        let b = await Shell.sh("brew list --versions mole 2>/dev/null", timeout: 20)
        if let m = b.stdout.firstMatch(of: /(\d+\.\d+(?:\.\d+)?)/) { return (String(m.1), true) }
        let v = await Shell.sh("mo --version 2>&1", timeout: 15)
        return (Fmt.stripANSI(v.stdout).firstMatch(of: /(\d+\.\d+(?:\.\d+)?)/).map { String($0.1) } ?? "", false)
    }

    public static func latest() async -> String? {
        let r = await Shell.sh("curl -fsSL --max-time 10 https://api.github.com/repos/tw93/Mole/releases/latest | grep -m1 '\"tag_name\"'", timeout: 20)
        return releaseVersion(r.stdout)
    }

    /// Mole tags its Mac releases "V1.77.0" (capital V); the Linux and Windows ones end in "-linux" and "-windows".
    static func releaseVersion(_ json: String) -> String? {
        json.firstMatch(of: /"tag_name"\s*:\s*"[vV]?([\d.]+)"/).map { String($0.1) }
    }

    public static func status() async -> MoleStatus? {
        MoleStatus.parse((await Shell.sh("mo status --json 2>/dev/null", timeout: 30)).stdout)
    }

    /// Why Burrow didn't start Mole, or can't trust what it said. Nothing was cleaned.
    struct Refusal: LocalizedError, Equatable {
        var why: String
        var errorDescription: String? { why }
    }

    /// The dry run. Deletes nothing; Mole writes the plan to ~/.config/mole/clean-list.txt.
    /// `progress` gets Mole's "➤ section" lines. Throws when Mole didn't finish or didn't
    /// write a new list, so an old list never passes for a fresh one.
    static func dryRun(command: String = "mo clean --dry-run 2>&1", progress: @escaping @Sendable (String) -> Void) async throws -> CleanScan {
        let started = Date()
        let r = await Shell.sh(command, timeout: 900) { line in
            let t = Fmt.stripANSI(line).trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("➤") { progress(String(t.dropFirst()).trimmingCharacters(in: .whitespaces)) }
        }
        guard r.ok else { throw Refusal(why: r.timedOut ? "Mole's check took over 15 minutes and was stopped." : "Mole's check stopped with an error (\(r.code)). \(r.tail)") }
        guard let written = ActionRunner.modified(Paths.cleanList.path), written >= started.timeIntervalSince1970 - 1,
              let data = try? Data(contentsOf: Paths.cleanList) else { throw Refusal(why: "Mole's check finished but didn't write its list.") }
        var scan = CleanScan.parse(String(decoding: data, as: UTF8.self))
        scan.steps = CleanStep.parse(r.stdout)
        return scan
    }

    /// The real clean, for an approved plan. Burrow writes a temporary whitelist for
    /// this run: your whitelist (or, if you have none, Mole's own defaults, which a
    /// whitelist file would otherwise switch off), the paths you unticked, the places
    /// Burrow never touches, and the Trash unless you ticked it. The original is journaled first and put back
    /// after, and on the next launch if Burrow was quit mid-run (`restoreWhitelistIfInterrupted`).
    /// Mole starts only once that whitelist is on disk and reads back the same; otherwise this throws.
    static func clean(_ approved: Approved, keep: [String], emptyTrash: Bool) async throws -> (result: Shell.Result, freed: Double) {
        if let bad = keep.first(where: { !canKeep($0) }) {
            throw Refusal(why: "Mole can't keep \(Paths.short(bad)) because of its name, so nothing was cleaned.")
        }
        let lock = try CleanLock.take()
        defer { lock.release() }
        try recoverWhitelist()
        let original = try readWhitelist()
        try write(JSONSerialization.data(withJSONObject: ["had": original != nil, "data": (original ?? Data()).base64EncodedString()]),
                  to: Paths.whitelistJournal, what: "a copy of your keep list")
        do {
            try write(temporaryWhitelist(original: original, keep: keep, emptyTrash: emptyTrash), to: Paths.whitelist, what: "the list of what to keep")
        } catch {
            restoreWhitelist(original)
            throw error
        }
        let before = freeBytes(), started = Date()
        let result = await ActionRunner.run(approved, timeout: 30 * 60)
        let after = freeBytes()
        restoreWhitelist(original)
        var freed = loggedFreed(since: started)
        if freed == nil, let m = Fmt.stripANSI(result.stdout).firstMatch(of: /Space freed:\s*([\d.]+\s*[KMGT]?B)/.ignoresCase()) {
            freed = Fmt.parseSize(String(m.1))
        }
        // The disk's own change is a fair stand-in only when Mole finished.
        return (result, freed ?? (result.ok ? max(0, after - before) : 0))
    }

    /// Mole skips whitelist lines like these, so the item would be deleted anyway.
    static func canKeep(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("..") && !path.contains("//") && !path.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    /// Writes a file and reads it back. A linked file (dotfiles) is written where it really is.
    private static func write(_ data: Data, to url: URL, what: String) throws {
        let real = url.resolvingSymlinksInPath()
        do {
            try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: real, options: .atomic)
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            throw Refusal(why: "Burrow couldn't save \(what), so nothing was changed. \(error.localizedDescription)")
        }
    }

    /// Your whitelist, byte for byte; nil when you have none. A file that can't be read is an error, not "none".
    private static func readWhitelist() throws -> Data? {
        guard FileManager.default.fileExists(atPath: Paths.whitelist.path) else { return nil }
        do { return try Data(contentsOf: Paths.whitelist) } catch {
            throw Refusal(why: "Burrow couldn't read Mole's keep list (\(Paths.short(Paths.whitelist.path))), so nothing was changed. \(error.localizedDescription)")
        }
    }

    /// Cloud folders: deleting there deletes on every device.
    static var cloudRoots: [String] {
        let h = Paths.home
        return ["\(h)/Library/CloudStorage", "\(h)/Library/CloudStorage/*", "\(h)/Library/Mobile Documents*"]
    }

    /// Mole reads whitelist lines as patterns, so "cache [1]" would match "cache 1" and leave
    /// what's inside the real folder unprotected. Escaped, it means the folder itself.
    static func whitelistEntry(_ path: String) -> String {
        path.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
    }

    /// The Trash is kept even when the preview didn't list it: something may have been moved there since.
    static func temporaryWhitelist(original: Data?, keep: [String], emptyTrash: Bool = false) -> Data {
        var data = original ?? Data((defaultWhitelist().joined(separator: "\n") + "\n").utf8)
        if let last = data.last, last != 10 { data.append(10) }
        let trash = emptyTrash ? [] : ["\(Paths.home)/.Trash", "\(Paths.home)/.Trash/*"]
        let lines = [thisRunOnly] + keep.map(whitelistEntry).flatMap { [$0, $0 + "/*"] } + trash + cloudRoots + Guard.whitelistPatterns()
        data.append(Data((lines.joined(separator: "\n") + "\n").utf8))
        return data
    }

    /// Marks a temporary whitelist. Without it, the file is yours and is never overwritten by a recovery.
    static let thisRunOnly = "# Burrow, this run only"

    /// DEFAULT_WHITELIST_PATTERNS from Mole's base.sh, with its variables filled in.
    static func defaultPatterns(in text: String, home: String) -> [String] {
        guard let block = text.firstMatch(of: /DEFAULT_WHITELIST_PATTERNS=\(\n([\s\S]*?)\n\)/) else { return [] }
        return block.1.split(separator: "\n").compactMap { $0.firstMatch(of: /^\s*"([^"]+)"/).map { String($0.1) } }.map {
            $0.replacingOccurrences(of: "$HOME", with: home)
                .replacingOccurrences(of: "$FINDER_METADATA_SENTINEL", with: "FINDER_METADATA")
                .replacingOccurrences(of: "$DS_STORE_SENTINEL", with: "DS_STORE")
        }
    }

    /// Mole's built-in whitelist (DEFAULT_WHITELIST_PATTERNS in its lib/core/base.sh),
    /// which applies only while ~/.config/mole/whitelist doesn't exist. Read from the
    /// installed Mole; the copy below is Mole 1.74's, for when it can't be found.
    static func defaultWhitelist() -> [String] {
        let h = Paths.home
        let fallback = ["Library/Caches/ms-playwright*", "Library/Caches/camoufox*", "Library/Caches/Cypress*", ".gradle/caches/*", ".gradle/daemon/*",
                        ".ollama/models/*", "Library/Caches/com.nssurge.surge-mac/*", "Library/Application Support/com.nssurge.surge-mac/*",
                        "Library/Caches/org.R-project.R/R/renv/*", "Library/Caches/JetBrains*", "Library/Caches/com.jetbrains.toolbox*",
                        "Library/Caches/tealdeer/tldr-pages", "Library/Application Support/JetBrains*", "Library/Caches/com.apple.finder",
                        "Library/Mobile Documents*"].map { "\(h)/\($0)" } + ["FINDER_METADATA"]
        for mo in ["/opt/homebrew/bin/mo", "/usr/local/bin/mo"] {
            guard let real = try? FileManager.default.destinationOfSymbolicLink(atPath: mo) else { continue }
            let bin = URL(fileURLWithPath: real, relativeTo: URL(fileURLWithPath: mo).deletingLastPathComponent()).standardizedFileURL
            let base = bin.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("libexec/lib/core/base.sh")
            guard let text = try? String(contentsOf: base, encoding: .utf8) else { continue }
            let items = defaultPatterns(in: text, home: h)
            if !items.isEmpty { return items }
        }
        return fallback
    }

    /// What Burrow 0.3.0's weekly clean added, without a mark: how to tell its leftover list from yours.
    private static var oldWeeklyLines: Data {
        let h = Paths.home
        return Data("\(h)/.Trash\n\(h)/.Trash/*\n\(h)/Library/CloudStorage\n\(h)/Library/CloudStorage/*\n\(h)/Library/Mobile Documents*\n".utf8)
    }

    /// Puts your whitelist back. The copy is kept if that fails, for the next try.
    @discardableResult
    static func restoreWhitelist(_ original: Data?) -> Bool {
        do {
            if let original { try write(original, to: Paths.whitelist, what: "your keep list") }
            else {
                let real = Paths.whitelist.resolvingSymlinksInPath()
                if FileManager.default.fileExists(atPath: real.path) { try FileManager.default.removeItem(at: real) }
            }
            try FileManager.default.removeItem(at: Paths.whitelistJournal)
            return true
        } catch { return false }
    }

    /// Your whitelist is still the temporary one: putting it back failed.
    static var whitelistNeedsRestoring: Bool { FileManager.default.fileExists(atPath: Paths.whitelistJournal.path) }

    /// Finishes what an interrupted clean (Burrow's or the weekly one) left. Call with the lock held.
    private static func recoverWhitelist() throws {
        let fm = FileManager.default
        let now = try readWhitelist()
        let temporary = now.map { $0.range(of: Data(thisRunOnly.utf8)) != nil } ?? false
        if fm.fileExists(atPath: Paths.whitelistJournal.path) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(contentsOf: Paths.whitelistJournal)) as? [String: Any], let had = o["had"] as? Bool else {
                // Written in one go, so a damaged one means the clean never started; keep it if the whitelist says otherwise.
                if temporary { throw Refusal(why: "Burrow's copy of your keep list is damaged, so nothing was changed. See \(Paths.short(Paths.whitelistJournal.path)).") }
                try? fm.removeItem(at: Paths.whitelistJournal)
                return
            }
            // "orig" is how Burrow 0.3.0 and earlier wrote it.
            let original = had ? (o["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? (o["orig"] as? String).map { Data($0.utf8) } : nil
            guard original != nil || !had else { throw Refusal(why: "Burrow's copy of your keep list is damaged, so nothing was changed. See \(Paths.short(Paths.whitelistJournal.path)).") }
            if temporary || (now == nil && had) {
                guard restoreWhitelist(original) else { throw Refusal(why: "Burrow couldn't put your keep list back after an interrupted clean, so nothing was changed.") }
            } else { try? fm.removeItem(at: Paths.whitelistJournal) }
        }
        if fm.fileExists(atPath: Paths.weeklyBackup.path) || fm.fileExists(atPath: Paths.weeklyHadNone.path) {
            let backup = try? Data(contentsOf: Paths.weeklyBackup)
            if temporary || (backup != nil && now == backup! + oldWeeklyLines) || (now == nil && backup != nil) {
                guard backup != nil || fm.fileExists(atPath: Paths.weeklyHadNone.path) else { throw Refusal(why: "Burrow couldn't read the weekly clean's copy of your keep list, so nothing was changed.") }
                if let backup { try write(backup, to: Paths.whitelist, what: "your keep list") }
                else { try fm.removeItem(at: Paths.whitelist.resolvingSymlinksInPath()) }
            }
            else if backup != nil {   // the whitelist is yours; the copy may still be worth having
                let aside = Paths.weeklyBackup.appendingPathExtension("old")
                try? fm.removeItem(at: aside)
                try? fm.moveItem(at: Paths.weeklyBackup, to: aside)
            }
            try? fm.removeItem(at: Paths.weeklyBackup)
            try? fm.removeItem(at: Paths.weeklyHadNone)
        }
    }

    static func restoreWhitelistIfInterrupted() {
        guard let lock = try? CleanLock.take() else { return }   // the weekly clean is running and puts it back itself
        defer { lock.release() }
        try? recoverWhitelist()
    }

    /// Adds paths to Mole's whitelist for good ("Always keep unticked"). A new whitelist starts
    /// from Mole's own defaults, which stop applying once the file exists.
    static func keepForever(_ paths: [String]) throws {
        if let bad = paths.first(where: { !canKeep($0) }) { throw Refusal(why: "Mole can't keep \(Paths.short(bad)) because of its name.") }
        let lock = try CleanLock.take()
        defer { lock.release() }
        try recoverWhitelist()
        var data = try readWhitelist() ?? Data(defaultWhitelist().joined(separator: "\n").utf8)
        if let last = data.last, last != 10 { data.append(10) }
        data.append(Data((paths.map(whitelistEntry).joined(separator: "\n") + "\n").utf8))
        try write(data, to: Paths.whitelist, what: "Mole's keep list")
    }

    /// What Mole logged for a clean that ended after `start` (its log has whole seconds), not an earlier run's figure.
    static func loggedFreed(since start: Date) -> Double? {
        let now = Date()
        for p in ["Library/Logs/mole/operations.log", ".config/mole/operations.log"] {
            if let t = try? String(contentsOfFile: Paths.home + "/" + p, encoding: .utf8), let f = moleLoggedFreed(t, within: now.timeIntervalSince(start) + 1, now: now) { return f }
        }
        return nil
    }

    public static func freeBytes() -> Double {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Double(v?.volumeAvailableCapacity ?? 0)
    }

    /// What `du` says a folder holds, for opening an item in the Clean list.
    /// The 12 largest things in a folder, plus the parts of it you kept, whatever their size.
    public static func children(of path: String, kept: Set<String> = []) async -> [CleanItem] {
        let r = await Shell.sh("cd \(Shell.quote(path)) 2>/dev/null && du -sk -- * .[!.]* 2>/dev/null | sort -nr | head -12", timeout: 60)
        var out: [CleanItem] = r.stdout.split(separator: "\n").compactMap { l in
            guard let m = String(l).wholeMatch(of: /(\d+)\t(.+)/), let kb = Double(m.1), kb * 1024 > 1024 * 1024 else { return nil }
            return CleanItem(path: path + "/" + m.2, size: kb * 1024, count: nil)
        }
        let shown = Set(out.map(\.path))
        // A kept part inside another kept part is already counted there.
        let rest = kept.subtracting(shown).filter { p in !kept.contains { p.hasPrefix($0 + "/") } }.sorted()
        guard !rest.isEmpty else { return out }
        let k = await Shell.sh("du -sk -- \(rest.map(Shell.quote).joined(separator: " ")) 2>/dev/null", timeout: 60)
        out += k.stdout.split(separator: "\n").compactMap { l in
            String(l).wholeMatch(of: /(\d+)\t(.+)/).flatMap { m in Double(m.1).map { CleanItem(path: String(m.2), size: $0 * 1024, count: nil) } }
        }
        return out
    }

    // MARK: Apps

    public static func apps() async -> [InstalledApp] {
        let list = UninstallListEntry.parse((await Shell.sh("mo uninstall --list 2>/dev/null", timeout: 180)).stdout)
        guard !list.isEmpty else { return [] }
        let mdls = await Shell.sh("while IFS= read -r p; do printf '%s\\t%s\\n' \"$p\" \"$(mdls -name kMDItemLastUsedDate -raw \"$p\" 2>/dev/null)\"; done",
                                  input: list.map(\.path).joined(separator: "\n") + "\n", timeout: 180)
        var last: [String: Double] = [:]
        for l in mdls.stdout.split(separator: "\n") {
            guard let i = l.lastIndex(of: "\t") else { continue }
            last[String(l[..<i])] = parseMdlsDate(String(l[l.index(after: i)...]))
        }
        let meta = parseAppsMeta((await Shell.script("apps-meta", input: list.map(\.path).joined(separator: "\n") + "\n", timeout: 400)).stdout)
        return list.map { a in
            InstalledApp(name: a.name, bundle: a.bundle_id ?? "", source: a.source ?? "App", uninstallName: a.uninstall_name ?? a.name, path: a.path,
                         size: meta[a.path] ?? (a.size.map { $0 == "--" ? 0 : Fmt.parseSize($0) } ?? 0), lastUsed: last[a.path] ?? 0)
        }
    }

    /// Everything an app left behind: Mole's dry-run plan plus Burrow's own search of ~/Library.
    public static func leftovers(of app: InstalledApp) async -> [Leftover] {
        var list = LeftoverList()
        list.add(app.path, size: app.size, group: .app)
        let preview = await Shell.sh("printf 'y\\n\\n' | mo uninstall --dry-run --with-data \(Shell.quote(app.uninstallName)) 2>&1", timeout: 180)
        for e in parseUninstallPreview(preview.stdout, appPath: app.path) {
            list.add(e.path, size: e.size, group: LeftoverList.group(for: e.path, appPath: app.path))
        }
        let found = await Shell.script("appfind", [app.bundle, app.name], timeout: 120)
        for e in parseAppFind(found.stdout) { list.add(e.path, size: e.size, group: LeftoverList.group(for: e.path, appPath: app.path)) }
        return list.sorted.filter { Guard.refusal(for: $0.path) == nil || $0.group == .app }
    }

    /// The Homebrew cask that installed an app, if any: its record has to go too, or
    /// `brew upgrade` brings the app back. Looked up before the checklist, which shows it.
    public static func cask(forApp appPath: String) async -> String? {
        let r = await Shell.sh("brew info --cask --json=v2 --installed 2>/dev/null", timeout: 90)
        guard let data = r.stdout.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = o["casks"] as? [[String: Any]] else { return nil }
        let base = (appPath as NSString).lastPathComponent
        for c in casks {
            let arts = c["artifacts"] as? [Any] ?? []
            let has = arts.contains { ($0 as? [String: Any])?["app"].flatMap { $0 as? [Any] }?.contains { ($0 as? String) == base } ?? false }
            if has, let token = c["token"] as? String { return token }
        }
        return nil
    }

    /// Run only after the app itself is in the Trash, for the cask the checklist showed.
    public static func forgetCask(_ token: String) async -> Bool {
        await Shell.sh("brew uninstall --cask --force \(Shell.quote(token)) 2>&1", timeout: 300).ok
    }
}

public enum Scanners {
    public static func oldFiles() async -> [OldFile] { parseOldFiles((await Shell.script("oldfiles", timeout: 300)).stdout) }
    /// The scan's lines, as they come and in the end; `ok` is false when it was cut short.
    static func dev(onLine: @escaping @Sendable (String) -> Void) async -> (text: String, ok: Bool) {
        let r = await Shell.script("devscan", timeout: 900, onLine: onLine)
        return (r.stdout, r.ok)
    }

    /// The folders programs are working in right now, with the program's name.
    static func workingFolders() async -> [(folder: String, program: String)]? {
        let r = await Shell.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-u", "\(getuid())", "-Fcn"], timeout: 30)
        return parseWorking(r)
    }

    static func parseWorking(_ r: Shell.Result) -> [(folder: String, program: String)]? {
        var out: [(folder: String, program: String)] = [], program = ""
        for l in r.stdout.split(separator: "\n") {
            if l.hasPrefix("c") { program = String(l.dropFirst()) } else if l.hasPrefix("n/") { out.append((String(l.dropFirst()), program)) }
        }
        // Burrow itself is always in it, so empty means lsof failed. One that was stopped lists only some.
        return out.isEmpty || r.timedOut ? nil : out
    }

    static func program(in folder: String, _ working: [(folder: String, program: String)]) -> String? {
        let real = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        return working.first { w in [folder, real, "/private" + real].contains { w.folder == $0 || w.folder.hasPrefix($0 + "/") } }?.program
    }

    /// Whether a program is working there, or nobody could tell: nil when it may go, otherwise why not.
    static func worktreeRefusal(_ worktree: String, working: [(folder: String, program: String)]?) -> String? {
        guard let working else { return "Burrow couldn't check what is running in the worktree" }
        return program(in: worktree, working).map { "\($0) is working in the worktree" }
    }

    /// nil when removing the worktree loses no work: nothing uncommitted, and its commits are also on a
    /// branch, tag or remote. When git can't answer, it stays.
    static func worktreeGitRefusal(_ worktree: String) async -> String? {
        func git(_ args: String...) async -> Shell.Result { await Shell.run("/usr/bin/env", ["git", "-C", worktree] + args, timeout: 60) }
        let status = await git("--no-optional-locks", "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none")
        guard status.ok else { return "git couldn't check it for uncommitted changes" }
        guard status.stdout.isEmpty else { return "it has uncommitted changes. Commit or stash them first" }
        let lock = await git("rev-parse", "--path-format=absolute", "--git-path", "locked")
        guard lock.ok else { return "git couldn't check it" }
        if FileManager.default.fileExists(atPath: lock.stdout.trimmingCharacters(in: .newlines)) { return "it's locked. Run git worktree unlock first if it can go" }
        let only = await git("rev-list", "--max-count=1", "HEAD", "--not", "--branches", "--tags", "--remotes")
        guard only.ok else { return "git couldn't check its commits" }
        return only.stdout.isEmpty ? nil : "it has commits that are on no branch. Run git switch -c <name> in it first, so they aren't lost"
    }

    /// Asked again right before a build folder leaves a worktree: nil when it may go, otherwise why not.
    static func worktreeBuildRefusal(_ path: String, in worktree: String, working: [(folder: String, program: String)]?) async -> String? {
        guard path.hasPrefix(worktree + "/") else { return "not inside that worktree" }
        if let why = worktreeRefusal(worktree, working: working) { return why }
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        let tracked = await Shell.run("/usr/bin/env", ["git", "-C", parent, "ls-files", "--", ":(literal)\(name)"], timeout: 30)
        guard tracked.ok else { return "git couldn't check it" }
        guard tracked.stdout.isEmpty else { return "git tracks files in it" }
        return await Shell.run("/usr/bin/env", ["git", "-C", parent, "check-ignore", "-q", "--", name], timeout: 30).ok ? nil : "git doesn't ignore it"
    }
    public static func tools() async -> [Tool] { parseTools((await Shell.script("tools", timeout: 300)).stdout) }
    public static func netCheck() async -> NetCheck { parseNetCheck((await Shell.script("netcheck", timeout: 60)).stdout) }
}

/// Full Disk Access can't be asked for; Burrow reads a file only it unlocks, and sends you to the pane.
public enum DiskAccess {
    public static var granted: Bool {
        let probes = ["Library/Application Support/com.apple.TCC/TCC.db", "Library/Safari/Bookmarks.plist", "Library/Containers/com.apple.stocks"]
        for p in probes {
            let path = Paths.home + "/" + p
            guard FileManager.default.fileExists(atPath: path) else { continue }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
            if isDir.boolValue { return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil }
            if let h = FileHandle(forReadingAtPath: path) { try? h.close(); return true }
            return false
        }
        return false
    }

    public static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}
