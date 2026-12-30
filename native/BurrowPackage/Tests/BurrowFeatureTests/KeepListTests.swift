import XCTest
@testable import BurrowFeature

/// What must hold before anything is deleted for good. Mole is never run here: a stand-in command
/// copies the whitelist it would have seen.
@MainActor final class KeepListTests: XCTestCase {
    let h = NSHomeDirectory()
    var d: URL!
    var seen: URL { d.appendingPathComponent("seen") }

    override func setUp() async throws {
        d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-keep-\(UUID().uuidString)")
        Paths.supportOverride = d.appendingPathComponent("support"); Paths.moleConfigOverride = d.appendingPathComponent("mole")
        try FileManager.default.createDirectory(at: Paths.moleConfig, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        chmod(Paths.moleConfig.path, 0o755)
        Paths.supportOverride = nil; Paths.moleConfigOverride = nil
        try? FileManager.default.removeItem(at: d)
    }

    func clean(keep: [String] = []) async throws -> Shell.Result {
        try await Mole.clean(Approved(Plan(kind: "clean", title: "", body: "", commands: ["cp \(Shell.quote(Paths.whitelist.path)) \(Shell.quote(seen.path))"], confirm: "")),
                             keep: keep, emptyTrash: false).result
    }

    func assertRefused(keep: [String] = [], _ says: String, line: UInt = #line) async {
        do { _ = try await clean(keep: keep); XCTFail("Mole was started", line: line) }
        catch { XCTAssertTrue(error.localizedDescription.contains(says), error.localizedDescription, line: line) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen.path), "Mole was started", line: line)
    }

    func testStopsWhenTheKeepListCannotBeSaved() async throws {
        try Data("/mine\n".utf8).write(to: Paths.whitelist)
        chmod(Paths.moleConfig.path, 0o555)
        await assertRefused("couldn't save the list of what to keep")
        chmod(Paths.moleConfig.path, 0o755)
        XCTAssertEqual(try Data(contentsOf: Paths.whitelist), Data("/mine\n".utf8))
        let r = try await clean()
        XCTAssertTrue(r.ok, "and it works again afterwards")
    }

    func testStopsWhenYourListCannotBeRead() async throws {
        try Data("/mine\n".utf8).write(to: Paths.whitelist)
        chmod(Paths.whitelist.path, 0)
        await assertRefused("couldn't read Mole's keep list")
        XCTAssertThrowsError(try Mole.keepForever(["/x"]))
        chmod(Paths.whitelist.path, 0o644)
        XCTAssertEqual(try Data(contentsOf: Paths.whitelist), Data("/mine\n".utf8))
    }

    func testYourListComesBackByteForByte() async throws {
        let mine = Data("/mine/caf".utf8) + Data([0xE9]) + Data("\n/other".utf8)   // Latin-1, not UTF-8
        try mine.write(to: Paths.whitelist)
        let r = try await clean(keep: ["\(h)/Library/Caches/x"])
        XCTAssertTrue(r.ok)
        XCTAssertEqual(try Data(contentsOf: Paths.whitelist), mine)
        XCTAssertFalse(Mole.whitelistNeedsRestoring)
        let saw = try Data(contentsOf: seen)
        XCTAssertTrue(saw.starts(with: mine + Data([10])))
        let lines = Set(String(decoding: saw, as: UTF8.self).split(separator: "\n").map(String.init))
        for p in ["Library/Caches/x", ".Trash", "Library/Mail", "Library/Mail Downloads", "Library/Messages/*", "Library/CloudStorage/*", ".ssh"] {
            XCTAssertTrue(lines.contains("\(h)/\(p)"), p)
        }
    }

