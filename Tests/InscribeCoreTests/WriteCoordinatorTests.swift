import CryptoKit
import Foundation
import Testing

@testable import InscribeCore

/// Collects stages from any thread.
final class StageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: [WriteStage] = []
    func append(_ stage: WriteStage) { lock.withLock { stages.append(stage) } }
    var all: [WriteStage] { lock.withLock { stages } }

    var names: [String] {
        var result: [String] = []
        for stage in all {
            let name =
                switch stage {
                case .checking: "checking"
                case .hashing: "hashing"
                case .unmounting: "unmounting"
                case .authorizing: "authorizing"
                case .writing: "writing"
                case .verifying: "verifying"
                case .ejecting: "ejecting"
                }
            if result.last != name { result.append(name) }
        }
        return result
    }
}

@Suite("Write coordinator")
struct WriteCoordinatorTests {
    let dir = TempDir()
    let target = usbStick(size: 1024 * 1024, major: 1, minor: 4)
    let disks: FakeDiskService
    let opener: FakeOpener
    let deviceURL: URL
    let imageData = patternData(100_000)
    let image: ImageInfo

    init() throws {
        disks = FakeDiskService(disks: [target])
        deviceURL = dir.file("device", Data(repeating: 0xEE, count: 1024 * 1024))
        opener = FakeOpener(fileURL: deviceURL)
        image = try ImageInspector.inspect(dir.file("image.img", imageData))
    }

    var goodFacts: DeviceFacts {
        DeviceFacts(isCharacterDevice: true, major: 1, minor: 4, blockSize: 512, capacity: 1024 * 1024)
    }

    func coordinator(facts: DeviceFacts? = nil) -> WriteCoordinator {
        WriteCoordinator(
            disks: disks, opener: opener, inspector: FakeInspector(facts: facts ?? goodFacts),
            writer: { RawImageWriter(chunkSize: 16 * 1024) }, systemPaths: ["/"]
        )
    }

    func run(
        _ c: WriteCoordinator? = nil, request: WriteRequest? = nil, cancel: CancellationFlag = CancellationFlag(),
        log: StageLog = StageLog()
    ) async -> Result<WriteOutcome, WriteFailure> {
        let c = c ?? coordinator()
        do throws(WriteFailure) {
            return .success(
                try await c.run(
                    request ?? WriteRequest(image: image, target: target, verify: true),
                    cancel: cancel, stage: { log.append($0) }
                ))
        } catch {
            return .failure(error)
        }
    }

    func deviceBytes() throws -> Data { try Data(contentsOf: deviceURL) }
    var deviceUntouched: Bool { (try? deviceBytes()) == Data(repeating: 0xEE, count: 1024 * 1024) }

    // MARK: Happy path

