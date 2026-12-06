import Foundation

// MARK: - Processes: who is using memory and CPU, grouped by who owns each process

/// One running process, from `ps`. `args` is already redacted.
public struct Proc: Hashable, Sendable, Identifiable {
    public var pid: Int32
    public var ppid: Int32
    public var uid: UInt32
    /// Resident memory in bytes.
    public var rss: Double
    /// `ps` %cpu: share of one core, averaged over the last few seconds.
    public var cpu: Double
    /// `ps` lstart with its spaces collapsed ("Sat Dec 5 10:12:01 2026"). With the pid, it says which process this is.
    public var started: String
    /// The executable: macOS's real path where it gives one, else `ps` comm.
    public var path: String
    /// What `ps` calls it (argv[0]): `claude` for ~/.local/share/claude/versions/2.1.0, `npm exec x` for node.
    public var command: String = ""
    /// The command line, with tokens and keys hidden (`ProcessSnapshot.redact`).
    public var args: String
    public var id: Int32 { pid }
    public var identity: ProcIdentity { ProcIdentity(pid: pid, started: started) }
    public var name: String { (path as NSString).lastPathComponent }
    public var commandName: String { (String(command.split(separator: " ").first ?? "") as NSString).lastPathComponent }
}

/// A pid and its start time: a pid alone can be reused by another program.
public struct ProcIdentity: Hashable, Sendable {
    public var pid: Int32
    public var started: String
}

public enum AgentKind: String, Sendable, CaseIterable {
    case claude, codex, gemini
    public var title: String {
        switch self { case .claude: "Claude Code"; case .codex: "Codex"; case .gemini: "Gemini CLI" }
    }
}

/// Processes that belong together: an app and its helpers, a coding-agent session and its MCP servers,
/// a command started from a shell, or something an agent left behind.
public struct ProcGroup: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case app, agent, leftover, background, system }

    public var kind: Kind
    public var id: String
    public var name: String
    /// The first process of the group (the app's main process, the session, the command).
    public var root: Proc
    public var members: [Proc]
    /// The .app bundle, for apps.
    public var appPath: String?
    public var agent: AgentKind?
    /// For an agent session: the app or terminal it runs in, nil when nothing holds it any more.
    public var host: String?
    /// The launchd job that keeps this process running, when there is one.
    public var launchdLabel: String?
    /// For an agent session: its helpers (MCP servers and tools), one name per process tree under it.
    public var helpers: [String] = []

    public var rss: Double { members.reduce(0) { $0 + $1.rss } }
    public var cpu: Double { members.reduce(0) { $0 + $1.cpu } }
    public var count: Int { members.count }
    public var startedAt: Date? { ProcessSnapshot.date(root.started) }

    /// An agent session nothing holds any more: its terminal or app closed, so launchd adopted it.
    public var detached: Bool { kind == .agent && root.ppid == 1 && launchdLabel == nil }
    /// Burrow never offers to quit Claude (this may be the app you're talking to) or itself.
    public var quittable: Bool { kind == .app && !name.hasPrefix("Claude") && name != "Burrow" }
    public var stoppable: Bool { kind == .agent || kind == .leftover || kind == .background }
}

public struct ProcessSnapshot: Sendable {
    public var at: Date
    public var groups: [ProcGroup]
    public var all: [Proc]
    /// launchd label → pid, for the jobs that are running.
    public var jobs: [String: Int32] = [:]

    public func groups(_ k: ProcGroup.Kind) -> [ProcGroup] { groups.filter { $0.kind == k } }
    public var totalRSS: Double { all.reduce(0) { $0 + $1.rss } }
    /// Agent processes nothing holds any more: leftovers plus detached sessions.
    public var leftBehind: [ProcGroup] { groups.filter { $0.kind == .leftover || $0.detached } }

    // MARK: Reading `ps`

    /// `LC_ALL=C ps -axww -o pid=,ppid=,uid=,rss=,%cpu=,lstart=,args=`
    public static let listCommand = "LC_ALL=C /bin/ps -axww -o pid=,ppid=,uid=,rss=,%cpu=,lstart=,args="
    /// `ps -axww -o pid=,comm=` (comm can hold spaces too, so it gets its own run)
    public static let commCommand = "LC_ALL=C /bin/ps -axww -o pid=,comm="

