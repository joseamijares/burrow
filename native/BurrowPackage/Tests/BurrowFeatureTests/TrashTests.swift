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

    func testKeepsAnotherFileWithTheSameNameAndDate() async throws {
        let m = BurrowModel(), file = bin.appendingPathComponent("it's \"odd\" $(x).txt"), other = dir.appendingPathComponent("other")
        try Data(count: 1_000_000).write(to: other)
        let date = try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        async let done: Void = m.emptyTrash()
        try await answer(m, true) { try self.fm.moveItem(at: file, to: self.dir.appendingPathComponent("put back")); try self.fm.moveItem(at: other, to: file) }
        await done
        XCTAssertEqual(try names(), [file.lastPathComponent])
    }

    func testKeepsAFolderEditedDeepInside() async throws {
        let m = BurrowModel(), folder = bin.appendingPathComponent("old folder"), before = ActionRunner.modified(folder.path)
        async let done: Void = m.emptyTrash()
        try await answer(m, true) {
            let h = try FileHandle(forWritingTo: folder.appendingPathComponent("inside/big"))
            try h.write(contentsOf: Data("an edit".utf8)); try h.close()   // same size, same folder dates
        }
        await done
        XCTAssertEqual(ActionRunner.modified(folder.path), before)
        XCTAssertEqual(try names(), ["old folder"])
    }

    func testKeepsAnEditWhoseDateWasPutBack() async throws {
        let m = BurrowModel(), top = "it's \"odd\" $(x).txt"
        async let done: Void = m.emptyTrash()
        try await answer(m, true) {
            for file in [top, "old folder/inside/big"] { try self.editKeepingDate(self.bin.appendingPathComponent(file)) }
        }
        await done
        XCTAssertEqual(try names(), [top, "old folder"])
    }

    /// Like Finder: you put it in the Trash, and nothing in it changed.
    func testDeletesAFileThatCantBeOpened() async throws {
        let m = BurrowModel()
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: bin.appendingPathComponent("old folder/inside/big").path)
        async let done: Void = m.emptyTrash()
        try await answer(m, true)
        await done
        XCTAssertEqual(try names(), [])
    }

    /// pnpm's node_modules share their files, so deleting one folder changes files in the next.
    func testEmptiesFoldersThatShareFiles() async throws {
        for n in ["one", "two", "three"] {
            try fm.createDirectory(at: bin.appendingPathComponent(n), withIntermediateDirectories: true)
            if n == "one" { try Data(count: 50_000).write(to: bin.appendingPathComponent("one/a")) }
            else { try fm.linkItem(at: bin.appendingPathComponent("one/a"), to: bin.appendingPathComponent("\(n)/a")) }
        }
        let m = BurrowModel()
        async let done: Void = m.emptyTrash()
        try await answer(m, true)
        await done
        XCTAssertEqual(try names(), [], m.toast ?? "")
    }

    /// Writes over the start of a file, then puts its date back.
    private func editKeepingDate(_ file: URL) throws {
        var s = stat()
        XCTAssertEqual(lstat(file.path, &s), 0)
        let h = try FileHandle(forWritingTo: file)
        try h.write(contentsOf: Data("an edit".utf8)); try h.close()
        var times = [s.st_atimespec, s.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)
    }

    func testKeepsFoldersWhoseSharedFileWasEdited() async throws {
        // one and two share "a"; three and four share "b", which nobody touches.
        for (n, f, from) in [("one", "a", nil), ("two", "a", "one"), ("three", "b", nil), ("four", "b", "three")] as [(String, String, String?)] {
            let d = bin.appendingPathComponent(n + "/in")
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            if let from { try fm.linkItem(at: bin.appendingPathComponent("\(from)/in/\(f)"), to: d.appendingPathComponent(f)) }
            else { try Data(count: 50_000).write(to: d.appendingPathComponent(f)) }
        }
        let m = BurrowModel()
        async let done: Void = m.emptyTrash()
        try await answer(m, true) { try self.editKeepingDate(self.bin.appendingPathComponent("two/in/a")) }
        await done
        XCTAssertEqual(try names(), ["one", "two"], m.toast ?? "")
    }

    /// Between two deletions: Burrow's own change to a shared file is fine, a later edit isn't.
    func testTellsItsOwnChangeToASharedFileFromAnEdit() throws {
        let one = bin.appendingPathComponent("one"), two = bin.appendingPathComponent("two")
        for d in [one, two] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data(count: 50_000).write(to: one.appendingPathComponent("a"))
        try fm.linkItem(at: one.appendingPathComponent("a"), to: two.appendingPathComponent("a"))
        let before = try XCTUnwrap(Trash.read(two.path))
        try fm.removeItem(at: one)
        let done = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let unlinked = Dictionary(uniqueKeysWithValues: before.linked.map { ($0, done) })
        let after = try XCTUnwrap(Trash.read(two.path, unlinked: unlinked))
        XCTAssertEqual(after.marker, before.marker)
        XCTAssertLessThanOrEqual(after.linkedChange, before.linkedChange)
        try editKeepingDate(two.appendingPathComponent("a"))
        let edited = try XCTUnwrap(Trash.read(two.path, unlinked: unlinked))
        XCTAssertEqual(edited.marker, before.marker, "only the change time shows it")
        XCTAssertGreaterThan(edited.linkedChange, before.linkedChange)
    }

    func testAFolderThatGrewInsideIsMeasuredAgain() async throws {
        let first = await Trash.contents()
        var known = try XCTUnwrap(first)
        let big = bin.appendingPathComponent("old folder/inside/big"), was = known[0].size
        let h = try FileHandle(forWritingTo: big)
        try h.seekToEnd(); try h.write(contentsOf: Data(count: 4_000_000)); try h.close()
        let soon = await Trash.contents(known: known)
        XCTAssertEqual(soon?.first?.size, was, "still good for a few minutes")
        for i in known.indices { known[i].read = Date(timeIntervalSinceNow: -Trash.folderSizeLasts - 1) }
        let later = await Trash.contents(known: known)
        XCTAssertGreaterThan(later?.first?.size ?? 0, was + 3_900_000)
    }

    func testALaunchAgentRemovedDuringAScanIsNotListed() async throws {
        let m = BurrowModel(), gone = dir.appendingPathComponent("gone.plist").path, here = dir.appendingPathComponent("here.plist").path
        for p in [gone, here] { try Data().write(to: URL(fileURLWithPath: p)) }
        let text = [here, gone].map { "L\t\($0)\tlabel\t/bin/ls\t1\t" }.joined(separator: "\n")
        XCTAssertEqual(DevScan.parse(text).launchAgents.count, 2)
        m.readDev = { _ in try? FileManager.default.removeItem(atPath: gone); return (text, true) }
        await m.scanDev()
        XCTAssertEqual(m.dev?.launchAgents.map(\.file), [here])
    }

    func testWhatCantBeReadIsLeftOutAndMeasuredAgain() async throws {
        let m = BurrowModel(), inside = bin.appendingPathComponent("old folder/inside")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: inside.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inside.path) }
        await m.refreshTrash()
        XCTAssertNil(try XCTUnwrap(m.trash?.first { $0.path.hasSuffix("/old folder") }).marker)
        XCTAssertLessThan(m.trashBytes, Trash.worthSaying)
        XCTAssertTrue(m.trashNotice?.contains("1 item Burrow couldn't look through") ?? false, "it may be big")
        m.trash?.append(TrashItem(path: "/x", size: Trash.worthSaying, marker: 1))
        XCTAssertTrue(m.trashNotice?.hasPrefix("At least ") ?? false)
        async let done: Void = m.emptyTrash()
        try await answer(m, true) {
            XCTAssertEqual(m.pendingPlan?.paths.count, 2)
            XCTAssertTrue(m.pendingPlan?.body.contains("couldn't read all of 1 other item, so it stays") ?? false, m.pendingPlan?.body ?? "")
        }
        await done
        XCTAssertEqual(try names(), ["old folder"])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inside.path)
        await m.refreshTrash()
        XCTAssertGreaterThan(m.trashBytes, 2_900_000, "an unknown size isn't kept as zero")
        XCTAssertNil(m.trashNotice, "all known, and too little to matter")
    }

    func testMeasuresLikeDu() async throws {
        let odd = bin.appendingPathComponent("two\nlines")
        try fm.createDirectory(at: odd, withIntermediateDirectories: true)
        try Data(count: 500_000).write(to: odd.appendingPathComponent("a"))
        try fm.linkItem(at: odd.appendingPathComponent("a"), to: odd.appendingPathComponent("b"))
        let du = await Shell.run("/usr/bin/du", ["-sk", odd.path])
        let r = try XCTUnwrap(Trash.read(odd.path))
        XCTAssertEqual((r.size / 1024).rounded(.up), Double(du.stdout.prefix { $0.isNumber }))
        XCTAssertEqual(Trash.read(odd.path), r)
    }

    func testRefusesATrashThatIsALink() async throws {
        let docs = dir.appendingPathComponent("docs"), link = dir.appendingPathComponent("linked")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data(count: 10).write(to: docs.appendingPathComponent("mine.txt"))
        try fm.createSymbolicLink(at: link, withDestinationURL: docs)
        Paths.trashOverride = link
        let m = BurrowModel()
        await m.emptyTrash()
        XCTAssertNil(m.pendingPlan)
        XCTAssertTrue(m.toast?.contains("a link to somewhere else") ?? false, m.toast ?? "")
        XCTAssertNotNil(Trash.refusal(link.path + "/mine.txt"))

        // It became a link while the question was open.
        Paths.trashOverride = bin
        async let done: Void = m.emptyTrash()
        try await answer(m, true) {
            try self.fm.moveItem(at: self.bin, to: self.dir.appendingPathComponent("bin2"))
            try self.fm.createSymbolicLink(at: self.bin, withDestinationURL: self.dir.appendingPathComponent("bin2"))
        }
        await done
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("bin2").path).count, 3)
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
            for _ in 0..<50 { guard await m.dev?.buildFolders.isEmpty != false else { break }; line(""); try? await Task.sleep(for: .milliseconds(100)) }   // as below, for a busy Mac
            for await _ in gate { break }
            line(Self.worktree(2))
            return ((first + [Self.worktree(2)]).joined(separator: "\n"), true)
        }
        async let done: Void = m.scanDev()
        for _ in 0..<500 where m.dev?.buildFolders.isEmpty != false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(m.dev?.worktrees.count, 1)
        XCTAssertEqual(m.devProgress, "Measured 1 of 2 worktrees…")
        XCTAssertEqual(m.devSelected, [Self.root + "/w1/node_modules"])
        let attempt = Task { await m.trashDev() }   // with a folder still ticked
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(m.pendingPlan, "nothing moves during a scan")
        m.answer(false)                    // so the test ends even if it did ask
        await attempt.value
        m.devSelected = []                 // unticked while it's still scanning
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
            // On a busy Mac the lines arrive together and only the first is shown; more output shows the rest.
            for _ in 0..<50 { guard await m.devSelected.isEmpty else { break }; line(""); try? await Task.sleep(for: .milliseconds(100)) }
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
