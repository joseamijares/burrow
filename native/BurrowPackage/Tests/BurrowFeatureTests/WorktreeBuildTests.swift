import XCTest
@testable import BurrowFeature

/// Build folders inside git worktrees, on throwaway repositories in the temp folder.
@MainActor
final class WorktreeBuildTests: XCTestCase {
    var home: URL!
    var repo: URL { home.appendingPathComponent("Projects/site") }
    func tree(_ name: String) -> URL { home.appendingPathComponent("elsewhere/\(name)") }

    override func setUp() async throws {
        // git and lsof report the real path, so start from it (/private/var, not /var).
        let tmp = realpath(FileManager.default.temporaryDirectory.path, nil)!
        defer { free(tmp) }
        home = URL(fileURLWithPath: String(cString: tmp)).appendingPathComponent("burrow-trees-\(UUID().uuidString)")
        Paths.supportOverride = home.appendingPathComponent("support")
        Paths.trashOverride = home.appendingPathComponent("bin")
        ActionRunner.mover = { try FileManager.default.removeItem(at: $0) }   // keep the real Trash clean
        try await sh("""
        mkdir -p Projects/site elsewhere && cd Projects/site && git init -q . && git config user.email t@example.com && git config user.name T
        printf 'node_modules\\n.next/\\ntarget\\n' > .gitignore && echo 1 > app.js && mkdir build && echo kept > build/icon.txt
        git add -A && git commit -qm one
        for n in old busy; do
          git worktree add -q -b $n ../../elsewhere/$n
          mkdir -p ../../elsewhere/$n/node_modules/a ../../elsewhere/$n/packages/one/two/.next
          dd if=/dev/zero of=../../elsewhere/$n/node_modules/a/big bs=1m count=12 2>/dev/null
          dd if=/dev/zero of=../../elsewhere/$n/packages/one/two/.next/big bs=1m count=11 2>/dev/null
          dd if=/dev/zero of=../../elsewhere/$n/build/big bs=1m count=11 2>/dev/null
        done
        echo 2 >> ../../elsewhere/old/app.js; echo new > ../../elsewhere/old/new.js
        """)
    }

    override func tearDown() async throws { Paths.supportOverride = nil; Paths.trashOverride = nil; try? FileManager.default.removeItem(at: home) }

    @discardableResult func sh(_ s: String) async throws -> String {
        let r = await Shell.sh("set -e; cd \(Shell.quote(home.deletingLastPathComponent().path)); mkdir -p \(home.lastPathComponent); cd \(home.lastPathComponent); \(s)")
        XCTAssertTrue(r.ok, r.tail)
        return r.stdout
    }

    func scan() async throws -> DevScan {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/BurrowFeature/Scripts/devscan.sh").standardized
        return DevScan.parse(try await sh("HOME=\(Shell.quote(home.path)) /bin/bash \(Shell.quote(script.path))"))
    }

