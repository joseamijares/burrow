import AppKit
import SwiftUI

// MARK: - Actions

extension BurrowModel {
    /// One look at every process. The Processes tab calls this every few seconds while it's open.
    public func sampleProcesses() async {
        let s = await Scanners.processSnapshot()
        procs = s
        processes = s.top()
        let agents = s.groups(.agent)
        let need = agents.filter { agentFolders[$0.id] == nil }
        if !need.isEmpty {
            let found = await Scanners.workingFolders(need.map(\.root.pid))
            for g in need { agentFolders[g.id] = found[g.root.pid].map(Paths.short) ?? "" }
        }
        let live = Set(agents.map(\.id))
        agentFolders = agentFolders.filter { live.contains($0.key) }
    }

    /// Stops agent sessions, leftovers or background commands: asks them to quit, then offers to force it.
    public func stop(_ groups: [ProcGroup]) async {
        let groups = groups.filter(\.stoppable)
        guard !groups.isEmpty else { return }
        let ids = groups.flatMap { $0.members.map(\.identity) }
        let mem = groups.reduce(0) { $0 + $1.memory }
        let one = groups.count == 1 ? groups[0] : nil
        let what = one.map { label($0) } ?? Fmt.plural(groups.count, "group")
        var body = "Burrow asks \(Fmt.plural(ids.count, "process", "processes")) to quit (SIGTERM), so they can finish what they're writing. Together they hold \(Fmt.bytes(mem))."
        if groups.contains(where: { $0.kind == .agent && !$0.detached }) {
            body += " If one of these sessions is a conversation you're using, it stops answering, and its MCP servers stop with it."
        }
        if groups.contains(where: { $0.launchdLabel != nil }) {
            body += " Something launchd keeps running comes back on its own; to turn it off for good, remove its launch agent in Login items."
        }
        let paths = groups.flatMap { g in g.members.prefix(12).map { PlannedPath(path: "\($0.pid)  " + Grouper.short($0), size: $0.memory) } }
        guard await ask(Plan(kind: "stop-process", title: "Stop \(what)?", body: body, paths: paths,
                             confirm: groups.count == 1 ? "Stop" : "Stop all", destructive: true)) != nil else { return }
        let reached = await Signals.send(SIGTERM, to: ids)
        if reached.isEmpty { show("They had already stopped."); await sampleProcesses(); return }
        try? await Task.sleep(for: .seconds(3))
        var left = await Scanners.alive(reached)
        if !left.isEmpty, await ask(Plan(kind: "force-stop", title: "\(Fmt.plural(left.count, "process", "processes")) didn't stop. Force stop?",
                                         body: "They ignored the request to quit. Force stopping (SIGKILL) ends them at once; anything they hadn't saved is lost.",
                                         confirm: "Force stop", destructive: true)) != nil {
            await Signals.send(SIGKILL, to: left)
            try? await Task.sleep(for: .seconds(1))
            left = await Scanners.alive(left)
        }
        ActionRunner.record("stop-process", freed: 0, note: groups.map(\.name).countedList, code: left.isEmpty ? nil : 1)
        history = History.load()
        show(left.isEmpty ? "Stopped \(what)." : "Stopped some; \(Fmt.plural(left.count, "process", "processes")) still running.")
        await sampleProcesses()
    }

    /// Quits an app the normal way (it can save first), and offers Force Quit if it doesn't.
    public func quitApp(_ g: ProcGroup) async {
        guard g.quittable, let path = g.appPath else { return }
        guard await ask(Plan(kind: "quit", title: "Quit \(g.name)?", body: "\(g.name) is asked to quit normally, so it can save your work first. It's holding \(Fmt.bytes(g.memory)) across \(Fmt.plural(g.count, "process", "processes")).",
                             confirm: "Quit \(g.name)", destructive: false)) != nil else { return }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }
        if apps.isEmpty {
            // Not a regular app (a background helper inside the bundle): ask its main process to quit.
            await Signals.send(SIGTERM, to: [g.root.identity])
        } else {
            apps.forEach { $0.terminate() }
        }
        try? await Task.sleep(for: .seconds(4))
        let still = apps.filter { !$0.isTerminated }
        if !still.isEmpty, await ask(Plan(kind: "force-quit", title: "\(g.name) hasn't quit. Force quit?",
                                         body: "It may be showing a dialog (an unsaved document, a download in progress). Look at it first if you can. Force quit ends it at once; unsaved work is lost.",
                                         confirm: "Force Quit", destructive: true)) != nil {
            still.forEach { $0.forceTerminate() }
        }
        ActionRunner.record("quit-app", freed: 0, note: g.name)
        history = History.load()
        try? await Task.sleep(for: .seconds(1))
        await sampleProcesses()
    }

    func label(_ g: ProcGroup) -> String {
        switch g.kind {
        case .agent: g.name + (agentFolders[g.id].flatMap { $0.isEmpty ? nil : " in " + $0 } ?? "")
        default: g.name
        }
    }
}

