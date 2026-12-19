import Dispatch
import Foundation
import Observation

@testable import InscribeCore

// MARK: - Waiting for things to happen

// Tests never sleep or poll. They wait for the model's own change notifications, or for a fake
// to say it was called, and check their condition again only then.

extension AppModel {
    /// Returns once `condition` holds, checking it now and each time the model changes.
    func until(_ condition: @escaping @MainActor @Sendable (AppModel) -> Bool) async {
        for await met in Observations({ @MainActor [self] in condition(self) }) where met { return }
    }
}

/// Lets a test wait for a fake's state to meet a condition. The fake calls `changed()` after
/// each change to its state.
final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func changed() {
        let woken = lock.withLock {
            count += 1
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in woken { waiter.resume() }
    }

    /// Returns once `condition` holds, checking it now and after each change.
    nonisolated(nonsending) func until(_ condition: () throws -> Bool) async rethrows {
        while true {
            let seen = lock.withLock { count }
            if try condition() { return }
            await withCheckedContinuation { waiter in
                // A change between checking and getting here would otherwise go unnoticed.
                let missed = lock.withLock {
                    guard count == seen else { return true }
                    waiters.append(waiter)
                    return false
                }
                if missed { waiter.resume() }
            }
        }
    }
}

/// A fake whose state tests can wait on.
protocol ChangeReporting: AnyObject {
    var changes: Changes { get }
}

extension ChangeReporting {
    /// Returns once `condition` holds for this fake, checking it again after each change.
    nonisolated(nonsending) func until(_ condition: (Self) -> Bool) async {
        await changes.until { condition(self) }
    }
}

// MARK: - Threads

/// The label of the dispatch queue the caller is running on. Swift's cooperative pool and
/// the main thread have their own labels, so this shows where blocking work really ran.
func currentQueueLabel() -> String {
    String(cString: __dispatch_queue_get_label(nil))
}

/// Where a piece of work ran.
struct Placement: Equatable, Sendable, CustomStringConvertible {
    var queue: String
    var isMainThread: Bool

    static var current: Placement { Placement(queue: currentQueueLabel(), isMainThread: Thread.isMainThread) }
    var description: String { "\(queue)\(isMainThread ? " (main thread)" : "")" }
}

// MARK: - Files

/// A temporary directory removed when the value is deallocated.
final class TempDir: @unchecked Sendable {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("InscribeTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        // Restore permissions so chmod 000 fixtures can be removed.
        if let items = FileManager.default.enumerator(atPath: url.path) {
            for case let item as String in items {
                chmod(url.appendingPathComponent(item).path, 0o700)
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String, _ data: Data) -> URL {
        let file = url.appendingPathComponent(name)
        try! data.write(to: file)
        return file
    }
}

/// Deterministic pseudo-random bytes, so failures are reproducible.
func patternData(_ count: Int, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> Data {
    var state = seed
    var data = Data(count: count)
    data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        for i in 0..<count {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            buffer[i] = UInt8(truncatingIfNeeded: state)
        }
    }
    return data
}

/// Sets a file's modification time to exactly `time`, to the nanosecond.
func setModified(_ url: URL, _ time: timespec) throws {
    let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), time]
    guard utimensat(AT_FDCWD, url.path, times, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
}

// MARK: - Image fixtures

enum Fixture {
    /// An ISO 9660 header, optionally with an MBR and/or GPT, padded to `size` bytes.
    static func iso(label: String = "EXAMPLE_26_04", mbr: Bool = true, gpt: Bool = false, size: Int = 64 * 1024) -> Data
    {
        var data = Data(count: max(size, 40 * 1024))
        if mbr {
            data[510] = 0x55
            data[511] = 0xAA
        }
        if gpt { data.replaceSubrange(512..<520, with: Data("EFI PART".utf8)) }
        data[32768] = 1
        data.replaceSubrange(32769..<32774, with: Data("CD001".utf8))
        var labelBytes = Data(label.utf8.prefix(32))
        labelBytes.append(Data(repeating: 0x20, count: 32 - labelBytes.count))
        data.replaceSubrange(32808..<32840, with: labelBytes)
        return data
    }

