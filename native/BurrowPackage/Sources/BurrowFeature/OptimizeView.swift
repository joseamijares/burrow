import SwiftUI

/// Mole's optimize: a dry run first, each task with Mole's own outcome, then one Optimize button.
struct OptimizeView: View {
    @Bindable var model: BurrowModel

    var body: some View {
        if let r = model.optimize {
            Page {
                PageHead(title: title(r), lede: lede(r)) {
                    ScanButton(busy: model.optimizeProgress != nil, scanned: false, first: "Preview again") { model.previewOptimize() }
                        .disabled(model.busy != nil)
                }
                if model.optimizeProgress != nil && model.busy == nil { Progress(text: "Previewing: \(model.optimizeProgress ?? "")") }
                needsYou(r)
                tasks(r)
                Lede(text: "Mole leaves out anything on its optimize whitelist (change it with mo optimize --whitelist in Terminal)."
                     + (r.fromMole ? "" : " This Mole didn't report each task's result, so Burrow read them from its wording."), size: 13)
            } bar: { bar(r) }
        } else {
            Page {
                PageHead(title: "Optimize", lede: "Mole's maintenance pass. It refreshes Finder's thumbnail and icon caches, compacts system databases, clears old app states and notifications, and checks login items, launch agents and Spotlight. The preview changes nothing.") { EmptyView() }
                if let p = model.optimizeProgress { Progress(text: "Previewing: \(p)") }
                else { Button { model.previewOptimize() } label: { Label("Preview", systemImage: "arrow.clockwise") }.buttonStyle(PrimaryButton()) }
            }
        }
    }

    /// Applied tasks Burrow can run itself (the admin ones go to Terminal).
    func inApp(_ r: OptimizeReport) -> [OptimizeTask] { r.tasks(.applied).filter { !$0.needsAdmin } }
    func adminReady(_ r: OptimizeReport) -> [OptimizeTask] { r.tasks(.applied).filter(\.needsAdmin) }

    func title(_ r: OptimizeReport) -> String {
        let n = r.count(.applied)
        if r.dryRun { return n == 0 ? "Nothing to change" : "\(Fmt.plural(n, "change")) to make" }
        return n == 0 ? "Nothing needed changing" : "\(Fmt.plural(n, "change")) made"
    }

    func lede(_ r: OptimizeReport) -> String {
        var s = r.dryRun ? "Mole's preview from \(Fmt.ago(r.at.timeIntervalSince1970)). Nothing has changed yet." : "Mole's run from \(Fmt.ago(r.at.timeIntervalSince1970))."
        s += " \(r.count(.unchanged)) of \(r.tasks.count) tasks found nothing to do."
        return s
    }

