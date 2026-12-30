import Foundation

extension BurrowModel {
    /// The prototype's sample data, for snapshots and previews. Never runs anything.
    static func sample() -> BurrowModel {
        let m = BurrowModel()
        let H = Paths.home, GB = Fmt.GB, MB = 1024.0 * 1024, now = Date().timeIntervalSince1970
        m.phase = .ready
        m.hasDiskAccess = true
        m.moleVersion = "1.74.0"
        m.moleLatest = "1.74.0"
        m.status = MoleStatus.parse("""
        {"health_score":62,"health_score_msg":"Fair: High Memory","procs":780,"uptime":"4d 0h",
         "hardware":{"model":"MacBook Pro","cpu_model":"Apple M3 Pro","total_ram":"18.0 GB","os_version":"macOS 27.0.1"},
         "cpu":{"usage":40,"load1":5.6},"memory":{"used_percent":82,"total":\(18 * GB),"swap_used":\(21.6 * GB),"pressure":"warn"},
         "disks":[{"mount":"/","used":\(431 * GB),"total":\(494 * GB),"used_percent":87,"purgeable":\(4.6 * GB)}],
         "network":[{"name":"en6","ip":"192.168.1.81","rx_rate_mbs":0.0076,"tx_rate_mbs":0.0082},{"name":"en0","ip":"192.168.1.77","rx_rate_mbs":0.0013,"tx_rate_mbs":0.0003}],
         "proxy":{"enabled":true,"type":"TUN","host":"utun0"},
         "batteries":[{"percent":100,"status":"charged","health":"Good","cycle_count":357}]}
        """)
        m.processes = [
            ProcessGroup(name: "Google Chrome", rss: 3.1 * GB, count: 41, appPath: "/Applications/Google Chrome.app"),
            ProcessGroup(name: "Slack", rss: 2.1 * GB, count: 6, appPath: "/Applications/Slack.app"),
            ProcessGroup(name: "Docker", rss: 1.2 * GB, count: 3, appPath: "/Applications/Docker.app"),
            ProcessGroup(name: "WindowServer", rss: 0.6 * GB, count: 1, appPath: nil),
        ]
        m.scan = CleanScan(categories: [
            CleanCategory(name: "User essentials", items: [CleanItem(path: H + "/Library/Caches", size: 4.39 * GB, count: 19), CleanItem(path: H + "/Library/Logs", size: 10.2 * MB, count: 10)]),
            CleanCategory(name: "Browsers", items: [CleanItem(path: H + "/Library/Caches/Google/Chrome", size: 3.07 * GB, count: 7)]),
            CleanCategory(name: "Developer tools", items: [CleanItem(path: H + "/.npm/_cacache", size: 705 * MB, count: 2), CleanItem(path: H + "/.npm/_npx", size: 810 * MB, count: 10)]),
            CleanCategory(name: "Trash", items: [CleanItem(path: H + "/.Trash/Old Timer.app", size: 1.4 * GB, count: 1), CleanItem(path: H + "/.Trash/old-site", size: 0.8 * GB, count: 1)]),
        ], at: Date().addingTimeInterval(-240)).groupingTrash()
        m.scan?.steps = [CleanStep(name: "npm cache", what: "would clean"),
                         CleanStep(name: "Docker build cache and dangling images", what: "would prune, build cache unused for 7 days"),
                         CleanStep(name: "Homebrew cleanup", what: "would free 1.2GB")]
        m.scanFresh = true
        m.excluded = m.defaultExclusions(m.scan!)
        m.old = [
            OldFile(kind: .installer, path: H + "/Downloads/Xcode_26.xip", size: 3.1 * GB, last: now - 240 * 86400),
            OldFile(kind: .installer, path: H + "/Downloads/Docker.dmg", size: 0.6 * GB, last: now - 210 * 86400),
            OldFile(kind: .large, path: H + "/Desktop/Screen Recording 2026-03-02.mov", size: 1.8 * GB, last: now - 260 * 86400),
        ]
        m.oldSelected = [H + "/Downloads/Xcode_26.xip"]
        var dev = DevScan()
        dev.worktrees = [Worktree(repo: H + "/Documents/app", path: H + "/Documents/app/.claude/worktrees/quiz-timer", branch: "quiz-timer",
                                  last: now - 74 * 86400, dirty: 0, merged: true, kb: 1.6 * 1024 * 1024, missing: false),
                         Worktree(repo: H + "/Documents/site", path: H + "/Documents/site/.claude/worktrees/new-pricing", branch: "new-pricing",
                                  last: now - 21 * 86400, dirty: 4, merged: false, kb: 1.9 * 1024 * 1024, missing: false),
                         Worktree(repo: H + "/Documents/site", path: H + "/Documents/site/.claude/worktrees/checkout-fix", branch: "checkout-fix",
                                  last: now - 3600, dirty: 2, merged: false, kb: 1.3 * 1024 * 1024, missing: false, busy: "node")]
        dev.buildFolders = [BuildFolder(path: H + "/Documents/site/node_modules", last: now - 60 * 86400, kb: 820 * 1024),
                            BuildFolder(path: H + "/Documents/site/.claude/worktrees/new-pricing/node_modules", last: now - 21 * 86400, kb: 1.1 * 1024 * 1024, worktree: H + "/Documents/site/.claude/worktrees/new-pricing"),
                            BuildFolder(path: H + "/Documents/site/.claude/worktrees/new-pricing/.next", last: now - 21 * 86400, kb: 640 * 1024, worktree: H + "/Documents/site/.claude/worktrees/new-pricing"),
                            BuildFolder(path: H + "/Documents/site/.claude/worktrees/checkout-fix/node_modules", last: now - 3600, kb: 1.1 * 1024 * 1024, worktree: H + "/Documents/site/.claude/worktrees/checkout-fix")]
        dev.agentDirs = [AgentDir(name: ".codex", kb: 9.2 * 1024 * 1024), AgentDir(name: ".claude", kb: 4.9 * 1024 * 1024)]
        dev.oldSessions = [OldSessions(name: ".claude", dir: H + "/.claude/projects", count: 214, bytes: 380 * MB)]
        dev.launchAgents = [LaunchAgent(file: H + "/Library/LaunchAgents/com.example.helper.plist", label: "com.example.helper",
                                        program: "/Applications/Example.app/Contents/helper", exists: false, pid: "-")]
        m.dev = dev
        m.devSelected = dev.suggestedBuilds
        m.apps = [
            InstalledApp(name: "Zoom", bundle: "us.zoom.xos", source: "App", uninstallName: "Zoom", path: "/Applications/zoom.us.app", size: 612 * MB, lastUsed: now - 210 * 86400),
            InstalledApp(name: "Unity Hub", bundle: "com.unity3d.unityhub", source: "App", uninstallName: "Unity Hub", path: "/Applications/Unity Hub.app", size: 480 * MB, lastUsed: now - 140 * 86400),
            InstalledApp(name: "Figma", bundle: "com.figma.Desktop", source: "App", uninstallName: "Figma", path: "/Applications/Figma.app", size: 302 * MB, lastUsed: 0),
            InstalledApp(name: "Slack", bundle: "com.tinyspeck.slackmacgap", source: "App", uninstallName: "Slack", path: "/Applications/Slack.app", size: 520 * MB, lastUsed: now - 3600),
        ]
        m.tools = [
            Tool(kind: .brew, name: "dotnet", version: "10.0.400", installed: now - 300 * 86400, kb: 669 * 1024, flag: 0, location: ""),
            Tool(kind: .brew, name: "postgresql@14", version: "14.19", installed: now - 500 * 86400, kb: 60 * 1024, flag: 1, location: ""),
            Tool(kind: .brew, name: "mole", version: "1.74.0", installed: now - 86400, kb: 4 * 1024, flag: 0, location: ""),
            Tool(kind: .npm, name: "@google/gemini-cli", version: "0.64.0", installed: now - 20 * 86400, kb: 100 * 1024, flag: 0, location: H + "/.local"),
            Tool(kind: .node, name: "v22.21.0", version: "v22.21.0", installed: now - 100 * 86400, kb: 1778 * 1024, flag: 1, location: ""),
        ]
        m.net = NetCheck(at: Date(), router: 3, dns: 18, internet: 24)
        m.optimize = OptimizeReport.parse("""
        ○ DRY RUN MODE, No files will be modified
        ⚙ System  14/18 GB RAM | 431/494 GB Disk | Uptime 4d
        ◎ Memory is tight · Google Chrome Helper (Renderer) ×51 3.21GB
        Performance diagnosis
          ◎ FontBase Helper has burned 6h CPU over 21h of runtime (~31% sustained)
          ⊙ Sustained for its whole lifetime; if it is not doing real work: kill -TERM 1119
        ➤ Finder Cache Refresh
          ○ QuickLook thumbnails refreshed
          ○ Icon services cache rebuilt
        @@burrow cache_refresh applied
        ➤ App State Cleanup
          ○ Removed 4 old saved state(s)
        @@burrow saved_state_cleanup applied
        ➤ Broken Config Repair
          ○ All preference files valid
        @@burrow fix_broken_configs unchanged
        ➤ Network Cache Refresh
          ○ DNS cache refreshed
        @@burrow network_optimization applied
        ➤ Database Optimization
          ○ No databases found to optimize
        @@burrow sqlite_vacuum unchanged
        ➤ Spotlight Optimization
          ○ Spotlight index already optimal
        @@burrow spotlight_index_optimize unchanged
        ➤ Periodic Maintenance
          ○ Periodic maintenance skipped (not available on this macOS version)
        @@burrow periodic_maintenance unavailable
        ➤ Disk Health
          ○ Disk verify skipped
        @@burrow disk_verify skipped
        ➤ Login Items
          ◎ Broken login item: Alfred 5 (app not found)
          ◎ 1 broken login item(s) · remove via System Settings > General > Login Items
        @@burrow login_items_audit attention
        ➤ Launch Agents Cleanup
          ○ Launch Agents all healthy
        @@burrow launch_agents_cleanup unchanged
        """, at: Date(timeIntervalSince1970: now - 600))
        m.trash = [TrashItem(path: H + "/.Trash/node_modules", size: 1.7 * GB, marker: 1), TrashItem(path: H + "/.Trash/Install Xcode.xip", size: 3.4 * GB, marker: 1)]
        m.routinesOn = ["weekly-clean": true]
        m.when = [:]
        m.history = [
            HistoryEntry(t: now - 2 * 86400, kind: "weekly-clean", freed: 4.1 * GB, how: "scheduled", note: nil, code: nil, log: nil),
            HistoryEntry(t: now - 3 * 86400, kind: "uninstall", freed: 820 * MB, how: "manual", note: "Unity Hub, 7 items", code: nil, log: "x.json"),
        ]
        m.procs = sampleProcesses(home: H)
        m.liveProcesses = false
        m.agentFolders = Dictionary(uniqueKeysWithValues: m.procs!.groups(.agent).map { ($0.id, $0.root.pid == 202 ? "~/Documents/site" : "~/Documents/api") })
        m.startup = sampleStartup(home: H)
        return m
    }