    /// - Parameters:
    ///   - list: `listCommand`'s output. - comm: `commCommand`'s output.
    ///   - real: "pid path" lines with each executable's real path (proc_pidpath), where macOS gives one.
    ///   - launchd: `launchctl list` (pid, status, label), to know which processes launchd keeps alive.
    ///   - me: the user's uid; other users' processes are only ever shown.
    ///   - selfPid: Burrow's pid; Burrow and what it runs are left out.
    public static func parse(list: String, comm: String, real: String = "", launchd: String = "", me: UInt32, selfPid: Int32,
                             home: String = Paths.home, at: Date = Date()) -> ProcessSnapshot {
        func pathMap(_ text: String) -> [Int32: String] {
            var out: [Int32: String] = [:]
            for l in text.split(separator: "\n") {
                guard let m = String(l).wholeMatch(of: /\s*(\d+)\s+(.+)/), let pid = Int32(m.1) else { continue }
                out[pid] = String(m.2).trimmingCharacters(in: .whitespaces)
            }
            return out
        }
        let comms = pathMap(comm), reals = pathMap(real)
        var procs: [Int32: Proc] = [:]
        let line = /\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+([\d.]+)\s+(\w{3}\s+\w{3}\s+\d+\s+[\d:]+\s+\d{4})\s?(.*)/
        for l in list.split(separator: "\n") {
            guard let m = String(l).wholeMatch(of: line), let pid = Int32(m.1), let ppid = Int32(m.2), let uid = UInt32(m.3) else { continue }
            let args = redact(String(m.7), home: home)
            let started = m.6.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            procs[pid] = Proc(pid: pid, ppid: ppid, uid: uid, rss: (Double(m.4) ?? 0) * 1024, cpu: Double(m.5) ?? 0,
                              started: started, path: redact(reals[pid] ?? comms[pid] ?? String(args.split(separator: " ").first ?? ""), home: ""),
                              command: redact(comms[pid] ?? "", home: ""), args: args)
        }
        var labels: [Int32: String] = [:]
        for l in launchd.split(separator: "\n") {
            let p = l.split(separator: "\t", omittingEmptySubsequences: false)
            if p.count >= 3, let pid = Int32(p[0]) { labels[pid] = String(p[2]) }
        }
        var snap = Grouper(procs: procs, labels: labels, me: me, selfPid: selfPid, home: home).run(at: at)
        for (pid, label) in labels where pid > 0 { snap.jobs[label] = pid }
        return snap
    }

    static func date(_ started: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return f.date(from: started)
    }

    /// Hides anything that looks like a secret in a command line: values of token/key/secret/password
    /// flags, `NAME_TOKEN=…` settings, and well-known key prefixes. Also shortens the home folder to ~.
    public static func redact(_ args: String, home: String = Paths.home) -> String {
        var s = args
        if !home.isEmpty { s = s.replacingOccurrences(of: home, with: "~") }
        let secretWord = #"(?:token|secret|password|passwd|api[-_]?key|apikey|auth|credential|key)"#
        // --access-token=VALUE, --api-key VALUE, -token=VALUE
        s = s.replacingOccurrences(of: #"(-{1,2}[A-Za-z0-9_-]*"# + secretWord + #"[A-Za-z0-9_-]*)(=|\s+)(?!-)\S+"#,
                                   with: "$1$2•••", options: [.regularExpression, .caseInsensitive])
        // GITHUB_TOKEN=VALUE
        s = s.replacingOccurrences(of: #"\b([A-Z0-9_]*"# + #"(?:TOKEN|SECRET|PASSWORD|API_KEY|APIKEY|AUTH|CREDENTIALS?)"# + #"[A-Z0-9_]*)=\S+"#,
                                   with: "$1=•••", options: .regularExpression)
        // Bare keys with known prefixes.
        s = s.replacingOccurrences(of: #"\b(?:sk-[A-Za-z0-9_-]{12,}|sk_(?:live|test)_[A-Za-z0-9]{12,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abpr]-[A-Za-z0-9-]{10,}|sntry[a-z]*_[A-Za-z0-9]{20,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9._-]+)"#,
                                   with: "•••", options: .regularExpression)
        // Authorization: Bearer x, --header "X-Api-Key: x", Cookie=x
        s = s.replacingOccurrences(of: #"\b(Bearer|Basic|Token)\s+[A-Za-z0-9._~+/=-]{6,}"#, with: "$1 •••", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"\b((?:x-)?(?:api-?key|auth-?token|access-?token)|cookie)(:\s*|=)(?!•)\S+"#, with: "$1$2•••", options: [.regularExpression, .caseInsensitive])
        // ?api_key=x&token=y
        s = s.replacingOccurrences(of: #"([?&][A-Za-z0-9_.-]*(?:token|key|secret|password|auth|sig|signature|code)[A-Za-z0-9_.-]*=)[^&\s"']+"#,
                                   with: "$1•••", options: [.regularExpression, .caseInsensitive])
        // https://user:password@host
        s = s.replacingOccurrences(of: #"(://[^/\s:@]+):[^@\s/]+@"#, with: "$1:•••@", options: .regularExpression)
        return s
    }
}

// MARK: - Who owns each process

struct Grouper {
    var procs: [Int32: Proc]
    var labels: [Int32: String]
    var me: UInt32
    var selfPid: Int32
    var home: String

    /// Where an owner's processes go.
    enum Owner: Hashable {
        case burrow
        case app(String)          // bundle path
        case agent(Int32)         // session root pid
        case leftover(Int32)      // root pid
        case background(Int32)    // root pid
        case system
        case none                 // shells, launchd: they belong to nobody
    }

    static let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "sh", "fish", "-fish", "login", "tmux", "screen", "nu", "dash", "ksh", "tcsh", "csh"]
    static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "Python", "ruby", "uv", "uvx", "npx", "npm", "pnpm", "yarn", "bunx", "pipx"]
    static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/", "/usr/lib/", "/Library/Developer/", "/private/var/"]

