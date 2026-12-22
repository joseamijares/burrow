import SwiftUI

/// The main window: a top bar with the global actions, the sidebar with every page, and the page.
public struct RootView: View {
    @Bindable var model: BurrowModel
    var updates: Updates?

    public init(model: BurrowModel, updates: Updates? = nil) {
        self.model = model
        self.updates = updates
        Fonts.register()
    }

    public var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, updates: updates)
            Rectangle().fill(Ink.divider).frame(height: 1)
            switch model.phase {
            case .starting:
                Spacer(); Progress(text: "Opening Burrow…"); Spacer()
            case .needsMole:
                NeedsMoleView(model: model)
            case .ready:
                if !model.hasDiskAccess && !model.onboardingDismissed {
                    OnboardingView(model: model)
                } else {
                    HStack(spacing: 0) {
                        Sidebar(model: model)
                        Rectangle().fill(Ink.divider).frame(width: 1)
                        page.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .background(Ink.paper)
        // The top bar sits in the title bar, beside the traffic lights (WindowChrome in the app).
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Ink.ink)
        .font(Typo.body())
        .overlay(alignment: .bottom) {
            if let t = model.toast {
                Text(t).font(Typo.body(14)).foregroundStyle(Ink.onButton)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Ink.button)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .sheet(item: Binding(get: { model.pendingPlan }, set: { if $0 == nil { model.answer(false) } })) { plan in
            ConfirmSheet(plan: plan, model: model)
        }
        .sheet(item: $model.uninstallSheet) { req in
            UninstallSheet(request: req, model: model)
        }
        .task { if model.phase == .starting { await model.start() } }
        // Pages that load on first visit, however they were opened (sidebar, shortcut or a link).
        .onChange(of: model.tab) { _, t in
            if t == .tools && model.tools == nil { Task { await model.scanTools() } }
            if t == .optimize && model.optimize == nil { model.previewOptimize() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let was = model.hasDiskAccess
            model.hasDiskAccess = DiskAccess.granted
            if !was && model.hasDiskAccess { model.recheckAccess() }
            if model.phase == .ready { Task { await model.refreshTrash() } }   // you may have emptied it in Finder
        }
    }

    @ViewBuilder var page: some View {
        switch model.tab {
        case .overview: OverviewView(model: model)
        case .clean: CleanView(model: model)
        case .optimize: OptimizeView(model: model)
        case .processes: ProcessesView(model: model)
        case .startup: StartupView(model: model)
        case .apps: AppsView(model: model)
        case .tools: ToolsView(model: model)
        case .files: OldFilesView(model: model)
        case .developer: DeveloperView(model: model)
        case .monitor: MonitorView(model: model)
        case .schedule: ScheduleView(model: model)
        }
    }
}

public struct TopBar: View {
    /// The app moves the traffic lights onto this bar's centre line (WindowChrome).
    public static let height: CGFloat = 52
    @Bindable var model: BurrowModel
    var updates: Updates?
    public var body: some View {
        HStack(spacing: 20) {
            HStack(spacing: 9) {
                TunnelMark()
                Text("burrow").font(Typo.display(21, .black)).tracking(-0.7)
            }
            .fixedSize()
            Spacer(minLength: 0)
            // A narrow window drops the status line, then the scan button's words.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    Text(model.statusLine).font(Typo.body(13)).foregroundStyle(Ink.muted).lineLimit(1).fixedSize()
                    UpdateButton(model: model, updates: updates)
                    scan(compact: false)
                }
                HStack(spacing: 16) { UpdateButton(model: model, updates: updates); scan(compact: false) }
                HStack(spacing: 12) { UpdateButton(model: model, updates: updates); scan(compact: true) }
            }
        }
        .padding(.leading, 92).padding(.trailing, 14)
        .frame(height: TopBar.height)
    }

    @ViewBuilder func scan(compact: Bool) -> some View {
        if model.phase == .ready {
            let title = model.scanProgress != nil ? "Scanning…" : model.scan != nil ? "Scan again" : "Scan my Mac"
            Button { model.scanClean() } label: {
                if compact { Image(systemName: "arrow.clockwise") } else { Label(title, systemImage: "arrow.clockwise") }
            }
            .buttonStyle(PrimaryButton())
            .help(title)
            .fixedSize()
            .disabled(model.scanProgress != nil)
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}

/// The top bar's update button: a dot when Burrow or Mole has a newer version,
/// and a menu to install it, check now, or see what's running.
struct UpdateButton: View {
    @Bindable var model: BurrowModel
    var updates: Updates?
    @State private var open = false

    var burrowNew: String? { updates?.isEnabled == true ? updates?.available : nil }
    var any: Bool { burrowNew != nil || model.moleUpdate != nil }
    var burrowVersion: String { updates?.version ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") }

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: any ? "arrow.down.circle.fill" : "arrow.down.circle")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(any ? Ink.deepSage : Ink.muted)
                .overlay(alignment: .topTrailing) {
                    if any { Rectangle().fill(Ink.cyan).frame(width: 8, height: 8).offset(x: 3, y: -3) }
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(any ? [burrowNew.map { "Burrow \($0)" }, model.moleUpdate.map { "Mole \($0)" }].compactMap { $0 }.joined(separator: " and ") + " available" : "Updates")
        .accessibilityLabel(any ? "Updates available" : "Updates")
        .popover(isPresented: $open, arrowEdge: .bottom) { panel }
    }

    var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(any ? "Updates available" : "Up to date").font(Typo.display(18, .semibold)).padding(.bottom, 10)
            row("Burrow", burrowVersion, new: burrowNew) {
                if let u = updates, u.isEnabled {
                    if burrowNew != nil { Button("Install") { open = false; u.check() }.buttonStyle(PrimaryButton()) }
                    else { Button("Check") { open = false; u.check() }.buttonStyle(LinkButton()).disabled(!u.canCheck) }
                } else {
                    Button("Releases") { open = false; NSWorkspace.shared.open(Updates.releasesPage) }.buttonStyle(LinkButton())
                }
            }
            row("Mole", model.moleVersion.isEmpty ? "–" : model.moleVersion, new: model.moleUpdate) {
                if model.moleUpdating { ProgressView().controlSize(.small) }
                else if model.moleUpdate != nil { Button("Update") { open = false; Task { await model.updateMole() } }.buttonStyle(PrimaryButton()) }
                else if !model.moleVersion.isEmpty {
                    Button("Check") {
                        Task { await model.checkMole(force: true); model.show(model.moleUpdate.map { "Mole \($0) is available." } ?? "Mole \(model.moleVersion) is up to date.") }
                    }.buttonStyle(LinkButton())
                }
            }
            Text("Burrow installs its own updates. Mole updates with \(model.moleViaBrew ? "Homebrew" : "mo update"); your settings stay.")
                .font(Typo.body(12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
        .padding(18)
        .frame(width: 320)
        .background(Ink.paper)
        .foregroundStyle(Ink.ink)
    }

    func row<A: View>(_ name: String, _ version: String, new: String?, @ViewBuilder action: () -> A) -> some View {
        RuledRow(minHeight: 44) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Typo.body(15, .medium))
                Text(new.map { "\(version) → \($0)" } ?? "\(version) · up to date").font(Typo.mono(12)).foregroundStyle(new != nil ? Ink.deepSage : Ink.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
    }
}

/// Every page, grouped, with a short figure or dot where a page has news.
/// The Mac's name sits on top; disk access and versions stay pinned at the bottom.
struct Sidebar: View {
    @Bindable var model: BurrowModel
    var body: some View {
        let h = model.status?.hardware
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(h?.model ?? "This Mac").font(Typo.display(20, .semibold)).tracking(-0.4).lineLimit(1).padding(.leading, 12).padding(.bottom, 4)
                    Text([h?.cpu_model, h?.total_ram].compactMap { $0 }.joined(separator: " · "))
                        .font(Typo.body(12)).foregroundStyle(Ink.muted2).lineLimit(1).padding(.leading, 12).padding(.bottom, 12)
                        .help(h?.os_version ?? "")
                    row(.overview)
                    ForEach(Tab.Section.allCases, id: \.self) { sec in
                        Text(sec.rawValue).font(Typo.body(12, .medium)).foregroundStyle(Ink.muted)
                            .padding(.leading, 12).padding(.top, 12).padding(.bottom, 4)
                        ForEach(sec.tabs) { row($0) }
                    }
                }
                .padding(EdgeInsets(top: 18, leading: 20, bottom: 10, trailing: 16))
            }
            .scrollIndicators(.never)
            VStack(alignment: .leading, spacing: 6) {
                Rectangle().fill(Ink.rule).frame(height: 1).padding(.bottom, 4)
                HStack(spacing: 8) {
                    Rectangle().fill(model.hasDiskAccess ? Ink.deepSage : Ink.warn).frame(width: 8, height: 8)
                    Text(model.hasDiskAccess ? "Full Disk Access on" : "Full Disk Access off").font(Typo.body(14, .medium))
                }
                if !model.hasDiskAccess {
                    Button("Turn it on") { DiskAccess.openSettings() }.buttonStyle(LinkButton(size: 12))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Burrow \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                    HStack(spacing: 4) {
                        Text("Mole \(model.moleVersion)")
                        if model.moleUpdating { Text("· updating…") }
                        else if let u = model.moleUpdate { Text("·"); Button("Update to \(u)") { Task { await model.updateMole() } }.buttonStyle(LinkButton(size: 12)) }
                        else if model.moleLatest != nil { Text("· up to date") }
                    }
                    Text("Uses Mole by tw93, GPL-3.0.")
                }
                .font(Typo.body(12)).foregroundStyle(Ink.muted2)
            }
            .padding(.leading, 32).padding(.trailing, 16).padding(.bottom, 16)
        }
        .frame(width: 248, alignment: .leading)
    }

    func row(_ t: Tab) -> some View {
        let on = model.tab == t
        return Button { model.tab = t } label: {
            HStack(spacing: 10) {
                Image(systemName: t.icon).font(.system(size: 13, weight: .regular))
                    .foregroundStyle(on ? Ink.ink : Ink.muted).frame(width: 18)
                Text(t.title).font(Typo.body(14, on ? .medium : .regular)).foregroundStyle(on ? Ink.ink : Ink.ink2).lineLimit(1)
                Spacer(minLength: 4)
                badge(t)
            }
            .padding(.leading, 10).padding(.trailing, 8).frame(minHeight: 28)
            .background(on ? Ink.sage : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(t.shortcut.map { KeyboardShortcut(KeyEquivalent($0), modifiers: .command) })
        .accessibilityLabel(t.title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// What each page has waiting: a size, a count, or a dot when it needs a look.
    @ViewBuilder func badge(_ t: Tab) -> some View {
        switch t {
        case .clean:
            if model.reclaimSafe > 0 { figure(Fmt.bytes(model.reclaimSafe), strong: true) }
        case .files:
            if model.old != nil, model.oldTotal > 0 { figure(Fmt.bytes(model.oldTotal)) }
        case .developer:
            if let d = model.dev, d.idleBuildBytes > 0 { figure(Fmt.bytes(d.idleBuildBytes)) }
        case .apps:
            if let n = model.apps?.filter({ $0.isUnused() }).count, n > 0 { figure("\(n) unused") }
        case .processes:
            let left = model.procs?.leftBehind.count ?? 0, agents = model.procs?.groups(.agent).count ?? 0
            if left > 0 { dot(Ink.warn) }
            else if agents > 0 { figure(agents == 1 ? "1 agent" : "\(agents) agents") }
        case .startup:
            if let s = model.startup {
                if !s.broken.isEmpty { dot(Ink.warn) } else { figure("\(s.active.count)") }
            }
        case .optimize:
            if (model.optimize?.count(.attention) ?? 0) > 0 { dot(Ink.warn) }
        case .monitor:
            if (model.status?.memory?.used_percent ?? 0) >= 80 { dot(Ink.neg) }
        default:
            EmptyView()
        }
    }

    func figure(_ s: String, strong: Bool = false) -> some View {
        Text(s).font(Typo.body(12, strong ? .bold : .regular)).foregroundStyle(strong ? Ink.deepSage : Ink.muted2).monospacedDigit().lineLimit(1)
    }

    func dot(_ c: Color) -> some View { Rectangle().fill(c).frame(width: 6, height: 6) }
}

/// A page: scrolling content with an optional action bar pinned under it.
struct Page<Content: View, Bar: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var bar: Bar
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) { content }
                    .padding(.horizontal, 44).padding(.top, 26).padding(.bottom, 40)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            bar
        }
    }
}

