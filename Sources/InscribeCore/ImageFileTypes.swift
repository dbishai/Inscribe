import UniformTypeIdentifiers

/// The kinds of file the Open dialog offers.
public enum ImageFileTypes {
    /// ISO images only (`public.iso-image`, the type macOS gives `.iso` files). Other files
    /// are greyed out in the dialog. A file dragged onto the window is still accepted and
    /// checked by its contents.
    public static let openable: [UTType] = [iso]

    /// macOS declares `public.iso-image` itself, so it is looked up rather than declared.
    /// (`UTType(importedAs:)` would promise an import declaration in the app's Info.plist,
    /// and macOS logs a warning when there isn't one.) Looking it up by extension can't
    /// fail: an undeclared extension still gets a dynamic type, which accepts only `.iso`.
    static let iso = UTType(filenameExtension: "iso", conformingTo: .diskImage)!

    /// Whether the Open dialog lets the person pick a file with this name.
    public static func canOpen(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return openable.contains { type.conforms(to: $0) }
    }
}
