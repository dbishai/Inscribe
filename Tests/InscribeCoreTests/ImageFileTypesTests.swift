import Foundation
import Testing
import UniformTypeIdentifiers

@testable import InscribeCore

@Suite("Open dialog file types")
struct ImageFileTypesTests {
    @Test("The dialog offers ISO images and nothing else")
    func onlyISO() {
        #expect(ImageFileTypes.openable.map(\.identifier) == ["public.iso-image"])
        #expect(!ImageFileTypes.openable.contains(.data), "would let every file through")
        #expect(!ImageFileTypes.openable.contains(.diskImage), "would let DMGs through")
    }

    /// The app doesn't declare the type in its Info.plist, so it must be macOS's own.
    @Test("The ISO type is the one macOS declares, not one the app would have to import")
    func systemDeclared() {
        #expect(ImageFileTypes.iso.identifier == "public.iso-image")
        #expect(ImageFileTypes.iso.isDeclared)
        #expect(!ImageFileTypes.iso.isDynamic)
        #expect(ImageFileTypes.iso.conforms(to: .diskImage))
    }

    @Test("macOS treats .iso files as ISO images, so they can be picked")
    func isoType() throws {
        let type = try #require(UTType(filenameExtension: "iso"))
        #expect(type.conforms(to: ImageFileTypes.iso))
    }

    @Test("ISO files can be picked, whatever the case of the extension", arguments: ["a.iso", "b.ISO", "c.Iso"])
    func picksISO(_ name: String) {
        #expect(ImageFileTypes.canOpen(URL(fileURLWithPath: "/tmp/\(name)")))
    }

    @Test(
        "Other files are greyed out",
        arguments: [
            "a.img", "b.dmg", "c.iso.xz", "d.zip", "e.gz", "f.bin", "g.raw", "h.txt", "i.app", "noextension",
        ])
    func refusesOthers(_ name: String) {
        #expect(!ImageFileTypes.canOpen(URL(fileURLWithPath: "/tmp/\(name)")))
    }
}