    @ViewBuilder func needsYou(_ r: OptimizeReport) -> some View {
        let attention = r.tasks(.attention) + r.tasks(.failed)
        let runaways = r.isRecent ? r.runaways : []
        let notes = r.shownNotes.filter { n in !runaways.contains { $0.detail == n } }
        if !attention.isEmpty || !runaways.isEmpty || !notes.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHead("Needs you", Fmt.plural(attention.count + runaways.count + notes.count, "thing"))
                ForEach(attention) { t in
                    RuledRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t.name).font(Typo.body(15, .medium))
                            ForEach(Array(t.lines.enumerated()), id: \.offset) { _, l in
                                Text(l).font(Typo.body(13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if t.outcome == .failed { Tag(text: "Failed", tone: .neg) }
                        if t.isLoginItems { Button("Open Login Items") { model.openLoginItems() }.buttonStyle(LinkButton()) }
                    }
                }
                ForEach(runaways) { p in
                    RuledRow {
                        Text(p.detail).font(Typo.body(15, .medium)).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Stop \(p.name)") { Task { await model.stopRunaway(p) } }.buttonStyle(LinkButton(negative: true))
                    }
                }
                ForEach(Array(notes.enumerated()), id: \.offset) { _, n in
                    RuledRow {
                        Text(n).font(Typo.body(15, .medium)).frame(maxWidth: .infinity, alignment: .leading)
                        if n.localizedCaseInsensitiveContains("memory") { Button("Details") { model.tab = .monitor }.buttonStyle(LinkButton()) }
                    }
                }
            }
        }
    }

    func tasks(_ r: OptimizeReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHead("Every task", [r.count(.applied) > 0 ? "\(r.count(.applied)) \(r.dryRun ? "to change" : "changed")" : nil,
                                       "\(r.count(.unchanged)) fine",
                                       r.count(.skipped) > 0 ? "\(r.count(.skipped)) skipped" : nil,
                                       r.count(.unavailable) > 0 ? "\(r.count(.unavailable)) not available" : nil]
                .compactMap { $0 }.joined(separator: " · "))
            ForEach(r.tasks) { t in
                RuledRow(minHeight: 44) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.name).font(Typo.body(15, .medium))
                        if !t.lines.isEmpty {
                            Text(t.lines.joined(separator: " · ")).font(Typo.body(13)).foregroundStyle(Ink.muted).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if t.needsAdmin { Text("admin").font(Typo.body(12)).foregroundStyle(Ink.muted2) }
                    tag(t, r).frame(width: 110, alignment: .trailing)
                }
            }
        }
    }

    func tag(_ t: OptimizeTask, _ r: OptimizeReport) -> Tag {
        if t.needsAdmin && t.outcome == .skipped && r.adminSkipped { return Tag(text: "Needs password", tone: .plain) }
        let text = r.dryRun ? t.outcome.previewLabel : t.outcome.label
        switch t.outcome {
        case .applied: return Tag(text: text, tone: .ok)
        case .attention: return Tag(text: text, tone: .warn)
        case .failed: return Tag(text: text, tone: .neg)
        default: return Tag(text: text, tone: .plain)
        }
    }

    @ViewBuilder func bar(_ r: OptimizeReport) -> some View {
        let mine = inApp(r), admin = adminReady(r)
        if model.busy != nil, let p = model.optimizeProgress {
            ActionBar(title: "Optimizing…", note: "Mole is on \(p). This usually takes a minute or two.") {
                Button {} label: { HStack { ProgressView().controlSize(.small); Text("Optimizing…") } }.buttonStyle(PrimaryButton()).disabled(true)
            }
        } else if !r.dryRun {
            ActionBar(title: "Done", note: r.adminSkipped ? "Tasks that need your administrator password were skipped. Run them in Terminal, or preview again to see what's left." : "Preview again any time to see what Mole would do now. Every run is logged in History.") {
                Button("Run in Terminal") { Task { await model.optimizeInTerminal() } }.buttonStyle(LinkButton())
                Button { model.previewOptimize() } label: { Label("Preview again", systemImage: "arrow.clockwise") }.buttonStyle(PrimaryButton()).disabled(model.optimizeProgress != nil)
            }
        } else {
            let title = mine.isEmpty ? (admin.isEmpty ? "Nothing to run" : "Ready in Terminal") : "\(Fmt.plural(mine.count, "change")) ready"
            let note = admin.isEmpty
                ? "Optimize runs every task Mole has and changes only what needs it. Old records it clears are deleted for good; your files are not touched."
                : "\(admin.map(\.name).joined(separator: ", ")) \(admin.count == 1 ? "needs" : "need") your administrator password, so \(admin.count == 1 ? "it runs" : "they run") in Terminal. Burrow runs the rest."
            ActionBar(title: title, note: note) {
                Button("Run in Terminal") { Task { await model.optimizeInTerminal() } }.buttonStyle(LinkButton())
                Button("Optimize") { Task { await model.runOptimize() } }.buttonStyle(PrimaryButton())
                    .disabled(mine.isEmpty || model.busy != nil || model.optimizeProgress != nil)
            }
        }
    }
}
