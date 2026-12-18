import CryptoKit
import Foundation
import Testing

@testable import InscribeCore

@Suite("Checksum input")
struct ChecksumTests {
    static let hex = "9c4b8f1d2e3a5b6c7d8e9f0a1b2c3d4e5f60718293a4b5c6d7e8f90123456789"
    static let other = String(repeating: "0", count: 64)
    let name = "example-os-26.04-desktop-amd64.iso"

    func parse(_ text: String) throws(ChecksumParseError) -> String? {
        try ChecksumInput.parse(text, fileName: name)?.description
    }

    @Test("Empty or blank input means no check", arguments: ["", "   ", "\n\n", "# only a comment"])
    func empty(_ text: String) throws {
        #expect(try parse(text) == nil)
    }

    @Test(
        "Accepts the formats download pages use",
        arguments: [
            hex,
            hex.uppercased(),
            "  \(hex)  \n",
            "sha256:\(hex)",
            "SHA256:\(hex)",
            "\(hex)  example-os-26.04-desktop-amd64.iso",
            "\(hex) *example-os-26.04-desktop-amd64.iso",
            "\(hex)\texample-os-26.04-desktop-amd64.iso",
            "\(hex)  ./example-os-26.04-desktop-amd64.iso",
            "SHA256 (example-os-26.04-desktop-amd64.iso) = \(hex)",
        ])
    func accepted(_ text: String) throws {
        #expect(try parse(text) == Self.hex)
    }

    @Test(
        "Rejects anything that isn't exactly a SHA-256",
        arguments: [
            String(hex.dropLast()),
            hex + "0",
            String(hex.dropLast()) + "g",
            "md5:\(hex)",
            "\(hex)x",
            String(repeating: "é", count: 64),
            "１２３４５６７８９０" + String(hex.dropFirst(10)),  // full-width digits
            "SHA256 (example-os.iso) = \(hex.dropLast())",
        ])
    func rejected(_ text: String) {
        #expect(throws: ChecksumParseError.notAChecksum) { try parse(text) }
    }

    @Test("A line for another file is refused rather than used")
    func differentFile() {
        #expect(throws: ChecksumParseError.differentFile("other-os.iso")) {
            try parse("\(Self.hex)  other-os.iso")
        }
        #expect(throws: ChecksumParseError.differentFile("other-os.iso")) {
            try parse("SHA256 (other-os.iso) = \(Self.hex)")
        }
    }

    @Test("Picks this file's line from a whole SHA256SUMS file")
    func sumsFile() throws {
        let sums = """
            -----BEGIN PGP SIGNED MESSAGE-----
            Hash: SHA256

            \(Self.other) *example-os-26.04-server-amd64.iso
            \(Self.hex) *example-os-26.04-desktop-amd64.iso
            -----BEGIN PGP SIGNATURE-----
            """
        #expect(try parse(sums) == Self.hex)
    }

    @Test("A SUMS file without this file is refused")
    func sumsFileMissing() {
        let sums = "\(Self.other)  a.iso\n\(Self.hex)  b.iso"
        #expect(throws: ChecksumParseError.noEntry(name)) { try parse(sums) }
    }

    @Test("Conflicting lines for the same file are refused")
    func sumsFileConflict() {
        let sums = "\(Self.other)  \(name)\n\(Self.hex)  \(name)"
        #expect(throws: ChecksumParseError.notAChecksum) { try parse(sums) }
    }

    @Test("Every error has a message")
    func messages() {
        for error in [ChecksumParseError.notAChecksum, .differentFile("a"), .noEntry("b")] {
            #expect(error.errorDescription?.isEmpty == false)
        }
    }

    @Test("Matches digests byte for byte and prints like shasum")
    func matching() throws {
        let data = Data("hello".utf8)
        let digest = SHA256.hash(data: data)
        let checksum = try #require(
            SHA256Checksum(hex: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"))
        #expect(checksum.matches(digest))
        #expect(!checksum.matches(SHA256.hash(data: Data("hellO".utf8))))
        #expect(SHA256Checksum(digest) == checksum)
        #expect(checksum.description == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        #expect(checksum.abbreviated == "2cf24dba…938b9824")
    }
}

@Suite("Image digest")
struct ImageDigestTests {
    @Test("Hashes the whole image with progress, in any chunk size", arguments: [1, 7, 4096, 1 << 20])
    func digest(chunk: Int) throws {
        let data = patternData(50_000)
        let source = MemorySource(data)
        var progress: [WriteProgress] = []
        let digest = try RawImageWriter(chunkSize: chunk).digest(
            of: source, imageSize: UInt64(data.count), cancel: CancellationFlag()
        ) { progress.append($0) }
        #expect(digest == SHA256.hash(data: data))
        #expect(progress.first == WriteProgress(phase: .hashing, completed: 0, total: 50_000))
        #expect(progress.last == WriteProgress(phase: .hashing, completed: 50_000, total: 50_000))
    }

    @Test("A short image is reported as changed")
    func shortImage() {
        let source = MemorySource(patternData(1_000))
        #expect(throws: WriteError.imageChanged(expected: 2_000, actual: 1_000)) {
            try RawImageWriter().digest(of: source, imageSize: 2_000, cancel: CancellationFlag()) { _ in }
        }
    }

    @Test("Stops when cancelled")
    func cancelled() {
        let flag = CancellationFlag()
        flag.cancel()
        #expect(throws: WriteError.cancelled) {
            try RawImageWriter().digest(of: MemorySource(patternData(1_000)), imageSize: 1_000, cancel: flag) { _ in }
        }
    }
}
