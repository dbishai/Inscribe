import CryptoKit
import Dispatch
import Foundation

// Inscribe's slow work is synchronous and blocks: IOKit walks, `diskutil`, `open` and
// `read` on image files, `authopen`, and the write loop. Swift's cooperative thread pool has
// only one thread per core and assumes nothing blocks it, so none of this may run there
// (`Task.detached`, `@concurrent` and plain nonisolated `async` functions all run there).
//
// Instead, each kind of work belongs to an actor whose executor is its own serial
// `DispatchSerialQueue`. Code isolated to the actor runs on that queue's thread, which can
// block for as long as it needs to without starving anything else, and callers simply
// `await` it. The actor also runs its work one call at a time.
//
// `WriteCoordinator` (WriteCoordinator.swift) follows the same pattern.

/// Lists the drives Inscribe may write to.
public actor DriveScanner {
    private let queue = DispatchSerialQueue(label: "Inscribe.DriveScan", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let disks: DiskServicing

    public init(disks: DiskServicing) {
        self.disks = disks
    }

    /// Every eligible drive, excluding the disks that hold any of `paths`.
    public func scan(protecting paths: [String]) -> [DiskDescription] {
        let protected = disks.protectedDisks(for: paths)
        return DiskPolicy.eligible(disks.wholeDisks(), protected: protected.disks)
    }
}

/// Reads a chosen image file to work out what it is.
///
/// Usually instant, but a file in iCloud that hasn't been downloaded, or one on a slow
/// network share, can take a long time to open.
public actor ImageLoader {
    public typealias Inspector = @Sendable (URL) throws(ImageError) -> ImageInfo

    private let queue = DispatchSerialQueue(label: "Inscribe.ImageLoader", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let inspector: Inspector

    public init(inspector: @escaping Inspector = { url throws(ImageError) in try ImageInspector.inspect(url) }) {
        self.inspector = inspector
    }

    public func inspect(_ url: URL) -> Result<ImageInfo, ImageError> {
        do throws(ImageError) {
            return .success(try inspector(url))
        } catch {
            return .failure(error)
        }
    }
}

/// Reads a whole image to work out its SHA-256, so a pasted checksum can be checked before
/// anyone clicks Write. Seconds for a few gigabytes on an internal disk; much longer from a
/// slow USB drive or a network share.
public actor ImageHasher {
    /// Hashes `image`, stopping with `.cancelled` once `cancel` is set. `progress` is called
    /// as it reads.
    public typealias Hash =
        @Sendable (ImageInfo, CancellationFlag, (WriteProgress) -> Void) throws(WriteFailure) -> SHA256Digest

    private let queue = DispatchSerialQueue(label: "Inscribe.ImageHash", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let hash: Hash

    public init(hash: @escaping Hash = ImageHasher.hashFile) {
        self.hash = hash
    }

    /// The image's SHA-256. Cancelling the calling task stops the read and returns `.cancelled`.
    public func digest(
        of image: ImageInfo, progress: @escaping @Sendable (WriteProgress) -> Void
    ) async -> Result<SHA256Digest, WriteFailure> {
        // The read loop can't see task cancellation, so it is bridged to a flag it polls.
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            do throws(WriteFailure) {
                return .success(try hash(image, flag, progress))
            } catch {
                return .failure(error)
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Reopens the image, checks it is the file that was chosen, unchanged, and hashes it.
    public static func hashFile(
        _ image: ImageInfo, cancel: CancellationFlag, progress: (WriteProgress) -> Void
    ) throws(WriteFailure) -> SHA256Digest {
        let source = try WriteCoordinator.openImage(image)
        defer { source.close() }
        do throws(WriteError) {
            return try RawImageWriter().digest(of: source, imageSize: image.size, cancel: cancel, progress: progress)
        } catch {
            switch error {
            case .cancelled: throw .cancelled
            case .imageChanged: throw .imageChanged
            default: throw .imageUnavailable(.unreadable(errno: EIO))
            }
        }
    }
}
