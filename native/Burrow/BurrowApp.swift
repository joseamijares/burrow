import AppKit
import BurrowFeature
import SwiftUI
import UserNotifications

/// Burrow for Mac: a Mac cleaner and health monitor on top of Mole (`mo`).
/// The window has the nine tabs; the menu bar panel keeps running when the
/// window is closed. It updates itself with Sparkle (Updates in BurrowFeature).
@main
struct BurrowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Burrow", id: "main") {
            RootView(model: delegate.model, updates: delegate.updates)
                .frame(minWidth: 1060, minHeight: 640)
                .background(WindowOpener(model: delegate.model))
                .background(WindowChrome())
        }
        .defaultSize(width: 1280, height: 840)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updates: delegate.updates)
            }
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarPanel(model: delegate.model) { tab in
                if let tab { delegate.model.tab = tab }
                delegate.model.openWindow?()
            }
            .background(WindowOpener(model: delegate.model))
        } label: {
            MenuBarLabel(model: delegate.model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: delegate.model, updates: delegate.updates)
        }
    }
}

/// Burrow's top bar is the title bar: RootView draws under it, and this moves the traffic lights
/// down onto the bar's centre line. (A toolbar would do that too, but it swallows clicks on the bar.)
struct WindowChrome: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { [weak v] in
            guard let w = v?.window else { return }
            context.coordinator.attach(w)
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    @MainActor
    final class Coordinator {
        private var tokens: [NSObjectProtocol] = []

        func attach(_ w: NSWindow) {
            place(w)
            // AppKit puts the buttons back whenever it lays the title bar out again.
            let names = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didResignKeyNotification, NSWindow.didExitFullScreenNotification, NSWindow.didChangeScreenNotification]
            for n in names {
                tokens.append(NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) { [weak self, weak w] _ in
                    MainActor.assumeIsolated { if let w { self?.place(w) } }
                })
            }
        }

        /// Makes the title bar as tall as Burrow's top bar and centres the three buttons in it.
        func place(_ w: NSWindow) {
            guard !w.styleMask.contains(.fullScreen), let close = w.standardWindowButton(.closeButton),
                  let container = close.superview?.superview else { return }
            let h = TopBar.height
            container.frame = NSRect(x: 0, y: w.frame.height - h, width: w.frame.width, height: h)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let b = w.standardWindowButton(kind) else { continue }
                b.setFrameOrigin(NSPoint(x: b.frame.origin.x, y: ((b.superview?.bounds.height ?? h) - b.frame.height) / 2))
            }
        }
    }
}

/// Hands the model a way to bring the main window forward (for confirmations
/// started from the menu bar, and the panel's Open buttons).
struct WindowOpener: View {
    var model: BurrowModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.onAppear {
            model.openWindow = {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = BurrowModel()
    let updates = Updates()

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { model.openWindow?() }
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