    func testNoListBeforeMeansNoneAfter() async throws {
        let r = try await clean()
        XCTAssertTrue(r.ok)
        XCTAssertTrue(String(decoding: try Data(contentsOf: seen), as: UTF8.self).contains(".ollama/models"), "Mole's own defaults still apply")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Paths.whitelist.path))
    }

    func testALinkedListStaysALink() async throws {
        let real = d.appendingPathComponent("dotfiles-whitelist")
        try Data("/mine\n".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: Paths.whitelist, withDestinationURL: real)
        let r = try await clean()
        XCTAssertTrue(r.ok)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: Paths.whitelist.path), real.path)
        XCTAssertEqual(try Data(contentsOf: real), Data("/mine\n".utf8))
    }

    func testStopsForANameMoleWouldIgnore() async {
        await assertRefused(keep: ["\(h)/Library/Caches/a..b"], "can't keep")
        await assertRefused(keep: ["\(h)/Library/Caches/a\nb"], "can't keep")
    }

    func testPutsTheListBackAfterACrash() throws {
        let fm = FileManager.default
        func crash(_ journal: [String: Any], now: String?) throws -> String? {
            try JSONSerialization.data(withJSONObject: journal).write(to: Paths.whitelistJournal)
            if let now { try Data(now.utf8).write(to: Paths.whitelist) } else { try? fm.removeItem(at: Paths.whitelist) }
            Mole.restoreWhitelistIfInterrupted()
            XCTAssertFalse(fm.fileExists(atPath: Paths.whitelistJournal.path))
            return try? String(contentsOf: Paths.whitelist, encoding: .utf8)
        }
        let temporary = "/mine\n\(Mole.thisRunOnly)\n/kept\n"
        XCTAssertEqual(try crash(["had": true, "data": Data("/mine\n".utf8).base64EncodedString()], now: temporary), "/mine\n")
        XCTAssertEqual(try crash(["had": true, "orig": "/mine\n"], now: temporary), "/mine\n", "as Burrow 0.3.0 wrote it")
        XCTAssertNil(try crash(["had": false, "orig": ""], now: temporary))
        XCTAssertEqual(try crash(["had": true, "orig": "/old\n"], now: "/edited since\n"), "/edited since\n")
        // The weekly clean's copies.
        try Data("/mine\n".utf8).write(to: Paths.weeklyBackup); try Data(temporary.utf8).write(to: Paths.whitelist)
        Mole.restoreWhitelistIfInterrupted()
        XCTAssertEqual(try String(contentsOf: Paths.whitelist, encoding: .utf8), "/mine\n")
        // …as 0.3.0's left them: no mark, but exactly its lines after yours.
        let old = "/mine\n\(h)/.Trash\n\(h)/.Trash/*\n\(h)/Library/CloudStorage\n\(h)/Library/CloudStorage/*\n\(h)/Library/Mobile Documents*\n"
        for (now, after) in [(old, "/mine\n"), (old + "/added since\n", old + "/added since\n")] {
            try Data("/mine\n".utf8).write(to: Paths.weeklyBackup); try Data(now.utf8).write(to: Paths.whitelist)
            Mole.restoreWhitelistIfInterrupted()
            XCTAssertEqual(try String(contentsOf: Paths.whitelist, encoding: .utf8), after)
            XCTAssertFalse(fm.fileExists(atPath: Paths.weeklyBackup.path))
        }
        XCTAssertTrue(fm.fileExists(atPath: Paths.weeklyBackup.path + ".old"), "the copy isn't thrown away")
        try Data("none".utf8).write(to: Paths.weeklyHadNone); try Data(temporary.utf8).write(to: Paths.whitelist)
        Mole.restoreWhitelistIfInterrupted()
        XCTAssertFalse(fm.fileExists(atPath: Paths.whitelist.path))
        XCTAssertFalse(fm.fileExists(atPath: Paths.weeklyHadNone.path))
    }

    func testADamagedCopyStopsTheClean() async throws {
        try Data("{\"had\":true}".utf8).write(to: Paths.whitelistJournal)
        try Data("/mine\n\(Mole.thisRunOnly)\n".utf8).write(to: Paths.whitelist)
        await assertRefused("damaged")
        XCTAssertTrue(Mole.whitelistNeedsRestoring)
    }

    func testTheAppAndTheWeeklyCleanTakeTurns() async throws {
        let lockf = "/usr/bin/lockf -k -s -t 0 \(Shell.quote(Paths.cleanLock.path)) "
        let mine = try CleanLock.take()
        let weekly = await Shell.sh(lockf + "true")
        XCTAssertEqual(weekly.code, 75, "the weekly clean waits for the app")
        mine.release()
        let free = await Shell.sh(lockf + "true")
        XCTAssertTrue(free.ok)
        let ready = d.appendingPathComponent("ready")
        let holder = Task { await Shell.sh(lockf + "/bin/bash -c \(Shell.quote("touch '\(ready.path)'; sleep 3"))") }
        while !FileManager.default.fileExists(atPath: ready.path) { try await Task.sleep(for: .milliseconds(20)) }
        await assertRefused("Another clean is running")
        _ = await holder.value
    }

    func testARefusedCleanChangesNothingOnScreen() async throws {
        let m = BurrowModel(), a = "\(h)/Library/Caches/burrow-a", b = "\(h)/Library/Caches/burrow-b"
        m.scan = CleanScan.parse("=== Caches ===\n\(a)  # 10MB\n\(b)  # 5MB\n")
        m.scanFresh = true
        m.excluded = [b]
        m.cleaner = { _, _, _ in throw Mole.Refusal(why: "Disk full.") }
        let run = Task { await m.runClean() }
        while m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(5)) }
        m.answer(true)
        await run.value
        XCTAssertEqual(m.toast, "Nothing was cleaned. Disk full.")
        XCTAssertEqual(m.excluded, [b])
        XCTAssertNotNil(m.scan)
        XCTAssertNil(m.busy)
        XCTAssertTrue(History.load().isEmpty)
    }

    // MARK: The check before a clean

    func testAnOldOrFailedCheckIsNotTrusted() async throws {
        try Data("=== Caches ===\n/old  # 1MB\n".utf8).write(to: Paths.cleanList)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: Paths.cleanList.path)
        for (command, says) in [("true", "didn't write its list"), ("echo boom; exit 3", "(3). boom")] {
            do { _ = try await Mole.dryRun(command: command) { _ in }; XCTFail(command) }
            catch { XCTAssertTrue(error.localizedDescription.contains(says), error.localizedDescription) }
        }
        let s = try await Mole.dryRun(command: "printf '=== Caches ===\\n/new  # 1MB\\n' > \(Shell.quote(Paths.cleanList.path)); echo '  ○ npm cache · would clean'") { _ in }
        XCTAssertEqual(s.categories.first?.items.first?.path, "/new")
        XCTAssertEqual(s.steps?.map(\.name), ["npm cache"])
    }

    func testAFailedCheckKeepsTheListButNotTheButton() async throws {
        let m = BurrowModel()
        m.scan = CleanScan.parse("=== Caches ===\n/x  # 1MB\n")
        m.scanFresh = true
        m.checker = { _ in throw Mole.Refusal(why: "Mole's check stopped.") }
        m.scanClean()
        while m.scanProgress != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(m.cleanReady)
        XCTAssertEqual(m.scan?.categories.count, 1)
        XCTAssertTrue(m.toast?.contains("Mole's check stopped") ?? false)
    }

    // MARK: What a clean also runs

    func testFindsTheStepsMoleLeavesOutOfItsList() {
        // Mole 1.78's own output on a Mac with Docker, then the wordings in its brew.sh and dev.sh.
        let steps = CleanStep.parse("""
        ➤ Developer tools
          ○ npm cache · would clean
          ○ npm cache directory · 3 items, 583.8MB dry
          ○ Docker build cache and dangling images · would prune, build cache unused for 7 days
          ○ uv cache · would skip (whitelist)
          ○ Trash · would empty, 1 item
          ⊙ Homebrew unused dependencies · imath · remove with brew autoremove
          ○ Homebrew cleanup · would free 1.2GB
            git 2.51.0 · 60MB
          ○ Google Chrome Service Worker, would clean 12MB, 2 protected
        """)
        XCTAssertEqual(steps.map(\.name), ["npm cache", "Docker build cache and dangling images", "Homebrew cleanup", "Google Chrome Service Worker"])
        XCTAssertEqual(CleanStep.parse("  ○ Homebrew cleanup · 3 items").first?.what, "3 items")
        XCTAssertEqual(CleanStep.parse("  ○ Homebrew · would cleanup").first?.keepPath, "\(h)/Library/Caches/Homebrew")
    }

    func testAnUntickedStepIsKeptShownAndRemembered() async throws {
        let m = BurrowModel(), docker = "\(h)/Library/Containers/com.docker.docker/Data"
        var s = CleanScan.parse("=== Caches ===\n\(h)/Library/Caches/burrow-a  # 10MB\n")
        s.steps = [CleanStep(name: "npm cache", what: "would clean"), CleanStep(name: "Docker build cache and dangling images", what: "would prune")]
        m.scan = s; m.scanFresh = true
        m.toggle(path: docker)
        XCTAssertEqual(m.exclusions(for: s, keeping: m.excluded), [docker], "still unticked after a new check")
        let kept = Counter2()
        m.cleaner = { _, keep, _ in await kept.set(keep); throw Mole.Refusal(why: "") }
        let run = Task { await m.runClean() }
        while m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(5)) }
        let plan = try XCTUnwrap(m.pendingPlan)
        XCTAssertTrue(plan.body.contains("npm cache"))
        XCTAssertFalse(plan.body.contains("Docker"))
        XCTAssertEqual(plan.paths.map(\.path), ["\(h)/Library/Caches/burrow-a"])
        m.answer(true)
        await run.value
        let value = await kept.value
        XCTAssertEqual(value, [docker])
    }

    func testAListSavedByAnEarlierBurrowStillLoads() throws {
        let s = try JSONDecoder().decode(CleanScan.self, from: Data(#"{"categories":[],"at":0}"#.utf8))
        XCTAssertNil(s.steps)
    }
}

private actor Counter2 { var value: [String] = []; func set(_ v: [String]) { value = v } }

/// weekly-clean.sh in a throwaway home, with stand-ins for mo and osascript.
final class WeeklyCleanTests: XCTestCase {
    var home: URL!
    var support: URL { home.appendingPathComponent("Library/Application Support/Burrow") }
    var whitelist: URL { home.appendingPathComponent(".config/mole/whitelist") }
    var seen: URL { home.appendingPathComponent("seen") }
    var history: String { (try? String(contentsOf: support.appendingPathComponent("history.jsonl"), encoding: .utf8)) ?? "" }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-weekly-\(UUID().uuidString)")
        let bin = home.appendingPathComponent("bin")
        for f in [bin, support, whitelist.deletingLastPathComponent()] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
        try stub("mo", "cp \"$HOME/.config/mole/whitelist\" \"$HOME/seen\"")
        try stub("osascript", "true")
        // The script sets its own PATH, so the stand-ins go in front of it there.
        let source = try String(contentsOf: Paths.scripts.appendingPathComponent("weekly-clean.sh"), encoding: .utf8)
        let faked = source.replacingOccurrences(of: "export PATH=\"", with: "export PATH=\"\(bin.path):")
        try XCTSkipIf(faked == source, "never run the real Mole")
        try faked.write(to: home.appendingPathComponent("weekly.sh"), atomically: true, encoding: .utf8)
    }

    override func tearDown() { chmod(whitelist.deletingLastPathComponent().path, 0o755); try? FileManager.default.removeItem(at: home) }

    func stub(_ name: String, _ body: String) throws {
        let f = home.appendingPathComponent("bin/\(name)")
        try "#!/bin/bash\n\(body)\n".write(to: f, atomically: true, encoding: .utf8)
        chmod(f.path, 0o755)
    }

    func weekly() async -> Shell.Result { await Shell.sh("HOME=\(Shell.quote(home.path)) /bin/bash \(Shell.quote(home.appendingPathComponent("weekly.sh").path))", timeout: 30) }

    func testKeepsEveryPlaceTheAppKeeps() async throws {
        let mine = Data("/mine/caf".utf8) + Data([0xE9])
        try mine.write(to: whitelist)
        let r = await weekly()
        XCTAssertTrue(r.ok, r.tail)
        XCTAssertEqual(try Data(contentsOf: whitelist), mine)
        let lines = Set(String(decoding: try Data(contentsOf: seen), as: UTF8.self).split(separator: "\n").map(String.init))
        for p in Guard.whitelistPatterns(home: home.path) + ["\(home.path)/.Trash", "\(home.path)/.Trash/*"] { XCTAssertTrue(lines.contains(p), "weekly-clean.sh doesn't keep \(p)") }
        XCTAssertTrue(history.contains(#""code":0"#), history)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).filter { $0.hasPrefix("whitelist") }, [])
    }

    func testCleansNothingWhenTheListCannotBeSaved() async throws {
        try Data("/mine\n".utf8).write(to: whitelist)
        chmod(whitelist.deletingLastPathComponent().path, 0o555)
        let r = await weekly()
        XCTAssertFalse(r.ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen.path), "Mole was started")
        XCTAssertEqual(try String(contentsOf: whitelist, encoding: .utf8), "/mine\n")
        XCTAssertTrue(history.contains("Could not save the keep list"), history)
    }

    func testPutsTheListBackAfterBeingKilled() async throws {
        for mine in ["/mine\n", nil] {
            if let mine { try Data(mine.utf8).write(to: whitelist) } else { try? FileManager.default.removeItem(at: whitelist) }
            try stub("mo", "kill -9 $PPID")
            _ = await weekly()
            XCTAssertTrue(try String(contentsOf: whitelist, encoding: .utf8).contains(Mole.thisRunOnly), "killed mid-clean")
            try stub("mo", "cp \"$HOME/.config/mole/whitelist\" \"$HOME/seen\"")
            let r = await weekly()
            XCTAssertTrue(r.ok, r.tail)
            XCTAssertEqual(try? String(contentsOf: whitelist, encoding: .utf8), mine)
            let marks = String(decoding: try Data(contentsOf: seen), as: UTF8.self).components(separatedBy: Mole.thisRunOnly).count - 1
            XCTAssertEqual(marks, 1, "it started from your list, not the leftover one")
        }
    }

    func testRecoversWhatBurrow030Left() async throws {
        let h = home.path, bak = support.appendingPathComponent("whitelist.weekly.bak")
        let old = "/mine\n\(h)/.Trash\n\(h)/.Trash/*\n\(h)/Library/CloudStorage\n\(h)/Library/CloudStorage/*\n\(h)/Library/Mobile Documents*\n"
        for (now, after) in [(old, "/mine\n"), ("/edited\n", "/edited\n")] {
            try Data("/mine\n".utf8).write(to: bak); try Data(now.utf8).write(to: whitelist)
            let r = await weekly()
            XCTAssertTrue(r.ok, r.tail)
            XCTAssertEqual(try String(contentsOf: whitelist, encoding: .utf8), after)
        }
        XCTAssertEqual(try String(contentsOf: bak.appendingPathExtension("old"), encoding: .utf8), "/mine\n")
    }

    func testRoutinesRunFromInsideTheApp() throws {
        let r = Routine.all[0], data = try XCTUnwrap(Scheduler.plist(for: r, when: r.defaultWhen))
        let o = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let script = try XCTUnwrap((o["ProgramArguments"] as? [String])?.last)
        XCTAssertTrue(script.hasPrefix(Bundle(for: BurrowModel.self).bundlePath) || script.contains(".bundle/"), script)
        XCTAssertTrue(FileManager.default.fileExists(atPath: script))
        XCTAssertFalse(script.contains("Application Support"))
        XCTAssertTrue(Scheduler.same(data, data))
        XCTAssertFalse(Scheduler.same(data, Scheduler.plist(for: Routine.all[1], when: r.defaultWhen)))
        XCTAssertFalse(Scheduler.same(data, nil))
        // A routine turned on by Burrow 0.3.0 runs the old copy, so it counts as changed and is reloaded at launch.
        var old = o
        old["ProgramArguments"] = ["/bin/bash", Paths.appSupport.appendingPathComponent("scripts/\(r.id).sh").path]
        XCTAssertFalse(Scheduler.same(data, try PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0)))
        for f in try FileManager.default.contentsOfDirectory(at: Paths.scripts, includingPropertiesForKeys: nil) {
            XCTAssertFalse(try String(contentsOf: f, encoding: .utf8).contains("$D/scripts"), f.lastPathComponent)
        }
    }
}