extension Grouper {
    /// A process for a list: its program and arguments, shortened.
    static func short(_ p: Proc) -> String {
        let a = p.args.isEmpty ? p.path : p.args
        return a.count > 110 ? String(a.prefix(110)) + "…" : a
    }
}

// MARK: - The tab

/// Everything running, grouped by who owns it: apps, coding-agent sessions and their MCP servers,
/// what agents left behind, commands and services, and macOS itself (read-only).
struct ProcessesView: View {
    @Bindable var model: BurrowModel
    @State private var tick = 0

    var body: some View {
        Page {
            PageHead(title: title, lede: lede) {
                HStack(spacing: 6) {
                    Text("Sort by").font(Typo.body(13)).foregroundStyle(Ink.muted)
                    sortButton("Memory", cpu: false)
                    sortButton("CPU", cpu: true)
                }
            }
            if let s = model.procs {
                findings(s)
                agents(s)
                leftovers(s)
                apps(s)
                background(s)
                system(s)
                Lede(text: "Memory is what macOS charges each program, as Activity Monitor shows it: what's in RAM plus what was compressed or swapped. For macOS's own processes Burrow can only see the part in RAM. CPU is a share of one core, so a busy app can pass 100%. Hover over a row for its command line; tokens and keys in it are hidden.", size: 13)
            } else {
                Progress(text: "Reading processes…")
            }
        }
        .task {
            // Live while the tab is open; the task ends when you switch tabs.
            // It waits while the window is closed or covered, and slows down behind another app.
            while !Task.isCancelled && model.liveProcesses {
                if model.windowVisible {
                    await model.sampleProcesses()
                    if tick % 5 == 0 { if let st = await Mole.status() { model.status = st } }
                    tick += 1
                }
                try? await Task.sleep(for: .seconds(NSApp.isActive ? 3 : 10))
            }
        }
    }

    // MARK: Head

    var title: String {
        guard let s = model.procs else { return "Processes" }
        let top = s.groups.filter { $0.kind != .system }.max { key($0) < key($1) }
        guard let top else { return "Processes" }
        return model.procSortCPU ? "\(top.name) is busiest" : "\(top.name) uses the most"
    }

    var lede: String {
        guard let s = model.procs else { return "Apps, coding agents, background commands and services: what each is using, and a way to stop it." }
        var parts = ["\(s.all.count) processes"]
        if let m = model.status?.memory {
            parts.append("\(Int(m.used_percent ?? 0))% of \(Fmt.bytes(m.total)) memory in use" + (m.pressure.map { ", pressure \($0)" } ?? ""))
            if (m.swap_used ?? 0) > 0 { parts.append("\(Fmt.bytes(m.swap_used)) swapped") }
        }
        if let c = model.status?.cpu?.usage { parts.append("CPU \(Int(c))%") }
        return parts.joined(separator: " · ") + ". Updates every few seconds while this tab is on screen."
    }

    func sortButton(_ t: String, cpu: Bool) -> some View {
        Button(t) { model.procSortCPU = cpu }
            .buttonStyle(.plain)
            .font(Typo.body(13, model.procSortCPU == cpu ? .medium : .regular))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(model.procSortCPU == cpu ? Ink.ink : Ink.muted)
            .background(model.procSortCPU == cpu ? Ink.sage : .clear, in: RoundedRectangle(cornerRadius: 2))
    }

    func key(_ g: ProcGroup) -> Double { model.procSortCPU ? g.cpu : g.memory }
    func sorted(_ gs: [ProcGroup]) -> [ProcGroup] { gs.sorted { key($0) > key($1) } }
    func totals(_ gs: [ProcGroup]) -> String {
        "\(Fmt.bytes(gs.reduce(0) { $0 + $1.memory })) · \(Int(gs.reduce(0) { $0 + $1.cpu }))% CPU"
    }

    // MARK: Worth a look

