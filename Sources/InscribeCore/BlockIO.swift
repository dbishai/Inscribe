import Foundation
import Synchronization

/// Positional reads. Implemented by files and devices; faked in tests.
public protocol PositionalReading: AnyObject {
    /// Reads up to `count` bytes at `offset`. Returns bytes read (0 at end) or -1 with `errno`.
    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) -> Int
}

/// Positional reads and writes on a device.
public protocol PositionalReadWriting: PositionalReading {
    /// Writes up to `count` bytes at `offset`. Returns bytes written or -1 with `errno`.
    func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) -> Int
    /// Flushes written data to the media. Failure is reported but not always fatal.
    func synchronize() -> Int32
}

/// A file descriptor that this object owns and closes exactly once.
public final class FileDescriptor: PositionalReadWriting, Sendable {
    public let rawValue: Int32
    private let isClosed = Mutex(false)

    public init(_ rawValue: Int32) { self.rawValue = rawValue }
    deinit { close() }

    public func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) -> Int {
        pread(rawValue, buffer, count, off_t(offset))
    }

    public func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) -> Int {
        pwrite(rawValue, buffer, count, off_t(offset))
    }

    public func synchronize() -> Int32 {
        if fcntl(rawValue, F_FULLFSYNC) == 0 { return 0 }
        return fsync(rawValue) == 0 ? 0 : errno
    }

    public func close() {
        let wasOpen = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        if wasOpen { Darwin.close(rawValue) }
    }

    public var closed: Bool { isClosed.withLock { $0 } }
}

/// What the opened descriptor really is, read from the descriptor itself rather than
/// from the name used to open it.
public struct DeviceFacts: Equatable, Sendable {
    public var isCharacterDevice: Bool
    public var major: Int32
    public var minor: Int32
    public var blockSize: UInt64
    public var capacity: UInt64

    public init(isCharacterDevice: Bool, major: Int32, minor: Int32, blockSize: UInt64, capacity: UInt64) {
        self.isCharacterDevice = isCharacterDevice
        self.major = major
        self.minor = minor
        self.blockSize = blockSize
        self.capacity = capacity
    }
}

public protocol DeviceInspecting: Sendable {
    func facts(of descriptor: FileDescriptor) throws -> DeviceFacts
}

/// Reads device facts with `fstat` and the disk ioctls.
public struct DeviceInspector: DeviceInspecting {
    // <sys/disk.h>: _IOR('d', 24, uint32_t) and _IOR('d', 25, uint64_t). Named like the C
    // macros so they can be searched for.
    // swift-format-ignore: AlwaysUseLowerCamelCase
    static let DKIOCGETBLOCKSIZE: UInt = 0x4004_6418
    // swift-format-ignore: AlwaysUseLowerCamelCase
    static let DKIOCGETBLOCKCOUNT: UInt = 0x4008_6419

    public init() {}

    public func facts(of descriptor: FileDescriptor) throws -> DeviceFacts {
        var st = stat()
        guard fstat(descriptor.rawValue, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let isChar = (st.st_mode & S_IFMT) == S_IFCHR
        var blockSize: UInt32 = 0
        var blockCount: UInt64 = 0
        if isChar {
            guard ioctl(descriptor.rawValue, Self.DKIOCGETBLOCKSIZE, &blockSize) == 0,
                ioctl(descriptor.rawValue, Self.DKIOCGETBLOCKCOUNT, &blockCount) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return DeviceFacts(
            isCharacterDevice: isChar,
            major: Int32((st.st_rdev >> 24) & 0xFF),
            minor: Int32(st.st_rdev & 0xFF_FFFF),
            blockSize: UInt64(blockSize),
            capacity: UInt64(blockSize) * blockCount
        )
    }
}
