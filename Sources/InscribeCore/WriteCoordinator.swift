import CryptoKit
import Foundation

public enum WriteStage: Sendable, Equatable {
    case checking
    /// Comparing the image with the expected checksum. The drive hasn't been touched yet.
    case hashing(WriteProgress)
    case unmounting
    case authorizing
    case writing(WriteProgress)
    case verifying(WriteProgress)
    case ejecting
}

public struct WriteRequest: Sendable {
    public var image: ImageInfo
    /// The drive exactly as it was shown when the person confirmed.
    public var target: DiskDescription
    public var verify: Bool
    /// When set, the image must have this SHA-256 or the drive is left alone.
    public var expectedChecksum: SHA256Checksum?

    public init(image: ImageInfo, target: DiskDescription, verify: Bool, expectedChecksum: SHA256Checksum? = nil) {
        self.image = image
        self.target = target
        self.verify = verify
        self.expectedChecksum = expectedChecksum
    }
}

public struct WriteOutcome: Sendable, Equatable {
    public var bytesWritten: UInt64
    public var verified: Bool
    /// The written data matched the checksum the person entered.
    public var checksumMatched: Bool
    /// Set when the image was written but the drive could not be ejected.
    public var ejectFailure: String?

    public init(bytesWritten: UInt64, verified: Bool, checksumMatched: Bool = false, ejectFailure: String? = nil) {
        self.bytesWritten = bytesWritten
        self.verified = verified
        self.checksumMatched = checksumMatched
        self.ejectFailure = ejectFailure
    }
}

public enum WriteFailure: Error, Equatable, Sendable, LocalizedError {
    case cancelled
    case invalidTarget
    case targetDisconnected
    case targetChanged
    case targetIneligible([IneligibilityReason])
    case cannotIdentifyProtectedDisks
    case imageUnavailable(ImageError)
    case imageChanged
    case checksumMismatch(expected: SHA256Checksum, actual: SHA256Checksum)
    case imageChangedWhileWriting
    case imageTooLarge(image: UInt64, capacity: UInt64)
    case unmount(String)
    case open(DeviceOpenError)
    case unexpectedDevice(String)
    case write(WriteError)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            "Writing was canceled. The drive may not be usable until it’s written or erased again."
        case .invalidTarget:
            "The selected drive isn’t valid."
        case .targetDisconnected:
            "The drive was disconnected."
        case .targetChanged:
            "The drive changed after you chose it. Nothing was written. Choose the drive again."
        case .targetIneligible(let reasons):
            "Inscribe won’t write to this drive because \(reasons.map(\.description).joined(separator: ", "))."
        case .cannotIdentifyProtectedDisks:
            "Inscribe couldn’t tell which disk holds the startup volume or the image, so nothing was written."
        case .imageUnavailable(let error):
            error.errorDescription
        case .imageChanged:
            "The image file changed after you chose it. Nothing was written. Choose the image again."
        case .checksumMismatch(let expected, let actual):
            "The image’s SHA-256 checksum (\(actual.abbreviated)) doesn’t match the one you entered "
                + "(\(expected.abbreviated)). Nothing was written. The download may be damaged or incomplete."
        case .imageChangedWhileWriting:
            "The image file changed while it was being written and no longer matches its checksum. "
                + "Write it again."
        case .imageTooLarge(let image, let capacity):
            "The image (\(Formatting.bytes(image))) is larger than the drive (\(Formatting.bytes(capacity)))."
        case .unmount(let why):
            why
        case .open(let error):
            error.errorDescription
        case .unexpectedDevice(let why):
            "Nothing was written because the opened device didn’t match the drive you chose (\(why))."
        case .write(let error):
            Self.describe(error)
        }
    }

    static func describe(_ error: WriteError) -> String {
        switch error {
        case .cancelled:
            "Writing was canceled. The drive may not be usable until it’s written or erased again."
        case .invalidBlockSize:
            "The drive reported a block size Inscribe can’t use."
        case .imageTooLarge(let image, let capacity):
            "The image (\(Formatting.bytes(image))) is larger than the drive (\(Formatting.bytes(capacity)))."
        case .imageReadFailed:
            "The image file couldn’t be read."
        case .imageChanged:
            "The image file changed while it was being written. The drive is incomplete."
        case .deviceWriteFailed, .deviceWroteNothing:
            "The drive stopped accepting data. It may be failing or was disconnected."
        case .deviceReadFailed, .deviceEndedEarly:
            "The drive couldn’t be read back for verification."
        case .verificationFailed:
            "The data on the drive doesn’t match the image. The drive may be failing."
        }
    }
}

