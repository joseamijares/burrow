import XCTest
@testable import BurrowFeature

@MainActor final class CleanSafetyTests: XCTestCase {
    let h = NSHomeDirectory()

    func testTrashIsKeptUnlessTicked() {
        // Nothing in the Trash when Mole looked: it's still kept, because something may land there since.
        let kept = String(decoding: Mole.temporaryWhitelist(original: Data(), keep: []), as: UTF8.self)
        XCTAssertTrue(kept.contains("\(h)/.Trash\n"))
        XCTAssertTrue(kept.contains("\(h)/.Trash/*\n"))
        XCTAssertFalse(String(decoding: Mole.temporaryWhitelist(original: Data(), keep: [], emptyTrash: true), as: UTF8.self).contains(".Trash"))
    }

    func testTrashOfAHomeOnAnotherDisk() {
        XCTAssertEqual(CleanItem.trashFolder(of: "/Volumes/Big/you/.Trash/a", home: "/Volumes/Big/you"), "/Volumes/Big/you/.Trash")
        XCTAssertNil(CleanItem.trashFolder(of: "/Volumes/Big/you/.Trashy", home: "/Volumes/Big/you"))
    }

    func testBracketsInNamesAreNotPatterns() {
        let text = String(decoding: Mole.temporaryWhitelist(original: Data(), keep: ["\(h)/Library/Caches/keep [1]"]), as: UTF8.self)
        XCTAssertTrue(text.contains(#"/Library/Caches/keep \[1\]/*"#), text)
        XCTAssertFalse(text.contains("keep [1]"))
    }

    func testUnmeasuredItemsCanBeCleaned() {
        let m = BurrowModel()
        m.scan = CleanScan.parse("=== Caches ===\n\(h)/Library/Caches/x  # size unknown\n")
        XCTAssertEqual(m.cleanSelected, 0)
        XCTAssertTrue(m.anythingTicked)
        m.excluded = ["\(h)/Library/Caches/x"]
        XCTAssertFalse(m.anythingTicked)
    }

    func testKeptPartIsMeasuredOutsideTheLargestTwelve() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-kids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: d) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        for n in 1...13 { try Data(repeating: 1, count: 2_000_000).write(to: d.appendingPathComponent("big\(n)")) }
        try Data(repeating: 1, count: 1_100_000).write(to: d.appendingPathComponent("it's [kept]"))
        let kept = d.path + "/it's [kept]"
        let kids = await Mole.children(of: d.path, kept: [kept])
        XCTAssertEqual(kids.count, 13)
        XCTAssertGreaterThan(kids.first { $0.path == kept }?.size ?? 0, 1_000_000)
    }

