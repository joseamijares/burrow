import AppKit
import Observation
import SwiftUI
@preconcurrency import UserNotifications

public enum Tab: String, CaseIterable, Identifiable, Sendable {
    // In sidebar order: the shortcuts follow it.
    case overview, clean, files, developer, apps, processes, startup, optimize, monitor, tools, schedule
    public var id: String { rawValue }

    /// The sidebar's sections. Overview sits above them on its own.
    public enum Section: String, CaseIterable, Sendable {
        case space = "Free up space", speed = "Speed up", manage = "Manage"
        public var tabs: [Tab] { Tab.allCases.filter { $0.section == self } }
    }
    public var section: Section? {
        switch self {
        case .overview: nil
        case .clean, .files, .developer, .apps: .space
        case .processes, .startup, .optimize, .monitor: .speed
        case .tools, .schedule: .manage
        }
    }
    public var icon: String {
        switch self {
        case .overview: "square.grid.2x2"; case .clean: "sparkles"; case .files: "doc"; case .developer: "hammer"
        case .apps: "app"; case .processes: "cpu"; case .startup: "power"; case .optimize: "bolt"; case .monitor: "waveform.path.ecg"
        case .tools: "wrench.and.screwdriver"; case .schedule: "calendar"
        }
    }
    /// ⌘1…⌘9, then ⌘0 for the tenth. The eleventh (Schedule) has none.
    public var shortcut: Character? {
        guard let i = Self.allCases.firstIndex(of: self), i < 10 else { return nil }
        return Character(String((i + 1) % 10))
    }
    public var title: String {
        switch self {
        case .overview: "Overview"; case .clean: "Clean"; case .optimize: "Optimize"; case .processes: "Processes"; case .startup: "Login items"; case .apps: "Apps"; case .tools: "Tools"
        case .files: "Old files"; case .developer: "Developer"; case .monitor: "Monitor"; case .schedule: "Schedule"
        }
    }
}

/// What Burrow remembers between launches (native-state.json).
struct SavedState: Codable {
    var scan: CleanScan?
    var apps: [InstalledApp]?
    var tools: [Tool]?
    var old: [OldFile]?
    var dev: DevScan?
    var when: [String: When]?
    var moleLatest: String?
    var moleCheckedAt: Date?
    var optimize: OptimizeReport?
    var startup: StartupScan?
}

/// Everything the window and the menu bar panel show, and every action they offer.
@MainActor
@Observable
public final class BurrowModel {
    public enum Phase { case starting, needsMole, ready }

    public var phase: Phase = .starting
    public var tab: Tab = .overview
    public var hasDiskAccess = DiskAccess.granted
    public var onboardingDismissed = UserDefaults.standard.bool(forKey: "onboardingDismissed")

    // Mole
    public var moleVersion = ""
    public var moleViaBrew = false
    public var moleLatest: String?
    var moleCheckedAt: Date?
    public var moleUpdating = false
    public var moleInstallLog = ""

    // Scans
    public var status: MoleStatus?
    public var processes: [ProcessGroup] = []
    /// The Processes tab's live view; sampled only while that tab is open.
    public var procs: ProcessSnapshot?
    public var procSortCPU = false
    /// Off for the sample model, so snapshots show the sample, not this Mac.
    @ObservationIgnored public var liveProcesses = true
    public var procShowAllApps = false
    /// Agent sessions' working folders, by group id (looked up once per session).
    public var agentFolders: [String: String] = [:]
    public var scan: CleanScan?
    public var scanFresh = false
    public var scanProgress: String?
    public var excluded: Set<String> = []
    public var expanded: Set<String> = []
    public var children: [String: [CleanItem]] = [:]
    public var loadingChildren: Set<String> = []
    public var protectedInScan: [String: String] = [:]

    public var apps: [InstalledApp]?
    public var appsBusy = false
    public var appFilter: AppFilter?
    public var tools: [Tool]?
    public var toolsBusy = false
    public var old: [OldFile]?
    public var oldBusy = false
    public var oldSelected: Set<String> = []
    public var dev: DevScan?
    public var devBusy = false
    public var devSelected: Set<String> = []
    /// What the running developer scan has done so far.
    public var devProgress: String?
    /// `dev` holds only part of a scan. It's shown but never saved, so the next launch scans again.
    @ObservationIgnored var devPartial = false
    /// Something on the Developer page is on its way to the Trash.
    public private(set) var devMoving = false
    @ObservationIgnored private var devScanWaiting = false
    /// Tests put a stand-in here.
    @ObservationIgnored var workingFolders: @Sendable () async -> [(folder: String, program: String)]? = { await Scanners.workingFolders() }
    /// What's in the Trash; nil until read, or when macOS won't let Burrow look.
    public internal(set) var trash: [TrashItem]?
    @ObservationIgnored var trashLook = 0
    public var net: NetCheck?
    public var netBusy = false
    public var optimize: OptimizeReport?
    /// What starts at login (Login items). Read on the first visit, then on request.
    public var startup: StartupScan?
    public var startupLoading = false
    /// Counts removals, so a scan that started before one doesn't bring the item back.
    @ObservationIgnored var startupRemovals = 0
    @ObservationIgnored var readStartup: @Sendable () async -> StartupScan = { await Scanners.startup() }
    /// The item whose "How to remove" steps are open.
    public var startupHelp: String?
    public var optimizeProgress: String?

    // Schedules and history
    public var routinesOn: [String: Bool] = [:]
    public var when: [String: When] = [:]
    public var history: [HistoryEntry] = []
    public var sweepPending = false

    // Actions in flight, the confirmation sheet, toasts
    public var busy: String?
    public var pendingPlan: Plan?
    var pendingContinuation: CheckedContinuation<Approved?, Never>?
    public var uninstallSheet: UninstallRequest?
    public var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var ticks = 0

    public var openWindow: (() -> Void)?

    public enum AppFilter: String, CaseIterable { case unused, largest, all }

    public init() {}

    // MARK: Start