    @Test("Writes, verifies and ejects in order")
    func happyPath() async throws {
        let log = StageLog()
        let result = await run(log: log)
        #expect(result == .success(WriteOutcome(bytesWritten: 100_000, verified: true, ejectFailure: nil)))
        #expect(log.names == ["checking", "unmounting", "authorizing", "writing", "verifying", "ejecting"])
        #expect(try deviceBytes().prefix(100_000) == imageData)

        let ops = disks.log.filter { !$0.hasPrefix("describe") && $0 != "protected" }
        #expect(
            ops == ["block disk4", "unmount disk4", "unblock disk4", "eject disk4"]
                || ops == ["block disk4", "unmount disk4", "eject disk4", "unblock disk4"])
        #expect(disks.mountBlocksHeld == 0)
        #expect(opener.requests.map(\.path) == ["/dev/rdisk4"])
        #expect(opener.opened.allSatisfy { $0.closed })
    }

    @Test("Mounts stay blocked while authorizing, writing and verifying")
    func mountsBlockedDuringWrite() async {
        let disks = disks
        let heldWhile = HeldLog()
        let result = await run(cancel: CancellationFlag(), log: StageLog())  // warm path sanity
        #expect(result.isSuccess)
        let c = coordinator()
        _ = try? await c.run(WriteRequest(image: image, target: target, verify: true), cancel: CancellationFlag()) {
            stage in
            switch stage {
            case .authorizing, .writing, .verifying: heldWhile.append(disks.mountBlocksHeld)
            default: break
            }
        }
        #expect(!heldWhile.values.isEmpty)
        #expect(heldWhile.values.allSatisfy { $0 == 1 })
        #expect(disks.mountBlocksHeld == 0)
    }

    @Test("The prompt names the drive")
    func prompt() async {
        _ = await run()
        #expect(opener.requests.first?.prompt.contains("Acme Ultra") == true)
        #expect(WriteCoordinator.authorizationPrompt(for: target).contains("erase"))
    }

    @Test("Skips verification when not requested")
    func noVerify() async {
        let log = StageLog()
        let result = await run(request: WriteRequest(image: image, target: target, verify: false), log: log)
        #expect(result == .success(WriteOutcome(bytesWritten: 100_000, verified: false, ejectFailure: nil)))
        #expect(!log.names.contains("verifying"))
    }

    // MARK: Checksum

    func checksum(of data: Data) -> SHA256Checksum { SHA256Checksum(SHA256.hash(data: data)) }

    @Test("A matching checksum is checked before the drive is touched, then the write goes ahead")
    func checksumMatches() async throws {
        let log = StageLog()
        let request = WriteRequest(
            image: image, target: target, verify: true, expectedChecksum: checksum(of: imageData))
        let result = await run(request: request, log: log)
        #expect(result == .success(WriteOutcome(bytesWritten: 100_000, verified: true, checksumMatched: true)))
        #expect(log.names == ["checking", "hashing", "unmounting", "authorizing", "writing", "verifying", "ejecting"])
        #expect(try deviceBytes().prefix(100_000) == imageData)
        // Hashing reports progress through to the full size.
        let hashed = log.all.compactMap { if case .hashing(let p) = $0 { p } else { nil } }
        #expect(hashed.last == WriteProgress(phase: .hashing, completed: 100_000, total: 100_000))
    }

    @Test("A mismatched checksum stops before unmounting, asking for a password, or writing")
    func checksumMismatch() async {
        let log = StageLog()
        let wrong = checksum(of: Data("something else".utf8))
        let request = WriteRequest(image: image, target: target, verify: true, expectedChecksum: wrong)
        let result = await run(request: request, log: log)
        #expect(result == .failure(.checksumMismatch(expected: wrong, actual: checksum(of: imageData))))
        #expect(log.names == ["checking", "hashing"])
        #expect(opener.requests.isEmpty)
        #expect(!disks.log.contains { $0.hasPrefix("unmount") || $0.hasPrefix("block") || $0.hasPrefix("eject") })
        #expect(deviceUntouched)
        #expect(
            WriteFailure.checksumMismatch(expected: wrong, actual: wrong).errorDescription?
                .contains("Nothing was written") == true)
    }

    @Test("Cancelling while checking the checksum leaves the drive alone")
    func cancelDuringHashing() async {
        let cancel = CancellationFlag()
        cancel.cancel()
        let request = WriteRequest(
            image: image, target: target, verify: true, expectedChecksum: checksum(of: imageData))
        let result = await run(request: request, cancel: cancel)
        #expect(result == .failure(.cancelled))
        #expect(opener.requests.isEmpty)
        #expect(deviceUntouched)
    }

    @Test("Without a checksum there is no checking stage")
    func noChecksum() async {
        let log = StageLog()
        _ = await run(log: log)
        #expect(!log.names.contains("hashing"))
    }

    @Test("An eject failure still counts as a successful write")
    func ejectFails() async {
        disks.ejectError = DiskServiceError.ejectRefused("Busy.")
        let result = await run()
        guard case .success(let outcome) = result else {
            Issue.record("expected success")
            return
        }
        #expect(outcome.ejectFailure?.contains("Busy.") == true)
    }

    // MARK: Refusals before anything happens

    @Test("Refuses an invalid target name without touching disks")
    func invalidName() async {
        var bad = target
        bad.bsdName = "disk4s1"
        let result = await run(request: WriteRequest(image: image, target: bad, verify: true))
        #expect(result == .failure(.invalidTarget))
        #expect(disks.log.isEmpty)
        #expect(opener.requests.isEmpty)
    }

    @Test("Refuses when the drive was unplugged")
    func disconnected() async {
        disks.disks = []
        #expect(await run() == .failure(.targetDisconnected))
        #expect(opener.requests.isEmpty)
        #expect(!disks.log.contains("unmount disk4"))
    }

    @Test("Refuses when a different drive now has the same name")
    func swapped() async {
        disks.disks = [usbStick(size: 2 * 1024 * 1024, minor: 4, model: "Other")]
        #expect(await run() == .failure(.targetChanged))
        #expect(opener.requests.isEmpty)
        #expect(deviceUntouched)
    }

    @Test("Refuses a drive that has become ineligible")
    func ineligible() async {
        disks.protected = ["disk0", "disk4"]
        #expect(await run() == .failure(.targetIneligible([.protectedDisk])))
        #expect(opener.requests.isEmpty)
    }

    @Test("Refuses when the startup disk can't be identified")
    func unresolvedProtected() async {
        disks.unresolved = ["/"]
        #expect(await run() == .failure(.cannotIdentifyProtectedDisks))
        #expect(opener.requests.isEmpty)
    }

    @Test("Refuses an image that was deleted")
    func imageDeleted() async throws {
        try FileManager.default.removeItem(at: image.url)
        #expect(await run() == .failure(.imageUnavailable(.notFound)))
        #expect(opener.requests.isEmpty)
    }

    @Test("Refuses an image that changed since it was chosen", arguments: ["content", "replace"])
    func imageChanged(_ how: String) async throws {
        // Times are set rather than left to the clock, so neither case depends on time having
        // moved on since the image was chosen.
        var later = image.modified
        later.tv_sec += 1
        if how == "content" {
            // Same file and size; only its modification time shows the edit.
            let handle = try FileHandle(forWritingTo: image.url)
            try handle.write(contentsOf: Data([1]))
            try handle.close()
            try setModified(image.url, later)
        } else {
            // Same size and time, so only the file itself differs.
            try FileManager.default.removeItem(at: image.url)
            try imageData.write(to: image.url)
            try setModified(image.url, image.modified)
        }
        #expect(await run() == .failure(.imageChanged))
        #expect(opener.requests.isEmpty)
    }

    @Test("Refuses an image bigger than the drive")
    func tooBig() async {
        var small = target
        small.mediaSize = 50_000
        disks.disks = [small]
        let result = await run(request: WriteRequest(image: image, target: small, verify: true))
        #expect(result == .failure(.imageTooLarge(image: 100_000, capacity: 50_000)))
        #expect(opener.requests.isEmpty)
        #expect(!disks.log.contains("unmount disk4"))
    }

    @Test("Cancelling before authorization never asks for a password")
    func cancelEarly() async {
        let flag = CancellationFlag()
        flag.cancel()
        #expect(await run(cancel: flag) == .failure(.cancelled))
        #expect(opener.requests.isEmpty)
    }

    @Test("Cancelling during unmount never asks for a password")
    func cancelDuringUnmount() async {
        let flag = CancellationFlag()
        disks.onUnmount = { flag.cancel() }
        #expect(await run(cancel: flag) == .failure(.cancelled))
        #expect(opener.requests.isEmpty)
        #expect(disks.mountBlocksHeld == 0)
    }

    // MARK: Unmount and authorization

    @Test("An unmount refusal stops before authorization and releases the mount block")
    func unmountRefused() async {
        disks.unmountError = DiskServiceError.unmountRefused("In use.")
        let result = await run()
        guard case .failure(.unmount(let message)) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(message.contains("In use."))
        #expect(opener.requests.isEmpty)
        #expect(disks.mountBlocksHeld == 0)
    }

    @Test("A drive swapped during unmount is caught before authorization")
    func swappedDuringUnmount() async {
        let other = usbStick(size: 1024 * 1024, minor: 9)
        disks.describeSequence = [target, other]
        #expect(await run() == .failure(.targetChanged))
        #expect(opener.requests.isEmpty)
    }

    @Test("Declining the password prompt is a cancellation")
    func userCancelled() async {
        opener.error = .cancelledByUser
        #expect(await run() == .failure(.cancelled))
        #expect(deviceUntouched)
        #expect(disks.mountBlocksHeld == 0)
    }

    @Test("Other authorization failures are reported")
    func openFails() async {
        opener.error = .notAuthorized(status: -60005)
        #expect(await run() == .failure(.open(.notAuthorized(status: -60005))))
        #expect(!disks.log.contains("eject disk4"))
    }

    // MARK: Checks on the opened descriptor

    @Test(
        "Refuses a descriptor that isn't the confirmed device",
        arguments: [
            DeviceFacts(isCharacterDevice: false, major: 1, minor: 4, blockSize: 512, capacity: 1024 * 1024),
            DeviceFacts(isCharacterDevice: true, major: 1, minor: 5, blockSize: 512, capacity: 1024 * 1024),
            DeviceFacts(isCharacterDevice: true, major: 2, minor: 4, blockSize: 512, capacity: 1024 * 1024),
            DeviceFacts(isCharacterDevice: true, major: 1, minor: 4, blockSize: 512, capacity: 2048 * 1024),
            DeviceFacts(isCharacterDevice: true, major: 1, minor: 4, blockSize: 0, capacity: 1024 * 1024),
        ])
    func wrongDevice(_ facts: DeviceFacts) async {
        let result = await run(coordinator(facts: facts))
        guard case .failure(.unexpectedDevice) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(deviceUntouched)
        #expect(opener.opened.allSatisfy { $0.closed })
        #expect(!disks.log.contains("eject disk4"))
    }

    @Test("Refuses when the device can't be inspected")
    func uninspectable() async {
        let c = WriteCoordinator(disks: disks, opener: opener, inspector: FakeInspector(facts: nil), systemPaths: ["/"])
        let result = await run(c)
        guard case .failure(.unexpectedDevice) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(deviceUntouched)
    }

    @Test("Refuses when the target has no device numbers to compare")
    func missingNumbers() async {
        var noNumbers = target
        noNumbers.bsdMajor = nil
        disks.disks = [noNumbers]
        let result = await run(request: WriteRequest(image: image, target: noNumbers, verify: true))
        guard case .failure(.unexpectedDevice) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(deviceUntouched)
    }

    @Test("A drive swapped after opening is caught before writing")
    func swappedAfterOpen() async {
        let other = usbStick(size: 1024 * 1024, minor: 9)
        disks.describeSequence = [target, target, other]
        #expect(await run() == .failure(.targetChanged))
        #expect(deviceUntouched)
        #expect(opener.opened.allSatisfy { $0.closed })
    }

    @Test("Padding that would overflow the device is refused")
    func paddingOverflow() throws {
        var small = target
        small.mediaSize = 100_100
        let facts = DeviceFacts(isCharacterDevice: true, major: 1, minor: 4, blockSize: 4096, capacity: 100_100)
        #expect(throws: WriteFailure.imageTooLarge(image: 100_000, capacity: 100_100)) {
            try WriteCoordinator.check(facts, against: small, imageSize: 100_000)
        }
    }

    // MARK: Failures during the write

    @Test("Cancelling mid-write reports cancellation and doesn't eject")
    func cancelDuringWrite() async throws {
        let flag = CancellationFlag()
        let c = smallChunks()
        let result: Result<WriteOutcome, WriteFailure>
        do throws(WriteFailure) {
            result = .success(
                try await c.run(WriteRequest(image: image, target: target, verify: true), cancel: flag) { stage in
                    if case .writing(let p) = stage, p.completed > 0 { flag.cancel() }
                })
        } catch {
            result = .failure(error)
        }
        #expect(result == .failure(.cancelled))
        #expect(!disks.log.contains("eject disk4"))
        #expect(disks.mountBlocksHeld == 0)
        #expect(opener.opened.allSatisfy { $0.closed })
        #expect(try deviceBytes().prefix(100_000) != imageData, "stopped part way through")
    }

    // MARK: Less common failures

    /// The checksum is checked before writing, but the file is read again to write it. If it
    /// was rewritten in between, what reached the drive isn't what was checked.
    @Test("An image rewritten after its checksum was checked is reported, and not ejected")
    func imageRewrittenAfterHashing() async throws {
        let checksum = SHA256Checksum(SHA256.hash(data: imageData))
        let request = WriteRequest(image: image, target: target, verify: true, expectedChecksum: checksum)
        let url = image.url
        let modified = image.modified
        disks.onUnmount = {
            // Same size, same inode, same modification time: only the bytes differ.
            let handle = try! FileHandle(forWritingTo: url)
            try! handle.write(contentsOf: Data(repeating: 0x42, count: 4096))
            try! handle.close()
            var times = [modified, modified]
            _ = utimensat(AT_FDCWD, url.path, &times, 0)
        }
        let result = await run(request: request)
        #expect(result == .failure(.imageChangedWhileWriting))
        #expect(!disks.log.contains("eject disk4"))
        #expect(disks.mountBlocksHeld == 0)
    }

    @Test("An unexpected unmount error is reported")
    func unmountOtherError() async {
        disks.unmountError = POSIXError(.EBUSY)
        let result = await run()
        guard case .failure(.unmount(let why)) = result else {
            Issue.record("expected an unmount failure, got \(result)")
            return
        }
        #expect(!why.isEmpty)
        #expect(opener.requests.isEmpty)
    }

    @Test("An unexpected error while opening the drive is reported, and nothing is written")
    func openOtherError() async {
        opener.otherError = POSIXError(.EIO)
        let result = await run()
        guard case .failure(.open(.launchFailed)) = result else {
            Issue.record("expected a launch failure, got \(result)")
            return
        }
        #expect(deviceUntouched)
        #expect(disks.mountBlocksHeld == 0)
    }

    @Test("The default writer is used when none is given")
    func defaultWriter() async {
        let c = WriteCoordinator(disks: disks, opener: opener, inspector: FakeInspector(facts: goodFacts))
        #expect(await runAsApp(c).isSuccess)
    }

    // MARK: Threads and task cancellation

    /// Runs through the public entry point, as the app does: cancelled through its task.
    func runAsApp(
        _ c: WriteCoordinator, request: WriteRequest? = nil, stage: @escaping @Sendable (WriteStage) -> Void = { _ in }
    ) async -> Result<WriteOutcome, WriteFailure> {
        do throws(WriteFailure) {
            return .success(
                try await c.run(request ?? WriteRequest(image: image, target: target, verify: true), stage: stage))
        } catch {
            return .failure(error)
        }
    }

    /// Cancels the task that is running the caller. Stage callbacks and the opener run
    /// synchronously inside the write's task, so this cancels the write itself.
    static func cancelCurrentTask() {
        withUnsafeCurrentTask { $0?.cancel() }
    }

    func smallChunks() -> WriteCoordinator {
        WriteCoordinator(
            disks: disks, opener: opener, inspector: FakeInspector(facts: goodFacts),
            writer: { RawImageWriter(chunkSize: 512) }, systemPaths: ["/"]
        )
    }

    @Test("Every step runs on the coordinator's queue, never the main thread or Swift's thread pool")
    func placement() async {
        let stages = PlacementLog()
        let checksum = SHA256Checksum(SHA256.hash(data: imageData))
        let request = WriteRequest(image: image, target: target, verify: true, expectedChecksum: checksum)
        let result = await runAsApp(coordinator(), request: request) { _ in stages.append(.current) }
        #expect(result.isSuccess)
        let expected = Placement(queue: "Inscribe.Write", isMainThread: false)
        #expect(disks.placements["describe"] == expected)
        #expect(disks.placements["protected"] == expected)
        #expect(opener.placement == expected)
        #expect(!stages.values.isEmpty)
        #expect(stages.values.allSatisfy { $0 == expected }, "\(Set(stages.values.map(\.description)))")
    }

    @Test("Cancelling the task mid-write stops it and doesn't eject")
    func taskCancelDuringWrite() async {
        let result = await runAsApp(smallChunks()) { stage in
            if case .writing(let p) = stage, p.completed > 0 { Self.cancelCurrentTask() }
        }
        #expect(result == .failure(.cancelled))
        #expect(!disks.log.contains("eject disk4"))
        #expect(disks.mountBlocksHeld == 0)
        #expect(opener.opened.allSatisfy { $0.closed })
    }

    @Test("Cancelling the task while verifying stops it")
    func taskCancelDuringVerify() async {
        let result = await runAsApp(smallChunks()) { stage in
            if case .verifying = stage { Self.cancelCurrentTask() }
        }
        #expect(result == .failure(.cancelled))
        #expect(!disks.log.contains("eject disk4"))
    }

    @Test("A task cancelled before the write starts never unmounts or asks for a password")
    func taskCancelledBeforeStart() async {
        let c = coordinator()
        let result = await Task {
            Self.cancelCurrentTask()
            return await runAsApp(c)
        }.value
        #expect(result == .failure(.cancelled))
        #expect(opener.requests.isEmpty)
        #expect(!disks.log.contains("unmount disk4"))
        #expect(deviceUntouched)
    }

    @Test("Cancelling the task while checking the checksum leaves the drive alone")
    func taskCancelDuringHashing() async {
        let checksum = SHA256Checksum(SHA256.hash(data: imageData))
        let request = WriteRequest(image: image, target: target, verify: true, expectedChecksum: checksum)
        let result = await runAsApp(smallChunks(), request: request) { stage in
            if case .hashing = stage { Self.cancelCurrentTask() }
        }
        #expect(result == .failure(.cancelled))
        #expect(!disks.log.contains("unmount disk4"))
        #expect(opener.requests.isEmpty)
        #expect(deviceUntouched)
    }

    @Test("Cancelling while the password dialog is up stops before anything is written")
    func taskCancelDuringAuthorization() async {
        opener.onOpen = { Self.cancelCurrentTask() }
        let result = await runAsApp(coordinator())
        #expect(result == .failure(.cancelled))
        #expect(deviceUntouched)
        #expect(opener.opened.allSatisfy { $0.closed })
        #expect(disks.mountBlocksHeld == 0)
        #expect(!disks.log.contains("eject disk4"))
    }

    /// With `Task.detached`, every write blocked a thread of Swift's pool; enough of them
    /// at once and nothing else in the app could run.
    @Test(
        "Writes stuck at the password dialog don't hold up Swift's thread pool",
        .timeLimit(.minutes(1)))
    func blockedWritesLeavePoolFree() async {
        let count = ProcessInfo.processInfo.activeProcessorCount + 2
        let dialogs = DispatchGroup()
        dialogs.enter()
        opener.onOpen = { dialogs.wait() }
        let writes = (0..<count).map { _ in
            let c = coordinator()
            return Task { await runAsApp(c) }
        }
        await opener.until { $0.requests.count == count }

        // Every write is now blocked in its own queue's thread. The pool still has room.
        let sum = await withTaskGroup(of: Int.self) { group in
            for i in 0..<(count * 4) { group.addTask { i } }
            return await group.reduce(0, +)
        }
        #expect(sum == (0..<(count * 4)).reduce(0, +))

        dialogs.leave()
        for write in writes { #expect(await write.value.isSuccess) }
    }

    @Test(
        "Every failure has a message",
        arguments: [
            WriteFailure.cancelled, .invalidTarget, .targetDisconnected, .targetChanged,
            .targetIneligible([.internalDevice, .readOnly]), .cannotIdentifyProtectedDisks,
            .imageUnavailable(.notFound), .imageChanged, .imageTooLarge(image: 2, capacity: 1), .unmount("x"),
            .imageChangedWhileWriting,
            .checksumMismatch(
                expected: SHA256Checksum(SHA256.hash(data: Data([1]))),
                actual: SHA256Checksum(SHA256.hash(data: Data()))),
            .open(.cancelledByUser), .unexpectedDevice("x"),
            .write(.cancelled), .write(.invalidBlockSize(3)), .write(.imageTooLarge(image: 2, capacity: 1)),
            .write(.imageReadFailed(errno: 5, offset: 0)), .write(.imageChanged(expected: 1, actual: 2)),
            .write(.deviceWriteFailed(errno: 5, offset: 0)), .write(.deviceWroteNothing(offset: 0)),
            .write(.deviceReadFailed(errno: 5, offset: 0)), .write(.deviceEndedEarly(offset: 0)),
            .write(.verificationFailed),
        ])
    func messages(_ failure: WriteFailure) {
        #expect(failure.errorDescription?.isEmpty == false)
    }

    @Test("Ineligibility messages list the reasons")
    func ineligibleMessage() {
        let text = WriteFailure.targetIneligible([.internalDevice, .readOnly]).errorDescription ?? ""
        #expect(text.contains("internal"))
        #expect(text.contains("read-only"))
    }
}

final class PlacementLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Placement] = []
    func append(_ value: Placement) { lock.withLock { items.append(value) } }
    var values: [Placement] { lock.withLock { items } }
}

final class HeldLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    func append(_ value: Int) { lock.withLock { items.append(value) } }
    var values: [Int] { lock.withLock { items } }
}

extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}