    func testConfirmationLeavesOutKeptParts() async throws {
        let m = BurrowModel(), a = "\(h)/Library/Caches/burrow-test-a", b = "\(h)/Library/Caches/burrow-test-b"
        m.scan = CleanScan.parse("=== Caches ===\n\(a)  # 10MB\n\(b)  # 5MB\n")
        m.scanFresh = true
        let sizes = m.scan!.categories[0].items.map(\.size), part = sizes[0] * 0.4
        m.children[a] = [CleanItem(path: a + "/kept", size: part, count: nil), CleanItem(path: a + "/other", size: 1, count: nil)]
        m.excluded = [a + "/kept"]
        m.cleaner = { _, _, _ in XCTFail("nobody said yes"); return (.init(code: 1, stdout: "", stderr: ""), 0) }
        let run = Task { await m.runClean() }
        while m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(5)) }
        let plan = try XCTUnwrap(m.pendingPlan)
        m.answer(false)
        await run.value
        XCTAssertEqual(plan.paths.map(\.size), [sizes[0] - part, sizes[1]])
        XCTAssertEqual(plan.paths.reduce(0) { $0 + $1.size }, m.cleanSelected, "the rows add up to the total")
    }

    func testCleanStopsIfTheListChangedDuringTheQuestion() async throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-ask-\(UUID().uuidString)")
        Paths.supportOverride = d.appendingPathComponent("support"); Paths.moleConfigOverride = d.appendingPathComponent("mole")
        defer { Paths.supportOverride = nil; Paths.moleConfigOverride = nil; try? FileManager.default.removeItem(at: d) }
        let m = BurrowModel()
        m.scan = CleanScan.parse("=== Caches ===\n\(h)/Library/Caches/burrow-test-none  # 1MB\n")
        m.scanFresh = true
        m.cleaner = { _, _, _ in XCTFail("cleaned with an old list"); return (.init(code: 1, stdout: "", stderr: ""), 0) }
        let run = Task { await m.runClean() }
        while m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(5)) }
        m.scan?.at = Date().addingTimeInterval(-5)
        m.answer(true)
        await run.value
        XCTAssertNil(m.busy)
        XCTAssertNotNil(m.scan, "nothing was cleaned and the new list is still there")
    }

    func testAScanFromBeforeARemovalIsDropped() async {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-scan-\(UUID().uuidString)")
        Paths.supportOverride = d
        defer { Paths.supportOverride = nil; try? FileManager.default.removeItem(at: d) }
        let m = BurrowModel(), old = StartupItem(kind: .app, name: "Old", path: "/Applications/Old.app")
        m.readStartup = { try? await Task.sleep(for: .milliseconds(200)); return StartupScan(items: [old]) }
        let early = Task { await m.scanStartup() }
        while !m.startupLoading { await Task.yield() }
        m.readStartup = { StartupScan(items: []) }
        await m.scanStartup(afterRemoval: true)
        await early.value
        XCTAssertEqual(m.startup?.items.count, 0)
    }

    func testUnmeasuredRowsAreListed() {
        let s = CleanScan.parse("=== Caches ===\n\(h)/Library/Caches/x  # size unknown\n\(h)/Library/Caches/y  # size unknown, 4 items\n")
        XCTAssertEqual(s.categories.first?.items.map(\.unmeasured), [true, true])
        XCTAssertEqual(s.categories.first?.items.last?.count, 4)
    }

    func testAnOldPreviewCannotBeCleaned() {
        let m = BurrowModel()
        m.scan = CleanScan(categories: [], at: Date())
        XCTAssertFalse(m.cleanReady, "a scan loaded from disk needs a new check")
        m.scanFresh = true
        XCTAssertTrue(m.cleanReady)
        m.scan?.at = Date().addingTimeInterval(-31 * 60)
        XCTAssertFalse(m.cleanReady)
    }

    func testANewCheckKeepsWhatYouUnticked() {
        let m = BurrowModel()
        let s = CleanScan.parse("=== Caches ===\n\(h)/Library/Caches/a  # 1MB\n\(h)/Library/Caches/b  # 1MB\n\(h)/.Trash/x  # 1MB\n")
        let next = m.exclusions(for: s, keeping: ["\(h)/Library/Caches/a", "\(h)/Library/Caches/b/part", "\(h)/Library/Caches/gone"])
        XCTAssertEqual(next, ["\(h)/Library/Caches/a", "\(h)/Library/Caches/b/part", "\(h)/.Trash"])
        XCTAssertTrue(m.exclusions(for: s, keeping: []).contains("\(h)/.Trash"), "a ticked Trash doesn't carry over")
    }

    func testOnlyAFinishedCleanSaysCleaned() {
        let ok = BurrowModel.cleanResult(.init(code: 0, stdout: "", stderr: ""), freed: 1024)
        XCTAssertNil(ok.note)
        XCTAssertTrue(ok.toast.hasPrefix("Cleaned."))
        let bad = BurrowModel.cleanResult(.init(code: 1, stdout: "", stderr: "no space"), freed: 0)
        XCTAssertFalse(bad.toast.contains("Cleaned"))
        XCTAssertFalse(bad.notification.contains("freed"))
        XCTAssertTrue(bad.toast.contains("no space"))
        let slow = BurrowModel.cleanResult(.init(code: 15, stdout: "", stderr: "", timedOut: true), freed: 2048)
        XCTAssertTrue(slow.toast.contains("2.0 KB was freed"))
    }

    func testAlwaysKeepStartsFromMolesDefaultsAndLeavesTheTrashOut() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-test-\(UUID().uuidString)")
        Paths.moleConfigOverride = d; Paths.supportOverride = d.appendingPathComponent("support")
        defer { Paths.moleConfigOverride = nil; Paths.supportOverride = nil; try? FileManager.default.removeItem(at: d) }
        try Mole.keepForever(["\(h)/Library/Caches/x"])
        try Mole.keepForever(["\(h)/Library/Caches/y"])
        let lines = try String(contentsOf: Paths.whitelist, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count { $0.contains(".ollama/models") }, 1)
        XCTAssertEqual(Array(lines.suffix(2)), ["\(h)/Library/Caches/x", "\(h)/Library/Caches/y"])
        XCTAssertFalse(lines.contains { $0.contains("$") }, "Mole's variables are filled in: \(lines)")
        let m = BurrowModel()
        m.excluded = ["\(h)/.Trash", "\(h)/Library/Caches/x"]
        XCTAssertEqual(m.keepable, ["\(h)/Library/Caches/x"])
    }

    func testReadsMole177sDefaults() {
        let base = """
        DEFAULT_WHITELIST_PATTERNS=(
            # Exact root (not a glob), see #2199.
            "$HOME/Library/Caches/ms-playwright"
            "$HOME/.ollama/models/*"
            "$FINDER_METADATA_SENTINEL"
            "$DS_STORE_SENTINEL"
        )
        OTHER=("no")
        """
        XCTAssertEqual(Mole.defaultPatterns(in: base, home: "/Users/you"),
                       ["/Users/you/Library/Caches/ms-playwright", "/Users/you/.ollama/models/*", "FINDER_METADATA", "DS_STORE"])
    }

    /// MOLE_ROOT=<a Mole source folder> MOLE_LIST=<a clean-list.txt it wrote>
    func testReadsARealMoleWhenAsked() throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["MOLE_ROOT"], let list = env["MOLE_LIST"] else { throw XCTSkip("set MOLE_ROOT and MOLE_LIST") }
        let d = Mole.defaultPatterns(in: try String(contentsOfFile: root + "/lib/core/base.sh", encoding: .utf8), home: h)
        print("DEFAULTS \(d.count)", d.suffix(3))
        XCTAssertGreaterThan(d.count, 14)
        XCTAssertFalse(d.contains { $0.contains("$") })
        let s = CleanScan.parse(try String(contentsOfFile: list, encoding: .utf8))
        print("LIST", s.categories.map { ($0.name, $0.items.map(\.path)) })
        XCTAssertFalse(s.categories.isEmpty)
    }

    func testMolesReleaseTags() {
        XCTAssertEqual(Mole.releaseVersion(#"  "tag_name": "V1.77.0","#), "1.77.0")
        XCTAssertEqual(Mole.releaseVersion(#""tag_name":"v1.74.0""#), "1.74.0")
        XCTAssertNil(Mole.releaseVersion(#""tag_name": "V0.10.0-linux","#))
        XCTAssertNil(Mole.releaseVersion(#""tag_name": "V1.48.0-windows","#))
    }
}

final class LoginItemTests: XCTestCase {
    let H = "/Users/you"
    func item(_ name: String) -> StartupItem { BurrowModel.sampleStartup(home: H).items.first { $0.name == name }! }
    func ran(_ out: String, _ err: String = "", code: Int32 = 0) -> LoginItems.Answer { LoginItems.answer(.init(code: code, stdout: out, stderr: err)) }

    func testAnswers() {
        XCTAssertEqual(ran("removed\n"), .removed)
        XCTAssertEqual(ran("gone\n"), .gone)
        XCTAssertEqual(ran("several\n"), .several)
        XCTAssertEqual(ran("still there\n"), .stillThere)
        XCTAssertEqual(ran("moved\n"), .moved)
        XCTAssertEqual(ran("", "execution error: Not authorized to send Apple events to System Events. (-1743)", code: 1), .notAllowed)
        if case .failed = ran("", "boom", code: 1) {} else { XCTFail("other errors are failures") }
    }

    func testNamesAreQuotedArguments() {
        let c = LoginItems.command(StartupItem(kind: .app, name: "It's \"$(x)\"", path: "/Applications/It's.app"))
        XCTAssertTrue(c.hasSuffix(#"'It'\''s "$(x)"' '/Applications/It'\''s.app'"#), c)
    }

    func testEveryItemCanBeRemovedOrSaysHow() {
        for i in BurrowModel.sampleStartup(home: H).items { XCTAssertGreaterThanOrEqual(i.removalSteps.count, 2, i.name) }
        XCTAssertTrue(item("Old Timer").isLoginApp)
        XCTAssertTrue(item("Keeper Browser Helper").removalSteps.contains { $0.contains("switch off Password Keeper") })
        XCTAssertTrue(item("GoogleUpdater").removalSteps.contains { $0.contains("administrator password") })
    }

    func testAnOldListIsReadAgain() {
        var s = StartupScan(items: [], at: Date())
        XCTAssertFalse(s.isOld())
        s.at = Date().addingTimeInterval(-15 * 86400)
        XCTAssertTrue(s.isOld())
    }
}