    /// A made-up `sfltool dumpbtm` for Login items: uid 501's records and the all-users (-2) ones.
    nonisolated static let sampleBTM = """
    ========================
     Records for UID -2 : FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE
    ========================

     Items:

     #1:
                     UUID: 00000000-0000-0000-0000-000000000001
                     Name: ollama
           Developer Name: (null)
                     Type: legacy daemon (0x10010)
                    Flags: [ legacy ] (0x1)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 16.com.example.ollama
                      URL: /Library/LaunchDaemons/com.example.ollama.plist
          Executable Path: /opt/homebrew/bin/ollama
               Generation: 3

    ========================
     Records for UID 0 : FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000
    ========================

     Items:

     #1:
                     UUID: 00000000-0000-0000-0000-000000000002
                     Name: Root Only
                     Type: legacy daemon (0x10010)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 16.com.example.rootonly
                      URL: /Library/LaunchDaemons/com.example.rootonly.plist

    ========================
     Records for UID 501 : 11111111-2222-3333-4444-555555555555
    ========================

     Items:

     #1:
                     UUID: 00000000-0000-0000-0000-000000000010
                     Name: Slack
           Developer Name: Slack Technologies
                     Type: app (0x2)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 2.com.tinyspeck.slackmacgap
                      URL: /Applications/Slack.app

     #2:
                     UUID: 00000000-0000-0000-0000-000000000011
                     Name: Spotify
                     Type: app (0x2)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 2.com.spotify.client
                      URL: /Applications/Spotify.app

     #3:
                     UUID: 00000000-0000-0000-0000-000000000012
                     Name: Old Timer
                     Type: app (0x2)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 2.com.example.oldtimer
                      URL: /Users/501/.Trash/Old Timer.app

     #4:
                     UUID: 00000000-0000-0000-0000-000000000013
                     Name: Password Keeper
                     Type: app (0x2)
              Disposition: [disabled, allowed, not notified] (0x2)
               Identifier: 2.com.example.keeper
                      URL: /Applications/Password Keeper.app

     #5:
                     UUID: 00000000-0000-0000-0000-000000000014
                     Name: Keeper Browser Helper
                     Type: login item (0x4)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 4.ABCDE.com.example.keeper.helper
                      URL: Contents/Library/LoginItems/Keeper Browser Helper.app
        Parent Identifier: 2.com.example.keeper

     #6:
                     UUID: 00000000-0000-0000-0000-000000000015
                     Name: KeeperUpdater
                     Type: agent (0x8)
              Disposition: [enabled, disallowed, notified] (0xb)
               Identifier: 8.com.example.keeper.updater
                      URL: Contents/Library/LaunchAgents/com.example.keeper.updater.plist
          Executable Path: Contents/MacOS/KeeperUpdater
                 Last Use: 2026-11-30 09:00:00-06:00
        Parent Identifier: 2.com.example.keeper

     #7:
                     UUID: 00000000-0000-0000-0000-000000000016
                     Name: postgres
                     Type: legacy agent (0x10008)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 8.homebrew.mxcl.postgresql@17
                      URL: /Users/501/Library/LaunchAgents/homebrew.mxcl.postgresql@17.plist
          Executable Path: /opt/homebrew/opt/postgresql@17/bin/postgres

     #8:
                     UUID: 00000000-0000-0000-0000-000000000017
                     Name: bash
                     Type: legacy agent (0x10008)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 8.com.example.daily-report
                      URL: /Users/501/Library/LaunchAgents/com.example.daily-report.plist
          Executable Path: /bin/bash
                 Last Use: 2026-12-04 08:00:00-06:00

     #9:
                     UUID: 00000000-0000-0000-0000-000000000018
                     Name: GoogleUpdater
           Developer Name: Google LLC
                     Type: legacy agent (0x10008)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 8.com.google.keystone.agent
                      URL: /Library/LaunchAgents/com.google.keystone.agent.plist
          Executable Path: /Library/Google/GoogleSoftwareUpdate/GoogleSoftwareUpdate.bundle/Contents/Resources/GoogleSoftwareUpdateAgent.app

     #10:
                     UUID: 00000000-0000-0000-0000-000000000019
                     Name: Password Keeper - background tasks
                     Type: background tasks (0x2000)
              Disposition: [enabled, allowed, notified] (0xb)
               Identifier: 8192.com.example.keeper
                      URL: (null)
        Parent Identifier: 2.com.example.keeper

     #11:
                     UUID: 00000000-0000-0000-0000-000000000020
                     Name: Example Corp
                     Type: developer (0x20)
              Disposition: [disabled, allowed, not notified] (0x2)
               Identifier: Example Corp
                      URL: (null)
      Embedded Item Identifiers:
        #1: 8.com.example.daily-report
    """