    /// A program working in the "busy" worktree until the test ends.
    func occupy() throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["60"]
        p.currentDirectoryURL = tree("busy").appendingPathComponent("packages")
        try p.run()
        return p
    }

    func testFindsIgnoredBuildFoldersAndNothingTracked() async throws {
        let p = try occupy()
        defer { p.terminate() }
        let d = try await scan()
        XCTAssertEqual(d.worktrees.count, 2)
        let old = try XCTUnwrap(d.worktreeBuilds.first { $0.worktree.branch == "old" })
        XCTAssertEqual(old.paths, [tree("old").path + "/node_modules", tree("old").path + "/packages/one/two/.next"], "build/ holds a tracked file")
        XCTAssertEqual(old.names, "node_modules, packages/one/two/.next")
        XCTAssertNil(old.worktree.busy)
        XCTAssertEqual(old.worktree.dirty, 3)
        XCTAssertEqual(d.worktrees.first { $0.branch == "busy" }?.busy, "sleep")
        XCTAssertTrue(d.suggestedBuilds.isEmpty, "used today")
        XCTAssertTrue(d.projectBuilds.isEmpty)
    }

    func testMovesOnlyBuildFoldersAndSkipsAWorktreeInUse() async throws {
        let model = BurrowModel()
        model.dev = try await scan()   // before anything runs in "busy"
        model.devSelected = Set(model.dev!.buildFolders.map(\.path))
        let before = try await sh("git -C elsewhere/old status --porcelain; git -C Projects/site branch")
        let p = try occupy()
        defer { p.terminate() }
        let run = Task { await model.trashDev() }
        try await answer(model)
        await run.value

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: tree("old").path + "/node_modules"))
        XCTAssertFalse(fm.fileExists(atPath: tree("old").path + "/packages/one/two/.next"))
        XCTAssertTrue(fm.fileExists(atPath: tree("old").path + "/build/icon.txt"))
        XCTAssertTrue(fm.fileExists(atPath: tree("busy").path + "/node_modules/a/big"), "a program was working there")
        let after = try await sh("git -C elsewhere/old status --porcelain; git -C Projects/site branch")
        XCTAssertEqual(after, before, "the branch and uncommitted changes stay")
        XCTAssertEqual(model.dev?.worktreeBuilds.map(\.worktree.branch), ["busy"])
        XCTAssertTrue(model.toast?.contains("sleep is working in the worktree") ?? false, model.toast ?? "")
    }

    func testAsksWhatIsRunningBeforeEachFolder() async throws {
        let model = BurrowModel()
        model.dev = try await scan()
        model.devSelected = Set(model.dev!.buildFolders.filter { $0.worktree == tree("old").path }.map(\.path))
        XCTAssertEqual(model.devSelected.count, 2)
        let asked = Counter(), folder = tree("old").path
        model.workingFolders = { await asked.next() == 1 ? [("/", "Burrow")] : [(folder, "node")] }   // starts after the first one
        let run = Task { await model.trashDev() }
        try await answer(model)
        await run.value
        XCTAssertEqual(model.dev?.buildFolders.filter { $0.worktree == folder }.count, 1)
        XCTAssertTrue(model.toast?.contains("node is working in the worktree") ?? false, model.toast ?? "")
    }

    func testAWorktreeStaysWhenNobodyCanTellWhatIsRunning() async throws {
        try await sh("cd elsewhere/old && git checkout -q . && rm -rf new.js build/big && git status --porcelain > ../../left && test ! -s ../../left")
        let model = BurrowModel()
        model.dev = try await scan()
        let w = try XCTUnwrap(model.dev?.worktrees.first { $0.branch == "old" })
        model.workingFolders = { nil }
        await model.removeWorktree(w)
        XCTAssertNil(model.pendingPlan)
        XCTAssertTrue(model.toast?.contains("couldn't check what is running") ?? false, model.toast ?? "")
        // Fine when asked, and a program started while the question was open.
        let asked = Counter()
        model.workingFolders = { await asked.next() == 1 ? [("/", "Burrow")] : [(w.path, "node")] }
        let run = Task { await model.removeWorktree(w) }
        try await answer(model)
        await run.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: w.path + "/app.js"))
        XCTAssertEqual(model.dev?.worktrees.count, 2)

        XCTAssertEqual(Scanners.parseWorking(.init(code: 1, stdout: "p1\ncnode\nn/a\n", stderr: ""))?.count, 1)
        XCTAssertNil(Scanners.parseWorking(.init(code: 0, stdout: "p1\ncnode\nn/a\n", stderr: "", timedOut: true)), "only part of the list")
        XCTAssertNil(Scanners.parseWorking(.init(code: 1, stdout: "", stderr: "")))
    }

    func testScansAndMovesNeverOverlap() async throws {
        let model = BurrowModel(), found = try await scan(), folder = tree("old").path
        model.dev = found
        model.devSelected = Set(found.buildFolders.filter { $0.worktree == folder }.map(\.path))
        let (gate, open) = AsyncStream.makeStream(of: Void.self), scans = Counter()
        model.readDev = { _ in _ = await scans.next(); for await _ in gate { break }; return ("", false) }

        // A scan starts while the question is open: nothing moves.
        let first = Task { await model.trashDev() }
        for _ in 0..<200 where model.pendingPlan == nil { try await Task.sleep(for: .milliseconds(20)) }
        let scanning = Task { await model.scanDev() }
        while !model.devBusy { await Task.yield() }
        try await answer(model)
        await first.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/node_modules"))
        XCTAssertTrue(model.toast?.contains("Nothing was moved") ?? false, model.toast ?? "")
        open.yield()
        await scanning.value

        // A scan asked for during a move starts after it.
        model.workingFolders = { await model.scanDev(); return await model.devBusy ? nil : [("/", "Burrow")] }
        let second = Task { await model.trashDev() }
        try await answer(model)
        await second.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/node_modules"))
        for _ in 0..<200 where !model.devBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.devBusy, "the scan that waited")
        for _ in 0..<500 { if await scans.count == 2 { break }; try await Task.sleep(for: .milliseconds(10)) }   // it's busy a moment before it reads
        open.yield()
        let ran = await scans.count
        XCTAssertEqual(ran, 2)
    }

    func testOnlyOneMoveAtATime() async throws {
        let model = BurrowModel(), folder = tree("old").path
        model.dev = try await scan()
        model.devSelected = Set(model.dev!.buildFolders.filter { $0.worktree == folder }.map(\.path))
        let (gate, open) = AsyncStream.makeStream(of: Void.self), asked = Counter()
        model.workingFolders = { if await asked.next() == 1 { for await _ in gate { break } }; return [("/", "Burrow")] }
        let first = Task { await model.trashDev() }
        try await answer(model)
        while await asked.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let second = Task { await model.trashDev() }
        try await answer(model)
        await second.value
        XCTAssertTrue(model.toast?.contains("still being moved") ?? false, model.toast ?? "")
        XCTAssertTrue(model.devMoving, "the first move still has it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/node_modules"))
        open.yield()
        await first.value
        XCTAssertFalse(model.devMoving)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/node_modules"))
    }

    actor Counter { var count = 0; func next() -> Int { count += 1; return count } }

    func testRefusesWhatGitTracksNowOrCannotCheck() async throws {
        let w = tree("old").path, nm = w + "/node_modules"
        let free = await Scanners.worktreeBuildRefusal(nm, in: w, working: [])
        XCTAssertNil(free)
        let unknown = await Scanners.worktreeBuildRefusal(nm, in: w, working: nil)
        XCTAssertNotNil(unknown)
        let outside = await Scanners.worktreeBuildRefusal(tree("busy").path + "/node_modules", in: w, working: [])
        XCTAssertNotNil(outside)
        let notIgnored = await Scanners.worktreeBuildRefusal(w + "/packages", in: w, working: [])
        XCTAssertEqual(notIgnored, "git doesn't ignore it")
        try await sh("cd elsewhere/old && echo x > node_modules/mine.js && git add -f node_modules/mine.js")
        let tracked = await Scanners.worktreeBuildRefusal(nm, in: w, working: [])
        XCTAssertEqual(tracked, "git tracks files in it")
    }

    func testSuggestsIdleOnesAndCountsAnOldWorktreeOnce() {
        let now = Date().timeIntervalSince1970, h = Paths.home + "/Projects/w"
        func w(_ n: String, days: Double, dirty: Int = 0, busy: String? = nil) -> Worktree {
            Worktree(repo: h, path: "\(h)/\(n)", branch: n, last: now - days * 86400, dirty: dirty, merged: false, kb: 1000, missing: false, busy: busy)
        }
        func b(_ n: String, days: Double) -> BuildFolder { BuildFolder(path: "\(h)/\(n)/dist", last: now - days * 86400, kb: 600, worktree: "\(h)/\(n)") }
        var d = DevScan()
        d.worktrees = [w("stale", days: 40), w("dirty", days: 20, dirty: 2), w("running", days: 20, busy: "node"), w("new", days: 1)]
        d.buildFolders = [b("stale", days: 40), b("dirty", days: 20), b("running", days: 20), b("new", days: 1)]
        XCTAssertEqual(d.suggestedBuilds, ["\(h)/stale/dist", "\(h)/dirty/dist"])
        XCTAssertEqual(d.leftoverBytes, 1600 * 1024)
        d.forget(["\(h)/dirty/dist"])
        XCTAssertEqual(d.worktrees[1].kb, 400)
        XCTAssertEqual(d.buildFolders.count, 3)
        // Recent edits count, however old the build folder is.
        let p = DevScan.parse("W\t\(h)\t\(h)/a\ta\t100\t\(Int(now))\t1\t0\t2048\t\nB\t\(h)/a\t\(h)/a/node_modules\t100\t1024\n")
        XCTAssertEqual(p.buildFolders.first?.idle, 0)
        XCTAssertNil(p.worktrees.first?.busy)
        // A list saved by an older Burrow still opens.
        XCTAssertNotNil(try? JSONDecoder().decode(BuildFolder.self, from: Data(#"{"path":"/a","last":1,"kb":2}"#.utf8)))
    }

    func answer(_ model: BurrowModel) async throws {
        for _ in 0..<200 {
            if model.pendingPlan != nil { model.answer(true); return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Burrow never asked")
    }
}