    static func mbrDisk(size: Int = 8 * 1024) -> Data {
        var data = patternData(size)
        data[510] = 0x55
        data[511] = 0xAA
        // Pattern bytes must not accidentally look like a GPT or ISO.
        if size >= 520 { data.replaceSubrange(512..<520, with: Data(count: 8)) }
        if size > 32774 { data.replaceSubrange(32769..<32774, with: Data(count: 5)) }
        return data
    }

    static func gptDisk(sectorSize: Int = 512, size: Int = 64 * 1024) -> Data {
        var data = Data(count: size)
        data[510] = 0x55
        data[511] = 0xAA  // protective MBR
        data.replaceSubrange(sectorSize..<sectorSize + 8, with: Data("EFI PART".utf8))
        return data
    }
}

// MARK: - Block devices

/// An in-memory device with injectable faults.
final class MemoryDevice: PositionalReadWriting, @unchecked Sendable {
    var storage: [UInt8]
    var maxWritePerCall = Int.max
    var maxReadPerCall = Int.max
    var failWrite: (offset: UInt64, errno: Int32)?
    var zeroWriteAt: UInt64?
    var interruptNextWrite = false
    var interruptNextRead = false
    var failRead: (offset: UInt64, errno: Int32)?
    var endReadAt: UInt64?
    var corruptReadAt: UInt64?
    var syncCount = 0
    private(set) var writes: [(offset: UInt64, count: Int)] = []
    private(set) var reads: [(offset: UInt64, count: Int)] = []
    var onWrite: ((UInt64) -> Void)?

    init(capacity: Int, fill: UInt8 = 0xEE) {
        storage = [UInt8](repeating: fill, count: capacity)
    }

    func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) -> Int {
        if interruptNextWrite {
            interruptNextWrite = false
            errno = EINTR
            return -1
        }
        if let fail = failWrite, offset >= fail.offset {
            errno = fail.errno
            return -1
        }
        if let zero = zeroWriteAt, offset >= zero { return 0 }
        let n = min(count, maxWritePerCall, storage.count - Int(offset))
        guard n > 0 else {
            errno = ENOSPC
            return -1
        }
        storage.withUnsafeMutableBytes { dst in
            (dst.baseAddress! + Int(offset)).copyMemory(from: buffer, byteCount: n)
        }
        writes.append((offset, n))
        onWrite?(offset)
        return n
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) -> Int {
        if interruptNextRead {
            interruptNextRead = false
            errno = EINTR
            return -1
        }
        if let fail = failRead, offset >= fail.offset {
            errno = fail.errno
            return -1
        }
        if let end = endReadAt, offset >= end { return 0 }
        let n = min(count, maxReadPerCall, max(0, storage.count - Int(offset)))
        guard n > 0 else { return 0 }
        storage.withUnsafeBytes { src in
            buffer.copyMemory(from: src.baseAddress! + Int(offset), byteCount: n)
        }
        if let corrupt = corruptReadAt, corrupt >= offset, corrupt < offset + UInt64(n) {
            let p = buffer.assumingMemoryBound(to: UInt8.self)
            p[Int(corrupt - offset)] ^= 0xFF
        }
        reads.append((offset, n))
        return n
    }

    func synchronize() -> Int32 {
        syncCount += 1
        return 0
    }

    func bytes(_ range: Range<Int>) -> Data { Data(storage[range]) }
}

/// An in-memory image source with injectable faults.
final class MemorySource: PositionalReading, @unchecked Sendable {
    var data: Data
    var maxReadPerCall = Int.max
    var failAt: (offset: UInt64, errno: Int32)?
    var interruptNextRead = false
    /// Appended after the first read, to simulate a file growing during the write.
    var growBy: Data?