    /// The .app bundle a path belongs to, for apps people open (not macOS's own CoreServices).
    func bundle(_ path: String) -> String? {
        let roots = ["/Applications/", "/System/Applications/", home + "/Applications/"]
        guard let root = roots.first(where: { path.hasPrefix($0) }) else { return nil }
        let rest = path.dropFirst(root.count)
        // The outermost .app ("Google Chrome.app", not its Helper (Renderer).app); folders like Utilities/ are allowed.
        guard let r = rest.range(of: ".app/") ?? (rest.hasSuffix(".app") ? rest.range(of: ".app", options: .backwards) : nil) else { return nil }
        return root + rest[..<r.upperBound].replacingOccurrences(of: ".app/", with: ".app")
    }

    func isSystem(_ p: Proc) -> Bool {
        p.uid != me || Self.systemPrefixes.contains { p.path.hasPrefix($0) } || p.pid <= 1 || (labels[p.pid]?.hasPrefix("com.apple.") ?? false)
    }

    func isShell(_ p: Proc) -> Bool { Self.shells.contains(p.name) || Self.shells.contains(p.commandName) }

    /// A coding-agent CLI: its own binary, or Node running its package.
    static func agent(_ p: Proc) -> AgentKind? {
        if bundleLike(p.path, under: "/Applications/") { return nil }
        for n in [p.name, p.commandName] {
            switch n {
            case "claude": return .claude
            case "codex": return .codex
            case "gemini": return .gemini
            default: break
            }
        }
        // The native installers keep versions in folders: ~/.local/share/claude/versions/2.1.0, ~/.codex/packages/…
        if p.path.contains("/.local/share/claude/versions/") { return .claude }
        if p.path.contains("/.codex/packages/") && p.name.hasPrefix("codex") { return .codex }
        guard interpreters.contains(p.name) || interpreters.contains(p.commandName) else { return nil }
        let a = p.args
        if a.contains("@anthropic-ai/claude-code") { return .claude }
        if a.contains("@openai/codex") { return .codex }
        if a.contains("@google/gemini-cli") { return .gemini }
        switch script(p).map({ ($0 as NSString).lastPathComponent }) {
        case "claude"?: return .claude
        case "codex"?: return .codex
        case "gemini"?: return .gemini
        default: return nil
        }
    }

    static func bundleLike(_ path: String, under root: String) -> Bool { path.hasPrefix(root) && path.contains(".app/") }

    /// The script or package an interpreter runs: `node /x/y.js` → /x/y.js, `npm exec @a/b@latest` → @a/b.
    static func script(_ p: Proc) -> String? {
        var t = p.args.split(separator: " ").map(String.init).dropFirst()
        while let f = t.first, f.hasPrefix("-") {
            t = t.dropFirst()
            if f == "-m", let mod = t.first { return mod }   // python -m module
        }
        if let f = t.first, ["exec", "run", "x", "dlx", "tool"].contains(f) {
            t = t.dropFirst()
            if let f2 = t.first, f2 == "run" { t = t.dropFirst() }   // uv tool run
            while let f = t.first, f.hasPrefix("-") { t = t.dropFirst() }
        }
        guard var s = t.first else { return nil }
        if let at = s.range(of: "@", options: .backwards), at.lowerBound != s.startIndex { s = String(s[..<at.lowerBound]) }
        return s
    }

