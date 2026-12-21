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
                .updateNotices(delegate.updates, canShow: delegate.canShowUpdateNotice)
        }
        .windowToolbarStyle(.unified)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updates.checkNow() }
                    .disabled(delegate.updates.isCheckingManually || !delegate.canShowUpdateNotice)
                Divider()
                Toggle(
                    "Check for Updates Automatically", isOn: Bindable(delegate.updates).checksAutomatically)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Image…") { delegate.ui.isChoosingImage = true }
                    .keyboardShortcut("o")
                    .disabled(delegate.model.isBusy || delegate.updates.isCheckingManually)
            }
            // Every toolbar action is also a menu command (HIG: Toolbars).
            CommandGroup(after: .newItem) {
                Divider()
                Button("Write to Drive…") { delegate.ui.isConfirming = true }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!delegate.model.canWrite || delegate.updates.isCheckingManually)
                Button("Stop Writing…") { delegate.ui.isConfirmingStop = true }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!delegate.model.isBusy)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel = {
        #if DEBUG
            if let model = UITestDrive.model() { return model }
        #endif
        return AppModel.live()
    }()
    let ui = UIState()
    /// Shows each write in the menu bar as a Live Activity, on macOS 27.3 and later.
    let liveActivity = WriteLiveActivity()
    /// Says when a newer release is on GitHub.
    let updates: UpdateChecker = {
        #if DEBUG
            if let updates = UITestUpdates.checker() { return updates }
        #endif
        return UpdateChecker.live()
    }()

    /// False while something else is on screen: a write's sheet (up from the start of a write
    /// until it's dismissed), the Open panel or a confirmation. No update alert appears over them.
    var canShowUpdateNotice: Bool {
        model.phase == .idle && !ui.isChoosingImage && !ui.isConfirming && !ui.isConfirmingStop
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let (model, liveActivity) = (model, liveActivity)
        Task.detached(priority: .utility) { await liveActivity.follow(model) }
        updates.checkAutomaticallyIfDue()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting mid-write leaves a half-written drive, so ask first, with "Keep Writing" as the default.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isBusy {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Stop writing and quit?"
            alert.informativeText = "The drive won’t be usable until it’s written or erased again."
            alert.addButton(withTitle: "Keep Writing")
            let quit = alert.addButton(withTitle: "Quit")
            quit.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        // No update check or alert while quitting.
        updates.stop()
        // Quit only once any write has actually stopped, so the drive is closed and macOS may
        // mount disks on it again. Live Activities belong to the system and would outlive the
        // app, so take them out of the menu bar too.
        Task {
            await model.stopWrite()
            await liveActivity.endAll(waitingAtMost: .seconds(1))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
