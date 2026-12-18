import CryptoKit
import Foundation

/// A SHA-256 checksum the person expects the image to have, usually copied from the
/// download page or a `SHA256SUMS` file.
public struct SHA256Checksum: Equatable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(hex: some StringProtocol) {
        guard hex.utf8.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var high: UInt8?
        for c in hex.utf8 {
            guard let nibble = Self.nibble(c) else { return nil }
            if let h = high {
                bytes.append(h << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        self.bytes = bytes
    }

    public init(_ digest: SHA256Digest) {
        bytes = Array(digest)
    }

    public func matches(_ digest: SHA256Digest) -> Bool { bytes == Array(digest) }

    /// Lowercase hex, as `shasum` prints it.
    public var description: String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// The first and last few characters, enough to compare by eye.
    public var abbreviated: String {
        let hex = description
        return "\(hex.prefix(8))…\(hex.suffix(8))"
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

public enum ChecksumParseError: Error, Equatable, Sendable, LocalizedError {
    case notAChecksum
    /// The pasted line names a different file.
    case differentFile(String)
    /// Several lines were pasted and none is for this file.
    case noEntry(String)

    public var errorDescription: String? {
        switch self {
        case .notAChecksum:
            "This isn’t a SHA-256 checksum. It should be 64 characters, 0–9 and a–f."
        case .differentFile(let name):
            "This checksum is for “\(name)”, not the chosen image."
        case .noEntry(let name):
            "The pasted text has no checksum for “\(name)”."
        }
    }
}

public enum ChecksumInput {
    /// Reads what the person typed or pasted. Accepts a bare checksum, a `sha256:`
    /// prefixed one, a `shasum` line (`<hex>  name` or `<hex> *name`), a BSD line
    /// (`SHA256 (name) = <hex>`), or a whole `SHA256SUMS` file, from which the line for
    /// `fileName` is taken. Returns nil when the text is empty: the check is optional.
    public static func parse(
        _ text: String, fileName: String
    ) throws(ChecksumParseError) -> SHA256Checksum? {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else { return nil }

        var entries: [(checksum: SHA256Checksum, name: String?)] = []
        for line in lines {
            guard let entry = entry(line) else {
                // PGP-signed SUMS files wrap the list in armour lines; skip anything else
                // only when there are several lines to choose from.
                if lines.count == 1 { throw .notAChecksum }
                continue
            }
            entries.append(entry)
        }

        if entries.count == 1, lines.count == 1 {
            let entry = entries[0]
            if let name = entry.name, !sameFile(name, fileName) { throw .differentFile(name) }
            return entry.checksum
        }
        guard !entries.isEmpty else { throw .notAChecksum }
        let matching = entries.filter { $0.name.map { sameFile($0, fileName) } ?? false }
        guard let first = matching.first else { throw .noEntry(fileName) }
        // Two different checksums for the same name can't both be right.
        guard matching.allSatisfy({ $0.checksum == first.checksum }) else { throw .notAChecksum }
        return first.checksum
    }

    static func entry(_ line: String) -> (checksum: SHA256Checksum, name: String?)? {
        // BSD style: SHA256 (name) = hex
        if line.hasPrefix("SHA256 ("), let close = line.range(of: ") = ", options: .backwards) {
            let name = line[line.index(line.startIndex, offsetBy: 8)..<close.lowerBound]
            guard let checksum = SHA256Checksum(hex: line[close.upperBound...]) else { return nil }
            return (checksum, String(name))
        }
        var rest = Substring(line)
        if rest.lowercased().hasPrefix("sha256:") { rest = rest.dropFirst(7) }
        guard let checksum = SHA256Checksum(hex: rest.prefix(64)) else { return nil }
        rest = rest.dropFirst(64)
        if rest.isEmpty { return (checksum, nil) }
        guard rest.first == " " || rest.first == "\t" else { return nil }
        rest = rest.dropFirst()
        if rest.first == "*" || rest.first == " " { rest = rest.dropFirst() }
        let name = rest.trimmingCharacters(in: .whitespaces)
        return (checksum, name.isEmpty ? nil : name)
    }

    /// Lines in SUMS files may carry a path such as `./example-os.iso`.
    static func sameFile(_ listed: String, _ fileName: String) -> Bool {
        (listed as NSString).lastPathComponent == fileName
    }
}