    public func start() async {
        phase = .starting
        try? Paths.makeFolders()
        Mole.restoreWhitelistIfInterrupted()
        load()
        hasDiskAccess = DiskAccess.granted
        guard await Mole.executable() != nil else { phase = .needsMole; return }
        let v = await Mole.version()
        moleVersion = v.version
        moleViaBrew = v.viaBrew
        for r in Routine.all { routinesOn[r.id] = r.isOn }
        let schedules = await Scheduler.refresh(when)
        for r in schedules.unloaded { routinesOn[r.id] = false }
        if let warning = Self.warning(unloaded: schedules.unloaded, outdated: schedules.outdated) { show(warning) }
        sweepPending = FileManager.default.fileExists(atPath: Paths.sweepPending.path)
        history = History.load()
        phase = .ready
        Task { await refreshTrash() }
        await refreshStatus()
        Task { await checkMole(force: false) }
        scanClean()
        if hasDiskAccess {
            if old == nil { Task { await scanOld() } }
            if dev == nil { Task { await scanDev() } }
        }
        if apps == nil { Task { await scanApps() } }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: Paths.state), let s = try? JSONDecoder().decode(SavedState.self, from: data) else {
            when = Self.prototypeSchedules()
            return
        }
        scan = s.scan?.groupingTrash(); apps = s.apps; tools = s.tools; old = s.old; dev = s.dev
        when = s.when ?? Self.prototypeSchedules()
        moleLatest = s.moleLatest; moleCheckedAt = s.moleCheckedAt
        optimize = s.optimize
        startup = s.startup
        if let scan { excluded = defaultExclusions(scan) }
        oldSelected = Set(oldDefaults)
        devSelected = dev?.suggestedBuilds ?? []
    }

    /// Times set in the Claude-app prototype (its state.json), so its schedules carry over.
    static func prototypeSchedules() -> [String: When] {
        guard let data = try? Data(contentsOf: Paths.appSupport.appendingPathComponent("state.json")),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sched = o["sched"] as? [String: [String: Any]] else { return [:] }
        var out: [String: When] = [:]
        for (id, s) in sched {
            guard let r = Routine.all.first(where: { $0.id == id }) else { continue }
            var w = r.defaultWhen
            if let h = s["hour"] as? Int { w.hour = h }
            if let m = s["minute"] as? Int { w.minute = m }
            if let d = s["weekday"] as? Int { w.weekday = d }
            if let d = s["day"] as? Int { w.day = d }
            out[id] = w
        }
        return out
    }

    func save() {
        let s = SavedState(scan: scan, apps: apps, tools: tools, old: old, dev: devPartial ? nil : dev, when: when, moleLatest: moleLatest, moleCheckedAt: moleCheckedAt, optimize: optimize, startup: startup)
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: Paths.state, options: .atomic) }
    }

    public func recheckAccess() {
        hasDiskAccess = DiskAccess.granted
        if hasDiskAccess {
            Task { await scanOld() }
            Task { await scanDev() }
        }
    }

    public func dismissOnboarding() {
        onboardingDismissed = true
        UserDefaults.standard.set(true, forKey: "onboardingDismissed")
    }

    // MARK: Toasts and confirmation

    public func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    /// Shows the plan and waits for the person. nil = cancelled.
    public func ask(_ plan: Plan) async -> Approved? {
        openWindow?()
        pendingContinuation?.resume(returning: nil)
        pendingPlan = plan
        return await withCheckedContinuation { pendingContinuation = $0 }
    }

    public func answer(_ yes: Bool) {
        guard let plan = pendingPlan else { return }
        pendingPlan = nil
        let c = pendingContinuation
        pendingContinuation = nil
        c?.resume(returning: yes ? Approved(plan) : nil)
    }

    func notify(_ body: String) {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let content = UNMutableNotificationContent()
            content.title = "Burrow"
            content.body = body
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // MARK: Numbers

    /// Something is ticked, even if Mole couldn't measure it.
    var anythingTicked: Bool {
        guard let scan else { return false }
        return scan.categories.contains { $0.items.contains { !excluded.contains($0.path) } }
            || (scan.steps ?? []).contains { s in s.keepPath.map { !excluded.contains($0) } ?? false }
    }
    /// What a clean would also run now, without the steps you unticked.
    var stepsToRun: [CleanStep] { (scan?.steps ?? []).filter { s in s.keepPath.map { !excluded.contains($0) } ?? true } }
    /// A part you kept is still being measured, so the total isn't right yet.
    var measuringKept: Bool { loadingChildren.contains { p in excluded.contains { $0.hasPrefix(p + "/") } } }

    public var cleanSelected: Double {
        (scan?.categories ?? []).flatMap(\.items).filter { !excluded.contains($0.path) }.reduce(0) { $0 + sizeToClean($1) }
    }

    /// A ticked row's size without the parts of it you kept.
    func sizeToClean(_ it: CleanItem) -> Double {
        max(0, it.size - (children[it.path] ?? []).filter { excluded.contains($0.path) }.reduce(0) { $0 + $1.size })
    }

    var oldDefaults: [String] {
        (old ?? []).filter { $0.kind == .installer && $0.path.range(of: #"\.(pkg|mpkg|xip)$"#, options: [.regularExpression, .caseInsensitive]) != nil
            && $0.path.hasPrefix(Paths.home + "/Downloads/") && (Fmt.days($0.last) ?? 0) >= 30 }.map(\.path)
    }

    public var oldTotal: Double { (old ?? []).reduce(0) { $0 + $1.size } }
    public var devTotal: Double { dev?.leftoverBytes ?? 0 }
    /// Without the Trash, which Clean leaves alone unless you tick it. TrashBanner shows that.
    public var reclaimSafe: Double { (scan?.total ?? 0) - (scan?.categories.flatMap(\.items).filter(\.isTrash).reduce(0) { $0 + $1.size } ?? 0) }
    public var reclaimReview: Double { oldTotal + devTotal }
    public var reclaimAll: Double { reclaimSafe + reclaimReview }
    public var unusedApps: [InstalledApp] { (apps ?? []).filter { $0.isUnused() } }

    public var moleUpdate: String? {
        guard let latest = moleLatest, !moleVersion.isEmpty, Self.newer(latest, than: moleVersion) else { return nil }
        return latest
    }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<3 where (i < x.count ? x[i] : 0) != (i < y.count ? y[i] : 0) { return (i < x.count ? x[i] : 0) > (i < y.count ? y[i] : 0) }
        return false
    }

    public var statusLine: String {
        if let busy { return busy }
        if let p = scanProgress { return "Scanning: " + p }
        if let p = optimizeProgress { return "Optimize: " + p }
        if let scan { return "Last scan " + Fmt.ago(scan.at.timeIntervalSince1970) }
        return ""
    }

    // MARK: Status and monitor

    /// The main window is on screen: not closed, minimized or fully covered. Live sampling waits for it,
    /// so Burrow costs next to nothing while it sits in the menu bar.
    public var windowVisible: Bool {
        NSApp?.windows.contains { $0.canBecomeMain && $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
    }

    /// Every 20 seconds. `mo status` takes Mole a few seconds of work, so with no window to show it in,
    /// Burrow asks once every two minutes (the menu bar panel asks again when it opens).
    func tick() async {
        ticks += 1
        if scanFresh && !cleanReady { scanFresh = false }
        guard windowVisible || ticks % 6 == 0 else { return }
        await refreshStatus()
    }

    public func refreshStatus() async {
        if let s = await Mole.status() { status = s }
        if liveProcesses { await sampleProcesses() }
    }

    public func netCheck() async {
        netBusy = true
        net = await Scanners.netCheck()
        netBusy = false
    }

    public func quit(_ p: ProcessGroup) async {
        guard let path = p.appPath else { return }
        guard await ask(Plan(kind: "quit", title: "Quit \(p.name)?", body: "\(p.name) is asked to quit normally, so it can save your work first.",
                             confirm: "Quit \(p.name)", destructive: false)) != nil else { return }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }
        apps.forEach { $0.terminate() }
        show(apps.isEmpty ? "\(p.name) isn't running as an app." : "Asked \(p.name) to quit.")
        try? await Task.sleep(for: .seconds(2.5))
        if liveProcesses { await sampleProcesses() }
    }

    public func flushDNS() async {
        let r = await Shell.run("/usr/bin/osascript", ["-e", "do shell script \"dscacheutil -flushcache; killall -HUP mDNSResponder\" with administrator privileges"])
        if r.ok {
            ActionRunner.record("flush-dns", freed: 0, note: nil)
            history = History.load()
            show("DNS cache flushed.")
        } else {
            show("DNS flush was cancelled.")
        }
    }

    // MARK: Clean

    func defaultExclusions(_ scan: CleanScan) -> Set<String> {
        var out = Set<String>()
        protectedInScan = [:]
        for c in scan.categories {
            for i in c.items {
                // The Trash is Burrow's undo for everything it moves there: unticked unless you tick it.
                if i.isTrash { out.insert(i.path) }
                if let why = Guard.protectedFromCleaning(i.path) { out.insert(i.path); protectedInScan[i.path] = why }
            }
        }
        return out
    }

    /// Mole looks again when it cleans, so an old preview no longer says what would go.
    static let previewLasts: TimeInterval = 30 * 60
    var cleanReady: Bool { scanFresh && Date().timeIntervalSince(scan?.at ?? .distantPast) < Self.previewLasts }

    /// What stays unticked after a new check: the defaults, plus what you had unticked that is still listed.
    /// A ticked Trash is never carried over.
    func exclusions(for new: CleanScan, keeping before: Set<String>) -> Set<String> {
        let listed = Set(new.categories.flatMap(\.items).map(\.path) + (new.steps ?? []).compactMap(\.keepPath))
        return defaultExclusions(new).union(before.filter { p in
            listed.contains(p) || listed.contains { p.hasPrefix($0 + "/") }
        })
    }

    public func scanClean() {
        guard scanProgress == nil else { return }
        scanProgress = "starting Mole…"
        Task {
            let result: CleanScan
            do {
                result = try await checker { [weak self] line in
                    Task { @MainActor in if self?.scanProgress != nil { self?.scanProgress = line } }
                }
            } catch {
                // The list on screen is from before: it stays, but nothing can be cleaned from it.
                scanProgress = nil
                scanFresh = false
                show("Couldn't check what there is to clean. \(error.localizedDescription)")
                return
            }
            scan = result
            scanFresh = true
            scanProgress = nil
            children = [:]
            expanded = []
            excluded = exclusions(for: result, keeping: excluded)
            // Reopen the folders you kept part of, so the total leaves those parts out.
            let rows = result.categories.flatMap(\.items), listed = Set(rows.map(\.path))
            let parts = excluded.subtracting(listed)
            for it in rows where parts.contains(where: { $0.hasPrefix(it.path + "/") }) { expand(it) }
            save()
            if result.categories.isEmpty && (result.steps ?? []).isEmpty { show("Mole found nothing to clean right now.") }
        }
    }

    public func toggle(category c: CleanCategory) {
        let allOn = c.items.allSatisfy { !excluded.contains($0.path) }
        for i in c.items where protectedInScan[i.path] == nil {
            if allOn { excluded.insert(i.path) } else { excluded.remove(i.path) }
        }
    }

    public func toggle(path: String) {
        guard protectedInScan[path] == nil else { return }
        if excluded.contains(path) { excluded.remove(path) } else { excluded.insert(path) }
    }

    public func expand(_ item: CleanItem) {
        if expanded.contains(item.path) { expanded.remove(item.path); return }
        expanded.insert(item.path)
        guard children[item.path] == nil else { return }
        loadingChildren.insert(item.path)
        let kept = excluded.filter { $0.hasPrefix(item.path + "/") }
        Task {
            children[item.path] = await Mole.children(of: item.path, kept: kept)
            loadingChildren.remove(item.path)
        }
    }

    /// Tests put a stand-in here, so none of them can reach a real clean.
    @ObservationIgnored var cleaner: @Sendable (Approved, [String], Bool) async throws -> (result: Shell.Result, freed: Double) = {
        try await Mole.clean($0, keep: $1, emptyTrash: $2)
    }
    @ObservationIgnored var checker: @Sendable (@escaping @Sendable (String) -> Void) async throws -> CleanScan = { try await Mole.dryRun(progress: $0) }

    public func runClean() async {
        guard cleanReady, let scan else { scanClean(); return }
        let sel = cleanSelected, previewAt = scan.at
        let keep = Array(excluded).sorted()
        let cleaned = scan.categories.flatMap(\.items).filter { !excluded.contains($0.path) }
        let emptyTrash = cleaned.contains(where: \.isTrash)
        let unmeasured = cleaned.count { $0.unmeasured == true }
        let steps = stepsToRun
        var body = "Mole deletes these caches, logs and leftovers for good. Apps rebuild caches as needed."
        if emptyTrash { body += " Mole also empties the Trash, including anything Burrow moved there." }
        if !keep.isEmpty { body += " \(Fmt.plural(keep.count, "item")) you unticked stay." }
        if unmeasured > 0 { body += " Mole couldn't measure \(Fmt.plural(unmeasured, "item")), so the total may be higher." }
        if !steps.isEmpty { body += "\n\nMole also cleans up inside other tools, which isn't in the total: \(steps.map(\.name).joined(separator: ", "))." }
        let what = sel > 0 ? Fmt.bytes(sel) : cleaned.isEmpty ? "other tools" : Fmt.plural(cleaned.count, "item")
        let plan = Plan(kind: "clean", title: "Clean \(what)?", body: body,
                        paths: cleaned.map { PlannedPath(path: $0.path, size: sizeToClean($0)) }, commands: ["mo clean 2>&1"],
                        confirm: "Clean \(what)")
        guard let ok = await ask(plan) else { return }
        // "Scan again" in the menu bar can replace the list while the question is open.
        guard self.scan?.at == previewAt else {
            show("The list was checked again while the question was open. Look it over, then press Clean.")
            return
        }
        guard cleanReady else {
            show("That list got old while the question was open. Checking again first.")
            scanClean(); return
        }
        busy = "Cleaning with Mole…"
        let result: Shell.Result, freed: Double
        do { (result, freed) = try await cleaner(ok, keep, emptyTrash) } catch {
            // Mole never started: what you unticked and the list stay as they are.
            busy = nil
            show("Nothing was cleaned. \(error.localizedDescription)")
            return
        }
        busy = nil
        var said = Self.cleanResult(result, freed: freed)
        if Mole.whitelistNeedsRestoring { said.toast += " Burrow couldn't put Mole's keep list back yet. It tries again before the next clean and when Burrow opens." }
        ActionRunner.record("clean", freed: freed, note: said.note, code: result.ok ? nil : Int(result.code))
        history = History.load()
        notify(said.notification)
        show(said.toast)
        excluded = []   // what you unticked was for this run only
        Task { await refreshTrash() }
        self.scan = nil
        scanFresh = false
        save()
        scanClean()
        await refreshStatus()
    }

    /// What to say after a clean: "Cleaned" only when Mole finished.
    static func cleanResult(_ r: Shell.Result, freed: Double) -> (note: String?, notification: String, toast: String) {
        if r.ok { return (nil, "Burrow freed \(Fmt.bytes(freed)).", "Cleaned. \(Fmt.bytes(freed)) freed.") }
        let some = freed > 0 ? " \(Fmt.bytes(freed)) was freed before it stopped." : ""
        if r.timedOut {
            return ("Stopped after 30 minutes", "The clean didn't finish.\(some)", "The clean took over 30 minutes and was stopped.\(some)")
        }
        return ("Mole exited with \(r.code)", "The clean didn't finish.\(some)", "Mole stopped with an error (\(r.code)).\(some) \(r.tail)")
    }

    /// What "Always keep unticked" would add. Not the Trash: it stays unticked by itself, and on
    /// Mole's whitelist it could never be ticked again.
    var keepable: [String] { excluded.filter { CleanItem.trashFolder(of: $0) == nil }.sorted() }

    public func keepForever() async {
        let keep = keepable
        guard !keep.isEmpty, await ask(Plan(kind: "whitelist", title: "Always keep these?",
                                            body: "Adds them to Mole's whitelist, so neither Burrow nor mo clean will delete them again.",
                                            paths: keep.map { PlannedPath(path: $0, size: 0) }, confirm: "Add to whitelist", destructive: false)) != nil else { return }
        do { try Mole.keepForever(keep); show("Added to the whitelist.") }
        catch { show("Not added. \(error.localizedDescription)") }
    }

    // MARK: Optimize

    /// Mole's optimize dry run: what each task would do. Changes nothing.
    public func previewOptimize() {
        guard optimizeProgress == nil else { return }
        optimizeProgress = "starting Mole…"
        Task {
            let r = await Mole.optimizePreview { [weak self] name in
                Task { @MainActor in if self?.optimizeProgress != nil { self?.optimizeProgress = name } }
            }
            optimizeProgress = nil
            if r.tasks.isEmpty { show("Mole's optimize preview returned nothing. Try mo optimize --dry-run in Terminal."); return }
            optimize = r
            save()
        }
    }

    /// Runs `mo optimize` for real. Without a terminal Mole can't ask for the admin
    /// password, so it skips those tasks and runs the rest; Terminal covers the full run.
    public func runOptimize() async {
        guard busy == nil, optimizeProgress == nil else { return }
        let plan = Plan(kind: "optimize", title: "Optimize this Mac?",
                        body: "Mole refreshes Finder's thumbnail and icon caches and compacts system databases. It deletes for good: corrupted preference and recent-items files, app window states older than 30 days, download history, delivered notifications older than 30 days and usage data older than 90. It also stops Finder writing .DS_Store files on network and USB drives, and removes old App Nap tweaks. Your documents stay. Tasks that need an administrator password are skipped here; run those in Terminal.",
                        commands: [Mole.optimizeCommand(dryRun: false)], confirm: "Optimize", destructive: false)
        guard let ok = await ask(plan) else { return }
        busy = "Optimizing with Mole…"
        optimizeProgress = "starting Mole…"
        let r = await ActionRunner.run(ok, timeout: 45 * 60) { [weak self] line in
            let t = Fmt.stripANSI(line).trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("➤"), !t.contains("admin access") else { return }
            Task { @MainActor in self?.optimizeProgress = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        }
        optimizeProgress = nil
        busy = nil
        let report = OptimizeReport.parse(r.stdout)
        if report.tasks.isEmpty {
            ActionRunner.record("optimize", freed: 0, note: "Mole exited with \(r.code)", code: Int(r.code))
            history = History.load()
            show(r.timedOut ? "Optimize took too long and was stopped." : "Optimize did not run: \(r.tail)")
            return
        }
        optimize = report
        save()
        let applied = report.count(.applied), failed = report.count(.failed)
        var note = "\(Fmt.plural(applied, "change"))"
        if failed > 0 { note += ", \(failed) failed" }
        if report.adminSkipped { note += ", admin tasks skipped" }
        ActionRunner.record("optimize", freed: 0, note: note, code: failed > 0 ? Int(r.code) : nil)
        history = History.load()
        show(failed > 0 ? "Optimized with \(failed) failed \(failed == 1 ? "task" : "tasks"). See the list." : "Optimized. \(Fmt.plural(applied, "change")) made.")
        await refreshStatus()
    }

    public func optimizeInTerminal() async {
        guard await ask(Plan(kind: "optimize-terminal", title: "Run the full optimize in Terminal?",
                             body: "Opens Terminal and runs mo optimize there, so Mole can ask for your administrator password for the DNS, network, permission and Spotlight tasks. Burrow doesn't see that password. Come back and preview again afterwards.",
                             confirm: "Open Terminal", destructive: false)) != nil else { return }
        if !(await Mole.optimizeInTerminal()) { show("Could not open Terminal. Run mo optimize there yourself.") }
    }

    /// Stops a process Mole's diagnosis flagged, after checking the pid is still that program.
    public func stopRunaway(_ p: Runaway) async {
        let now = await Shell.run("/bin/ps", ["-o", "comm=", "-p", "\(p.pid)"], timeout: 10)
        let comm = now.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard now.ok, !comm.isEmpty, comm.localizedCaseInsensitiveContains(p.name) || p.name.localizedCaseInsensitiveContains((comm as NSString).lastPathComponent) else {
            show("Burrow couldn't confirm process \(p.pid) is still \(p.name), so it left it alone. Preview again for a fresh list."); return
        }
        guard await ask(Plan(kind: "quit", title: "Stop \(p.name)?", body: "\(p.detail). Burrow asks it to quit (SIGTERM), so it can save first. The app that owns it may start it again.",
                             confirm: "Stop \(p.name)", destructive: false)) != nil else { return }
        let r = await Shell.run("/bin/kill", ["-TERM", "\(p.pid)"], timeout: 10)
        show(r.ok ? "Asked \(p.name) to quit." : "Could not stop \(p.name): \(r.tail)")
        if r.ok { optimize?.notes.removeAll { $0 == p.detail || $0.contains("kill -TERM \(p.pid)") } ; save() }
    }

    public func openAutomationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
    }

    public func openLoginItems() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
    }

    // MARK: Mole updates

    public func checkMole(force: Bool) async {
        if !force, let at = moleCheckedAt, Date().timeIntervalSince(at) < 6 * 3600 { return }
        if let l = await Mole.latest() { moleLatest = l; moleCheckedAt = Date(); save() }
    }

    public func updateMole() async {
        guard let to = moleUpdate else { return }
        // Burrow runs Homebrew without its automatic update, so ask for one, or it won't know the new version.
        let cmd = moleViaBrew ? "brew update 2>&1 && brew upgrade mole 2>&1" : "mo update 2>&1"
        guard let ok = await ask(Plan(kind: "mole-update", title: "Update Mole to \(to)?",
                                      body: moleViaBrew ? "Runs brew update, then brew upgrade mole. Your whitelist and settings stay." : "Runs mo update. Your whitelist and settings stay.",
                                      commands: [cmd], confirm: "Update Mole", destructive: false)) else { return }
        moleUpdating = true
        busy = "Updating Mole…"
        let r = await ActionRunner.run(ok, timeout: 15 * 60)
        moleVersion = await Mole.version().version
        busy = nil
        moleUpdating = false
        if !r.ok { show("Mole update failed: \(r.tail)") }
        else if Self.newer(to, than: moleVersion) { show("Mole is still \(moleVersion). \(moleViaBrew ? "Homebrew may not have \(to) yet; try again later." : "Try mo update in Terminal.")") }
        else { show("Mole is now \(moleVersion).") }
    }

    public func installMole() async {
        moleInstallLog = "Running brew install mole…"
        let r = await Shell.sh("brew install mole 2>&1", timeout: 15 * 60) { [weak self] line in
            Task { @MainActor in self?.moleInstallLog = Fmt.stripANSI(line) }
        }
        moleInstallLog = r.ok ? "Mole installed." : "brew install mole failed: \(r.tail)"
        if r.ok { await start() }
    }

    // MARK: Apps

    public func scanApps() async {
        guard !appsBusy else { return }
        appsBusy = true
        let list = await Mole.apps()
        if !list.isEmpty { apps = list; save() } else { show("App scan found nothing. Is Mole working? Try mo uninstall --list in Terminal.") }
        appsBusy = false
    }

    public func beginUninstall(_ app: InstalledApp) async {
        guard !app.isProtected else { return }
        busy = "Finding everything \(app.name) left on this Mac…"
        let items = await Mole.leftovers(of: app)
        let cask = await Mole.cask(forApp: app.path)
        busy = nil
        openWindow?()
        uninstallSheet = UninstallRequest(app: app, items: items, cask: cask)
    }

    public func finishUninstall(_ req: UninstallRequest) async {
        uninstallSheet = nil
        let app = req.app
        let chosen = req.items.filter(\.on)
        guard !chosen.isEmpty else { return }
        let plan = Plan(kind: "uninstall", title: "Uninstall \(app.name)", body: "", paths: chosen.map { PlannedPath(path: $0.path, size: $0.size) },
                        confirm: "Move to Trash")
        // The checklist sheet is the preview; pressing its button approves exactly what is ticked.
        let approved = Approved(plan)
        let running = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == app.path || (!app.bundle.isEmpty && $0.bundleIdentifier == app.bundle) }
        if !running.isEmpty {
            guard await ask(Plan(kind: "quit", title: "Quit \(app.name) first?",
                                 body: "\(app.name) is open. Burrow asks it to quit so nothing is in use while it is removed.",
                                 confirm: "Quit \(app.name)", destructive: false)) != nil else { return }
            running.forEach { $0.terminate() }
            try? await Task.sleep(for: .seconds(2.5))
        }
        busy = "Moving \(app.name) to the Trash…"
        let agents = chosen.filter { $0.path.contains("/LaunchAgents/") && $0.path.hasSuffix(".plist") }
        let out = await ActionRunner.trash(approved, history: nil) {
            for a in agents { _ = await Shell.sh("launchctl bootout gui/$(id -u) \(Shell.quote(a.path)) 2>/dev/null; true", timeout: 20) }
        }
        let appGone = !FileManager.default.fileExists(atPath: app.path)
        var cask: String?
        if appGone {
            apps?.removeAll { $0.path == app.path }
            if let token = req.cask, req.forgetCask, await Mole.forgetCask(token) {
                cask = token
                tools?.removeAll { $0.kind == .cask && $0.name == token }
            }
        }
        Task { await refreshTrash() }
        // Give the history line its app name (trash() wrote a generic one).
        rewriteLastHistory(note: "\(app.name), \(Fmt.plural(out.moved.count, "item"))\(cask.map { ", Homebrew cask \($0) removed" } ?? "")")
        busy = nil
        save()
        if !out.failed.isEmpty || !appGone {
            show(appGone ? "\(out.failed.count) item(s) could not be moved; they are probably owned by the system or in use."
                 : "\(app.name) itself could not be moved, usually because it was installed for all users. In Terminal: mo uninstall \"\(app.uninstallName)\"")
        } else {
            show("\(app.name) and \(Fmt.plural(max(0, out.moved.count - 1), "related item")) moved to the Trash (\(Fmt.bytes(out.freed))). Empty the Trash to free the space.")
        }
    }

    func rewriteLastHistory(note: String) {
        guard var text = try? String(contentsOf: Paths.history, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let last = lines.last, let data = last.data(using: .utf8), var e = try? JSONDecoder().decode(HistoryEntry.self, from: data) else { return }
        e.note = note
        if let d = try? JSONEncoder().encode(e) { lines[lines.count - 1] = String(decoding: d, as: UTF8.self) }
        text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: Paths.history, atomically: true, encoding: .utf8)
        history = History.load()
    }

    // MARK: Tools

    public func scanTools() async {
        guard !toolsBusy else { return }
        toolsBusy = true
        tools = await Scanners.tools()
        save()
        toolsBusy = false
    }

    public func uninstall(_ t: Tool) async {
        guard !t.isProtected else { return }
        let extra = t.kind == .brew && t.flag == 1 ? " Its background service is stopped first."
            : t.kind == .node ? " Every global npm package installed under this version goes with it."
            : t.kind == .brew ? " brew autoremove then removes dependencies nothing else needs." : ""
        guard let ok = await ask(Plan(kind: "tool-uninstall", title: "Uninstall \(t.name)?",
                                      body: "Runs the command below and removes it for good, not to the Trash.\(extra) You can reinstall it later the same way you installed it.",
                                      paths: [PlannedPath(path: t.commandShown, size: t.bytes)], commands: [t.command], confirm: "Uninstall")) else { return }
        busy = "Uninstalling \(t.name)…"
        let r = await ActionRunner.run(ok, timeout: 600, freed: t.bytes)
        busy = nil
        if r.ok {
            tools?.removeAll { $0.id == t.id }
            ActionRunner.record("tool-uninstall", freed: t.kind == .cask ? 0 : t.bytes, note: "\(t.kind.rawValue) \(t.name)")
            history = History.load()
            save()
            show("\(t.name) uninstalled.")
        } else {
            show("Could not uninstall \(t.name): \(r.tail)")
        }
    }

    // MARK: Old files

    public func scanOld() async {
        guard !oldBusy else { return }
        oldBusy = true
        old = await Scanners.oldFiles()
        oldSelected = Set(oldDefaults)
        save()
        oldBusy = false
    }

    public func trashOld() async {
        let items = (old ?? []).filter { oldSelected.contains($0.path) }
        guard !items.isEmpty, let ok = await ask(Plan(kind: "trash-old", title: "Move \(Fmt.plural(items.count, "file")) to the Trash?",
                                                      body: "You can put them back from the Trash until it is emptied. The space is free after that.",
                                                      paths: items.map { PlannedPath.now($0.path, size: $0.size) }, confirm: "Move to Trash")) else { return }
        busy = "Moving to Trash…"
        let out = await ActionRunner.trash(ok)
        busy = nil
        old?.removeAll { out.moved.contains($0.path) }
        oldSelected.subtract(out.moved)
        Task { await refreshTrash() }
        history = History.load()
        save()
        show(out.summary)
    }

    // MARK: Developer

    /// Tests put a stand-in here.
    @ObservationIgnored var readDev: @Sendable (@escaping @Sendable (String) -> Void) async -> (text: String, ok: Bool) = { await Scanners.dev(onLine: $0) }

    /// The first scan fills the page as it goes. A later one keeps the last list until it's done.
    /// Nothing can be moved meanwhile: the scan may have measured it already and would list it again.
    public func scanDev() async {
        guard !devBusy else { return }
        guard !devMoving else { devScanWaiting = true; return }
        devBusy = true
        defer { devBusy = false; devProgress = nil }
        let first = dev == nil || devPartial, read = readDev
        if first { devSelected = [] }
        let (lines, feed) = AsyncStream.makeStream(of: String.self)
        async let finished = { let r = await read { feed.yield($0) }; feed.finish(); return r }()
        var text = "", shown = Date.distantPast, offered: Set<String> = []
        // Ticks what turned out to be idle, once: what you untick meanwhile stays unticked. A newer
        // folder found later in the same worktree takes that worktree's ticks back.
        func offer(_ d: DevScan) {
            let now = d.suggestedBuilds
            devSelected.subtract(offered.subtracting(now))
            devSelected.formUnion(now.subtracting(offered))
            offered.formUnion(now)
        }
        // Login items can remove a launch agent while the scan runs, so one that is gone isn't listed.
        func parse(_ text: String) -> DevScan {
            var d = DevScan.parse(text)
            d.launchAgents.removeAll { !FileManager.default.fileExists(atPath: $0.file) }
            return d
        }
        for await l in lines {
            text += l + "\n"
            guard -shown.timeIntervalSinceNow > 0.4 else { continue }
            shown = Date()
            let d = parse(text)
            devProgress = Self.progress(d)
            guard first else { continue }
            devPartial = true
            dev = d
            offer(d)
        }
        let end = await finished
        guard end.ok || first else { show("The developer scan stopped early, so the last list stays."); return }
        let d = parse(end.text)
        dev = d
        devPartial = !end.ok
        if first { offer(d) } else { devSelected = d.suggestedBuilds }
        save()
        if !end.ok { show("The developer scan stopped early. Some folders may be missing.") }
    }

    /// After the answer, before anything moves: false when a scan or another move is running.
    /// Until `endMove`, a new scan waits, so it can't list what is being moved.
    private func beginMove() -> Bool {
        guard !devBusy else { show("A developer scan started while the question was open. Nothing was moved; try again when it's done."); return false }
        guard !devMoving else { show("Something else is still being moved. Nothing more was moved; try again when it's done."); return false }
        devMoving = true
        return true
    }

    private func endMove() {
        devMoving = false
        if devScanWaiting { devScanWaiting = false; Task { await scanDev() } }
    }

    static func progress(_ d: DevScan) -> String? {
        guard let n = d.expected, n > 0 else { return nil }
        return d.worktrees.count < n ? "Measured \(d.worktrees.count) of \(Fmt.plural(n, "worktree"))…" : "Measured \(Fmt.plural(n, "worktree")). Looking at other build folders and coding agents…"
    }

    public func trashDev() async {
        guard let dev, !devBusy else { return }
        var items = dev.buildFolders.filter { devSelected.contains($0.path) }
        if let dd = dev.derivedData, devSelected.contains(dd.path) { items.append(dd) }
        guard !items.isEmpty, let ok = await ask(Plan(kind: "trash-dev", title: "Move \(Fmt.plural(items.count, "build folder")) to the Trash?",
                                                      body: Self.devBody(worktrees: Set(items.compactMap(\.worktree)).count),
                                                      paths: items.map { $0.worktree == nil ? PlannedPath(path: $0.path, size: $0.bytes) : .now($0.path, size: $0.bytes) },
                                                      confirm: "Move to Trash")) else { return }
        guard beginMove() else { return }
        defer { endMove() }
        busy = "Moving to Trash…"
        let inside = Dictionary(items.compactMap { b in b.worktree.map { (b.path, $0) } }, uniquingKeysWith: { a, _ in a })
        let working = workingFolders
        let out = await ActionRunner.trash(ok, check: { path in
            guard let w = inside[path] else { return nil }
            return await Scanners.worktreeBuildRefusal(path, in: w, working: await working())   // asked for each folder: a program can start meanwhile
        })
        busy = nil
        self.dev?.forget(out.moved)
        Task { await refreshTrash() }
        devSelected.subtract(out.moved)
        history = History.load()
        save()
        let kept = out.skipped.first.map { s in " \(((inside[s.path] ?? s.path) as NSString).lastPathComponent): \(s.why)." }
        show(out.summary + (kept ?? ""))
    }

    static func devBody(worktrees n: Int) -> String {
        "Projects rebuild these on the next install or build (npm install, cargo build, Xcode)."
            + (n == 0 ? "" : " In \(Fmt.plural(n, "worktree")), only these folders go: the code, the branch and uncommitted changes stay.")
            + " The space is free once you empty the Trash."
    }

    /// A worktree with nothing uncommitted, whose commits are also on a branch, tag or remote, goes to the
    /// Trash, then git forgets that one worktree. The branch stays; the files can come back, but not as a worktree.
    public func removeWorktree(_ w: Worktree) async {
        guard !devBusy else { return }
        if w.missing {
            guard let ok = await ask(Plan(kind: "worktree", title: "Prune missing worktree?", body: "The folder is already gone. This clears git's record of it, and of any other worktree of this repository whose folder is missing.",
                                          paths: [PlannedPath(path: w.path, size: 0)], commands: ["git -C \(Shell.quote(w.repo)) worktree prune 2>&1"],
                                          confirm: "Prune", destructive: false)) else { return }
            guard beginMove() else { return }
            defer { endMove() }
            busy = "Pruning…"
            let r = await ActionRunner.run(ok)
            busy = nil
            if r.ok { dev?.worktrees.removeAll { $0.path == w.path }; ActionRunner.record("worktree", freed: 0, note: "pruned " + (w.path as NSString).lastPathComponent) }
            show(r.ok ? "Pruned." : r.tail)
        } else {
            if let why = await Scanners.worktreeGitRefusal(w.path) { show("It stays: \(why)."); return }
            if let why = Scanners.worktreeRefusal(w.path, working: await workingFolders()) { show("It stays: \(why)."); return }
            if let env = await ActionRunner.envFile(in: w.path) {
                show("That worktree holds \(Paths.short(env)). Burrow never moves .env files; move it out first, or remove the worktree with git."); return
            }
            guard let ok = await ask(Plan(kind: "worktree", title: "Move this worktree to the Trash?",
                                          body: "Nothing in it is uncommitted. Its folder goes to the Trash (ignored files such as node_modules too; a worktree holding a .env file is skipped), then git forgets the worktree. Its commits stay in the repository. If you take the folder back out of the Trash you get the files, not a working git folder.",
                                          paths: [PlannedPath(path: w.path, size: w.bytes)], confirm: "Move to Trash")) else { return }
            guard beginMove() else { return }
            defer { endMove() }
            busy = "Moving to Trash…"
            let working = workingFolders, path = w.path
            var forgotten = true
            let out = await ActionRunner.trash(ok, history: (w.path as NSString).lastPathComponent, check: { _ in
                if let why = Scanners.worktreeRefusal(path, working: await working()) { return why }
                return await Scanners.worktreeGitRefusal(path)
            })
            busy = nil
            if !out.moved.isEmpty {
                // Only this one: `worktree prune` would also forget others whose folder is missing for now.
                forgotten = await Shell.run("/usr/bin/env", ["git", "-C", w.repo, "worktree", "remove", w.path], timeout: 60).ok
                dev?.worktrees.removeAll { $0.path == w.path }
                devSelected.subtract((dev?.buildFolders ?? []).filter { $0.worktree == w.path }.map(\.path))
                dev?.buildFolders.removeAll { $0.worktree == w.path }
            }
            Task { await refreshTrash() }
            show(out.moved.isEmpty ? "Could not move it: \((out.skipped + out.failed).first?.why ?? "unknown")" : "Worktree moved to the Trash. Empty the Trash to free the space." + (forgotten ? "" : " Git still lists it; run git worktree prune in that repository."))
        }
        history = History.load()
        save()
    }

    public func removeLaunchAgent(_ l: LaunchAgent) async {
        guard let ok = await ask(Plan(kind: "launch-agent", title: "Remove this launch agent?",
                                      body: "It stops now and no longer starts at login. The file goes to the Trash. If the app that made it is still installed, it may add it back.",
                                      paths: [PlannedPath(path: l.file, size: 0)], confirm: "Remove", note: l.label)) else { return }
        let out = await ActionRunner.trash(ok) {
            _ = await Shell.sh("launchctl bootout gui/$(id -u) \(Shell.quote(l.file)) 2>/dev/null; true", timeout: 30)
        }
        if !out.moved.isEmpty { dev?.launchAgents.removeAll { $0.file == l.file } }
        history = History.load()
        save()
        show(out.moved.isEmpty ? "Could not remove it." : "Launch agent removed.")
    }

    public func trimSessions(_ name: String) async {
        guard let o = dev?.oldSessions.first(where: { $0.name == name }), o.count > 0 else { return }
        let title = AgentDir.names[name] ?? name
        guard let ok = await ask(Plan(kind: "trim", title: "Move \(o.count) old transcripts to the Trash?",
                                      body: "\(title) transcripts older than 30 days (\(Fmt.bytes(o.bytes))). Memory folders are never touched. You will not be able to resume those sessions unless you put them back from the Trash.",
                                      paths: [PlannedPath(path: o.dir, size: o.bytes)],
                                      commands: ["/bin/bash \(Shell.quote(Paths.scripts.appendingPathComponent("trim-sessions.sh").path)) \(Shell.quote(o.dir)) \(Shell.quote(title))"],
                                      confirm: "Move to Trash")) else { return }
        guard beginMove() else { return }
        defer { endMove() }
        busy = "Moving transcripts…"
        let r = await ActionRunner.run(ok, freed: o.bytes)
        busy = nil
        if r.ok, let i = dev?.oldSessions.firstIndex(where: { $0.name == name }) {
            dev?.oldSessions[i].count = 0
            dev?.oldSessions[i].bytes = 0
            ActionRunner.record("trim", freed: o.bytes, note: "\(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) files")
        }
        Task { await refreshTrash() }
        history = History.load()
        save()
        show(r.ok ? "Moved to the Trash. Empty the Trash to free the space." : "Could not move: \(r.tail)")
    }

    public func openSweep() {
        tab = .developer
        sweepPending = false
        try? FileManager.default.removeItem(at: Paths.sweepPending)
        Task { await scanDev() }
    }

    // MARK: Schedule

    static func warning(unloaded: [Routine], outdated: [Routine]) -> String? {
        func names(_ l: [Routine]) -> String { l.map(\.name).joined(separator: ", ") }
        var says: [String] = []
        if !outdated.isEmpty { says.append("Burrow couldn't update \(names(outdated)), so the older version still runs. Turn it off and on again in Schedule.") }
        if !unloaded.isEmpty { says.append("Not loaded, so it won't run for now: \(names(unloaded)). Turn it on again in Schedule.") }
        return says.isEmpty ? nil : says.joined(separator: " ")
    }

    public func toggle(_ r: Routine) async {
        let on = routinesOn[r.id] ?? false
        busy = on ? "Turning off \(r.name)…" : "Turning on \(r.name)…"
        do {
            if on { try await Scheduler.turnOff(r); routinesOn[r.id] = false; show("\(r.name) is off.") }
            else {
                try await Scheduler.turnOn(r, when: when[r.id] ?? r.defaultWhen)
                routinesOn[r.id] = true
                show("\(r.name) is on." + (r.defaultWhen.kind == .interval ? "" : " Next: \((when[r.id] ?? r.defaultWhen).nextText)."))
            }
        } catch {
            show("Could not change the schedule: \(error.localizedDescription)")
        }
        busy = nil
        save()
    }

    public func setWhen(_ r: Routine, _ w: When) async {
        when[r.id] = w
        save()
        if routinesOn[r.id] == true {
            do { try await Scheduler.turnOn(r, when: w); show("Schedule updated. Next: \(w.nextText).") }
            catch { routinesOn[r.id] = r.isOn; show("Could not update: \(error.localizedDescription)") }
        }
    }

    // MARK: Finder

    public func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

public struct UninstallRequest: Identifiable {
    public let id = UUID()
    public var app: InstalledApp
    public var items: [Leftover]
    /// The Homebrew cask that installed it; its record is removed after the app, if ticked.
    public var cask: String?
    public var forgetCask = true
}
