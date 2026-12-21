import AppKit
import SwiftUI

// MARK: - Actions

extension BurrowModel {
    /// Reads what starts at login (about 15 seconds: macOS's list is slow to answer).
    public func scanStartup() async {
        guard !startupLoading else { return }
        startupLoading = true
        startup = await Scanners.startup()
        startupLoading = false
        save()
    }

    /// Removes one of your own launch agents (to the Trash, after stopping it).
    public func remove(_ item: StartupItem) async {
        guard item.removable else { return }
        await removeLaunchAgent(LaunchAgent(file: item.path, label: item.label ?? "", program: item.program ?? "", exists: !item.missing, pid: ""))
        if !FileManager.default.fileExists(atPath: item.path) {
            startup?.items.removeAll { $0.id == item.id }
            save()
        }
    }

    /// Whether a login item is running now, and the memory it holds (with what it started).
    func usage(_ i: StartupItem) -> (pid: Int32, memory: Double)? {
        guard let s = procs else { return nil }
        if let label = i.label, let pid = s.jobs[label] {
            if let g = s.groups.first(where: { $0.members.contains { $0.pid == pid } }), g.root.pid == pid { return (pid, g.memory) }
            return (pid, s.all.first { $0.pid == pid }?.memory ?? 0)
        }
        let target: String? = i.kind == .app || i.kind == .helper ? i.path : i.program
        guard let t = target, t.hasPrefix("/") else { return nil }
        let bundle = t.hasSuffix(".app") ? t + "/" : nil
        let hits = s.all.filter { $0.path == t || (bundle.map($0.path.hasPrefix) ?? false) }
        guard let first = hits.first else { return nil }
        return (first.pid, hits.reduce(0) { $0 + $1.memory })
    }
}

// MARK: - Page

/// Login items: what opens or starts when you log in, what's running from it now, and what points to something gone.
struct StartupView: View {
    @Bindable var model: BurrowModel

    var body: some View {
        Page {
            PageHead(title: title, lede: lede) {
                ScanButton(busy: model.startupLoading, scanned: model.startup != nil, first: "Check") { Task { await model.scanStartup() } }
            }
            if let s = model.startup {
                if !s.complete {
                    Banner(text: "macOS didn't share its list of login items, so this shows only launch agents and daemons. Apps that open at login are in System Settings.") {
                        Button("Open Login Items") { model.openLoginItems() }.buttonStyle(LinkButton(size: 13))
                    }
                }
                findings(s)
                apps(s)
                helpers(s)
                agents(s)
                daemons(s)
                Lede(text: "This is the list System Settings › General › Login Items & Extensions shows. To stop an app opening at login, or to switch off an app's helpers, use the switches there. Burrow can remove launch agents in your own Library; the ones for all users need an admin.", size: 13)
            } else {
                Progress(text: "Reading what starts at login. macOS takes about 15 seconds to answer…")
            }
        }
        .task {
            if model.startup == nil { await model.scanStartup() }
        }
        .task {
            // Running or not, and memory: refreshed while the page is open.
            while !Task.isCancelled && model.liveProcesses {
                if model.windowVisible { await model.sampleProcesses() }
                try? await Task.sleep(for: .seconds(NSApp.isActive ? 5 : 15))
            }
        }
    }

    var title: String {
        guard let s = model.startup else { return "Login items" }
        let n = s.active.count
        return n == 0 ? "Nothing starts at login" : "\(n) \(n == 1 ? "thing starts" : "things start") at login"
    }

    var lede: String {
        guard let s = model.startup else { return "Apps that open when you log in, the helpers they add, and the background agents and services that start with your Mac." }
        let live = s.active.compactMap { model.usage($0) }
        var t = "Apps that open when you log in, the helpers they add, and background agents and services."
        if model.procs != nil { t += " \(live.count) running now, using \(Fmt.bytes(live.reduce(0) { $0 + $1.memory }))." }
        t += " Checked \(Fmt.ago(s.at.timeIntervalSince1970))."
        return t
    }

    // MARK: Sections