/// Schedules, with a stand-in for launchctl: these never touch the real ones.
final class ScheduleReloadTests: XCTestCase {
    var d: URL!
    override func setUpWithError() throws {
        d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-launchd-\(UUID().uuidString)")
        Paths.launchAgentsOverride = d.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: Paths.launchAgents, withIntermediateDirectories: true)
        // "loaded" is what launchd has; while "broken" exists, nothing can be loaded.
        let fake = d.appendingPathComponent("launchctl")
        try """
        #!/bin/bash
        cd "$(dirname "$0")"; echo "$1" >> calls
        case "$1" in
          print) [ -f loaded ] && cat loaded;;
          bootout) rm -f loaded;;
          bootstrap) [ -f broken ] && { echo "Bootstrap failed: 5"; exit 5; }; echo "state = waiting" > loaded;;
        esac
        """.write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        Scheduler.launchctl = Shell.quote(fake.path)
    }
    override func tearDown() { Scheduler.launchctl = "launchctl"; Paths.launchAgentsOverride = nil; try? FileManager.default.removeItem(at: d) }

    func exists(_ n: String) -> Bool { FileManager.default.fileExists(atPath: d.appendingPathComponent(n).path) }

    func testAFailedReloadIsTriedAgain() async throws {
        let r = Routine.all[0], new = try XCTUnwrap(Scheduler.plist(for: r, when: r.defaultWhen))
        try XCTUnwrap(Scheduler.plist(for: r, when: When(kind: .weekly, weekday: 3, day: 1, hour: 5, minute: 0))).write(to: r.plistURL)
        try Data().write(to: d.appendingPathComponent("broken")); try Data("state = waiting".utf8).write(to: d.appendingPathComponent("loaded"))
        for _ in 0..<2 {
            let failed = await Scheduler.refresh([:])
            XCTAssertEqual(failed.unloaded.map(\.id), [r.id], "reported, and tried again although the file is already the new one")
            XCTAssertTrue(Scheduler.same(new, try Data(contentsOf: r.plistURL)))
        }
        try FileManager.default.removeItem(at: d.appendingPathComponent("broken"))
        let fixed = await Scheduler.refresh([:])
        XCTAssertTrue(fixed.unloaded.isEmpty && fixed.outdated.isEmpty)
        XCTAssertTrue(exists("loaded"))
        try FileManager.default.removeItem(at: d.appendingPathComponent("calls"))
        _ = await Scheduler.refresh([:])
        XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("calls"), encoding: .utf8), "print\n", "a loaded one is left alone")
    }

    @MainActor func testSaysWhenTheOldVersionStillRuns() async throws {
        let r = Routine.all[0]
        try XCTUnwrap(Scheduler.plist(for: r, when: When(kind: .weekly, weekday: 3, day: 1, hour: 5, minute: 0))).write(to: r.plistURL)
        try Data("state = waiting".utf8).write(to: d.appendingPathComponent("loaded"))
        chmod(Paths.launchAgents.path, 0o555)
        defer { chmod(Paths.launchAgents.path, 0o755) }
        let old = await Scheduler.refresh([:])
        XCTAssertEqual(old.outdated.map(\.id), [r.id])
        XCTAssertTrue(old.unloaded.isEmpty && exists("loaded"))
        XCTAssertTrue(BurrowModel.warning(unloaded: old.unloaded, outdated: old.outdated)?.contains("older version still runs") ?? false)
        try FileManager.default.removeItem(at: d.appendingPathComponent("loaded"))
        let off = await Scheduler.refresh([:])
        XCTAssertEqual(off.unloaded.map(\.id), [r.id], "nothing runs, so it isn't shown as on")
        XCTAssertTrue(off.outdated.isEmpty)
        XCTAssertNil(BurrowModel.warning(unloaded: [], outdated: []))
    }

    func testARunningRoutineIsLeftAlone() async throws {
        let r = Routine.all[0], old = try XCTUnwrap(Scheduler.plist(for: r, when: When(kind: .weekly, weekday: 3, day: 1, hour: 5, minute: 0)))
        try old.write(to: r.plistURL)
        try Data("\tpid = 42\n".utf8).write(to: d.appendingPathComponent("loaded"))
        let failed = await Scheduler.refresh([:])
        XCTAssertTrue(failed.unloaded.isEmpty && failed.outdated.isEmpty)
        XCTAssertTrue(Scheduler.same(old, try Data(contentsOf: r.plistURL)))
        do { try await Scheduler.turnOff(r); XCTFail("stopped a running clean") } catch {}
        XCTAssertTrue(r.isOn && exists("loaded"))
    }
}

