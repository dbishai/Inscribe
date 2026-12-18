import Foundation
import Testing

@testable import InscribeCore

@Suite("Image inspection")
struct ImageInspectorTests {
    let dir = TempDir()

    @Test("Hybrid ISO with MBR")
    func hybridMBR() throws {
        let info = try ImageInspector.inspect(
            dir.file("example-os.iso", Fixture.iso(label: "Example OS 26.04 LTS amd64")))
        #expect(info.kind == .hybridISO)
        #expect(info.volumeLabel == "Example OS 26.04 LTS amd64")
        #expect(info.warnings.isEmpty)
        #expect(info.size == 64 * 1024)
        #expect(info.name == "example-os.iso")
    }

    @Test("Hybrid ISO with GPT only")
    func hybridGPT() throws {
        let info = try ImageInspector.inspect(
            dir.file("other-os.iso", Fixture.iso(label: "Sample-WS-Live-45", mbr: false, gpt: true)))
        #expect(info.kind == .hybridISO)
        #expect(info.warnings.isEmpty)
    }

    @Test("ISO without a partition table warns it won't boot")
    func isoOnly() throws {
        let info = try ImageInspector.inspect(dir.file("plain.iso", Fixture.iso(label: "DATA", mbr: false)))
        #expect(info.kind == .isoOnly)
        #expect(info.warnings == [.notHybrid])
    }

    @Test(
        "Windows installer ISOs are flagged",
        arguments: [
            "CCCOMA_X64FRE_EN-US_DV9", "CPBA_A64FRE_EN-US_DV9", "CCSA_X64FRE_EN-GB_DV5", "J_CCSA_X64FRE_DE-DE_DV5",
        ])
    func windows(_ label: String) throws {
        let info = try ImageInspector.inspect(dir.file("win.iso", Fixture.iso(label: label, mbr: false)))
        #expect(info.kind == .isoOnly)
        #expect(info.warnings == [.notHybrid, .windowsInstaller])
    }

    @Test(
        "Linux labels aren't mistaken for Windows",
        arguments: [
            "Example OS 26.04 LTS amd64", "Sample-WS-Live-45", "ROLLING_202612", "sample 13.2.0 amd64 n",
            "SAMPLEBSD_14",
        ])
    func notWindows(_ label: String) {
        #expect(!ImageInspector.looksLikeWindows(label))
    }

    @Test("Raw disk images with MBR or GPT")
    func diskImages() throws {
        #expect(try ImageInspector.inspect(dir.file("board.img", Fixture.mbrDisk())).kind == .diskImage)
        #expect(try ImageInspector.inspect(dir.file("gpt.img", Fixture.gptDisk())).kind == .diskImage)
        let gpt4k = Fixture.gptDisk(sectorSize: 4096)
        var noMBR = gpt4k
        noMBR[510] = 0
        noMBR[511] = 0
        #expect(try ImageInspector.inspect(dir.file("gpt4k.img", noMBR)).kind == .diskImage)
    }

    @Test("Unrecognized data is allowed with a warning")
    func unknown() throws {
        let info = try ImageInspector.inspect(dir.file("blob.bin", Data(repeating: 0x41, count: 4096)))
        #expect(info.kind == .unknown)
        #expect(info.warnings == [.unrecognized])
    }

    @Test("Files smaller than a sector are still inspected")
    func tiny() throws {
        let info = try ImageInspector.inspect(dir.file("tiny.img", Data([1, 2, 3])))
        #expect(info.kind == .unknown)
        #expect(info.size == 3)
    }