extension Page where Bar == EmptyView {
    init(@ViewBuilder content: () -> Content) { self.content = content(); bar = EmptyView() }
}

struct ActionBar<Trailing: View>: View {
    var title: String
    var note: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Ink.divider).frame(height: 1)
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Typo.display(22, .semibold)).tracking(-0.4)
                    Text(note).font(Typo.body(13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            .padding(.horizontal, 44).padding(.vertical, 14)
            .frame(minHeight: 84)
            .background(Ink.panel)
        }
    }
}

struct ScanButton: View {
    var busy: Bool
    var scanned: Bool
    var first = "Scan"
    var action: () -> Void
    var body: some View {
        Button(action: action) { Label(busy ? "Scanning…" : scanned ? "Scan again" : first, systemImage: "arrow.clockwise") }
            .buttonStyle(GhostButton()).disabled(busy)
    }
}

struct AccessBanner: View {
    @Bindable var model: BurrowModel
    var body: some View {
        if !model.hasDiskAccess {
            Banner(text: "Burrow doesn't have Full Disk Access, so macOS may block it from Documents, Desktop and Downloads. Turn it on for Burrow in Privacy & Security, then come back.") {
                Button("Open Privacy settings") { DiskAccess.openSettings() }.buttonStyle(LinkButton(size: 13))
                Button("Check again") { model.recheckAccess(); model.show(model.hasDiskAccess ? "Access looks good. Scanning again." : "Still off. If you just turned it on, quit and reopen Burrow.") }
                    .buttonStyle(LinkButton(size: 13))
            }
        }
    }
}