    /// A short name for a process: the app, the script or package, or the program.
    func display(_ p: Proc) -> String {
        if let b = bundle(p.path) { return ((b as NSString).lastPathComponent as NSString).deletingPathExtension }
        if Self.interpreters.contains(p.name) || Self.interpreters.contains(p.commandName), let s = Self.script(p) {
            let base = s.hasPrefix("@") ? s : (s as NSString).lastPathComponent
            for ext in [".js", ".mjs", ".cjs", ".py", ".ts"] where base.hasSuffix(ext) { return String(base.dropLast(ext.count)) }
            return base
        }
        return p.name
    }

    /// Coding-agent tooling: what a leftover looks like.
    func agentish(_ p: Proc) -> Bool {
        let first = p.args.split(separator: " ").dropFirst().first { !$0.hasPrefix("-") }.map { ($0 as NSString).lastPathComponent } ?? ""
        let t = [display(p), p.name, p.commandName, first].joined(separator: " ").lowercased()
        return ["mcp", "modelcontextprotocol", "claude", "codex", "gemini", "playwright", "chrome-devtools", "puppeteer"].contains { t.contains($0) }
    }

    func run(at: Date) -> ProcessSnapshot {
        var owners: [Int32: Owner] = [:]

        func owner(_ pid: Int32, depth: Int = 0) -> Owner {
            if let o = owners[pid] { return o }
            guard let p = procs[pid], depth < 200 else { return .none }
            let o = decide(p, depth: depth)
            owners[pid] = o
            return o
        }

        func decide(_ p: Proc, depth: Int) -> Owner {
            if p.pid == selfPid { return .burrow }
            let parent: Owner = (p.ppid > 1 && procs[p.ppid] != nil && p.ppid != p.pid) ? owner(p.ppid, depth: depth + 1) : .none
            if parent == .burrow { return .burrow }
            if p.uid != me { return .system }
            switch parent {
            case .agent, .leftover: return parent    // an agent's MCP servers and shells, wherever their program lives
            default: break
            }
            if Self.agent(p) != nil { return .agent(p.pid) }
            if isShell(p) { return .none }
            if let b = bundle(p.path) {
                if case .app = parent { return parent }   // an app's helper from another bundle (Claude running Pen's MCP server)
                return .app(b)
            }
            switch parent {
            case .app, .background: return parent
            case .system where p.ppid > 1: return .system   // a worker of a root daemon (nginx, postgres run as root)
            default: break
            }
            if isSystem(p) { return .system }
            if p.ppid == 1, labels[p.pid] == nil, agentish(p) { return .leftover(p.pid) }
            return .background(p.pid)
        }

        for pid in procs.keys { _ = owner(pid) }

        var buckets: [Owner: [Proc]] = [:]
        for (pid, o) in owners { if let p = procs[pid] { buckets[o, default: []].append(p) } }

        var groups: [ProcGroup] = []
        for (o, members) in buckets {
            let sorted = members.sorted { $0.pid < $1.pid }
            switch o {
            case .burrow, .none: continue
            case .system:
                // One group per program, so WindowServer and its like show on their own.
                for (name, ms) in Dictionary(grouping: sorted, by: { $0.name }) {
                    groups.append(ProcGroup(kind: .system, id: "sys:" + name, name: name, root: ms[0], members: ms))
                }
            case .app(let b):
                // The main process: the one whose parent isn't in the app.
                let main = sorted.first { owners[$0.ppid] != o } ?? sorted[0]
                groups.append(ProcGroup(kind: .app, id: "app:" + b, name: ((b as NSString).lastPathComponent as NSString).deletingPathExtension,
                                        root: main, members: [main] + sorted.filter { $0 != main }, appPath: b))
            case .agent(let pid), .leftover(let pid), .background(let pid):
                guard let root = procs[pid] else { continue }
                var g = ProcGroup(kind: .background, id: "\(pid):\(root.started)", name: display(root), root: root,
                                  members: [root] + sorted.filter { $0.pid != pid }, launchdLabel: labels[pid])
                if case .agent = o {
                    g.kind = .agent
                    g.agent = Self.agent(root)
                    g.name = g.agent?.title ?? g.name
                    g.host = host(of: root)
                    g.helpers = helpers(of: root, in: sorted)
                } else if case .leftover = o {
                    g.kind = .leftover
                }
                groups.append(g)
            }
        }
        return ProcessSnapshot(at: at, groups: groups.sorted { $0.rss > $1.rss }, all: procs.values.sorted { $0.pid < $1.pid })
    }