    @ViewBuilder func findings(_ s: StartupScan) -> some View {
        let broken = s.broken
        if !broken.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Worth a look")
                ForEach(broken) { i in
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(i.inTrash ? "\(i.name) \(i.kind == .app ? "opens" : "starts") at login, but it's in the Trash"
                                 : "\(i.name) starts at login, but what it runs is gone").font(Typo.body(15, .medium))
                            Text(Paths.short(i.kind == .app || i.kind == .helper ? i.path : (i.program ?? i.path)))
                                .font(Typo.mono(12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        fix(i).frame(width: 140, alignment: .trailing)
                    }
                }
            }
        }
    }

    @ViewBuilder func fix(_ i: StartupItem) -> some View {
        if i.removable { Button("Remove") { Task { await model.remove(i) } }.buttonStyle(LinkButton(negative: true)) }
        else if i.kind == .agent || i.kind == .daemon { Button("Show file") { model.reveal(i.path) }.buttonStyle(LinkButton()) }
        else { Button("Open Login Items") { model.openLoginItems() }.buttonStyle(LinkButton()) }
    }

    @ViewBuilder func apps(_ s: StartupScan) -> some View {
        let list = sorted(s.items(.app))
        if s.complete {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead(title: "Opens at login") {
                    Button("Change in System Settings") { model.openLoginItems() }.buttonStyle(LinkButton(size: 13))
                }
                if list.isEmpty { Empty(text: "No apps open at login.") }
                ForEach(list) { i in
                    row(i, appIcon: i.path) {
                        Text(i.name).font(Typo.body(15, .medium))
                        Text(Paths.short(i.path)).font(Typo.mono(12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    } action: { Color.clear }
                }
            }
        }
    }

    @ViewBuilder func helpers(_ s: StartupScan) -> some View {
        let list = sorted(s.items(.helper))
        if s.complete && !list.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Start with your apps", Fmt.plural(list.count, "helper"))
                ForEach(list) { i in
                    row(i, icon: "puzzlepiece.extension") {
                        HStack(spacing: 8) {
                            Text(i.name).font(Typo.body(15, .medium)).lineLimit(1)
                            if !i.allowed { Tag(text: "Off in Settings", tone: .plain) }
                        }
                        Text(i.owner.map { "From \($0)" } ?? Paths.short(i.path)).font(Typo.body(13)).foregroundStyle(Ink.muted).lineLimit(1)
                    } action: { Color.clear }
                }
            }
        }
    }

    @ViewBuilder func agents(_ s: StartupScan) -> some View {
        // Yours first: those are the ones Burrow can remove.
        let list = s.items(.agent).filter { !$0.isBurrows }.sorted { ($0.removable ? 0 : 1, $0.name.lowercased()) < ($1.removable ? 0 : 1, $1.name.lowercased()) }
        VStack(alignment: .leading, spacing: 0) {
            SectionHead("Background agents", Fmt.plural(list.count, "agent"))
            if list.isEmpty { Empty(text: "No launch agents.") }
            ForEach(list) { i in
                row(i, icon: "gearshape") {
                    HStack(spacing: 8) {
                        Text(i.name).font(Typo.body(15, .medium)).lineLimit(1)
                        if i.restarts { Tag(text: "Restarts on its own", tone: .plain) }
                        if i.forEveryone { Tag(text: "All users", tone: .plain) }
                        if !i.allowed { Tag(text: "Off in Settings", tone: .plain) }
                    }
                    Text([i.label, i.program.map(Paths.short)].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(Typo.mono(12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                } action: {
                    if i.removable { Button("Remove") { Task { await model.remove(i) } }.buttonStyle(LinkButton(negative: true)) }
                    else { Button("Show file") { model.reveal(i.path) }.buttonStyle(LinkButton()) }
                }
            }
        }
    }

    @ViewBuilder func daemons(_ s: StartupScan) -> some View {
        let list = s.items(.daemon).sorted { $0.name.lowercased() < $1.name.lowercased() }
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("System services", "run as root from startup, for every user")
                ForEach(list) { i in
                    row(i, icon: "server.rack") {
                        HStack(spacing: 8) {
                            Text(i.name).font(Typo.body(15, .medium)).lineLimit(1)
                            if i.restarts { Tag(text: "Restarts on its own", tone: .plain) }
                            if !i.allowed { Tag(text: "Off in Settings", tone: .plain) }
                        }
                        Text([i.label, i.program.map(Paths.short)].compactMap { $0 }.joined(separator: "  ·  "))
                            .font(Typo.mono(12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    } action: {
                        Button("Show file") { model.reveal(i.path) }.buttonStyle(LinkButton())
                    }
                }
            }
        }
    }

    // MARK: Rows

    /// Running ones first, biggest first; then the rest by name.
    func sorted(_ items: [StartupItem]) -> [StartupItem] {
        items.sorted { a, b in
            let x = model.usage(a)?.memory ?? -1, y = model.usage(b)?.memory ?? -1
            return x != y ? x > y : a.name.lowercased() < b.name.lowercased()
        }
    }

    func row<Label: View, Action: View>(_ i: StartupItem, icon: String? = nil, appIcon: String? = nil,
                                         @ViewBuilder label: () -> Label, @ViewBuilder action: () -> Action) -> some View {
        RuledRow(minHeight: 52) {
            Group {
                if let appIcon, !i.missing { Image(nsImage: AppIcons.icon(appIcon)).resizable() }
                else { Image(systemName: icon ?? "app.dashed").font(.system(size: 14)).foregroundStyle(Ink.muted) }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) { label() }
                .frame(maxWidth: .infinity, alignment: .leading)
            status(i).frame(width: 190, alignment: .trailing)
            action().frame(width: 84, alignment: .trailing)
        }
        .help(i.path)
    }

    @ViewBuilder func status(_ i: StartupItem) -> some View {
        if i.inTrash { Text("In the Trash").font(Typo.body(13)).foregroundStyle(Ink.neg) }
        else if i.missing { Text("Program missing").font(Typo.body(13)).foregroundStyle(Ink.neg) }
        else if let u = model.usage(i) {
            HStack(spacing: 8) {
                Text("Running").font(Typo.body(13)).foregroundStyle(Ink.deepSage)
                SizeText(bytes: u.memory)
            }
        } else if !i.allowed {
            Text("Doesn't run").font(Typo.body(13)).foregroundStyle(Ink.muted2)
        } else {
            Text(i.lastUse.map { "Ran " + $0.formatted(.relative(presentation: .named)) } ?? "Not running")
                .font(Typo.body(13)).foregroundStyle(Ink.muted2).lineLimit(1)
        }
    }
}
