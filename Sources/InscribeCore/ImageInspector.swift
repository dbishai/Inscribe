import Foundation

public enum ImageKind: String, Sendable, Equatable {
    /// ISO 9660 with a partition table: written as-is, it boots from USB (most Linux ISOs).
    case hybridISO
    /// ISO 9660 with no partition table: written as-is, it usually will not boot.
    case isoOnly
    /// A raw disk image with an MBR or GPT partition table (.img, .raw).
    case diskImage
    /// Nothing recognizable; it will be written byte for byte.
    case unknown

    public var displayName: String {
        switch self {
        case .hybridISO: "Bootable ISO image"
        case .isoOnly: "ISO image"
        case .diskImage: "Disk image"
        case .unknown: "Raw image"
        }
    }
}

public enum ImageWarning: Hashable, Sendable {
    /// ISO with no partition table: the drive probably will not start a computer.
    case notHybrid
    /// Looks like a Windows installer, which needs a different tool.
    case windowsInstaller
    /// No partition table or ISO structure was found.
    case unrecognized

    public var message: String {
        switch self {
        case .notHybrid:
            "This ISO has no partition table, so a drive written from it probably won’t start a computer."
        case .windowsInstaller:
            "This looks like a Windows installer. Writing it byte for byte won’t make a bootable drive."
        case .unrecognized:
            "Inscribe doesn’t recognize this image’s format. It will be copied to the drive byte for byte."
        }
    }
}

public enum ImageError: Error, Equatable, Sendable, LocalizedError {
    case notFound
    case notARegularFile
    case unreadable(errno: Int32)
    case empty
    case compressed(format: String)
    case appleDiskImage

    public var errorDescription: String? {
        switch self {
        case .notFound: "The file couldn’t be found."
        case .notARegularFile: "Choose a disk image file, not a folder or device."
        case .unreadable: "The file couldn’t be read."
        case .empty: "The file is empty."
        case .compressed(let format):
            "This file is compressed (\(format)). Decompress it first, then choose the image inside."
        case .appleDiskImage: "This is a Mac disk image (.dmg). Inscribe writes ISO and raw disk images."
        }
    }
}

public struct ImageInfo: Sendable, Equatable {
    public var url: URL
    public var size: UInt64
    public var kind: ImageKind
    public var volumeLabel: String?
    public var warnings: [ImageWarning]
    /// File identity, used to detect the image changing between selection and writing.
    public var device: Int32
    public var inode: UInt64
    public var modified: timespec

    public var name: String { url.lastPathComponent }

    public init(
        url: URL, size: UInt64, kind: ImageKind, volumeLabel: String? = nil, warnings: [ImageWarning] = [],
        device: Int32 = 0, inode: UInt64 = 0, modified: timespec = timespec()
    ) {
        self.url = url
        self.size = size
        self.kind = kind
        self.volumeLabel = volumeLabel
        self.warnings = warnings
        self.device = device
        self.inode = inode
        self.modified = modified
    }

    public static func == (a: ImageInfo, b: ImageInfo) -> Bool {
        a.url == b.url && a.size == b.size && a.kind == b.kind && a.volumeLabel == b.volumeLabel
            && a.warnings == b.warnings && a.device == b.device && a.inode == b.inode
            && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
    }
}

public enum ImageInspector {
    /// Bytes read from the start of the image: enough for MBR, GPT (512 and 4K sectors)
    /// and the ISO 9660 primary volume descriptor at 32 KiB.
    static let headerLength = 40 * 1024