    @ViewBuilder func findings(_ s: ProcessSnapshot) -> some View {
        let left = s.leftBehind
        let busy = sorted(s.groups.filter { $0.kind != .system && $0.cpu >= 60 }).prefix(3)
        let sessions = s.groups(.agent)
        let helperNames = sessions.flatMap { $0.helpers.filter { $0 != "shell" } }
        let helpers = helperNames.count
        let repeated = Dictionary(grouping: helperNames, by: { $0 }).filter { $0.value.count > 1 }.sorted { $0.value.count > $1.value.count }
        let idle = sessions.filter { $0.idle(now: s.at) }
        let parked = s.parked.prefix(4)
        let swap = model.status?.memory?.swap_used ?? 0
        if !left.isEmpty || !busy.isEmpty || sessions.count >= 3 || !idle.isEmpty || !parked.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Worth a look")
                if !left.isEmpty {
                    let mem = left.reduce(0) { $0 + $1.memory }
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(Fmt.plural(left.reduce(0) { $0 + $1.count }, "process", "processes")) left behind by coding agents").font(Typo.body(15, .medium))
                            Text("Their session or terminal is gone, but they're still running: \(left.map(\.name).countedList).")
                                .font(Typo.body(13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SizeText(bytes: mem)
                        Button("Stop them") { Task { await model.stop(left) } }.buttonStyle(LinkButton(negative: true)).frame(width: 84, alignment: .trailing)
                    }
                }
                ForEach(Array(parked)) { g in
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(g.name) holds \(Fmt.bytes(g.memory)), but only \(Fmt.bytes(g.resident)) of it is in RAM").font(Typo.body(15, .medium))
                            Text("macOS compressed or swapped most of the rest (some can be graphics memory)." + (swap > 4 * Fmt.GB ? " If you're done with it, \(g.kind == .app ? "quitting" : "stopping") it is the quickest way to shrink the \(Fmt.bytes(swap)) in swap." : ""))
                                .font(Typo.body(13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SizeText(bytes: g.memory)
                        action(g).frame(width: 84, alignment: .trailing)
                    }
                }
                ForEach(Array(busy)) { g in
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(g.name) is using \(Int(g.cpu))% CPU").font(Typo.body(15, .medium))
                            Text(busyNote(g)).font(Typo.body(13)).foregroundStyle(Ink.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SizeText(bytes: g.memory)
                        action(g).frame(width: 84, alignment: .trailing)
                    }
                }
                if sessions.count >= 3 || !idle.isEmpty {
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(Fmt.plural(sessions.count, "coding-agent session")) open, with \(Fmt.plural(helpers, "helper"))").font(Typo.body(15, .medium))
                            Text((idle.isEmpty ? "" : "\(idle.count) \(idle.count == 1 ? "has" : "have") been open for more than a day and \(idle.count == 1 ? "is" : "are") quiet now, holding \(Fmt.bytes(idle.reduce(0) { $0 + $1.memory })). ")
                                 + "Each session starts its own MCP servers"
                                 + (repeated.isEmpty ? "." : " (\(repeated.prefix(3).map { "\($0.key) ×\($0.value.count)" }.joined(separator: ", "))).")
                                 + " Stop the ones you're done with below.")
                                .font(Typo.body(13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SizeText(bytes: sessions.reduce(0) { $0 + $1.memory })
                        Color.clear.frame(width: 84)
                    }
                }
            }
        }
    }

    func busyNote(_ g: ProcGroup) -> String {
        let since = g.startedAt.map { " Started " + $0.formatted(.relative(presentation: .named)) + "." } ?? ""
        switch g.kind {
        case .app: return "Across \(Fmt.plural(g.count, "process", "processes")).\(since)"
        case .agent: return "A session that's working right now.\(since)"
        default: return "Busy the whole time it's been running uses battery and makes the fans spin.\(since)"
        }
    }

    // MARK: Sections

    @ViewBuilder func agents(_ s: ProcessSnapshot) -> some View {
        let gs = sorted(s.groups(.agent))
        if !gs.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Coding agents", totals(gs))
                ForEach(gs) { g in
                    row(g, icon: "terminal") {
                        HStack(spacing: 8) {
                            Text(g.name).font(Typo.body(15, .medium))
                            if g.detached { Tag(text: "Nothing holds it", tone: .warn) }
                            else if g.idle(now: s.at) { Tag(text: "Quiet for now", tone: .plain) }
                        }
                        Text(agentLine(g)).font(Typo.body(13)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                        let h = g.helpers.filter { $0 != "shell" }
                        if !h.isEmpty {
                            Text(h.countedList).font(Typo.mono(11)).foregroundStyle(Ink.muted2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    func agentLine(_ g: ProcGroup) -> String {
        var parts: [String] = []
        parts.append(g.host.map { "in \($0)" } ?? "no app or terminal")
        if let f = model.agentFolders[g.id], !f.isEmpty { parts.append(f) }
        if let d = g.startedAt { parts.append("started " + d.formatted(.relative(presentation: .named))) }
        parts.append(Fmt.plural(g.count, "process", "processes"))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder func leftovers(_ s: ProcessSnapshot) -> some View {
        let gs = sorted(s.groups(.leftover))
        if !gs.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Left behind", totals(gs))
                ForEach(gs) { g in
                    row(g, icon: "questionmark.square.dashed") {
                        Text(g.name).font(Typo.body(15, .medium))
                        Text(Grouper.short(g.root)).font(Typo.mono(11)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                        Text(since(g)).font(Typo.body(13)).foregroundStyle(Ink.muted)
                    }
                }
            }
        }
    }

    @ViewBuilder func apps(_ s: ProcessSnapshot) -> some View {
        let all = sorted(s.groups(.app))
        let gs = model.procShowAllApps ? all : Array(all.prefix(12))
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead(title: "Apps") { Text(totals(all)) }
                ForEach(gs) { g in
                    row(g, appIcon: g.appPath) {
                        (Text(g.name).font(Typo.body(15, .medium)) + Text(" · \(g.count)").foregroundColor(Ink.muted)).lineLimit(1)
                    }
                }
                if all.count > 12 {
                    Button(model.procShowAllApps ? "Show fewer" : "Show all \(all.count)") { model.procShowAllApps.toggle() }
                        .buttonStyle(LinkButton(size: 13)).padding(.top, 12)
                }
            }
        }
    }

    @ViewBuilder func background(_ s: ProcessSnapshot) -> some View {
        let gs = sorted(s.groups(.background)).filter { $0.memory >= 5 * 1024 * 1024 || $0.cpu >= 1 }
        if !gs.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Commands and services", totals(gs))
                ForEach(gs.prefix(25)) { g in
                    row(g, icon: g.launchdLabel != nil ? "gearshape" : "chevron.left.forwardslash.chevron.right") {
                        HStack(spacing: 8) {
                            Text(g.name).font(Typo.body(15, .medium))
                            if g.launchdLabel != nil { Tag(text: "Restarts on its own", tone: .plain) }
                        }
                        Text(g.launchdLabel ?? Grouper.short(g.root)).font(Typo.mono(11)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
    }

    @ViewBuilder func system(_ s: ProcessSnapshot) -> some View {
        let all = s.groups(.system)
        let gs = sorted(all).prefix(6)
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead(title: "macOS") { Text("\(all.reduce(0) { $0 + $1.count }) processes · " + totals(all)) }
                ForEach(Array(gs)) { g in
                    row(g, icon: "apple.logo") { Text(g.name).font(Typo.body(15, .medium)).lineLimit(1) }
                }
                Text("macOS's own processes. Burrow only shows them: they restart, or the Mac needs them.")
                    .font(Typo.body(13)).foregroundStyle(Ink.muted).padding(.top, 12)
            }
        }
    }

    // MARK: Rows

    func row<Label: View>(_ g: ProcGroup, icon: String? = nil, appIcon: String? = nil, @ViewBuilder label: () -> Label) -> some View {
        let max = (model.procSortCPU ? model.procs?.maxCPU : model.procs?.maxMemory) ?? 1
        return RuledRow(minHeight: 52) {
            Group {
                if let appIcon { Image(nsImage: AppIcons.icon(appIcon)).resizable() }
                else if let icon { Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Ink.muted) }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) { label() }
                .frame(maxWidth: .infinity, alignment: .leading)
            Meter(fraction: key(g) / Swift.max(max, 1), color: g.cpu >= 60 ? Ink.neg : g.kind == .system ? Ink.ruleStrong : Ink.ink)
                .frame(width: 120)
            Text(g.cpu >= 0.05 ? String(format: g.cpu >= 10 ? "%.0f%%" : "%.1f%%", g.cpu) : "–")
                .font(Typo.mono(13)).monospacedDigit().foregroundStyle(g.cpu >= 60 ? Ink.neg : Ink.ink)
                .frame(width: 60, alignment: .trailing)
            SizeText(bytes: g.memory)
            action(g).frame(width: 84, alignment: .trailing)
        }
        .help(Grouper.short(g.root) + (g.memory > g.resident ? "\n\(Fmt.bytes(g.resident)) in RAM; the other \(Fmt.bytes(g.memory - g.resident)) is compressed, swapped or graphics memory" : ""))
    }

    @ViewBuilder func action(_ g: ProcGroup) -> some View {
        if g.kind == .app {
            if g.quittable { Button("Quit") { Task { await model.quitApp(g) } }.buttonStyle(LinkButton(negative: true)) } else { Color.clear }
        } else if g.stoppable {
            Button("Stop") { Task { await model.stop([g]) } }.buttonStyle(LinkButton(negative: true))
        } else {
            Color.clear
        }
    }

    func since(_ g: ProcGroup) -> String {
        g.startedAt.map { "Started " + $0.formatted(.relative(presentation: .named)) + ", still running" } ?? ""
    }
}

/// App icons, kept: the list redraws every few seconds and asking the workspace each time is slow.
@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ path: String) -> NSImage {
        if let i = cache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        cache[path] = i
        return i
    }
}
