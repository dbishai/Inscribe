import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import InscribeCore

/// A RAM disk attached for one test. It belongs to the current user, so it can be
/// opened, unmounted and ejected without a password, and it never touches real media.
final class RAMDisk: @unchecked Sendable {
    let bsd: BSDName
    let size: UInt64

    init(megabytes: Int = 8) throws {
        let sectors = megabytes * 2048
        let result = try ProcessRunner().run("/usr/bin/hdiutil", ["attach", "-nomount", "ram://\(sectors)"])
        let output = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0,
            let name = BSDName.wholeDisk(containing: output.components(separatedBy: .whitespaces)[0])
        else {
            throw POSIXError(.ENODEV)
        }
        bsd = name
        size = UInt64(sectors) * 512
    }

    func detach() {
        _ = try? ProcessRunner().run("/usr/bin/hdiutil", ["detach", bsd.blockDevicePath, "-force"])
    }

    deinit { detach() }
}

/// Presents one RAM disk as a USB stick so the coordinator's full path can run against it.
/// Everything else (unmount, mount blocking, eject, protected disks) is the real service.
final class PretendUSB: DiskServicing, @unchecked Sendable {
    let base: DiskArbitrationService
    let bsd: String

    init(base: DiskArbitrationService, bsd: String) {
        self.base = base
        self.bsd = bsd
    }

    func disguise(_ d: DiskDescription) -> DiskDescription {
        guard d.bsdName == bsd else { return d }
        var d = d
        d.busProtocol = "USB"
        // Since macOS 27, Disk Arbitration doesn't say whether a RAM disk is internal.
        d.isInternal = false
        d.deviceModel = "Test Stick"
        d.mediaPath = "test:\(bsd)"
        return d
    }

    func wholeDisks() -> [DiskDescription] { base.wholeDisks().map(disguise) }
    func describe(_ bsd: BSDName) -> DiskDescription? { base.describe(bsd).map(disguise) }
    func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String]) {
        base.protectedDisks(for: paths)
    }
    func unmountAll(_ bsd: BSDName) async throws { try await base.unmountAll(bsd) }
    func blockMounts(on bsd: BSDName) -> MountBlocking { base.blockMounts(on: bsd) }
    func eject(_ bsd: BSDName) async throws { try await base.eject(bsd) }
    func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject { base.watch(onChange) }
}

let systemTestsEnabled = ProcessInfo.processInfo.environment["INSCRIBE_SKIP_SYSTEM_TESTS"] == nil

@Suite(
    "System (real Disk Arbitration, authopen and a RAM disk)", .serialized, .enabled(if: systemTestsEnabled),
    .timeLimit(.minutes(5)))
struct SystemTests {
    let service = DiskArbitrationService()

    /// Returns once `condition` holds, checking it now and after each change Disk Arbitration
    /// reports.
    nonisolated(nonsending) func untilDisks(_ condition: () throws -> Bool) async rethrows {
        let changes = Changes()
        let token = service.watch { changes.changed() }
        try await changes.until(condition)
        withExtendedLifetime(token) {}
    }

    @Test("The startup disk is protected and never eligible")
    func startupDisk() throws {
        let protected = service.protectedDisks(for: ["/", "/System/Volumes/Data"])
        #expect(protected.unresolved.isEmpty)
        #expect(!protected.disks.isEmpty)

        let all = service.wholeDisks()
        #expect(!all.isEmpty)
        let eligible = DiskPolicy.eligible(all, protected: protected.disks)
        for disk in eligible {
            #expect(disk.isInternal == false)
            #expect(!protected.disks.contains(disk.bsdName))
            #expect(disk.busProtocol != "Disk Image")
        }
        for name in protected.disks {
            #expect(!eligible.contains { $0.bsdName == name })
        }
    }

