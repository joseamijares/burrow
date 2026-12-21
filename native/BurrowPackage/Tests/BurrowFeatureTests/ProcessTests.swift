import Foundation
import XCTest
@testable import BurrowFeature

/// The Processes tab's grouping, against a made-up process list (no real tokens or home folders).
final class ProcessTests: XCTestCase {
    let home = "/Users/you"
    let t = "Sat Dec  5 09:00:00 2026"

    /// Builds `ps` output: (pid, ppid, uid, rss KB, cpu, comm, args).
    func snap(_ rows: [(Int, Int, Int, Int, Double, String, String)], real: [Int: String] = [:], launchd: String = "") -> ProcessSnapshot {
        let list = rows.map { "\($0.0) \($0.1) \($0.2) \($0.3) \($0.4) \(t) \($0.6)" }.joined(separator: "\n")
        let comm = rows.map { "\($0.0) \($0.5)" }.joined(separator: "\n")
        let realText = real.map { "\($0.key) \($0.value)" }.joined(separator: "\n")
        return ProcessSnapshot.parse(list: list, comm: comm, real: realText, launchd: launchd, me: 501, selfPid: 900, home: home)
    }

    lazy var sample: ProcessSnapshot = {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let claudeApp = "/Applications/Claude.app/Contents/MacOS/Claude"
        let disclaimer = "/Applications/Claude.app/Contents/Helpers/disclaimer"
        let cc = "\(home)/Library/Application Support/Claude/claude-code/2.1.0/abc/claude.app/Contents/MacOS/claude"
        return snap([
            (1, 0, 0, 10000, 0.5, "/sbin/launchd", "/sbin/launchd"),
            (400, 1, 88, 60000, 40, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", "WindowServer -daemon"),
            (100, 1, 501, 200000, 1, chrome, chrome),
            (101, 100, 501, 900000, 12, helper, helper + " --type=renderer"),
            (102, 100, 501, 4000, 0, "\(home)/.codex/plugins/host", "\(home)/.codex/plugins/host chrome-extension://x/"),
            // Claude app, a Code-tab session under it, and that session's MCP servers.
            (200, 1, 501, 220000, 3, claudeApp, claudeApp),
            (201, 200, 501, 700, 0, disclaimer, disclaimer + " --pgroup -- \(cc)"),
            (202, 201, 501, 260000, 4, cc, cc + " --output-format stream-json"),
            (203, 202, 501, 48000, 0, "npm", "npm exec @sentry/mcp-server@latest --access-token=sntryu_FAKEFAKEFAKEFAKEFAKE0000 --host=sentry.io"),
            (204, 203, 501, 7000, 0, "node", "node \(home)/.npm/_npx/1/node_modules/.bin/sentry-mcp --access-token=FAKE"),
            (205, 202, 501, 5000, 0, "/Applications/Pen.app/Contents/Resources/mcp-server", "/Applications/Pen.app/Contents/Resources/mcp-server --agent claudeCodeCLI"),
            (206, 202, 501, 2000, 0, "/bin/zsh", "/bin/zsh -c npm test"),
            (207, 206, 501, 90000, 30, "node", "node \(home)/proj/node_modules/.bin/jest"),
            // Claude app's own MCP server, from another app's bundle.
            (210, 200, 501, 4000, 0, "/Applications/Pen.app/Contents/Resources/mcp-server", "/Applications/Pen.app/Contents/Resources/mcp-server --agent claudeDesktop"),
            // A terminal: Codex CLI in it, and a dev server in another shell.
            (300, 1, 501, 80000, 1, "/Applications/Ghostty.app/Contents/MacOS/ghostty", "ghostty"),
            (301, 300, 0, 1000, 0, "/usr/bin/login", "login -fp you"),
            (302, 301, 501, 2000, 0, "-zsh", "-zsh"),
            (303, 302, 501, 50000, 2, "node", "node /opt/homebrew/bin/codex"),
            (304, 303, 501, 30000, 1, "/opt/homebrew/lib/node_modules/@openai/codex/vendor/codex", "codex exec"),
            (310, 301, 501, 2000, 0, "-zsh", "-zsh"),
            (311, 310, 501, 150000, 70, "node", "node \(home)/site/node_modules/.bin/next dev"),
            (312, 311, 501, 40000, 5, "node", "node \(home)/site/node_modules/next/dist/server/worker.js"),
            // Left behind: an MCP server whose session is gone, and its node child.
            (500, 1, 501, 48000, 0, "npm", "npm exec figma-developer-mcp --stdio"),
            (501, 500, 501, 60000, 0, "node", "node \(home)/.npm/_npx/2/node_modules/.bin/figma-developer-mcp --stdio"),
            // A Claude Code session whose terminal closed.
            (510, 1, 501, 120000, 0, "claude", "claude --resume"),
            // A launch agent's daemon, and a plain one-off command.
            (600, 1, 501, 30000, 0, "/opt/homebrew/opt/postgresql@17/bin/postgres", "/opt/homebrew/opt/postgresql@17/bin/postgres -D /opt/homebrew/var/postgresql@17"),
            (610, 1, 501, 9000, 0, "/opt/homebrew/bin/ollama", "ollama serve"),
            // Burrow and what it runs: never listed.
            (900, 1, 501, 90000, 2, "/Applications/Burrow.app/Contents/MacOS/Burrow", "Burrow"),
            (901, 900, 501, 1000, 0, "/bin/ps", "/bin/ps -axww"),
        ], launchd: "PID\tStatus\tLabel\n600\t0\thomebrew.mxcl.postgresql@17\n-\t0\tcom.example.idle\n")
    }()

    func group(_ id: Int32) -> ProcGroup? { sample.groups.first { $0.members.contains { $0.pid == id } } }

    func testAppsRollUpTheirHelpers() {
        let chrome = group(101)
        XCTAssertEqual(chrome?.kind, .app)
        XCTAssertEqual(chrome?.name, "Google Chrome")
        XCTAssertEqual(chrome?.appPath, "/Applications/Google Chrome.app")
        XCTAssertEqual(chrome?.root.pid, 100)
        XCTAssertEqual(chrome?.count, 3, "the native-messaging host Chrome started belongs to Chrome")
        XCTAssertEqual(chrome?.cpu ?? 0, 13, accuracy: 0.01)
        XCTAssertEqual(chrome?.quittable, true)
    }

    func testClaudeAppIsNeverQuittableAndKeepsItsOwnMCPServer() {
        let claude = group(200)
        XCTAssertEqual(claude?.kind, .app)
        XCTAssertEqual(claude?.quittable, false)
        XCTAssertEqual(group(210)?.id, claude?.id, "Pen's server, run by Claude, goes with Claude")
        XCTAssertEqual(group(201)?.id, claude?.id)
    }

    func testAgentSessionOwnsItsMCPServersAndShells() throws {
        let s = try XCTUnwrap(group(202))
        XCTAssertEqual(s.kind, .agent)
        XCTAssertEqual(s.agent, .claude)
        XCTAssertEqual(s.host, "Claude")
        XCTAssertFalse(s.detached)
        XCTAssertEqual(Set(s.members.map(\.pid)), [202, 203, 204, 205, 206, 207])
        XCTAssertEqual(s.helpers.filter { $0 != "shell" }, ["@sentry/mcp-server", "Pen"])
        XCTAssertTrue(s.stoppable)
    }

    func testCodexInATerminal() throws {
        let s = try XCTUnwrap(group(303))
        XCTAssertEqual(s.kind, .agent)
        XCTAssertEqual(s.agent, .codex)
        XCTAssertEqual(s.host, "Ghostty")
        XCTAssertEqual(Set(s.members.map(\.pid)), [303, 304], "the native codex under the node wrapper is the same session")
    }

    func testShellsSplitCommandsFromTheTerminal() throws {
        let dev = try XCTUnwrap(group(311))
        XCTAssertEqual(dev.kind, .background)
        XCTAssertEqual(dev.name, "next")
        XCTAssertEqual(Set(dev.members.map(\.pid)), [311, 312])
        XCTAssertEqual(group(300)?.count, 1, "Ghostty itself, without what runs in its shells")
        XCTAssertNil(group(302), "shells belong to nobody")
    }

    func testLeftBehind() {
        let left = sample.leftBehind
        XCTAssertEqual(Set(left.map(\.root.pid)), [500, 510])
        XCTAssertEqual(group(501)?.id, group(500)?.id)
        XCTAssertEqual(group(500)?.kind, .leftover)
        XCTAssertEqual(group(500)?.name, "figma-developer-mcp")
        XCTAssertEqual(group(510)?.kind, .agent)
        XCTAssertEqual(group(510)?.detached, true)
    }

    func testTerminalAgentsByTheirRealPaths() {
        let s = snap([
            (10, 1, 501, 9000, 0, "/Applications/Terminal.app/Contents/MacOS/Terminal", "Terminal"),
            (11, 10, 501, 2000, 0, "-zsh", "-zsh"),
            (12, 11, 501, 200000, 3, "claude", "claude"),
            (13, 11, 501, 90000, 1, "codex", "codex"),
            (14, 12, 501, 40000, 0, "node", "node \(home)/.npm/_npx/1/node_modules/.bin/playwright-mcp"),
        ], real: [11: "/bin/zsh", 12: "\(home)/.local/share/claude/versions/2.1.337",
                  13: "\(home)/.codex/packages/standalone/releases/0.162.1-aarch64-apple-darwin/bin/codex",
                  14: "/opt/homebrew/Cellar/node/25.0.0/bin/node"])
        let claude = s.groups.first { $0.root.pid == 12 }
        XCTAssertEqual(claude?.kind, .agent)
        XCTAssertEqual(claude?.agent, .claude)
        XCTAssertEqual(claude?.host, "Terminal")
        XCTAssertEqual(claude?.helpers, ["playwright-mcp"])
        XCTAssertEqual(s.groups.first { $0.root.pid == 13 }?.agent, .codex)
    }

    func testOnlyAdoptedAgentsCountAsLeftBehind() {
        let s = snap([
            (20, 1, 501, 9000, 0, "/opt/homebrew/bin/supervisord", "supervisord -c x.conf"),
            (21, 20, 501, 90000, 0, "claude", "claude -p nightly"),                // run by a supervisor: not left behind
            (22, 1, 501, 90000, 0, "codex", "codex exec nightly"),                  // a launchd job's: not left behind
            (23, 1, 501, 90000, 0, "claude", "claude --resume"),                    // adopted by launchd: left behind
            (30, 1, 501, 50000, 0, "node", "node \(home)/claude-projects/site/server.js"), // a folder name isn't tooling
        ], launchd: "22\t0\tcom.me.codex-nightly\n")
        XCTAssertEqual(Set(s.leftBehind.map(\.root.pid)), [23])
        XCTAssertEqual(s.groups.first { $0.root.pid == 30 }?.kind, .background)
    }

    func testServicesAndCommands() {
        XCTAssertEqual(group(600)?.kind, .background)
        XCTAssertEqual(group(600)?.launchdLabel, "homebrew.mxcl.postgresql@17")
        XCTAssertEqual(group(610)?.kind, .background)
        XCTAssertNil(group(610)?.launchdLabel)
    }

    func testSystemIsReadOnlyAndBurrowIsHidden() {
        XCTAssertEqual(group(400)?.kind, .system)
        XCTAssertEqual(group(400)?.stoppable, false)
        XCTAssertEqual(group(400)?.name, "WindowServer")
        XCTAssertNil(group(900))
        XCTAssertNil(group(901))
        XCTAssertEqual(group(1)?.kind, .system)
    }

    func testSecretsNeverReachTheSnapshot() {
        let text = sample.all.map(\.args).joined(separator: "\n")
        XCTAssertFalse(text.contains("FAKE"))
        XCTAssertFalse(text.contains(home), "home folder shortened to ~")
        XCTAssertTrue(text.contains("--access-token=•••"))
        XCTAssertTrue(text.contains("--host=sentry.io"), "other flags stay")
    }

    func testRedact() {
        let r = { ProcessSnapshot.redact($0, home: "/Users/you") }
        XCTAssertEqual(r("tool --api-key abc123 --port 80"), "tool --api-key ••• --port 80")
        XCTAssertEqual(r("env GITHUB_TOKEN=ghp_x run"), "env GITHUB_TOKEN=••• run")
        XCTAssertEqual(r("x sk-ant-api03-abcdefghijklmnop y"), "x ••• y")
        XCTAssertEqual(r("git clone https://me:hunter2@example.com/r"), "git clone https://me:•••@example.com/r")
        XCTAssertEqual(r("node /Users/you/a.js --verbose"), "node ~/a.js --verbose")
        XCTAssertEqual(r("mcp-remote https://x.dev/mcp --header Authorization: Bearer abcdef123456"), "mcp-remote https://x.dev/mcp --header Authorization: Bearer •••")
        XCTAssertEqual(r("curl -H X-Api-Key:abcdef123456 u"), "curl -H X-Api-Key:••• u")
        XCTAssertEqual(r("x https://h.io/sse?api_key=abc123&team=a&token=zz"), "x https://h.io/sse?api_key=•••&team=a&token=•••")
    }

    func testTabShortcutsStayInRange() {
        XCTAssertEqual(Tab.allCases.count, 11)
        XCTAssertEqual(Tab.overview.shortcut, "1")
        XCTAssertEqual(Tab.tools.shortcut, "0")
        XCTAssertNil(Tab.schedule.shortcut)
        let keys = Tab.allCases.compactMap(\.shortcut)
        XCTAssertEqual(keys.count, 10)
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    /// Memory is the footprint where macOS gives one (it counts what was compressed or swapped), else what's in RAM.
    func testFootprintAndParked() {
        let GB = 1024.0 * 1024 * 1024
        let rows: [(Int, Int, Int, Int, Double, String, String)] = [
            (100, 1, 501, 60_000, 0, "/Applications/Bambu.app/Contents/MacOS/Bambu", "Bambu"),
            (110, 1, 501, 900_000, 2, "/Applications/Slack.app/Contents/MacOS/Slack", "Slack"),
            (200, 1, 501, 50_000, 0, "/Applications/Claude.app/Contents/MacOS/Claude", "Claude"),
            (400, 1, 88, 60_000, 4, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", "WindowServer"),
        ]
        let list = rows.map { "\($0.0) \($0.1) \($0.2) \($0.3) \($0.4) \(t) \($0.6)" }.joined(separator: "\n")
        let comm = rows.map { "\($0.0) \($0.5)" }.joined(separator: "\n")
        let s = ProcessSnapshot.parse(list: list, comm: comm, footprint: [100: 3.9 * GB, 110: 1.0 * GB, 200: 4 * GB], me: 501, selfPid: 900, home: home)
        let bambu = s.groups.first { $0.name == "Bambu" }!
        XCTAssertEqual(bambu.memory, 3.9 * GB, accuracy: 1)
        XCTAssertEqual(bambu.resident, 60_000 * 1024, accuracy: 1)
        XCTAssertTrue(bambu.parked)
        // Slack is mostly in RAM; Claude is never offered; WindowServer has no footprint and falls back to RAM.
        XCTAssertEqual(s.parked.map(\.name), ["Bambu"])
        XCTAssertEqual(s.groups.first { $0.name == "WindowServer" }?.memory, 60_000 * 1024)
        XCTAssertEqual(s.groups.first?.name, "Claude")
        XCTAssertEqual(s.maxMemory, 4 * GB, accuracy: 1)
        // The short list for Overview and Monitor: same figures, and only apps Burrow may quit carry a path.
        let top = s.top(3)
        XCTAssertEqual(top.map(\.name), ["Claude", "Bambu", "Slack"])
        XCTAssertNil(top[0].appPath)
        XCTAssertEqual(top[1].appPath, "/Applications/Bambu.app")
    }

    func testStartDate() {
        let d = ProcessSnapshot.date("Sat Dec 5 09:00:00 2026")
        XCTAssertEqual(d.map { Calendar.current.dateComponents([.year, .month, .day, .hour], from: $0) },
                       DateComponents(year: 2026, month: 12, day: 5, hour: 9))
        XCTAssertNil(ProcessSnapshot.date("nonsense"))
        let old = snap([(303, 1, 501, 50000, 0, "/opt/homebrew/bin/codex", "codex")]).groups(.agent).first
        XCTAssertEqual(old?.idle(now: ProcessSnapshot.date("Sun Dec 6 10:00:00 2026")!), true)
        XCTAssertEqual(old?.idle(now: ProcessSnapshot.date("Sat Dec 5 12:00:00 2026")!), false)
    }

    /// The sidebar lists Overview, then each section in turn; shortcuts must follow that order.
    func testSidebarOrderMatchesShortcuts() {
        let sidebar = [Tab.overview] + Tab.Section.allCases.flatMap(\.tabs)
        XCTAssertEqual(sidebar, Tab.allCases)
        XCTAssertEqual(Tab.allCases.filter { $0.section == nil }, [.overview])
        XCTAssertEqual(Tab.Section.speed.tabs, [.processes, .startup, .optimize, .monitor])
    }
}

/// Reads this Mac's processes (changes nothing), and stops a `sleep` it started itself:
/// `BURROW_LIVE=1 swift test --filter LiveProcessTests`.
final class LiveProcessTests: XCTestCase {
    /// How long one look at every process takes. The Processes tab does this every 3 seconds.
    func testSnapshotCost() async throws {
        guard ProcessInfo.processInfo.environment["BURROW_LIVE"] != nil else { throw XCTSkip("set BURROW_LIVE=1") }
        var times: [Double] = []
        var n = 0
        for _ in 0..<5 {
            let t = Date()
            n = await Scanners.processSnapshot().all.count
            times.append(Date().timeIntervalSince(t) * 1000)
        }
        print("LIVE snapshot: \(n) processes, ms per look: \(times.map { Int($0) })")
        XCTAssertLessThan(times.dropFirst().min() ?? 0, 400)
    }

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["BURROW_LIVE"] == "1" else { throw XCTSkip("set BURROW_LIVE=1") }
    }

    func testSnapshot() async {
        let s = await Scanners.processSnapshot()
        XCTAssertGreaterThan(s.all.count, 50)
        for k in [ProcGroup.Kind.agent, .leftover, .app, .background] {
            for g in s.groups(k).prefix(k == .app ? 8 : 20) {
                print("LIVE \(k.rawValue): \(g.name) | \(g.count) procs | \(Fmt.bytes(g.memory)) | cpu \(Int(g.cpu)) | host \(g.host ?? "-") | \(g.helpers.countedList)")
            }
        }
        XCTAssertFalse(s.all.map(\.args).joined().contains(Paths.home + "/"), "home folder is shortened")
    }

    func testForceStopsWhatIgnoresTERM() async throws {
        // A shell and its child, both ignoring SIGTERM.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "trap '' TERM; /bin/sleep 600 & wait"]
        try p.run()
        defer { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        try await Task.sleep(for: .milliseconds(400))
        let s = await Scanners.processSnapshot()
        let ids = s.all.filter { $0.pid == p.processIdentifier || $0.ppid == p.processIdentifier }.map(\.identity)
        XCTAssertEqual(ids.count, 2)
        let reached = await Signals.send(SIGTERM, to: ids)
        XCTAssertEqual(Set(reached), Set(ids))
        try await Task.sleep(for: .seconds(1))
        let still = await Scanners.alive(reached)
        XCTAssertEqual(Set(still), Set(ids), "TERM was ignored, so both are still there")
        await Signals.send(SIGKILL, to: still)
        try await Task.sleep(for: .milliseconds(500))
        let gone = await Scanners.alive(ids)
        XCTAssertTrue(gone.isEmpty)
    }

    func testStopsOnlyTheSameProcess() async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["600"]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        let s = await Scanners.processSnapshot()
        let me = try XCTUnwrap(s.all.first { $0.pid == p.processIdentifier })
        // A wrong start time is a different process: left alone.
        let wrong = ProcIdentity(pid: me.pid, started: "Mon Jan 1 00:00:00 2001")
        let none = await Signals.send(SIGTERM, to: [wrong])
        XCTAssertTrue(none.isEmpty)
        XCTAssertTrue(p.isRunning)
        let hit = await Signals.send(SIGTERM, to: [me.identity])
        XCTAssertEqual(hit, [me.identity])
        p.waitUntilExit()
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
    }
}

final class StartupTests: XCTestCase {
    let H = "/Users/you"
    func scan() -> StartupScan { BurrowModel.sampleStartup(home: H) }
    func item(_ name: String) -> StartupItem? { scan().items.first { $0.name == name } }

    func testKeepsYourRecordsAndAllUsersOnly() {
        let s = scan()
        XCTAssertNil(item("Root Only"), "uid 0's records are someone else's")
        XCTAssertEqual(item("ollama")?.kind, .daemon)
        XCTAssertTrue(s.complete)
    }

    func testAppsThatOpenAtLogin() {
        let apps = scan().items(.app).map(\.name).sorted()
        // Password Keeper is only the parent of its helpers ("disabled"): it doesn't open at login itself.
        XCTAssertEqual(apps, ["Old Timer", "Slack", "Spotify"])
        let old = item("Old Timer")!
        XCTAssertEqual(old.path, H + "/.Trash/Old Timer.app", "/Users/<uid> becomes the home folder")
        XCTAssertTrue(old.inTrash)
        XCTAssertEqual(Set(scan().broken.map(\.name)), ["daily-report", "Old Timer"])
    }

    func testHelpersBelongToTheirApp() {
        let h = item("Keeper Browser Helper")!
        XCTAssertEqual(h.kind, .helper)
        XCTAssertEqual(h.owner, "Password Keeper")
        XCTAssertEqual(h.path, "/Applications/Password Keeper.app/Contents/Library/LoginItems/Keeper Browser Helper.app")
        let u = item("KeeperUpdater")!
        XCTAssertFalse(u.allowed, "disallowed: switched off in System Settings")
        XCTAssertEqual(u.program, "/Applications/Password Keeper.app/Contents/MacOS/KeeperUpdater")
        XCTAssertNotNil(u.lastUse)
        XCTAssertFalse(scan().active.contains(u))
    }

    func testAgentsAreNamedAndRemovableOnlyInYourLibrary() {
        let pg = item("postgres")!
        XCTAssertEqual(pg.label, "homebrew.mxcl.postgresql@17")
        XCTAssertTrue(pg.restarts)
        let report = item("daily-report")!  // "bash" says nothing; the label does
        XCTAssertEqual(report.program, H + "/bin/daily-report.sh")
        XCTAssertTrue(report.missing)
        let google = item("GoogleUpdater")!
        XCTAssertTrue(google.forEveryone)
        XCTAssertFalse(google.removable)
        XCTAssertFalse(scan().items.contains { $0.name.contains("background tasks") || $0.name == "Example Corp" })
    }

    func testFoldersFallback() {
        let s = StartupScan.fromFolders([("/Library/LaunchDaemons", "com.example.d.plist"), ("\(H)/Library/LaunchAgents", "com.example.a.plist"), ("/Library/LaunchAgents", "notes.txt")],
                                        job: { $0.hasSuffix("a.plist") ? .init(label: "com.example.a", program: "/usr/bin/true", disabled: true) : nil },
                                        exists: { _ in true })
        XCTAssertFalse(s.complete)
        XCTAssertEqual(s.items.map(\.kind), [.daemon, .agent])
        XCTAssertEqual(s.items[1].allowed, false)
        XCTAssertEqual(s.items[0].label, "com.example.d")
    }

    @MainActor func testRunningStatusFromTheProcessList() {
        let m = BurrowModel.sample()
        let items = m.startup!.items
        func used(_ n: String) -> Bool { m.usage(items.first { $0.name == n }!) != nil }
        XCTAssertTrue(used("Slack"), "matched by the app's folder")
        XCTAssertTrue(used("postgres"), "matched by its launchd label")
        XCTAssertTrue(used("ollama"), "matched by its program")
        XCTAssertFalse(used("GoogleUpdater"))
    }

    func testReadsTheRealListWhenAsked() async throws {
        guard ProcessInfo.processInfo.environment["BURROW_LIVE"] == "1" else { throw XCTSkip("set BURROW_LIVE=1") }
        let s = await Scanners.startup()
        print("LIVE startup: complete=\(s.complete) apps=\(s.items(.app).count) helpers=\(s.items(.helper).count) agents=\(s.items(.agent).count) daemons=\(s.items(.daemon).count) broken=\(s.broken.count)")
        XCTAssertFalse(s.items.isEmpty)
    }
}
