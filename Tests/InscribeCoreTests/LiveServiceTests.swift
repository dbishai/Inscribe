import Foundation
import Synchronization
import Testing

@testable import InscribeCore

/// The real Disk Arbitration service, used only in ways that change nothing: listing and
/// describing disks, and registering then releasing callbacks for a disk that doesn't exist.
/// (SystemTests, which attach RAM disks and write through authopen, cover the rest.)
@Suite("Disk Arbitration service (read-only)")
struct LiveServiceTests {
    let service = DiskArbitrationService()
    /// A disk number nothing on this Mac uses.
    let missing = BSDName("disk987")!

    var startupDisks: Set<String> { service.protectedDisks(for: ["/"]).disks }

    @Test("Lists whole, physical disks, including the startup disk, and offers none of the startup disks")
    func lists() throws {
        let disks = service.wholeDisks()
        #expect(!disks.isEmpty)
        #expect(disks.allSatisfy { $0.isWhole == true })
        #expect(disks.allSatisfy { DiskArbitrationService.isPhysicalRoot($0.bsdName) })
        let startup = startupDisks
        try #require(!startup.isEmpty)
        #expect(!Set(disks.map(\.bsdName)).isDisjoint(with: startup))
        let offered = DiskPolicy.eligible(disks, protected: startup)
        #expect(Set(offered.map(\.bsdName)).isDisjoint(with: startup))
    }

    @Test("Describes a disk that exists, and nothing for one that doesn't")
    func describe() throws {
        let first = try #require(service.wholeDisks().first)
        let described = try #require(service.describe(BSDName(first.bsdName)!))
        #expect(described.identity == first.identity)
        #expect(service.describe(missing) == nil)
    }

    @Test("Resolves the startup volume; reports paths it can't resolve")
    func protectedDisks() {
        let found = service.protectedDisks(for: ["/", "/System/Volumes/Data"])
        #expect(found.unresolved.isEmpty)
        #expect(!found.disks.isEmpty)
        let none = service.protectedDisks(for: ["/no/such/path/\(UUID().uuidString)"])
        #expect(none.disks.isEmpty)
        #expect(none.unresolved.count == 1)
    }

    /// The bug this guards against: a file (the image) isn't a volume, so asking about the
    /// file itself found nothing and every write was refused.
    @Test("Resolves a file to the disk of the volume holding it")
    func protectedDisksForAFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "inscribe-\(UUID().uuidString).iso")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let found = service.protectedDisks(for: [file.path])
        #expect(found.unresolved.isEmpty)
        #expect(!found.disks.isEmpty)
        // The temporary folder is on the startup disk's data volume.
        #expect(found.disks == service.protectedDisks(for: ["/System/Volumes/Data"]).disks)
    }

    @Test("Finds the volume holding a path, and nothing for a path that doesn't exist")
    func volumeContaining() throws {
        let root = try #require(DiskArbitrationService.volume(containing: "/"))
        #expect(root.mountPoint == "/")
        #expect(root.device?.hasPrefix("disk") == true)
        let file = try #require(DiskArbitrationService.volume(containing: FileManager.default.temporaryDirectory.path))
        #expect(file.mountPoint == "/System/Volumes/Data")
        #expect(DiskArbitrationService.volume(containing: "/no/such/path/\(UUID().uuidString)") == nil)
    }

    @Test("Walks a partition up to its physical disk")
    func physicalWholeDisk() throws {
        let root = try #require(startupDisks.sorted().first)
        #expect(DiskArbitrationService.physicalWholeDisk(of: root) != nil)
        #expect(DiskArbitrationService.physicalWholeDisk(of: missing.rawValue) == nil)
        #expect(!DiskArbitrationService.isPhysicalRoot(missing.rawValue))
    }

    @Test("Unmounting or ejecting a disk that doesn't exist fails with a reason", .timeLimit(.minutes(1)))
    func missingDiskOperations() async {
        #expect(service.describe(missing) == nil)
        await #expect(throws: (any Error).self) { try await service.unmountAll(missing) }
        await #expect(throws: (any Error).self) { try await service.eject(missing) }
    }

    /// The fix for releasing a mount block: unregistering happens on the session's queue,
    /// so it can be done from any thread, any number of times.
    @Test("Mount blocks release safely from many threads at once")
    func mountBlocks() async throws {
        let blocks = (0..<50).map { _ in service.blockMounts(on: missing) }
        DispatchQueue.concurrentPerform(iterations: 500) { i in blocks[i % blocks.count].release() }
        // Released blocks free their state on the session's queue. Once that has run, the
        // service must still answer.
        await service.drained()
        #expect(!service.wholeDisks().isEmpty)
    }

    @Test("A mount block that's never released explicitly is released when it goes away")
    func mountBlockDeinit() async {
        do { _ = service.blockMounts(on: missing) }
        await service.drained()
        #expect(!service.wholeDisks().isEmpty)
    }

    /// Disk Arbitration reports every disk already attached when a watcher starts.
    @Test(
        "A watcher hears about the startup disk, from its own queue, and can be released",
        .timeLimit(.minutes(1)))
    func watcher() async throws {
        let startup = try #require(startupDisks.first)
        let events = Mutex<[DiskEvent]>([])
        let placements = Mutex<Set<String>>([])
        let changes = Changes()
        var token: AnyObject? = service.watchDisks { event in
            events.withLock { $0.append(event) }
            placements.withLock { _ = $0.insert(currentQueueLabel()) }
            changes.changed()
        }
        await changes.until { events.withLock { $0 }.contains(.appeared(startup)) }
        #expect(placements.withLock { $0 } == ["Inscribe.DiskWatcher"])

        withExtendedLifetime(token) {}
        token = nil
        await service.drained()
        #expect(!service.wholeDisks().isEmpty)
    }

    @Test("Many watchers can come and go")
    func watchers() async {
        for _ in 0..<20 {
            let token = service.watch {}
            withExtendedLifetime(token) {}
        }
        await service.drained()
        #expect(!service.wholeDisks().isEmpty)
    }
}