@MainActor final class WorktreeCommitTests: XCTestCase {
    var home: URL!
    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-commits-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        Paths.supportOverride = home.appendingPathComponent("support")
        try await sh("""
        git init -q -b main repo; cd repo; git config user.email t@example.com; git config user.name T
        echo 1 > a; git add a; git commit -qm one
        git worktree add -q --detach ../loose; git worktree add -q -b side ../side; git worktree add -q -b away ../away
        (cd ../loose; echo 2 > a; git commit -qam "only here"); mv ../away ../away-for-now
        """)
    }
    override func tearDown() async throws { Paths.supportOverride = nil; try? FileManager.default.removeItem(at: home) }

    @discardableResult func sh(_ s: String) async throws -> String {
        let r = await Shell.sh("set -e; cd \(Shell.quote(home.path)); \(s)")
        XCTAssertTrue(r.ok, r.tail)
        return r.stdout
    }

    func path(_ n: String) -> String { home.appendingPathComponent(n).path }

    func testCommitsOnNoBranchKeepTheWorktree() async throws {
        let loose = await Scanners.worktreeGitRefusal(path("loose"))
        XCTAssertTrue(loose?.contains("on no branch") ?? false, loose ?? "nil")
        let side = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertNil(side)
        try await sh("cd loose; git tag keep-me")
        let tagged = await Scanners.worktreeGitRefusal(path("loose"))
        XCTAssertNil(tagged)
        try await sh("echo 3 > side/new")
        let dirty = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertTrue(dirty?.contains("uncommitted") ?? false)
        try await sh("git -C repo config status.showUntrackedFiles no")
        let hidden = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertTrue(hidden?.contains("uncommitted") ?? false, "even when git is set to hide new files")
        try await sh("rm side/new; git -C repo worktree lock ../side")
        let locked = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertTrue(locked?.contains("locked") ?? false, locked ?? "nil")
        try await sh("echo broken > side/.git")
        let broken = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertTrue(broken?.contains("git couldn't check") ?? false, broken ?? "nil")
    }

    func testIgnoresARepositoryNamedInTheEnvironment() async throws {
        try await sh("echo 3 > side/new")
        setenv("GIT_DIR", path("repo/.git"), 1); setenv("GIT_WORK_TREE", path("repo"), 1)
        defer { unsetenv("GIT_DIR"); unsetenv("GIT_WORK_TREE") }
        let dirty = await Scanners.worktreeGitRefusal(path("side"))
        XCTAssertTrue(dirty?.contains("uncommitted") ?? false, "answered for the other repository: \(dirty ?? "nil")")
        let top = try await sh("cd side; git rev-parse --show-toplevel")
        XCTAssertTrue(top.hasSuffix(path("side") + "\n"), top)   // git spells /var as /private/var
    }

    func testRemovingOneForgetsOnlyThatOne() async throws {
        let old = ActionRunner.mover
        ActionRunner.mover = { try FileManager.default.removeItem(at: $0) }
        defer { ActionRunner.mover = old }
        let m = BurrowModel()
        m.workingFolders = { [("/", "Burrow")] }
        let script = Paths.scripts.appendingPathComponent("devscan.sh").path
        try await sh("mkdir Projects; mv repo Projects/repo; cd Projects/repo; git worktree repair ../../loose ../../side")
        m.dev = DevScan.parse(try await sh("HOME=\(Shell.quote(home.path)) /bin/bash \(Shell.quote(script))"))
        let loose = try XCTUnwrap(m.dev?.worktrees.first { $0.path.hasSuffix("/loose") })
        await m.removeWorktree(loose)
        XCTAssertNil(m.pendingPlan, "not even asked")
        XCTAssertTrue(FileManager.default.fileExists(atPath: loose.path))
        let side = try XCTUnwrap(m.dev?.worktrees.first { $0.path.hasSuffix("/side") })
        let run = Task { await m.removeWorktree(side) }
        for _ in 0..<500 where m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(m.pendingPlan, m.toast ?? "")
        m.answer(true)
        await run.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: side.path))
        let list = try await sh("cd Projects/repo; git worktree list --porcelain; git branch")
        XCTAssertFalse(list.contains("worktree \(side.path)\n"), list)
        XCTAssertTrue(list.contains(path("away")), "a worktree whose folder is away for now is still known")
        XCTAssertTrue(list.contains("side"), "the branch stays")
    }
}
