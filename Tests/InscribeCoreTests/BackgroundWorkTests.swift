import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import InscribeCore

@Suite("Background work")
struct BackgroundWorkTests {
    let dir = TempDir()

    // MARK: Drive scanner

    @Test("Lists eligible drives, leaving out the disks that hold the given paths")
    func scan() async {
        let disks = FakeDiskService(disks: [
            usbStick("disk6"), usbStick("disk4"), DiskDescription(bsdName: "disk0", isInternal: true, mediaSize: 1),
        ])
        disks.protected = ["disk0", "disk6"]
        let found = await DriveScanner(disks: disks).scan(protecting: ["/", "/Volumes/X/image.iso"])
        #expect(found.map(\.bsdName) == ["disk4"])
        #expect(disks.protectedPaths == [["/", "/Volumes/X/image.iso"]])
    }

    @Test("Scans on its own queue")
    func scanPlacement() async {
        let disks = FakeDiskService(disks: [usbStick()])
        _ = await DriveScanner(disks: disks).scan(protecting: ["/"])
        #expect(disks.placements["list"] == Placement(queue: "Inscribe.DriveScan", isMainThread: false))
    }

    /// The scanner's actor runs on a serial queue, so scans can't overlap. This would catch it
    /// if they ever did: each scan looks for another one running as it goes.
    @Test("Runs one scan at a time")
    func scansSerially() async {
        let disks = FakeDiskService(disks: [usbStick()])
        let running = Mutex(0)
        let most = Mutex(0)
        disks.onList = {
            let now = running.withLock {
                $0 += 1
                return $0
            }
            most.withLock { $0 = max($0, now) }
            running.withLock { $0 -= 1 }
        }
        let scanner = DriveScanner(disks: disks)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { _ = await scanner.scan(protecting: ["/"]) } }
        }
        #expect(disks.scanCount == 20)
        #expect(most.withLock { $0 } == 1)
    }

    // MARK: Image loader

    @Test("Returns what the inspector found, or its error")
    func inspect() async {
        let loader = ImageLoader()
        let good = await loader.inspect(dir.file("a.iso", Fixture.iso()))
        #expect((try? good.get())?.kind == .hybridISO)
        let empty = await loader.inspect(dir.file("b.iso", Data()))
        #expect(empty == .failure(.empty))
    }

    @Test("Reads on its own queue")
    func inspectPlacement() async {
        let seen = Mutex<Placement?>(nil)
        let loader = ImageLoader { url throws(ImageError) in
            seen.withLock { $0 = .current }
            return try ImageInspector.inspect(url)
        }
        _ = await loader.inspect(dir.file("a.iso", Fixture.iso()))
        #expect(seen.withLock { $0 } == Placement(queue: "Inscribe.ImageLoader", isMainThread: false))
    }

    // MARK: Image hasher

    @Test("Hashes the chosen file, reporting progress up to the whole size")
    func hash() async throws {
        let data = Fixture.iso(size: 3 * 1024 * 1024 + 17)
        let image = try ImageInspector.inspect(dir.file("a.iso", data))
        let seen = Mutex<[WriteProgress]>([])
        let result = await ImageHasher().digest(of: image) { p in seen.withLock { $0.append(p) } }
        #expect(try result.get() == SHA256.hash(data: data))
        let progress = seen.withLock { $0 }
        #expect(progress.first?.completed == 0)
        #expect(progress.last == WriteProgress(phase: .hashing, completed: image.size, total: image.size))
    }

    @Test("Reads on its own queue")
    func hashPlacement() async throws {
        let image = try ImageInspector.inspect(dir.file("a.iso", Fixture.iso()))
        let seen = Mutex<Placement?>(nil)
        let hasher = ImageHasher { image, cancel, progress throws(WriteFailure) in
            seen.withLock { $0 = .current }
            return try ImageHasher.hashFile(image, cancel: cancel, progress: progress)
        }
        _ = await hasher.digest(of: image) { _ in }
        #expect(seen.withLock { $0 } == Placement(queue: "Inscribe.ImageHash", isMainThread: false))
    }

    @Test("Cancelling the task stops the read", .timeLimit(.minutes(1)))
    func hashCancelled() async throws {
        let image = try ImageInspector.inspect(dir.file("a.iso", Fixture.iso()))
        // The read stands still until cancelled, then stops only if it was told.
        let started = Gate()
        let cancelled = Gate()
        let hasher = ImageHasher { _, cancel, _ throws(WriteFailure) in
            started.open()
            cancelled.wait()
            if cancel.isCancelled { throw .cancelled }
            return SHA256.hash(data: Data())
        }
        let task = Task { await hasher.digest(of: image) { _ in } }
        await withCheckedContinuation { k in
            DispatchQueue.global().async {
                started.wait()
                k.resume()
            }
        }
        task.cancel()  // Runs the cancellation handler before returning.
        cancelled.open()
        #expect(await task.value == .failure(.cancelled))
    }

    @Test("The real read stops between chunks once cancelled")
    func hashFileCancelled() throws {
        let image = try ImageInspector.inspect(dir.file("a.iso", Fixture.iso()))
        let flag = CancellationFlag()
        flag.cancel()
        #expect(throws: WriteFailure.cancelled) { try ImageHasher.hashFile(image, cancel: flag) { _ in } }
    }

    @Test("A file that has gone or changed since it was chosen isn't hashed")
    func hashMissingOrChanged() async throws {
        let url = dir.file("a.iso", Fixture.iso())
        let image = try ImageInspector.inspect(url)
        try Fixture.iso(label: "OTHER").write(to: url)
        #expect(await ImageHasher().digest(of: image) { _ in } == .failure(.imageChanged))
        try FileManager.default.removeItem(at: url)
        #expect(await ImageHasher().digest(of: image) { _ in } == .failure(.imageUnavailable(.notFound)))
    }

    /// Each actor blocks only its own queue's thread. If they ran on Swift's pool, enough
    /// of them stuck at once (a slow network share, a hung `diskutil`) would stop every
    /// other task in the app.
    @Test("Blocked loaders and scanners don't hold up Swift's thread pool", .timeLimit(.minutes(1)))
    func blockedWorkLeavesPoolFree() async {
        let count = ProcessInfo.processInfo.activeProcessorCount + 2
        let release = DispatchGroup()
        release.enter()
        let started = Mutex(0)
        let changes = Changes()
        let block: @Sendable () -> Void = {
            started.withLock { $0 += 1 }
            changes.changed()
            release.wait()
        }
        let url = dir.file("a.iso", Fixture.iso())
        let loads = (0..<count).map { _ in
            let loader = ImageLoader { url throws(ImageError) in
                block()
                return try ImageInspector.inspect(url)
            }
            return Task { await loader.inspect(url) }
        }
        let scans = (0..<count).map { _ in
            let disks = FakeDiskService(disks: [usbStick()])
            disks.onList = block
            let scanner = DriveScanner(disks: disks)
            return Task { await scanner.scan(protecting: ["/"]) }
        }
        await changes.until { started.withLock { $0 } == count * 2 }

        let sum = await withTaskGroup(of: Int.self) { group in
            for i in 0..<(count * 4) { group.addTask { i } }
            return await group.reduce(0, +)
        }
        #expect(sum == (0..<(count * 4)).reduce(0, +))

        release.leave()
        for load in loads { #expect((try? await load.value.get()) != nil) }
        for scan in scans { #expect(await scan.value.count == 1) }
    }
}
