import XCTest
@testable import BurrowFeature

/// Emptying a stand-in Trash in the temp folder, and results that arrive during a scan.
@MainActor
final class TrashTests: XCTestCase {
    var dir: URL!
    var bin: URL { dir.appendingPathComponent("bin") }
    let fm = FileManager.default

    override func setUp() async throws {
        dir = fm.temporaryDirectory.appendingPathComponent("burrow-trash-\(UUID().uuidString)")
        Paths.supportOverride = dir.appendingPathComponent("support")
        Paths.trashOverride = bin
        try fm.createDirectory(at: bin.appendingPathComponent("old folder/inside"), withIntermediateDirectories: true)
        try Data(count: 3_000_000).write(to: bin.appendingPathComponent("old folder/inside/big"))
        try Data(count: 1_000_000).write(to: bin.appendingPathComponent("it's \"odd\" $(x).txt"))
        try Data(count: 10).write(to: dir.appendingPathComponent("outside.txt"))
        try fm.createSymbolicLink(at: bin.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("outside.txt"))
    }

    override func tearDown() async throws { Paths.supportOverride = nil; Paths.trashOverride = nil; try? fm.removeItem(at: dir) }

    func names() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: bin.path)) }

    /// Answers the confirmation once it shows, after doing `first`.
    func answer(_ m: BurrowModel, _ yes: Bool, first: () throws -> Void = {}) async throws {
        for _ in 0..<500 where m.pendingPlan == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(m.pendingPlan)
        try first()
        m.answer(yes)
    }

    func testMeasuresTheTrash() async throws {
        let found = await Trash.contents()
        let t = try XCTUnwrap(found)
        XCTAssertEqual(t.count, 3)
        XCTAssertEqual(t.first?.path, bin.path + "/old folder")
        XCTAssertGreaterThan(t[0].size, 2_900_000)
        XCTAssertGreaterThan(t[1].size, 900_000)
        Paths.trashOverride = dir.appendingPathComponent("nowhere")
        let none = await Trash.contents()
        XCTAssertNil(none)
    }

    func testEmptiesOnlyWhatThePreviewListed() async throws {
        let m = BurrowModel()
        async let done: Void = m.emptyTrash()
        try await answer(m, true) {
            XCTAssertEqual(m.pendingPlan?.paths.count, 3)
            try Data(count: 5).write(to: self.bin.appendingPathComponent("just arrived.txt"))
        }
        await done
        XCTAssertEqual(try names(), ["just arrived.txt"])
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("outside.txt").path), "a link's target stays")
        XCTAssertEqual(m.trash?.count, 1)
        XCTAssertEqual(m.history.first?.kind ?? m.history.last?.kind, "empty-trash")
        XCTAssertEqual(History.total(m.history), 0, "not counted twice")
    }

    func testSayingNoKeepsEverything() async throws {
        let m = BurrowModel(), before = try names()
        async let done: Void = m.emptyTrash()
        try await answer(m, false)
        await done
        XCTAssertEqual(try names(), before)
    }

    func testKeepsSomethingReplacedSinceThePreview() async throws {
        let m = BurrowModel(), file = bin.appendingPathComponent("it's \"odd\" $(x).txt")
        async let done: Void = m.emptyTrash()
        try await answer(m, true) { try self.fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path) }
        await done
        XCTAssertEqual(try names(), [file.lastPathComponent])
    }

    func testRefusesAnythingNotDirectlyInTheTrash() async throws {
        let t = bin.path
        for p in [dir.appendingPathComponent("outside.txt").path, t, t + "/", t + "/..", t + "/.", t + "/old folder/inside", t + "/../outside.txt", "/"] {
            XCTAssertNotNil(Trash.refusal(p), p)
        }
        XCTAssertNil(Trash.refusal(t + "/link"))
    }

    // MARK: Live results

    /// Under home, because Burrow never lists anything outside it. Nothing is made there.
    nonisolated static let root = Paths.home + "/Projects/made-up"
    nonisolated static func worktree(_ n: Int) -> String { "W\t\(root)\t\(root)/w\(n)\tb\t1000\t1000\t0\t1\t2048\t" }

    func testFirstScanShowsResultsAsTheyArrive() async throws {
        let m = BurrowModel()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        m.readDev = { line in
            let first = ["N\t2", Self.worktree(1), "B\t\(Self.root)/w1\t\(Self.root)/w1/node_modules\t1000\t20480"]
            for l in first { line(l); try? await Task.sleep(for: .milliseconds(450)) }
            for await _ in gate { break }
            line(Self.worktree(2))
            return ((first + [Self.worktree(2)]).joined(separator: "\n"), true)
        }
        async let done: Void = m.scanDev()
        for _ in 0..<500 where m.dev?.buildFolders.isEmpty != false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(m.dev?.worktrees.count, 1)
        XCTAssertEqual(m.devProgress, "Measured 1 of 2 worktrees…")
        XCTAssertEqual(m.devSelected, [Self.root + "/w1/node_modules"])
        m.devSelected = []                 // unticked while it's still scanning
        await m.trashDev()
        XCTAssertNil(m.pendingPlan, "nothing moves during a scan")
        open.yield()
        await done
        XCTAssertEqual(m.dev?.worktrees.count, 2)
        XCTAssertEqual(m.devSelected, [])
        XCTAssertFalse(m.devBusy)
        XCTAssertNil(m.devProgress)
    }

    func testANewerFolderTakesTheTicksBack() async throws {
        let m = BurrowModel(), w = Self.root + "/w1", now = Int(Date().timeIntervalSince1970)
        let lines = ["N\t1", Self.worktree(1), "B\t\(w)\t\(w)/node_modules\t1000\t20480", "B\t\(w)\t\(w)/.next\t\(now)\t20480"]
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        m.readDev = { line in
            for l in lines.dropLast() { line(l); try? await Task.sleep(for: .milliseconds(450)) }
            for await _ in gate { break }
            line(lines[3])
            return (lines.joined(separator: "\n"), true)
        }
        async let done: Void = m.scanDev()
        for _ in 0..<500 where m.devSelected.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(m.devSelected, [w + "/node_modules"])
        open.yield()
        await done
        XCTAssertEqual(m.dev?.buildFolders.count, 2)
        XCTAssertEqual(m.devSelected, [], "the worktree was used today")
    }

    func testAPartialScanIsNeverSaved() async throws {
        func saved() throws -> DevScan? { try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: Paths.state)).dev }
        try fm.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        let m = BurrowModel()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        m.readDev = { line in line(Self.worktree(1)); for await _ in gate { break }; return (Self.worktree(1), false) }
        async let done: Void = m.scanDev()
        for _ in 0..<500 where m.dev == nil { try await Task.sleep(for: .milliseconds(10)) }
        m.save()                            // another scan finishing meanwhile saves too
        XCTAssertNil(try saved())
        open.yield()
        await done
        XCTAssertEqual(m.dev?.worktrees.count, 1, "shown")
        XCTAssertNil(try saved(), "cut short, so the next launch scans again")
        m.readDev = { _ in (Self.worktree(1) + "\n" + Self.worktree(2), true) }
        await m.scanDev()
        XCTAssertEqual(try saved()?.worktrees.count, 2)
    }

    func testLaterScanKeepsTheListUntilItsDone() async throws {
        let m = BurrowModel()
        m.dev = DevScan.parse(Self.worktree(9))
        m.readDev = { line in line("N\t1"); line(Self.worktree(1)); return ("N\t1\n" + Self.worktree(1), false) }
        await m.scanDev()
        XCTAssertEqual(m.dev?.worktrees.map(\.path), [Self.root + "/w9"], "a scan cut short doesn't replace a full one")
        m.readDev = { line in line(Self.worktree(1)); return (Self.worktree(1), true) }
        await m.scanDev()
        XCTAssertEqual(m.dev?.worktrees.map(\.path), [Self.root + "/w1"])
    }
}