/// Runs one write from start to finish. Every step that can be checked is checked again
/// as late as possible, because drives can be unplugged and disk numbers reused.
///
/// Almost every step blocks: `diskutil`, hashing the image, waiting for the person to
/// answer the password dialog, and minutes of writing. So the coordinator is an actor on
/// its own serial queue (see BackgroundWork.swift), and all of that runs on that queue's
/// thread, never on Swift's cooperative pool or the main thread.
public actor WriteCoordinator {
    private let queue = DispatchSerialQueue(label: "Inscribe.Write", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    let disks: DiskServicing
    let opener: DeviceOpening
    let inspector: DeviceInspecting
    let writer: @Sendable () -> RawImageWriter
    /// Paths whose disks must never be written: the startup volume by default.
    let systemPaths: [String]

    public init(
        disks: DiskServicing,
        opener: DeviceOpening = AuthopenOpener(),
        inspector: DeviceInspecting = DeviceInspector(),
        writer: @escaping @Sendable () -> RawImageWriter = { RawImageWriter() },
        systemPaths: [String] = ["/", "/System/Volumes/Data"]
    ) {
        self.disks = disks
        self.opener = opener
        self.inspector = inspector
        self.writer = writer
        self.systemPaths = systemPaths
    }

    public nonisolated static func authorizationPrompt(for target: DiskDescription) -> String {
        "Inscribe needs your permission to erase “\(target.displayName)” and write an image to it."
    }

    /// Writes `request`. `stage` is called on the coordinator's queue as the write moves on.
    ///
    /// Cancelling the calling task stops the write at the next safe point: between steps,
    /// or between chunks while hashing, writing and verifying.
    public func run(
        _ request: WriteRequest,
        stage: @escaping @Sendable (WriteStage) -> Void
    ) async throws(WriteFailure) -> WriteOutcome {
        // The blocking loops can't see task cancellation, so it is bridged to a flag they poll.
        let flag = CancellationFlag()
        let result = await withTaskCancellationHandler {
            do throws(WriteFailure) {
                return Result<WriteOutcome, WriteFailure>.success(try await run(request, cancel: flag, stage: stage))
            } catch {
                return .failure(error)
            }
        } onCancel: {
            flag.cancel()
        }
        return try result.get()
    }

    /// The write itself, cancelled through `cancel`. Tests call this to cancel at exact moments.
    func run(
        _ request: WriteRequest,
        cancel: CancellationFlag,
        stage: @escaping @Sendable (WriteStage) -> Void
    ) async throws(WriteFailure) -> WriteOutcome {
        stage(.checking)
        guard let bsd = BSDName(request.target.bsdName) else { throw .invalidTarget }

        try revalidate(bsd, request: request)
        let source = try Self.openImage(request.image)
        defer { source.close() }
        guard request.image.size <= request.target.mediaSize else {
            throw .imageTooLarge(image: request.image.size, capacity: request.target.mediaSize)
        }
        if cancel.isCancelled { throw .cancelled }

        // A damaged download must never cost the person what's on the drive, so the
        // checksum is checked before anything is unmounted or erased.
        if let expected = request.expectedChecksum {
            let actual: SHA256Digest
            do throws(WriteError) {
                actual = try writer().digest(of: source, imageSize: request.image.size, cancel: cancel) {
                    stage(.hashing($0))
                }
            } catch {
                throw error == .cancelled ? .cancelled : .imageUnavailable(.unreadable(errno: EIO))
            }
            guard expected.matches(actual) else {
                throw .checksumMismatch(expected: expected, actual: SHA256Checksum(actual))
            }
            if cancel.isCancelled { throw .cancelled }
        }

        stage(.unmounting)
        let block = disks.blockMounts(on: bsd)
        defer { block.release() }
        do {
            try await disks.unmountAll(bsd)
        } catch let error as DiskServiceError {
            throw .unmount(error.errorDescription ?? "")
        } catch {
            throw .unmount(error.localizedDescription)
        }
        if cancel.isCancelled { throw .cancelled }

        // Last look before asking for a password: the drive must still be the same one.
        try revalidate(bsd, request: request)

        stage(.authorizing)
        let device: FileDescriptor
        do {
            // Blocks this queue until the person answers the password dialog.
            device = try opener.openReadWrite(bsd.rawDevicePath, prompt: Self.authorizationPrompt(for: request.target))
        } catch let error as DeviceOpenError {
            throw error == .cancelledByUser ? .cancelled : .open(error)
        } catch {
            throw .open(.launchFailed(error.localizedDescription))
        }
        defer { device.close() }

        // The descriptor is what will be written. Check it is the confirmed drive.
        let facts: DeviceFacts
        do { facts = try inspector.facts(of: device) } catch {
            throw .unexpectedDevice("it couldn’t be inspected")
        }
        try Self.check(facts, against: request.target, imageSize: request.image.size)
        try revalidate(bsd, request: request)
        if cancel.isCancelled { throw .cancelled }

        let image = request.image
        let verify = request.verify
        let written: SHA256Digest
        do throws(WriteError) {
            written = try writer().write(
                source: source, imageSize: image.size, to: device,
                blockSize: facts.blockSize, capacity: facts.capacity,
                verify: verify, cancel: cancel
            ) { progress in
                stage(progress.phase == .verifying ? .verifying(progress) : .writing(progress))
            }
        } catch {
            throw error == .cancelled ? .cancelled : .write(error)
        }
        device.close()

        // The same file was read for both, but its contents could have been rewritten in
        // between: what reached the drive must be what was checked.
        if let expected = request.expectedChecksum, !expected.matches(written) {
            throw .imageChangedWhileWriting
        }

        stage(.ejecting)
        var ejectFailure: String?
        do { try await disks.eject(bsd) } catch {
            ejectFailure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        return WriteOutcome(
            bytesWritten: image.size, verified: verify,
            checksumMatched: request.expectedChecksum != nil, ejectFailure: ejectFailure
        )
    }

    /// Confirms the drive is present, unchanged, and still allowed.
    func revalidate(_ bsd: BSDName, request: WriteRequest) throws(WriteFailure) {
        guard let current = disks.describe(bsd) else { throw .targetDisconnected }
        guard current.identity == request.target.identity else { throw .targetChanged }

        let protected = disks.protectedDisks(for: systemPaths + [request.image.url.path])
        guard protected.unresolved.isEmpty else { throw .cannotIdentifyProtectedDisks }
        let reasons = DiskPolicy.reasons(current, protected: protected.disks)
        guard reasons.isEmpty else { throw .targetIneligible(reasons) }
    }

    /// Checks what `authopen` returned is the confirmed drive and is big enough.
    nonisolated static func check(_ facts: DeviceFacts, against target: DiskDescription, imageSize: UInt64)
        throws(WriteFailure)
    {
        guard facts.isCharacterDevice else { throw .unexpectedDevice("it isn’t a raw disk device") }
        guard let major = target.bsdMajor, let minor = target.bsdMinor,
            facts.major == major, facts.minor == minor
        else { throw .unexpectedDevice("its device number is different") }
        guard facts.capacity == target.mediaSize else { throw .unexpectedDevice("its size is different") }
        guard facts.blockSize > 0 else { throw .unexpectedDevice("it has no block size") }
        let padded = RawImageWriter.paddedLength(imageSize, blockSize: facts.blockSize)
        guard padded <= facts.capacity else { throw .imageTooLarge(image: imageSize, capacity: facts.capacity) }
    }

    /// Reopens the image and checks it is the same file, unchanged, that was inspected.
    nonisolated static func openImage(_ image: ImageInfo) throws(WriteFailure) -> FileDescriptor {
        let fd = open(image.url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw .imageUnavailable(errno == ENOENT ? .notFound : .unreadable(errno: errno))
        }
        let descriptor = FileDescriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw .imageUnavailable(.unreadable(errno: errno)) }
        guard st.st_dev == image.device, st.st_ino == image.inode, UInt64(st.st_size) == image.size,
            st.st_mtimespec.tv_sec == image.modified.tv_sec,
            st.st_mtimespec.tv_nsec == image.modified.tv_nsec
        else { throw .imageChanged }
        return descriptor
    }
}
