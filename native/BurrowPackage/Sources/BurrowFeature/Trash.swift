import SwiftUI

/// What the Trash holds. Moving something there is Burrow's undo, but its space
/// isn't free until the Trash is emptied, so Burrow keeps saying how much is left.
public struct TrashItem: Hashable, Sendable, Identifiable {
    public var path: String, size: Double
    public var modified: Double? = nil
    /// Which file this is (disk and inode): another one can take the same name and date.
    var identity: String? = nil
    /// `Trash.Reading.marker`; nil when Burrow couldn't read all of it, so the size isn't known either.
    var marker: UInt64? = nil
    var linkedChange: Int64 = 0
    var read = Date.distantPast
    public var id: String { path }
}

public enum Trash {
    /// Below this it isn't worth mentioning.
    static let worthSaying: Double = 50 * 1024 * 1024

    /// A folder's own date doesn't show that something deeper inside grew, so its size is only
    /// good for this long. Reading a big one takes seconds, too much for every return to Burrow.
    static let folderSizeLasts: TimeInterval = 5 * 60

    /// Everything directly in the Trash, largest first; nil when macOS won't let Burrow look
    /// (no Full Disk Access). Things already measured and unchanged keep their size.
    static func contents(known: [TrashItem] = []) async -> [TrashItem]? {
        let folder = Paths.trash.path
        guard rootRefusal() == nil, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let old = Dictionary(known.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [TrashItem] = [], new: [TrashItem] = []
        for n in names where n != ".DS_Store" {
            let p = folder + "/" + n
            let now = TrashItem(path: p, size: 0, modified: ActionRunner.modified(p), identity: identity(p))
            if let k = old[p], k.marker != nil, k.modified == now.modified, k.identity == now.identity,
               !isFolder(p) || -k.read.timeIntervalSinceNow < folderSizeLasts { out.append(k) } else { new.append(now) }
        }
        // Four at a time.
        await withTaskGroup(of: [TrashItem].self) { g in
            for lane in 0..<4 {
                let mine = stride(from: lane, to: new.count, by: 4).map { new[$0] }
                if !mine.isEmpty { g.addTask { mine.map { i in
                    guard let r = read(i.path) else { return i }
                    var i = i
                    i.size = r.size; i.marker = r.marker; i.linkedChange = r.linkedChange; i.read = Date()
                    return i
                } } }
            }
            for await part in g { out += part }
        }
        return out.sorted { $0.size > $1.size }
    }

    struct Reading: Equatable {
        var size: Double
        /// Changes when anything in it is added, removed, replaced or edited.
        var marker: UInt64
        /// Files in it that also have a name elsewhere (or a second one in here).
        var linked: Set<UInt64> = []
        /// The latest change to any of those, except the ones Burrow made (nanoseconds since 1970).
        var linkedChange: Int64 = 0
    }

    /// Looks through one item and everything in it, without following links; nil when a folder in it
    /// can't be listed. Names, sizes and dates only, so a file that can't be opened still counts.
    ///
    /// The marker holds each file's change time too, which shows an edit even when its date was put
    /// back. Not for a file with several names (pnpm's node_modules share theirs): deleting one name
    /// changes that time for the others. Those are compared through `linkedChange`, where `unlinked`
    /// says which files Burrow deleted a name of, and when it was done: only a later change counts.
    static func read(_ path: String, unlinked: [UInt64: Int64] = [:]) -> Reading? {
        guard let start = strdup(path) else { return nil }
        defer { free(start) }
        var paths: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(fts) }
        var out = Reading(size: 0, marker: 0)
        while true {
            errno = 0
            guard let e = fts_read(fts) else { return errno == 0 && out.marker != 0 ? out : nil }
            switch Int32(e.pointee.fts_info) {
            case FTS_DP: continue
            case FTS_D, FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT: break
            default: return nil
            }
            guard let s = e.pointee.fts_statp?.pointee else { return nil }
            // A file with several names in here takes its space once.
            let inode = UInt64(s.st_ino), shared = s.st_mode & S_IFMT != S_IFDIR && (s.st_nlink > 1 || unlinked[inode] != nil)
            if !shared || out.linked.insert(inode).inserted { out.size += Double(s.st_blocks) * 512 }
            let changed = Int64(s.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(s.st_ctimespec.tv_nsec)
            if shared, changed > unlinked[inode] ?? 0 { out.linkedChange = max(out.linkedChange, changed) }
            var h: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a; added up, so the order doesn't matter
            func mix(_ b: UInt8) { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
            var c = UnsafePointer(e.pointee.fts_path!)
            while c.pointee != 0 { mix(UInt8(bitPattern: c.pointee)); c += 1 }
            for v in [Int64(s.st_dev), Int64(bitPattern: inode), Int64(s.st_size), Int64(s.st_mtimespec.tv_sec), Int64(s.st_mtimespec.tv_nsec), shared ? 0 : changed] {
                withUnsafeBytes(of: v) { $0.forEach(mix) }
            }
            out.marker = out.marker &+ h
        }
    }

    static func identity(_ path: String) -> String? {
        var s = stat()
        return lstat(path, &s) == 0 ? "\(s.st_dev):\(s.st_ino)" : nil
    }

    static func isFolder(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR
    }

    /// The Trash has to be a real folder: through a link, emptying it would delete what the link points to.
    static func rootRefusal() -> String? {
        var s = stat()
        guard lstat(Paths.trash.path, &s) == 0 else { return "the Trash can't be read" }
        return isFolder(Paths.trash.path) ? nil : "the Trash folder is a link to somewhere else"
    }

    /// Only something directly in your own Trash may be deleted for good.
    static func refusal(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", path == Paths.trash.path + "/" + name else { return "not in the Trash" }
        return rootRefusal()
    }
}

extension ActionRunner {
    /// Deletes what the preview listed, for good, and nothing that reached the Trash or changed since.
    static func emptyTrash(_ approved: Approved) async -> ActionOutcome {
        let plan = approved.plan, log = logFile(plan.kind), fm = FileManager.default
        writeLog(plan, outcome: nil, file: log)
        var out = ActionOutcome(), unlinked: [UInt64: Int64] = [:]
        for item in plan.paths {
            if let why = Trash.refusal(item.path) { out.skipped.append((item.path, why)); continue }
            guard Trash.identity(item.path) != nil else { out.skipped.append((item.path, "already gone")); continue }
            if modified(item.path) != item.modified { out.skipped.append((item.path, "changed since the preview")); continue }
            // Last, right before it goes: a folder's own date doesn't show an edit deeper inside.
            guard let then = item.marker, let now = Trash.read(item.path, unlinked: unlinked) else { out.skipped.append((item.path, "Burrow couldn't read all of it")); continue }
            guard now.marker == then, now.linkedChange <= item.linkedChange else { out.skipped.append((item.path, "changed since the preview")); continue }
            do {
                try fm.removeItem(atPath: item.path)   // a symlink goes as the link itself
                out.moved.append(item.path)
                out.freed += item.size
            } catch {
                out.failed.append((item.path, error.localizedDescription))
            }
            // Even when it failed: some of it may be gone.
            let done = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
            for f in now.linked { unlinked[f] = done }
        }
        writeLog(plan, outcome: out, file: log)
        History.append(HistoryEntry(t: Date().timeIntervalSince1970, kind: plan.kind, freed: out.freed, how: "manual",
                                    note: Fmt.plural(out.moved.count, "item"), log: log.lastPathComponent))
        return out
    }
}

extension BurrowModel {
    public var trashBytes: Double { (trash ?? []).reduce(0) { $0 + $1.size } }

    /// What the banner says; nil while the Trash holds too little to matter. Something Burrow
    /// couldn't look through may be big, so it is always mentioned.
    var trashNotice: String? {
        let unknown = (trash ?? []).count { $0.marker == nil }, enough = trashBytes >= Trash.worthSaying
        if enough { return "\(unknown > 0 ? "At least " : "")\(Fmt.bytes(trashBytes)) is in the Trash. That space isn't free until you empty it." }
        return unknown > 0 ? "The Trash holds \(Fmt.plural(unknown, "item")) Burrow couldn't look through, so how much space it takes is unknown." : nil
    }

    /// Looks again after something moved, and when you come back to Burrow.
    public func refreshTrash() async {
        trashLook += 1
        let look = trashLook
        let found = await Trash.contents(known: trash ?? [])
        if look == trashLook { trash = found }   // a later look knows better
    }

    public func emptyTrash() async {
        guard busy == nil else { return }
        // Read again in full, so the preview and the check before deleting compare the same things.
        busy = "Looking in the Trash…"
        trashLook += 1
        let found = await Trash.contents()
        trash = found
        busy = nil
        guard let found, !found.isEmpty else {
            show(found != nil ? "The Trash is already empty."
                 : Trash.rootRefusal().map { "Burrow can't empty it: \($0)." } ?? "macOS won't let Burrow look in the Trash. Turn on Full Disk Access, or empty it in Finder.")
            return
        }
        let items = found.filter { $0.marker != nil }, unread = found.count - items.count
        guard !items.isEmpty else { show("Burrow couldn't read what's in the Trash. Empty it in Finder."); return }
        let total = items.reduce(0) { $0 + $1.size }, size = total > 0 ? " · \(Fmt.bytes(total))" : ""
        guard let ok = await ask(Plan(kind: "empty-trash", title: "Empty the Trash?",
                                      body: Self.emptyBody(items.count, unread: unread),
                                      paths: items.map { PlannedPath(path: $0.path, size: $0.size, modified: $0.modified, marker: $0.marker, linkedChange: $0.linkedChange) },
                                      confirm: "Empty Trash\(size)")) else { return }
        busy = "Emptying the Trash…"
        let out = await ActionRunner.emptyTrash(ok)
        busy = nil
        await refreshTrash()
        if trash?.isEmpty == true { scan?.dropTrash() }   // Mole listed it before
        history = History.load()
        save()
        show(Self.emptied(out))
        await refreshStatus()
    }

    static func emptyBody(_ n: Int, unread: Int = 0) -> String {
        "Deletes \(n == 1 ? "this item" : "these \(n) items") for good, including things you put there yourself. You can't undo this. Anything added after this list stays, and the Trash of other disks isn't touched."
            + (unread > 0 ? " Burrow couldn't read all of \(Fmt.plural(unread, "other item")), so \(unread == 1 ? "it stays" : "they stay") too." : "")
    }

    static func emptied(_ o: ActionOutcome) -> String {
        let left = o.skipped.count + o.failed.count
        if o.moved.isEmpty { return "Nothing was deleted: \((o.failed + o.skipped).first?.why ?? "the Trash was already empty")." }
        return "Deleted \(Fmt.plural(o.moved.count, "item")) from the Trash (\(Fmt.bytes(o.freed)))." + (left > 0 ? " \(left) stayed: \((o.failed + o.skipped)[0].why)." : "")
    }
}

/// On the pages that move things to the Trash, while it holds enough to matter.
struct TrashBanner: View {
    var model: BurrowModel
    var body: some View {
        if let text = model.trashNotice {
            Banner(text: text, info: true) {
                Button("Open Trash") { NSWorkspace.shared.open(Paths.trash) }.buttonStyle(LinkButton(size: 13))
                Button("Empty Trash…") { Task { await model.emptyTrash() } }.buttonStyle(LinkButton(size: 13)).disabled(model.busy != nil)
            }
        }
    }
}
