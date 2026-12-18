import AppKit
import InscribeCore
import InscribeUI
import SwiftUI

@main
struct InscribeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Inscribe", id: "main") {
            ContentView(model: delegate.model, ui: delegate.ui)
        }
        .windowToolbarStyle(.unified)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Image…") { delegate.ui.isChoosingImage = true }
                    .keyboardShortcut("o")
                    .disabled(delegate.model.isBusy)
            }
            // Every toolbar action is also a menu command (HIG: Toolbars).
            CommandGroup(after: .newItem) {
                Divider()
                Button("Write to Drive…") { delegate.ui.isConfirming = true }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!delegate.model.canWrite)
                Button("Stop Writing…") { delegate.ui.isConfirmingStop = true }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!delegate.model.isBusy)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel.live()
    let ui = UIState()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting mid-write leaves a half-written drive, so ask first, with "Keep Writing" as the default.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop writing and quit?"
        alert.informativeText = "The drive won’t be usable until it’s written or erased again."
        alert.addButton(withTitle: "Keep Writing")
        let quit = alert.addButton(withTitle: "Quit")
        quit.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        // Quit only once the write has actually stopped, so the drive is closed and macOS
        // may mount disks on it again.
        Task {
            await model.stopWrite()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
