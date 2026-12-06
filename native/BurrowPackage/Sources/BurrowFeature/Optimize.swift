import Foundation

// MARK: - mo optimize [--dry-run]

/// One of Mole's optimize tasks ("➤ Finder Cache Refresh") and what it said.
public struct OptimizeTask: Codable, Hashable, Sendable, Identifiable {
    /// Mole's own outcomes (lib/optimize/outcomes.sh).
    public enum Outcome: String, Codable, Sendable, CaseIterable {
        case applied, unchanged, skipped, unavailable, attention, failed
    }
    public var name: String
    /// Mole's task id (cache_refresh…), when the hook reported it.
    public var action: String?
    public var outcome: Outcome
    /// Mole's lines for the task, without their icons.
    public var lines: [String]
    public var id: String { name }

    /// Tasks that only run with an administrator password.
    public static let adminActions: Set<String> = [
        "network_optimization", "network_stack_optimize", "disk_permissions_repair", "spotlight_index_optimize", "periodic_maintenance",
    ]
    public var needsAdmin: Bool { action.map { Self.adminActions.contains($0) } ?? false }
    public var isLoginItems: Bool { action == "login_items_audit" || name == "Login Items" }
}

/// A process Mole's diagnosis says has been busy its whole life.
public struct Runaway: Hashable, Sendable, Identifiable {
    public var name: String
    public var pid: Int32
    public var detail: String
    public var id: Int32 { pid }
}

public struct OptimizeReport: Codable, Sendable {
    public var at: Date
    public var dryRun: Bool
    /// "13/18 GB RAM | 396/460 GB Disk | Uptime 1d"
    public var system: String?
    /// Mole's health notes above the tasks (memory, busy processes).
    public var notes: [String]
    public var tasks: [OptimizeTask]
    /// The summary block, e.g. "Would apply 1 optimizations", "12 unchanged | 3 skipped".
    public var summary: [String]
    /// Mole ran without an admin password, so the admin tasks were skipped.
    public var adminSkipped: Bool
    /// Outcomes came from Mole itself (the hook), not from reading the wording.
    public var fromMole: Bool

    /// Less than a day old: its process ids and findings still mean something.
    public var isRecent: Bool { Date().timeIntervalSince(at) < 86400 }

    public func count(_ o: OptimizeTask.Outcome) -> Int { tasks.filter { $0.outcome == o }.count }
    public func tasks(_ o: OptimizeTask.Outcome) -> [OptimizeTask] { tasks.filter { $0.outcome == o } }

    /// Processes the diagnosis suggests stopping: "X has burned …" then "… kill -TERM 1234".
    public var runaways: [Runaway] {
        var out: [Runaway] = []
        for (i, n) in notes.enumerated() {
            guard let m = n.firstMatch(of: /kill -TERM (\d+)/), let pid = Int32(m.1), i > 0,
                  let who = notes[i - 1].firstMatch(of: /^(.+?) has (?:burned|used|been)/) else { continue }
            out.append(Runaway(name: String(who.1), pid: pid, detail: notes[i - 1]))
        }
        return out
    }

    /// Notes to show as text (the kill hints become a Quit button instead).
    public var shownNotes: [String] { notes.filter { $0.firstMatch(of: /kill -TERM \d+/) == nil } }

    static let icons: Set<Character> = ["○", "✓", "◎", "☻", "⊙", "•", "↳", "-", "⚙", "●"]