    public static func inspect(_ url: URL) throws(ImageError) -> ImageInfo {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw errno == ENOENT || errno == ENOTDIR ? .notFound : .unreadable(errno: errno)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { throw .unreadable(errno: errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw .notARegularFile }
        guard st.st_size > 0 else { throw .empty }
        let size = UInt64(st.st_size)

        let header = try readFully(fd, length: min(headerLength, Int(size)), offset: 0)
        var trailer = Data()
        if size >= 512 {
            trailer = try readFully(fd, length: 512, offset: off_t(size - 512))
        }

        let (kind, label, warnings) = try classify(header: header, trailer: trailer)
        return ImageInfo(
            url: url, size: size, kind: kind, volumeLabel: label, warnings: warnings,
            device: st.st_dev, inode: st.st_ino, modified: st.st_mtimespec
        )
    }

    /// Classifies an image from its first bytes and its last 512 bytes. Pure, for testing.
    public static func classify(
        header: Data, trailer: Data
    ) throws(ImageError) -> (ImageKind, String?, [ImageWarning]) {
        if let format = compressionFormat(header) { throw .compressed(format: format) }
        if trailer.count == 512, trailer.prefix(4) == Data("koly".utf8) { throw .appleDiskImage }
        if header.starts(with: Data("encrcdsa".utf8)) { throw .appleDiskImage }

        let hasMBR =
            header.count >= 512 && header[header.startIndex + 510] == 0x55
            && header[header.startIndex + 511] == 0xAA
        let hasGPT = bytes(header, at: 512, equal: "EFI PART") || bytes(header, at: 4096, equal: "EFI PART")
        let isISO = bytes(header, at: 32769, equal: "CD001")
        let label = isISO ? isoVolumeLabel(header) : nil

        var warnings: [ImageWarning] = []
        let kind: ImageKind
        if isISO {
            kind = (hasMBR || hasGPT) ? .hybridISO : .isoOnly
            if kind == .isoOnly { warnings.append(.notHybrid) }
            if let label, looksLikeWindows(label) { warnings.append(.windowsInstaller) }
        } else if hasMBR || hasGPT {
            kind = .diskImage
        } else {
            kind = .unknown
            warnings.append(.unrecognized)
        }
        return (kind, label, warnings)
    }

    static func compressionFormat(_ header: Data) -> String? {
        let signatures: [(String, [UInt8])] = [
            ("XZ", [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]),
            ("gzip", [0x1F, 0x8B]),
            ("Zip", [0x50, 0x4B, 0x03, 0x04]),
            ("bzip2", [0x42, 0x5A, 0x68]),
            ("Zstandard", [0x28, 0xB5, 0x2F, 0xFD]),
            ("7-Zip", [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]),
        ]
        return signatures.first { header.starts(with: $0.1) }?.0
    }

    static func bytes(_ data: Data, at offset: Int, equal ascii: String) -> Bool {
        let expected = Data(ascii.utf8)
        guard data.count >= offset + expected.count else { return false }
        let start = data.startIndex + offset
        return data[start..<start + expected.count] == expected
    }

    /// The volume identifier from the primary volume descriptor (offset 32768 + 40, 32 bytes).
    static func isoVolumeLabel(_ header: Data) -> String? {
        let offset = 32768 + 40
        guard header.count >= offset + 32 else { return nil }
        let start = header.startIndex + offset
        let raw = String(decoding: header[start..<start + 32], as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Windows media labels look like `CCCOMA_X64FRE_EN-US_DV9` or `CPBA_A64FRE_EN-US_DV9`.
    static func looksLikeWindows(_ label: String) -> Bool {
        let upper = label.uppercased()
        return upper.contains("FRE_") || upper.hasPrefix("CCCOMA_") || upper.hasPrefix("CCSA_")
            || upper.hasPrefix("CPBA_") || upper.hasPrefix("WIN")
    }

    static func readFully(_ fd: Int32, length: Int, offset: off_t) throws(ImageError) -> Data {
        var data = Data(count: length)
        var done = 0
        while done < length {
            let n = data.withUnsafeMutableBytes { buffer in
                pread(fd, buffer.baseAddress! + done, length - done, offset + off_t(done))
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw .unreadable(errno: errno)
            }
            if n == 0 { break }
            done += n
        }
        return data.prefix(done)
    }
}