    init(_ data: Data) { self.data = data }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) -> Int {
        if interruptNextRead {
            interruptNextRead = false
            errno = EINTR
            return -1
        }
        if let fail = failAt, offset >= fail.offset {
            errno = fail.errno
            return -1
        }
        defer {
            if let grow = growBy {
                data.append(grow)
                growBy = nil
            }
        }
        let available = max(0, data.count - Int(offset))
        let n = min(count, maxReadPerCall, available)
        guard n > 0 else { return 0 }
        data.withUnsafeBytes { src in
            buffer.copyMemory(from: src.baseAddress! + Int(offset), byteCount: n)
        }
        return n
    }
}

// MARK: - Disk service fake

final class FakeDiskService: DiskServicing, ChangeReporting, @unchecked Sendable {
    let changes = Changes()
    private let lock = NSLock()
    private var _disks: [DiskDescription]
    private var _log: [String] = []
    /// When set, `describe` answers from here in order, then falls back to `disks`.
    var describeSequence: [DiskDescription?] = []
    var protected: Set<String> = ["disk0"]
    var unresolved: [String] = []
    var unmountError: Error?
    var ejectError: Error?
    var onUnmount: (() -> Void)?
    private var _onList: (@Sendable () -> Void)?
    private var heldScan: Gate?
    private(set) var mountBlocksHeld = 0
    private(set) var mountBlocksCreated = 0
    private var _watchers: [@Sendable () -> Void] = []
    private var _placements: [String: Placement] = [:]
    private var _protectedPaths: [[String]] = []

    var watchers: [@Sendable () -> Void] { lock.withLock { _watchers } }
    /// Where each kind of call last ran ("list", "describe", "protected").
    var placements: [String: Placement] { lock.withLock { _placements } }
    /// The paths passed to each `protectedDisks` call.
    var protectedPaths: [[String]] { lock.withLock { _protectedPaths } }
    var scanCount: Int { log.filter { $0 == "list" }.count }

    /// Simulates Disk Arbitration reporting a change, from its own queue.
    func fireWatchers() {
        for watcher in watchers { watcher() }
    }

    private func place(_ name: String) {
        let here = Placement.current
        lock.withLock { _placements[name] = here }
    }

    init(disks: [DiskDescription] = []) { _disks = disks }

    var disks: [DiskDescription] {
        get { lock.withLock { _disks } }
        set { lock.withLock { _disks = newValue } }
    }

    /// Called at the start of every scan (`wholeDisks`), on the scanning thread.
    var onList: (@Sendable () -> Void)? {
        get { lock.withLock { _onList } }
        set { lock.withLock { _onList = newValue } }
    }

    /// Makes the next scan wait, once it has started, until the returned gate opens.
    func holdNextScan() -> Gate {
        let gate = Gate()
        lock.withLock { heldScan = gate }
        return gate
    }

    var log: [String] { lock.withLock { _log } }
    private func record(_ entry: String) {
        lock.withLock { _log.append(entry) }
        changes.changed()
    }

    func wholeDisks() -> [DiskDescription] {
        place("list")
        // Taking the hold and counting the scan happen together, so a test that sees the count
        // knows which scan is held.
        let (hold, onList) = lock.withLock {
            _log.append("list")
            defer { heldScan = nil }
            return (heldScan, _onList)
        }
        changes.changed()
        onList?()
        hold?.wait()
        return disks
    }

    func describe(_ bsd: BSDName) -> DiskDescription? {
        record("describe \(bsd)")
        place("describe")
        let scripted: (hasValue: Bool, value: DiskDescription?) = lock.withLock {
            if describeSequence.isEmpty { return (false, nil) }
            return (true, describeSequence.removeFirst())
        }
        if scripted.hasValue { return scripted.value }
        return disks.first { $0.bsdName == bsd.rawValue }
    }