    /// The app an agent runs in (Claude, Terminal, iTerm2, Visual Studio Code…), nil when it's held by launchd alone.
    func host(of p: Proc) -> String? {
        var cur = procs[p.ppid]
        var hops = 0
        while let c = cur, c.pid > 1, hops < 50 {
            if let b = bundle(c.path) { return ((b as NSString).lastPathComponent as NSString).deletingPathExtension }
            if c.name == "tmux" || c.name == "screen" { return c.name }
            if c.name == "sshd" || c.name == "sshd-session" { return "SSH" }
            cur = procs[c.ppid]; hops += 1
        }
        return nil
    }

    /// One name per process tree under a session: its MCP servers and the tools it's running.
    func helpers(of root: Proc, in members: [Proc]) -> [String] {
        let pids = Set(members.map(\.pid))
        var out: [String] = []
        for c in members where c.ppid == root.pid && pids.contains(c.pid) {
            // An `npm exec x` wrapper names the server better than the node under it.
            out.append(isShell(c) ? "shell" : display(c))
        }
        return out
    }
}

extension Array where Element == String {
    /// "sentry-mcp ×2, figma-developer-mcp"
    var countedList: String {
        var order: [String] = [], n: [String: Int] = [:]
        for s in self { if n[s] == nil { order.append(s) }; n[s, default: 0] += 1 }
        return order.map { n[$0]! > 1 ? "\($0) ×\(n[$0]!)" : $0 }.joined(separator: ", ")
    }
}

// MARK: - Sampling and signals

extension Scanners {
    /// A fresh look at every process. Fast (two `ps` runs and `launchctl list`).
    public static func processSnapshot() async -> ProcessSnapshot {
        async let list = Shell.sh(ProcessSnapshot.listCommand, timeout: 15)
        async let comm = Shell.sh(ProcessSnapshot.commCommand, timeout: 15)
        async let jobs = Shell.run("/bin/launchctl", ["list"], timeout: 15)
        let (l, c, j) = await (list, comm, jobs)
        // The real executable where macOS tells us: npm, nginx and others rename themselves in ps.
        var lines: [String] = []
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for row in l.stdout.split(separator: "\n") {
            guard let m = String(row).firstMatch(of: /^\s*(\d+)\s/), let pid = Int32(m.1) else { continue }
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 { lines.append("\(pid) " + String(cString: buf)) }
        }
        return ProcessSnapshot.parse(list: l.stdout, comm: c.stdout, real: lines.joined(separator: "\n"), launchd: j.stdout, me: getuid(), selfPid: getpid())
    }

    /// Which of these processes are still the same ones (same pid, same start time, still yours).
    public static func alive(_ ids: [ProcIdentity]) async -> [ProcIdentity] {
        guard !ids.isEmpty else { return [] }
        let r = await Shell.run("/usr/bin/env", ["LC_ALL=C", "/bin/ps", "-o", "pid=,uid=,lstart=", "-p", ids.map { String($0.pid) }.joined(separator: ",")], timeout: 15)
        var now: [Int32: String] = [:]
        for l in r.stdout.split(separator: "\n") {
            guard let m = String(l).wholeMatch(of: /\s*(\d+)\s+(\d+)\s+(.+)/), let pid = Int32(m.1), UInt32(m.2) == getuid() else { continue }
            now[pid] = m.3.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        }
        return ids.filter { now[$0.pid] == $0.started }
    }

    /// The folder each process runs in, for naming agent sessions.
    public static func workingFolders(_ pids: [Int32]) async -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        let r = await Shell.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-Fn", "-p", pids.map(String.init).joined(separator: ",")], timeout: 15)
        var out: [Int32: String] = [:], cur: Int32?
        for l in r.stdout.split(separator: "\n") {
            if l.hasPrefix("p") { cur = Int32(l.dropFirst()) }
            else if l.hasPrefix("n"), let c = cur { out[c] = String(l.dropFirst()) }
        }
        return out
    }
}

/// Sends signals, only to processes that are still the ones the person saw.
public enum Signals {
    /// Sends `signal` to each process that is still the same one. Returns the ones it reached.
    @discardableResult
    public static func send(_ signal: Int32, to ids: [ProcIdentity]) async -> [ProcIdentity] {
        let me = getpid()
        let still = await Scanners.alive(ids.filter { $0.pid > 1 && $0.pid != me })
        return still.filter { kill($0.pid, signal) == 0 }
    }
}
