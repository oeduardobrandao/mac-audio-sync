import AppKit
import SwiftUI

public struct MacAudioSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    public init() {
        // Launched as a bare binary (swift run, Terminal) there is no bundle telling AppKit this
        // is a regular app: without this the window opens behind everything with no Dock icon.
        NSApplication.shared.setActivationPolicy(.regular)
        AppDelegate.activate()
    }

    public var body: some Scene {
        WindowGroup("Mac Audio Sync") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 520, minHeight: 600)
        }
        .defaultSize(width: 600, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            // One window: the model drives a single audio session.
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        Self.activate()
        if let path = ProcessInfo.processInfo.environment["MAS_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated { Self.snapshotMainWindow(to: path) }
            }
        }
    }

    /// Test hook (MAS_SNAPSHOT=<png path>): renders this app's own window, which needs no
    /// screen-recording permission. MAS_SNAPSHOT_QUIT=1 quits afterwards.
    static func snapshotMainWindow(to path: String) {
        if let window = NSApplication.shared.windows.first(where: \.isVisible),
           let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                               [.boundsIgnoreFraming, .bestResolution]) {
            let rep = NSBitmapImageRep(cgImage: image)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        if ProcessInfo.processInfo.environment["MAS_SNAPSHOT_QUIT"] != nil {
            NSApplication.shared.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting while hosting (or connected) lets the audio fade out and tells the other Macs
    /// before the app exits — a hard stop clicks on every Mac.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = AppModel.current, model.needsGracefulShutdown else { return .terminateNow }
        let reply = TerminationReply(sender)
        model.shutdown { reply.send() }
        // Never let a stop that doesn't finish hold up quitting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated { reply.send() }
        }
        return .terminateLater
    }

    @MainActor
    static func activate() {
        if #available(macOS 14.0, *) {
            NSApplication.shared.activate()
        } else {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

/// Answers a `.terminateLater` exactly once.
@MainActor
private final class TerminationReply {
    private let app: NSApplication
    private var sent = false

    init(_ app: NSApplication) { self.app = app }

    func send() {
        guard !sent else { return }
        sent = true
        // Always after applicationShouldTerminate has returned .terminateLater.
        DispatchQueue.main.async { [app] in
            MainActor.assumeIsolated { app.reply(toApplicationShouldTerminate: true) }
        }
    }
}