    nonisolated static func sampleStartup(home H: String) -> StartupScan {
        let jobs: [String: StartupScan.Job] = [
            H + "/Library/LaunchAgents/homebrew.mxcl.postgresql@17.plist": .init(label: "homebrew.mxcl.postgresql@17", program: "/opt/homebrew/opt/postgresql@17/bin/postgres", restarts: true),
            H + "/Library/LaunchAgents/com.example.daily-report.plist": .init(label: "com.example.daily-report", program: H + "/bin/daily-report.sh"),
            "/Library/LaunchDaemons/com.example.ollama.plist": .init(label: "com.example.ollama", program: "/opt/homebrew/bin/ollama", restarts: true),
        ]
        var s = StartupScan.parse(sampleBTM, uid: 501, home: H, job: { jobs[$0] }, exists: { !$0.contains("/.Trash/") && !$0.contains("daily-report.sh") })
        s.at = Date().addingTimeInterval(-600)
        return s
    }

    /// A made-up process list for the Processes tab.
    static func sampleProcesses(home H: String) -> ProcessSnapshot {
        let t = Date().addingTimeInterval(-3 * 3600)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let st = f.string(from: t)
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Helper (Renderer).app/Contents/MacOS/Helper (Renderer)"
        let cc = H + "/Library/Application Support/Claude/claude-code/2.1.0/x/claude.app/Contents/MacOS/claude"
        let rows: [(Int, Int, Int, Int, Double, String, String)] = [
            (400, 1, 88, 600_000, 31, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", "WindowServer"),
            (410, 1, 0, 900_000, 4, "/usr/libexec/mds_stores", "mds_stores"),
            (100, 1, 501, 300_000, 3, chrome, chrome),
            (101, 100, 501, 2_900_000, 48, helper, helper),
            (110, 1, 501, 140_000, 0, "/Applications/Slack.app/Contents/MacOS/Slack", "Slack"),
            (120, 1, 501, 650_000, 92, "/Applications/Spotify.app/Contents/MacOS/Spotify", "Spotify"),
            (200, 1, 501, 900_000, 3, "/Applications/Claude.app/Contents/MacOS/Claude", "Claude"),
            (201, 200, 501, 700, 0, "/Applications/Claude.app/Contents/Helpers/disclaimer", "disclaimer"),
            (202, 201, 501, 420_000, 6, cc, cc),
            (203, 202, 501, 48_000, 0, "/opt/homebrew/bin/node", "npm exec @sentry/mcp-server@latest"),
            (204, 202, 501, 52_000, 0, "/opt/homebrew/bin/node", "npm exec xcodebuildmcp@latest mcp"),
            (205, 202, 501, 61_000, 0, "/opt/homebrew/bin/node", "npm exec figma-developer-mcp --stdio"),
            (300, 1, 501, 80_000, 1, "/Applications/Ghostty.app/Contents/MacOS/ghostty", "ghostty"),
            (302, 300, 501, 2_000, 0, "/bin/zsh", "-zsh"),
            (303, 302, 501, 210_000, 1, "/opt/homebrew/bin/codex", "codex"),
            (304, 303, 501, 52_000, 0, "/opt/homebrew/bin/node", "npm exec xcodebuildmcp@latest mcp"),
            (310, 300, 501, 2_000, 0, "/bin/zsh", "-zsh"),
            (311, 310, 501, 380_000, 12, "/opt/homebrew/bin/node", "node \(H)/site/node_modules/.bin/next dev"),
            (500, 1, 501, 48_000, 0, "/opt/homebrew/bin/node", "npm exec figma-developer-mcp --stdio"),
            (501, 500, 501, 160_000, 0, "/opt/homebrew/bin/node", "node \(H)/.npm/_npx/2/node_modules/.bin/figma-developer-mcp --stdio"),
            (502, 1, 501, 90_000, 0, "/opt/homebrew/bin/node", "node \(H)/.npm/_npx/3/node_modules/.bin/playwright-mcp"),
            (600, 1, 501, 30_000, 0, "/opt/homebrew/opt/postgresql@17/bin/postgres", "postgres -D /opt/homebrew/var/postgresql@17"),
            (610, 1, 501, 1_100_000, 0, "/opt/homebrew/bin/ollama", "ollama serve"),
        ]
        let list = rows.map { "\($0.0) \($0.1) \($0.2) \($0.3) \($0.4) \(st) \($0.6)" }.joined(separator: "\n")
        let comm = rows.map { "\($0.0) \($0.5)" }.joined(separator: "\n")
        return ProcessSnapshot.parse(list: list, comm: comm, launchd: "600\t0\thomebrew.mxcl.postgresql@17\n",
                                     footprint: [110: 2.1 * 1024 * 1024 * 1024], me: 501, selfPid: 1, home: H)
    }
}