    func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String]) {
        record("protected")
        place("protected")
        lock.withLock { _protectedPaths.append(paths) }
        return (protected, unresolved)
    }

    func unmountAll(_ bsd: BSDName) async throws {
        record("unmount \(bsd)")
        onUnmount?()
        if let unmountError { throw unmountError }
    }

    func blockMounts(on bsd: BSDName) -> MountBlocking {
        record("block \(bsd)")
        lock.withLock {
            mountBlocksHeld += 1
            mountBlocksCreated += 1
        }
        return FakeBlock { [weak self] in
            self?.record("unblock \(bsd)")
            self?.lock.withLock { self?.mountBlocksHeld -= 1 }
        }
    }

    func eject(_ bsd: BSDName) async throws {
        record("eject \(bsd)")
        if let ejectError { throw ejectError }
    }

    func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject {
        record("watch")
        lock.withLock { _watchers.append(onChange) }
        return WatchToken { [weak self] in
            self?.record("unwatch")
            self?.lock.withLock { self?._watchers.removeAll() }
        }
    }
}

/// Stands in for Disk Arbitration's watch token: watching stops when it's released.
final class WatchToken {
    private let onRelease: () -> Void
    init(_ onRelease: @escaping () -> Void) { self.onRelease = onRelease }
    deinit { onRelease() }
}

/// A one-shot gate: work that calls `wait()` blocks its thread until `open()`.
final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

final class FakeBlock: MountBlocking, @unchecked Sendable {
    private var onRelease: (() -> Void)?
    init(_ onRelease: @escaping () -> Void) { self.onRelease = onRelease }
    func release() {
        onRelease?()
        onRelease = nil
    }
    deinit { release() }
}

// MARK: - Opener and inspector fakes

/// Opens a regular file instead of a device, and records what it was asked.
final class FakeOpener: DeviceOpening, ChangeReporting, @unchecked Sendable {
    let changes = Changes()
    let lock = NSLock()
    var fileURL: URL
    var error: DeviceOpenError?
    /// An error that isn't a `DeviceOpenError`, as an unexpected failure would be.
    var otherError: (any Error)?
    /// Runs while "the password dialog is up", on the thread that opens the device.
    var onOpen: (() -> Void)?
    private var _requests: [(path: String, prompt: String)] = []
    private var _opened: [FileDescriptor] = []
    private var _placement: Placement?

    var requests: [(path: String, prompt: String)] { lock.withLock { _requests } }
    var opened: [FileDescriptor] { lock.withLock { _opened } }
    var placement: Placement? { lock.withLock { _placement } }

    init(fileURL: URL) { self.fileURL = fileURL }

    func openReadWrite(_ path: String, prompt: String) throws -> FileDescriptor {
        lock.withLock {
            _requests.append((path, prompt))
            _placement = .current
        }
        changes.changed()
        onOpen?()
        if let error { throw error }
        if let otherError { throw otherError }
        let fd = open(fileURL.path, O_RDWR)
        precondition(fd >= 0, "fixture missing")
        let descriptor = FileDescriptor(fd)
        lock.withLock { _opened.append(descriptor) }
        return descriptor
    }
}

struct FakeInspector: DeviceInspecting {
    var facts: DeviceFacts?
    func facts(of descriptor: FileDescriptor) throws -> DeviceFacts {
        guard let facts else { throw POSIXError(.ENOTTY) }
        return facts
    }
}

// MARK: - Descriptions

func usbStick(
    _ name: String = "disk4", size: UInt64 = 64 * 1024 * 1024, major: Int32 = 1, minor: Int32 = 4,
    model: String = "Ultra", vendor: String = "Acme", volumes: [String] = ["UNTITLED"]
) -> DiskDescription {
    DiskDescription(
        bsdName: name, busProtocol: "USB", deviceVendor: vendor, deviceModel: model,
        mediaName: "\(vendor) \(model) Media",
        mediaPath: "IODeviceTree:/arm-io/usb/\(name)", mediaSize: size, blockSize: 512,
        bsdMajor: major, bsdMinor: minor, volumeNames: volumes
    )
}
