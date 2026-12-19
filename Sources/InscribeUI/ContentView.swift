import AppKit
import InscribeCore
import SwiftUI
import UniformTypeIdentifiers

/// Window-only state that doesn't belong in the model.
@MainActor
@Observable
public final class UIState {
    public var isChoosingImage = false
    public var isConfirming = false
    public var isConfirmingStop = false

    public init() {}
}

/// The main window, modelled on Disk Utility's Restore sheet: a compact grouped form
/// for choosing the image and the drive, one prominent Write… action on the trailing
/// edge of the toolbar, and a sheet that shows the write while it runs.
public struct ContentView: View {
    @Bindable var model: AppModel
    @Bindable var ui: UIState
    @State private var isDropTargeted = false

    public init(model: AppModel, ui: UIState) {
        self.model = model
        self.ui = ui
    }

    public var body: some View {
        Form {
            Section {
                ImageRow(model: model, ui: ui, isDropTargeted: isDropTargeted)
                if let error = model.imageError {
                    Notice(text: error, symbol: "xmark.octagon.fill")
                }
                ForEach(model.image?.warnings ?? [], id: \.self) { warning in
                    Notice(text: warning.message, symbol: "exclamationmark.triangle.fill")
                }
                if model.image != nil {
                    ChecksumRow(model: model)
                }
            }
            Section {
                DrivePicker(model: model)
                Toggle("Verify after writing", isOn: $model.verify)
            } footer: {
                if model.drives.isEmpty {
                    Text("Connect a USB drive or memory card.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("Write Image")
        .navigationSubtitle(model.image?.name ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Write…") { ui.isConfirming = true }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canWrite)
                    .help(model.writeBlocker ?? "Erase the selected drive and write the image to it")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // The drop has to be accepted or refused right away; the file is read afterwards,
            // and any problem with it is shown in the window.
            guard !model.isBusy, let url = urls.first, url.isFileURL else { return false }
            Task { await model.chooseImage(url) }
            return true
        } isTargeted: {
            isDropTargeted = $0 && !model.isBusy
        }
        .fileImporter(isPresented: $ui.isChoosingImage, allowedContentTypes: ImageFileTypes.openable) { result in
            if case .success(let url) = result { Task { await model.chooseImage(url) } }
        }
        .confirmationDialog(
            model.confirmationTitle, isPresented: $ui.isConfirming, titleVisibility: .visible
        ) {
            Button("Erase and Write", role: .destructive) { model.startWrite() }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(model.confirmationMessage)
        }
        .dialogSeverity(.critical)
        .sheet(isPresented: .constant(model.phase != .idle)) {
            WriteSheet(model: model, ui: ui)
                .interactiveDismissDisabled()
        }
        .onChange(of: model.phase) { _, phase in
            switch phase {
            case .finished, .failed: NSApp.requestUserAttention(.informationalRequest)
            default: break
            }
        }
        .task { await model.watchDrives() }
    }
}

// MARK: - Image

/// The file's own icon, its name and kind, and the one way to change it. The row is
/// also where a dragged image lands, so it is what lights up during a drag.
private struct ImageRow: View {
    let model: AppModel
    let ui: UIState
    let isDropTargeted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let image = model.image {
                    Image(nsImage: Icons.file(image.url))
                        .resizable()
                } else {
                    Image(systemName: "doc")
                        .resizable()
                        .scaledToFit()
                        .fontWeight(.light)
                        .foregroundStyle(.tertiary)
                        .padding(6)
                }
            }
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if let image = model.image {
                    Text(image.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(image.url.path)
                    Text("\(image.kind.displayName) · \(Formatting.bytes(image.size))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No Image Selected")
                        .font(.headline)
                    Text("Choose a disk image or drag one here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 8)

            Button("Choose…") { ui.isChoosingImage = true }
        }
        .padding(.vertical, 4)
        .background {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.tint, lineWidth: 2)
                    .padding(-6)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// One row: "Checksum" with a field that says "Optional" until something is pasted in.
/// Following the HIG for long values in a text field: one line, truncated in the middle
/// ("3f1c9a7e5b…c1e9f7a3b5d2") so the row never changes size, with the full hash in a tooltip.
struct ChecksumRow: View {
    @Bindable var model: AppModel
    @FocusState private var isFocused: Bool

    /// Don't complain while someone is still typing the 64 characters.
    private var visibleError: String? {
        guard let error = model.checksumError else { return nil }
        return isFocused && model.checksumText.count < 64 ? nil : error
    }

    /// The expansion tooltip: the full hash once there is one, otherwise what the field is for.
    private var tooltip: String {
        model.checksumText.isEmpty
            ? "Paste the SHA-256 checksum from the download page. Nothing is erased unless the image matches it."
            : model.checksumText
    }

    var body: some View {
        LabeledContent("Checksum") {
            TextField("Checksum", text: $model.checksumText, prompt: Text("Optional"))
                .labelsHidden()
                .font(model.checksumText.isEmpty ? .body : .body.monospaced())
                .autocorrectionDisabled()
                .lineLimit(1)
                .truncationMode(.middle)
                .focused($isFocused)
                .onSubmit { isFocused = false }  // Return ends editing.
                .frame(width: Self.fieldWidth)
        }
        .help(tooltip)
        // The result appears a while after pasting; VoiceOver users hear it without hunting for it.
        .onChange(of: model.checksumAnnouncement) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        if let error = visibleError {
            Notice(text: error, symbol: "xmark.octagon.fill")
        }
        ChecksumStatusView(model: model)
    }

    /// About 24 characters of a monospaced hash, plus the ellipsis.
    static let fieldWidth: CGFloat = 200
}

/// The result of checking the image against a pasted checksum, which starts as soon as one
/// is entered.
struct ChecksumStatusView: View {
    let model: AppModel

    var body: some View {
        let message = model.checksumStatusMessage ?? ""
        switch model.checksumStatus {
        case .none:
            EmptyView()
        case .checking(let fraction):
            Label {
                Text(message)
            } icon: {
                ProgressView(value: fraction ?? 0)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        case .matches:
            Notice(text: message, symbol: "checkmark.circle.fill", tint: .green)
        case .doesNotMatch, .failed:
            Notice(text: message, symbol: "xmark.octagon.fill")
        }
    }
}

private struct Notice: View {
    let text: String
    let symbol: String
    var tint: Color?

    var body: some View {
        Label {
            Text(text)
        } icon: {
            if let tint {
                Image(systemName: symbol).foregroundStyle(tint)
            } else {
                Image(systemName: symbol).symbolRenderingMode(.multicolor)
            }
        }
        .font(.callout)
    }
}

// MARK: - Drive

private struct DrivePicker: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.drives.isEmpty {
            Picker("Drive", selection: .constant(0)) {
                Text("No Drives Connected").tag(0)
            }
            .pickerStyle(.menu)
            .disabled(true)
            .accessibilityIdentifier("drive-picker")
        } else {
            Picker("Drive", selection: $model.selectedDriveID) {
                if model.selectedDriveID == nil {
                    Text("Choose a Drive").tag(String?.none)
                    Divider()
                }
                ForEach(model.drives) { drive in
                    Label {
                        Text(Self.title(drive))
                    } icon: {
                        Image(nsImage: Icons.drive(drive, size: 16))
                    }
                    .tag(Optional(drive.id))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("drive-picker")
            .help(model.selectedDrive.map { "\($0.displayName) (\($0.bsdName))" } ?? "")
        }
    }

    /// Name, then the volumes on it (the surest way to tell two sticks apart), then size.
    static func title(_ drive: DiskDescription) -> String {
        var title = drive.displayName
        if !drive.volumeNames.isEmpty { title += " (\(drive.volumeNames.joined(separator: ", ")))" }
        return title + " — " + Formatting.bytes(drive.mediaSize)
    }
}

// MARK: - Write sheet

/// Shown for the whole write, like Disk Utility's Restore sheet: it covers the form
/// so nothing can be changed, and turns into the result when the write ends.
struct WriteSheet: View {
    let model: AppModel
    @Bindable var ui: UIState

    private var drive: DiskDescription? { model.activeDrive ?? model.selectedDrive }
    private var driveName: String { drive?.displayName ?? "the drive" }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 16) {
                DriveIcon(drive: drive, phase: model.phase)
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                switch model.phase {
                case .running:
                    Button("Stop…") { ui.isConfirmingStop = true }
                        .keyboardShortcut(.cancelAction)
                default:
                    Button("Done") { model.reset() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .alert("Stop writing?", isPresented: $ui.isConfirmingStop) {
            Button("Keep Writing", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Stop", role: .destructive) { model.cancelWrite() }
        } message: {
            Text("“\(driveName)” won’t be usable until it’s written or erased again.")
        }
        .dialogSeverity(.critical)
    }

    private var title: String {
        switch model.phase {
        case .running(.hashing): "Checking “\(model.image?.name ?? "image")”"
        case .running(.verifying): "Verifying “\(driveName)”"
        case .running: "Writing “\(model.image?.name ?? "image")” to “\(driveName)”"
        case .finished: "“\(driveName)” is ready"
        case .failed: model.statusTitle
        case .idle: ""
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .running(let stage):
            if let fraction = model.progressFraction {
                ProgressView(value: fraction)
                    .accessibilityLabel(title)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel(title)
            }
            Text(progressLine(stage))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            if let rate = model.bytesPerSecond {
                DisclosureGroup("Details") {
                    LabeledContent("Speed", value: Formatting.rate(rate))
                    LabeledContent("Step", value: model.statusTitle)
                    LabeledContent("Device", value: drive?.bsdName ?? "—")
                }
                .font(.callout)
                .monospacedDigit()
            }
        case .finished, .failed:
            Text(model.statusDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .idle:
            EmptyView()
        }
    }

    private func progressLine(_ stage: WriteStage) -> String {
        switch stage {
        case .hashing(let p), .writing(let p), .verifying(let p):
            let remaining = model.secondsRemaining.map(Formatting.remaining) ?? "Estimating time remaining…"
            return "\(Formatting.bytes(p.completed)) of \(Formatting.bytes(p.total)) — \(remaining)"
        case .authorizing:
            return model.statusDetail
        default:
            return model.statusTitle
        }
    }
}

/// The drive's system icon, badged with the result when the write ends.
private struct DriveIcon: View {
    let drive: DiskDescription?
    let phase: AppModel.Phase

    var body: some View {
        Image(nsImage: drive.map { Icons.drive($0, size: 64) } ?? Icons.external)
            .resizable()
            .frame(width: 64, height: 64)
            .overlay(alignment: .bottomTrailing) {
                Group {
                    switch phase {
                    case .finished:
                        Image(systemName: "checkmark.circle.fill")
                    case .failed:
                        Image(systemName: "xmark.octagon.fill")
                    default:
                        EmptyView()
                    }
                }
                .symbolRenderingMode(.multicolor)
                .font(.system(size: 24))
                .background(Circle().fill(.background).padding(2))
                .offset(x: 4, y: 4)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Icons

/// The same icons the Finder and Disk Utility show: the file type's icon for images,
/// and the storage family's media icons for drives.
@MainActor
enum Icons {
    private static func load(_ path: String) -> NSImage? { NSImage(contentsOfFile: path) }

    static let external =
        load("/System/Library/Extensions/IOStorageFamily.kext/Contents/Resources/External.icns")
        ?? NSWorkspace.shared.icon(for: .volume)
    static let removable =
        load("/System/Library/Extensions/IOStorageFamily.kext/Contents/Resources/Removable.icns")
        ?? external
    static let sdCard =
        load("/System/Library/Extensions/IOSCSIArchitectureModelFamily.kext/Contents/Resources/SD.icns")
        ?? removable

    static func drive(_ drive: DiskDescription, size: CGFloat) -> NSImage {
        let proto = drive.busProtocol?.lowercased() ?? ""
        let model = (drive.deviceModel ?? "").lowercased()
        let base: NSImage =
            if proto.contains("secure digital") || proto == "sd" || model.contains("sd") && model.contains("reader") {
                sdCard
            } else if drive.isRemovable == true {
                removable
            } else {
                external
            }
        return sized(base, size)
    }

    static func file(_ url: URL) -> NSImage {
        let type = UTType(filenameExtension: url.pathExtension) ?? .diskImage
        return NSWorkspace.shared.icon(for: type)
    }

    private static func sized(_ image: NSImage, _ size: CGFloat) -> NSImage {
        let copy = image.copy() as? NSImage ?? image
        copy.size = NSSize(width: size, height: size)
        return copy
    }
}

#if DEBUG
    #Preview("Writing") {
        WriteSheet(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .writing), ui: UIState()
        )
    }

    #Preview("Finished") {
        WriteSheet(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .finished), ui: UIState()
        )
    }

    #Preview("Failed") {
        WriteSheet(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .failed), ui: UIState()
        )
    }
#endif

#if DEBUG
    // Named like the window, because the canvas sometimes titles the window with the
    // preview's name. This is the README's main screenshot.
    #Preview("Write Image") {
        let model = PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4")
        model.checksumText = PreviewModels.sampleChecksum
        return ContentView(model: model, ui: UIState())
            .task {
                // Previews give the field focus; show it as it looks once you've pasted and moved on.
                try? await Task.sleep(for: .milliseconds(300))
                for window in NSApp.windows { window.makeFirstResponder(nil) }
            }
    }

    #Preview("Checksum doesn't match") {
        let model = PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4")
        model.checksumText = "3f1c9a7e5b2d8046c1e9f7a3b5d2c8e4f6a1b9d7c3e5f2a8b4d6c1e9f7a3b5d2"
        return ContentView(model: model, ui: UIState())
    }

    #Preview("Checking checksum") {
        let model = PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", slowHashing: true)
        model.checksumText = PreviewModels.sampleChecksum
        return ContentView(model: model, ui: UIState())
    }

    #Preview("Checksum entered, wrong file") {
        let model = PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4")
        model.checksumText = String(repeating: "ab", count: 32) + "  other-os-1.0.iso"
        return ContentView(model: model, ui: UIState())
    }
#endif
