import SwiftUI

/// What the Trash holds. Moving something there is Burrow's undo, but its space
/// isn't free until the Trash is emptied, so Burrow keeps saying how much is left.
public struct TrashItem: Hashable, Sendable, Identifiable {
    public var path: String, size: Double
    public var modified: Double? = nil
    public var id: String { path }
}

public enum Trash {
    /// Below this it isn't worth mentioning.
    static let worthSaying: Double = 50 * 1024 * 1024

    /// Everything directly in the Trash, largest first; nil when macOS won't let Burrow look
    /// (no Full Disk Access). Things already measured and unchanged keep their size.
    static func contents(known: [TrashItem] = []) async -> [TrashItem]? {
        let folder = Paths.trash.path
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let old = Dictionary(known.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [TrashItem] = [], new: [String] = []
        for n in names where n != ".DS_Store" {
            let p = folder + "/" + n
            if let k = old[p], k.modified == ActionRunner.modified(p) { out.append(k) } else { new.append(p) }
        }
        if !new.isEmpty {
            let r = await Shell.run("/usr/bin/xargs", ["-0", "-P", "4", "-n", "8", "/usr/bin/du", "-sk", "--"], input: new.joined(separator: "\0") + "\0", timeout: 300)
            var kb: [String: Double] = [:]
            for l in r.stdout.split(separator: "\n") {
                let p = l.split(separator: "\t", maxSplits: 1)
                if p.count == 2 { kb[String(p[1])] = Double(p[0]) }
            }
            out += new.map { TrashItem(path: $0, size: (kb[$0] ?? 0) * 1024, modified: ActionRunner.modified($0)) }
        }
        return out.sorted { $0.size > $1.size }
    }

    /// Only something directly in your own Trash may be deleted for good.
    static func refusal(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", path == Paths.trash.path + "/" + name else { return "not in the Trash" }
        return nil
    }
}

extension ActionRunner {
    /// Deletes what the preview listed, for good, and nothing that reached the Trash since.
    static func emptyTrash(_ approved: Approved) async -> ActionOutcome {
        let plan = approved.plan, log = logFile(plan.kind), fm = FileManager.default
        writeLog(plan, outcome: nil, file: log)
        var out = ActionOutcome()
        for item in plan.paths {
            if let why = Trash.refusal(item.path) { out.skipped.append((item.path, why)); continue }
            guard (try? fm.attributesOfItem(atPath: item.path)) != nil else { out.skipped.append((item.path, "already gone")); continue }
            if modified(item.path) != item.modified { out.skipped.append((item.path, "changed since the preview")); continue }
            do {
                try fm.removeItem(atPath: item.path)   // a symlink goes as the link itself
                out.moved.append(item.path)
                out.freed += item.size
            } catch {
                out.failed.append((item.path, error.localizedDescription))
            }
        }
        writeLog(plan, outcome: out, file: log)
        History.append(HistoryEntry(t: Date().timeIntervalSince1970, kind: plan.kind, freed: out.freed, how: "manual",
                                    note: Fmt.plural(out.moved.count, "item"), log: log.lastPathComponent))
        return out
    }
}

extension BurrowModel {
    public var trashBytes: Double { (trash ?? []).reduce(0) { $0 + $1.size } }

    /// Looks again after something moved, and when you come back to Burrow.
    public func refreshTrash() async {
        trashLook += 1
        let look = trashLook
        let found = await Trash.contents(known: trash ?? [])
        if look == trashLook { trash = found }   // a later look knows better
    }

    public func emptyTrash() async {
        guard busy == nil else { return }
        await refreshTrash()
        guard let items = trash, !items.isEmpty else {
            show(trash == nil ? "macOS won't let Burrow look in the Trash. Turn on Full Disk Access, or empty it in Finder." : "The Trash is already empty.")
            return
        }
        let total = trashBytes, size = total > 0 ? " · \(Fmt.bytes(total))" : ""
        guard let ok = await ask(Plan(kind: "empty-trash", title: "Empty the Trash?",
                                      body: Self.emptyBody(items.count),
                                      paths: items.map { PlannedPath(path: $0.path, size: $0.size, modified: $0.modified) },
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

    static func emptyBody(_ n: Int) -> String {
        "Deletes \(n == 1 ? "this item" : "these \(n) items") for good, including things you put there yourself. You can't undo this. Anything added after this list stays, and the Trash of other disks isn't touched."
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
        if model.trashBytes >= Trash.worthSaying {
            Banner(text: "\(Fmt.bytes(model.trashBytes)) is in the Trash. That space isn't free until you empty it.", info: true) {
                Button("Open Trash") { NSWorkspace.shared.open(Paths.trash) }.buttonStyle(LinkButton(size: 13))
                Button("Empty Trash…") { Task { await model.emptyTrash() } }.buttonStyle(LinkButton(size: 13)).disabled(model.busy != nil)
            }
        }
    }
}