@Suite("File descriptors and device facts")
struct BlockIOTests {
    let dir = TempDir()

    func open(_ url: URL, _ flags: Int32 = O_RDWR) -> FileDescriptor {
        FileDescriptor(Darwin.open(url.path, flags))
    }

    @Test("A regular file is reported as not a disk, with no block size")
    func regularFile() throws {
        let fd = open(dir.file("f", Data(count: 4096)))
        let facts = try DeviceInspector().facts(of: fd)
        #expect(!facts.isCharacterDevice)
        #expect(facts.blockSize == 0)
        #expect(facts.capacity == 0)
    }

    @Test("A character device that isn't a disk is refused")
    func notADisk() {
        let fd = open(URL(fileURLWithPath: "/dev/null"), O_RDONLY)
        #expect(throws: POSIXError.self) { try DeviceInspector().facts(of: fd) }
    }

    @Test("A closed descriptor can't be inspected")
    func closedDescriptor() {
        let fd = open(dir.file("f", Data(count: 1)))
        fd.close()
        #expect(throws: POSIXError.self) { try DeviceInspector().facts(of: fd) }
    }

    @Test("Writes, reads back and flushes")
    func readWriteSync() {
        let fd = open(dir.file("f", Data(count: 16)))
        let bytes: [UInt8] = [1, 2, 3, 4]
        #expect(bytes.withUnsafeBytes { fd.write(from: $0.baseAddress!, count: 4, at: 8) } == 4)
        var back = [UInt8](repeating: 0, count: 4)
        #expect(back.withUnsafeMutableBytes { fd.read(into: $0.baseAddress!, count: 4, at: 8) } == 4)
        #expect(back == bytes)
        #expect(fd.synchronize() == 0)
    }

    @Test("Flushing a descriptor that can't be flushed reports the error")
    func syncFails() {
        // fsync(2): EINVAL when the descriptor is a socket rather than a file.
        let fd = FileDescriptor(socket(AF_UNIX, SOCK_STREAM, 0))
        #expect(fd.synchronize() == EINVAL)
    }

    /// Closing twice would close whatever file reused the number in between.
    @Test("Closes exactly once, even when closed from many threads at once")
    func closesOnce() {
        let url = dir.file("f", Data(count: 1))
        for _ in 0..<50 {
            let fd = open(url)
            DispatchQueue.concurrentPerform(iterations: 16) { _ in fd.close() }
            #expect(fd.closed)
            // The number is free again, so the next open reuses it; a second close would
            // have closed this new descriptor.
            let next = open(url)
            #expect(fcntl(next.rawValue, F_GETFD) != -1)
        }
    }
}