    public static func parse(_ raw: String, at: Date = Date()) -> OptimizeReport {
        var r = OptimizeReport(at: at, dryRun: false, system: nil, notes: [], tasks: [], summary: [], adminSkipped: false, fromMole: false)
        var warned: [Bool] = []      // per task: a ◎ or ☻ line
        var failedIcon: [Bool] = []
        var marked: [Bool] = []
        var inSummary = false, summaryDone = false
        for rawLine in Fmt.stripANSI(raw).split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("=====") {
                if inSummary { inSummary = false; summaryDone = true } else if !summaryDone { inSummary = true }
                continue
            }
            if inSummary {
                if !line.hasPrefix("Run without") { r.summary.append(line) }
                continue
            }
            if let m = line.wholeMatch(of: /@@burrow ([a-z0-9_]+) ([a-z]+)/) {
                guard !r.tasks.isEmpty, let o = OptimizeTask.Outcome(rawValue: String(m.2)) else { continue }
                r.tasks[r.tasks.count - 1].action = String(m.1)
                r.tasks[r.tasks.count - 1].outcome = o
                marked[marked.count - 1] = true
                continue
            }
            if line.contains("DRY RUN MODE") { r.dryRun = true; continue }
            if line.hasPrefix("➤") {
                // Mole's password prompt uses the same arrow ("➤ System optimization requires admin access").
                if line.contains("admin access") || line.contains("credentials") { continue }
                r.tasks.append(OptimizeTask(name: String(line.dropFirst()).trimmingCharacters(in: .whitespaces), action: nil, outcome: .unchanged, lines: []))
                warned.append(false); failedIcon.append(false); marked.append(false)
                continue
            }
            let icon = line.first.flatMap { icons.contains($0) ? $0 : nil }
            var text = line
            if let icon, line.count > 1, line.dropFirst().first == " " { text = String(line.dropFirst(2)) } else if icon != nil && line.count == 1 { continue }
            if text.contains("sudo-required optimizations") && text.contains("not granted") { r.adminSkipped = true; continue }
            if r.tasks.isEmpty {
                if icon == "⚙", text.hasPrefix("System") { r.system = text.dropFirst("System".count).trimmingCharacters(in: .whitespaces); continue }
                if line == "Optimize" || line == "Performance diagnosis" || icon == nil || text.hasPrefix("Active Whitelist") { continue }
                r.notes.append(text)
                continue
            }
            let i = r.tasks.count - 1
            r.tasks[i].lines.append(text)
            if icon == "◎" { warned[i] = true }
            if icon == "☻" || text.hasPrefix("Failed") { failedIcon[i] = true }
        }
        r.fromMole = !r.tasks.isEmpty && marked.allSatisfy { $0 }
        for i in r.tasks.indices where !marked[i] {
            r.tasks[i].outcome = guess(r.tasks[i].lines, warned: warned[i], failed: failedIcon[i])
        }
        return r
    }

    /// For a Mole without the hook: Mole's wording, read conservatively.
    static func guess(_ lines: [String], warned: Bool, failed: Bool) -> OptimizeTask.Outcome {
        let t = lines.joined(separator: "\n").lowercased()
        if failed { return .failed }
        if t.contains("not available") || t.contains("not readable") || t.contains("unavailable") || t.contains("not supported") { return .unavailable }
        if t.contains("skipped") { return .skipped }
        if warned { return .attention }
        if lines.isEmpty { return .unchanged }
        let calm = /already|healthy|\bvalid\b|optimal|nothing|up to date|^no |\bclean$/
        if lines.allSatisfy({ $0.lowercased().firstMatch(of: calm) != nil }) { return .unchanged }
        return .applied
    }
}

extension OptimizeTask.Outcome {
    public var label: String {
        switch self {
        case .applied: "Changed"; case .unchanged: "Fine"; case .skipped: "Skipped"
        case .unavailable: "Not available"; case .attention: "Needs you"; case .failed: "Failed"
        }
    }
    /// The dry run's wording.
    public var previewLabel: String { self == .applied ? "Will change" : label }
}

extension Mole {
    static var optimizeHook: String { Paths.scripts.appendingPathComponent("optimize-hook.sh").path }

    /// The command Burrow runs. BASH_ENV loads the hook only for this run of Mole.
    public static func optimizeCommand(dryRun: Bool) -> String {
        "BASH_ENV=\(Shell.quote(optimizeHook)) mo optimize\(dryRun ? " --dry-run" : "") 2>&1"
    }

    /// The preview. Changes nothing; `progress` gets each task's name as Mole reaches it.
    public static func optimizePreview(progress: @escaping @Sendable (String) -> Void) async -> OptimizeReport {
        let r = await Shell.sh(optimizeCommand(dryRun: true), timeout: 600) { line in
            let t = Fmt.stripANSI(line).trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("➤") { progress(String(t.dropFirst()).trimmingCharacters(in: .whitespaces)) }
        }
        return OptimizeReport.parse(r.stdout)
    }

    /// Opens Terminal with `mo optimize`, where Mole can ask for the admin password itself.
    /// A .command file opened with Terminal, so Burrow needs no Automation permission.
    public static func optimizeInTerminal() async -> Bool {
        let file = Paths.appSupport.appendingPathComponent("Optimize in Terminal.command")
        let script = "#!/bin/bash\n# Written by Burrow: runs Mole's optimize with admin tasks.\nexport PATH=\"\(Shell.path)\"\nclear\nmo optimize\necho\necho \"Done. You can close this window and go back to Burrow.\"\n"
        do {
            try FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        } catch { return false }
        return await Shell.run("/usr/bin/open", ["-a", "Terminal", file.path], timeout: 30).ok
    }
}