    @Test(
        "Compressed files are refused with their format",
        arguments: [
            ([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], "XZ"),
            ([0x1F, 0x8B, 0x08], "gzip"),
            ([0x50, 0x4B, 0x03, 0x04], "Zip"),
            ([0x42, 0x5A, 0x68, 0x39], "bzip2"),
            ([0x28, 0xB5, 0x2F, 0xFD], "Zstandard"),
            ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], "7-Zip"),
        ] as [([UInt8], String)])
    func compressed(_ magic: [UInt8], _ format: String) {
        var data = Data(magic)
        data.append(Data(count: 4096))
        let url = dir.file("image.\(format)", data)
        #expect(throws: ImageError.compressed(format: format)) { try ImageInspector.inspect(url) }
    }

    @Test("Mac disk images are refused")
    func dmg() {
        var data = Data(count: 8192)
        data.replaceSubrange(8192 - 512..<8192 - 508, with: Data("koly".utf8))
        let udif = dir.file("app.dmg", data)
        #expect(throws: ImageError.appleDiskImage) { try ImageInspector.inspect(udif) }

        var encrypted = Data("encrcdsa".utf8)
        encrypted.append(Data(count: 4096))
        let enc = dir.file("secret.dmg", encrypted)
        #expect(throws: ImageError.appleDiskImage) { try ImageInspector.inspect(enc) }
    }

    @Test("Empty files are refused")
    func empty() {
        let url = dir.file("empty.iso", Data())
        #expect(throws: ImageError.empty) { try ImageInspector.inspect(url) }
    }

    @Test("Missing files are reported")
    func missing() {
        let url = dir.url.appendingPathComponent("nope.iso")
        #expect(throws: ImageError.notFound) { try ImageInspector.inspect(url) }
        let nested = dir.url.appendingPathComponent("nope/inner.iso")
        #expect(throws: ImageError.notFound) { try ImageInspector.inspect(nested) }
    }

    @Test("Folders are refused")
    func folder() {
        #expect(throws: ImageError.notARegularFile) { try ImageInspector.inspect(dir.url) }
    }

    @Test("Character devices are refused")
    func device() {
        #expect(throws: ImageError.notARegularFile) { try ImageInspector.inspect(URL(fileURLWithPath: "/dev/zero")) }
    }

    @Test("Unreadable files are reported")
    func unreadable() throws {
        let url = dir.file("locked.iso", Fixture.iso())
        chmod(url.path, 0)
        defer { chmod(url.path, 0o600) }
        #expect(throws: ImageError.unreadable(errno: EACCES)) { try ImageInspector.inspect(url) }
    }

    @Test("Symlinks to images are followed")
    func symlink() throws {
        let target = dir.file("real.iso", Fixture.iso())
        let link = dir.url.appendingPathComponent("link.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let info = try ImageInspector.inspect(link)
        #expect(info.kind == .hybridISO)
    }

    @Test("Records file identity for change detection")
    func identity() throws {
        let url = dir.file("a.iso", Fixture.iso())
        let first = try ImageInspector.inspect(url)
        let again = try ImageInspector.inspect(url)
        #expect(first == again)
        #expect(first.inode != 0)

        try Fixture.iso(label: "CHANGED").write(to: url)
        let changed = try ImageInspector.inspect(url)
        #expect(changed.volumeLabel == "CHANGED")
    }

    @Test("Volume label edge cases")
    func labels() {
        #expect(ImageInspector.isoVolumeLabel(Fixture.iso(label: "")) == nil)
        #expect(ImageInspector.isoVolumeLabel(Fixture.iso(label: "  PADDED  ")) == "PADDED")
        #expect(ImageInspector.isoVolumeLabel(Data(count: 100)) == nil)
        let long = String(repeating: "X", count: 40)
        #expect(ImageInspector.isoVolumeLabel(Fixture.iso(label: long)) == String(repeating: "X", count: 32))
    }

    @Test("Classification works on data slices with a non-zero start index")
    func slices() throws {
        var padded = Data(count: 7)
        padded.append(Fixture.iso())
        let slice = padded[7...]
        let (kind, label, _) = try ImageInspector.classify(header: slice, trailer: Data())
        #expect(kind == .hybridISO)
        #expect(label == "EXAMPLE_26_04")
    }

    @Test("Every warning and error has a message")
    func messages() {
        for warning in [ImageWarning.notHybrid, .windowsInstaller, .unrecognized] {
            #expect(!warning.message.isEmpty)
        }
        let errors: [ImageError] = [
            .notFound, .notARegularFile, .unreadable(errno: EIO), .empty, .compressed(format: "XZ"), .appleDiskImage,
        ]
        for error in errors { #expect(error.errorDescription?.isEmpty == false) }
        for kind in [ImageKind.hybridISO, .isoOnly, .diskImage, .unknown] { #expect(!kind.displayName.isEmpty) }
    }
}
