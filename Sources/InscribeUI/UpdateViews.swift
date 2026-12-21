import AppKit
import InscribeCore
import SwiftUI

extension View {
    /// Shows what `updates` has to say, like the window's other dialogs: a sheet while a check
    /// from the menu runs, then an alert. `canShow` is false while something else is on screen
    /// (a write's sheet, the Open panel or a confirmation), and the alert waits until it's true.
    public func updateNotices(_ updates: UpdateChecker, canShow: Bool) -> some View {
        modifier(UpdateNotices(updates: updates, canShow: canShow))
    }
}

private struct UpdateNotices: ViewModifier {
    let updates: UpdateChecker
    let canShow: Bool
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: .constant(updates.isCheckingManually)) {
                CheckingSheet { updates.cancel() }
                    .interactiveDismissDisabled()
            }
            .alert(
                updates.notice?.title ?? "",
                isPresented: Binding(
                    get: { updates.notice != nil && canShow && !updates.isCheckingManually },
                    set: { if !$0 { updates.dismiss() } }
                ),
                presenting: updates.notice
            ) { notice in
                if case .available = notice {
                    Button("View Release") {
                        openURL(UpdateChecker.releasePage)
                        updates.dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("Not Now", role: .cancel) { updates.dismiss() }
                    Button("Skip This Version") { updates.dismiss(skipping: true) }
                } else {
                    Button("OK") { updates.dismiss() }
                }
            } message: { notice in
                Text(notice.message)
            }
            // An automatic check may find an update while another app is in front.
            .onChange(of: updates.notice != nil) { _, hasNotice in
                if hasNotice { NSApp.activate() }
            }
    }
}

/// Shown while a check from the menu runs, which can take a while on a slow network.
struct CheckingSheet: View {
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Checking for Updates…")
                .font(.headline)
            ProgressView()
                .progressViewStyle(.linear)
                .accessibilityLabel("Checking for updates")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}