    @Test("The startup volume traces back to an internal physical disk")
    func startupPhysical() throws {
        let root = try #require(
            service.protectedDisks(for: ["/"]).disks.first { name in
                service.wholeDisks().contains { $0.bsdName == name }
            })
        let bsd = try #require(BSDName(root))
        let description = try #require(service.describe(bsd))
        #expect(description.isInternal == true)
        #expect(!DiskPolicy.isEligible(description, protected: []))
    }

    @Test("Synthesized APFS containers aren't listed as separate drives")
    func noSynthesized() {
        for disk in service.wholeDisks() {
            #expect(DiskArbitrationService.physicalWholeDisk(of: disk.bsdName) == disk.bsdName)
        }
    }

    @Test("A RAM disk is seen but refused as a disk image")
    func ramDiskRefused() throws {
        let ram = try RAMDisk()
        let description = try #require(service.describe(ram.bsd))
        #expect(description.mediaSize == ram.size)
        // Its protocol ("Disk Image" before macOS 27, "Virtual Interface" since) and whether
        // it's internal (unreported since macOS 27) vary; its model and I/O path give it away.
        #expect(DiskPolicy.reasons(description, protected: []).contains(.diskImage))
        // With those other refusals set aside, the disk-image check alone still refuses it.
        var disguised = description
        disguised.busProtocol = "USB"
        disguised.isInternal = false
        #expect(DiskPolicy.reasons(disguised, protected: []) == [.diskImage])
        #expect(service.wholeDisks().contains { $0.bsdName == ram.bsd.rawValue })
        let eligible = DiskPolicy.eligible(service.wholeDisks(), protected: [])
        #expect(!eligible.contains { $0.bsdName == ram.bsd.rawValue })
    }

    @Test("Device facts from ioctls match Disk Arbitration")
    func deviceFacts() throws {
        let ram = try RAMDisk()
        let description = try #require(service.describe(ram.bsd))
        let fd = open(ram.bsd.rawDevicePath, O_RDWR)
        try #require(fd >= 0)
        let descriptor = FileDescriptor(fd)
        let facts = try DeviceInspector().facts(of: descriptor)
        #expect(facts.isCharacterDevice)
        #expect(facts.major == description.bsdMajor)
        #expect(facts.minor == description.bsdMinor)
        #expect(facts.blockSize == description.blockSize)
        #expect(facts.capacity == description.mediaSize)
        try WriteCoordinator.check(facts, against: description, imageSize: 1000)
    }

    @Test("A regular file isn't mistaken for a device")
    func regularFileFacts() throws {
        let descriptor = FileDescriptor(open("/etc/hosts", O_RDONLY))
        let facts = try DeviceInspector().facts(of: descriptor)
        #expect(!facts.isCharacterDevice)
        #expect(throws: WriteFailure.self) {
            try WriteCoordinator.check(facts, against: usbStick(), imageSize: 1)
        }
    }

    @Test("Writes and verifies on a raw device opened through authopen")
    func authopenRawDevice() throws {
        let ram = try RAMDisk()
        let descriptor = try AuthopenOpener(authorization: .delegated)
            .openReadWrite(ram.bsd.rawDevicePath, prompt: "unused")
        let facts = try DeviceInspector().facts(of: descriptor)
        let image = patternData(3 * 1024 * 1024 + 7)
        let digest = try RawImageWriter().write(
            source: MemorySource(image), imageSize: UInt64(image.count), to: descriptor,
            blockSize: facts.blockSize, capacity: facts.capacity, verify: true, cancel: CancellationFlag()
        ) { _ in }
        descriptor.close()
        #expect(digest == SHA256.hash(data: image))

        let check = FileHandle(forReadingAtPath: ram.bsd.blockDevicePath)
        let back = try #require(try check?.read(upToCount: image.count))
        try check?.close()
        #expect(back == image)
    }

    @Test("Unmounts a mounted volume, blocks remounting while held, then allows it")
    func unmountAndBlock() async throws {
        let ram = try RAMDisk(megabytes: 16)
        let erase = try ProcessRunner().run(
            "/usr/sbin/diskutil", ["eraseDisk", "HFS+", "INSCRIBETEST", "GPT", ram.bsd.rawValue])
        try #require(erase.status == 0, "\(String(decoding: erase.stdout, as: UTF8.self))")
        // Whether GPT gets an EFI partition depends on the disk's size and the macOS version,
        // so find the slice holding the volume rather than assume it.
        let list = try ProcessRunner().run("/usr/sbin/diskutil", ["list", "-plist", ram.bsd.rawValue])
        let plist = try PropertyListSerialization.propertyList(from: list.stdout, format: nil) as? [String: Any]
        let partitions = (plist?["AllDisksAndPartitions"] as? [[String: Any]])?.first?["Partitions"] as? [[String: Any]]
        let volume = try #require(
            partitions?.first { $0["VolumeName"] as? String == "INSCRIBETEST" }?["DeviceIdentifier"] as? String)
        func mounted() throws -> Bool {
            let r = try ProcessRunner().run("/usr/sbin/diskutil", ["info", "-plist", volume])
            let info = try PropertyListSerialization.propertyList(from: r.stdout, format: nil) as? [String: Any]
            return (info?["MountPoint"] as? String)?.isEmpty == false
        }
        try await untilDisks { try mounted() }
        #expect(service.describe(ram.bsd)?.volumeNames.contains("INSCRIBETEST") == true)

        let block = service.blockMounts(on: ram.bsd)
        try await service.unmountAll(ram.bsd)
        #expect(try !mounted())

        let refused = try ProcessRunner().run("/usr/sbin/diskutil", ["mountDisk", ram.bsd.rawValue])
        #expect(try !mounted(), "Mounting must be refused while blocked (diskutil exit \(refused.status))")

        block.release()
        block.release()  // idempotent
        await service.drained()  // Releasing finishes on the session's queue.
        let allowed = try ProcessRunner().run("/usr/sbin/diskutil", ["mountDisk", ram.bsd.rawValue])
        #expect(allowed.status == 0)
        try await untilDisks { try mounted() }

        try await service.unmountAll(ram.bsd)
        try await service.eject(ram.bsd)
        await untilDisks { service.describe(ram.bsd) == nil }
    }

    @Test("Unmounting a disk that's gone is an error")
    func unmountMissing() async throws {
        let ram = try RAMDisk()
        let bsd = ram.bsd
        ram.detach()
        await untilDisks { service.describe(bsd) == nil }
        await #expect(throws: (any Error).self) { try await service.unmountAll(bsd) }
    }

    @Test("The watcher reports a disk appearing and disappearing, then stops when released")
    func watcher() async throws {
        let heard = DiskEvents()
        var token: AnyObject? = service.watchDisks(heard.record)
        let ram = try RAMDisk()
        await heard.until(.appeared(ram.bsd.rawValue))
        ram.detach()
        await heard.until(.disappeared(ram.bsd.rawValue))

        withExtendedLifetime(token) {}
        token = nil
        await service.drained()
        let before = heard.all.count

        // Another disk comes and goes. A watcher still registered hears it; the released one
        // mustn't.
        let control = DiskEvents()
        let other = service.watchDisks(control.record)
        let another = try RAMDisk()
        await control.until(.appeared(another.bsd.rawValue))
        another.detach()
        await control.until(.disappeared(another.bsd.rawValue))
        withExtendedLifetime(other) {}
        #expect(heard.all.count == before, "a released watcher hears nothing")
    }

    @Test("Mount blocks can be released from any thread, many times, while disks come and go")
    func mountBlockRelease() async throws {
        let ram = try RAMDisk()
        let blocks = (0..<50).map { _ in service.blockMounts(on: ram.bsd) }
        DispatchQueue.concurrentPerform(iterations: 200) { i in blocks[i % blocks.count].release() }
        let allowed = try ProcessRunner().run("/usr/sbin/diskutil", ["mountDisk", ram.bsd.rawValue])
        _ = allowed  // A blank RAM disk has nothing to mount; this only exercises the callbacks.
        await service.drained()  // Every release has run before the disk goes.
    }

    @Test("End to end: the coordinator writes, verifies and ejects a whole drive via authopen")
    func endToEnd() async throws {
        let ram = try RAMDisk(megabytes: 16)
        let dir = TempDir()
        let imageData = {
            var iso = Fixture.iso(label: "E2E_TEST", size: 5 * 1024 * 1024 + 123)
            iso.replaceSubrange(100_000..<200_000, with: patternData(100_000))
            return iso
        }()
        let image = try ImageInspector.inspect(dir.file("e2e.iso", imageData))
        #expect(image.kind == .hybridISO)

        let disks = PretendUSB(base: service, bsd: ram.bsd.rawValue)
        let target = try #require(disks.describe(ram.bsd))
        #expect(DiskPolicy.isEligible(target, protected: disks.protectedDisks(for: ["/"]).disks))

        let coordinator = WriteCoordinator(disks: disks, opener: AuthopenOpener(authorization: .delegated))
        let log = StageLog()
        let outcome = try await coordinator.run(
            WriteRequest(image: image, target: target, verify: true), cancel: CancellationFlag()
        ) { log.append($0) }

        #expect(outcome.bytesWritten == UInt64(imageData.count))
        #expect(outcome.verified)
        #expect(outcome.ejectFailure == nil)
        #expect(log.names == ["checking", "unmounting", "authorizing", "writing", "verifying", "ejecting"])
        await untilDisks { service.describe(ram.bsd) == nil }  // Ejected.
    }
}

/// Disk Arbitration's reports to one watcher, which a test can wait on.
final class DiskEvents: Sendable {
    private let events = Mutex<[DiskEvent]>([])
    let changes = Changes()

    var all: [DiskEvent] { events.withLock { $0 } }

    func record(_ event: DiskEvent) {
        events.withLock { $0.append(event) }
        changes.changed()
    }

    /// Returns once `event` has been reported.
    func until(_ event: DiskEvent) async {
        await changes.until { all.contains(event) }
    }
}
