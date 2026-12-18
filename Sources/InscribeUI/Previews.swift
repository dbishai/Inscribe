#if DEBUG
    import CryptoKit
    import Foundation
    import InscribeCore
    import Synchronization
    import SwiftUI

    // Xcode canvas previews of the main window in each state it can be in.
    // Every preview uses fake disks and a fake writer: nothing touches real drives.

    #Preview("Empty") {
        ContentView(model: PreviewModels.make(drives: []), ui: UIState())
    }

    #Preview("Ready to write") {
        ContentView(model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4"), ui: UIState())
    }

    #Preview("Warning, image too large") {
        ContentView(
            model: PreviewModels.make(image: PreviewModels.oldISO, drives: [PreviewModels.smallSD], select: "disk5"),
            ui: UIState()
        )
    }

    #Preview("Unusable image") {
        ContentView(model: PreviewModels.make(imageError: .compressed(format: "xz")), ui: UIState())
    }

    #Preview("Writing") {
        ContentView(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .writing), ui: UIState())
    }

    #Preview("Finished") {
        ContentView(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .finished), ui: UIState())
    }

    #Preview("Failed") {
        ContentView(
            model: PreviewModels.make(image: PreviewModels.exampleOS, select: "disk4", run: .failed), ui: UIState())
    }

    // MARK: - Sample data

    @MainActor
    enum PreviewModels {
        enum Run { case writing, finished, failed }

        /// What the fake image "hashes" to, and the checksum that matches it.
        nonisolated static let sampleDigest = SHA256.hash(data: Data("example-os".utf8))
        static var sampleChecksum: String { SHA256Checksum(sampleDigest).description }

        static let exampleOS = ImageInfo(
            url: URL(fileURLWithPath: "/Users/Shared/example-os-26.04-amd64.iso"),
            size: 5_800_000_000, kind: .hybridISO, volumeLabel: "Example OS 26.04"
        )

        static let oldISO = ImageInfo(
            url: URL(fileURLWithPath: "/Users/Shared/rescue-cd.iso"),
            size: 9_400_000_000, kind: .isoOnly, warnings: [.notHybrid]
        )

        static let usbStick = DiskDescription(
            bsdName: "disk4", deviceVendor: "Acme", deviceModel: "Ultra USB 3.0",
            mediaSize: 32_000_000_000, volumeNames: ["BACKUP"]
        )

        static let smallSD = DiskDescription(
            bsdName: "disk5", busProtocol: "Secure Digital", deviceVendor: "Generic", deviceModel: "SD Card Reader",
            mediaSize: 8_000_000_000
        )

        /// A model with an image (or image error), drives and, optionally, a write already started.
        static func make(
            image: ImageInfo? = nil,
            imageError: ImageError? = nil,
            drives: [DiskDescription] = [usbStick, smallSD],
            select driveID: String? = nil,
            run: Run? = nil,
            slowHashing: Bool = false
        ) -> AppModel {
            let model = AppModel(
                disks: PreviewDisks(drives),
                runner: runner(for: run),
                hasher: hasher(slow: slowHashing),
                clock: steppingClock(),
                defaults: UserDefaults(suiteName: "InscribePreviews") ?? .standard
            )
            model.applyDrives(drives)
            if let image { model.applyImage(.success(image)) }
            if let imageError { model.applyImage(.failure(imageError)) }
            model.selectedDriveID = driveID
            if run != nil { model.startWrite() }
            return model
        }

        /// "Hashes" the image at once, or stops 40% of the way through until cancelled.
        private static func hasher(slow: Bool) -> ImageHasher {
            ImageHasher { image, cancel, progress throws(WriteFailure) in
                if slow {
                    progress(WriteProgress(phase: .hashing, completed: image.size * 2 / 5, total: image.size))
                    while !cancel.isCancelled { Thread.sleep(forTimeInterval: 0.2) }
                    throw .cancelled
                }
                return sampleDigest
            }
        }

        private static func runner(for run: Run?) -> AppModel.Runner {
            { request, stage in
                switch run {
                case .finished:
                    return .success(WriteOutcome(bytesWritten: request.image.size, verified: true))
                case .failed:
                    return .failure(.targetDisconnected)
                case .writing, nil:
                    // A few progress updates (about 20 MB/s on the stepping clock), then hold at ~41%.
                    let total = request.image.size
                    // Spaced out: the window shows only the newest update, and the speed estimate
                    // needs more than one.
                    for done in [1_600_000_000, 2_000_000_000, 2_400_000_000] as [UInt64] {
                        stage(.writing(WriteProgress(phase: .writing, completed: done, total: total)))
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    // Hold until Stop cancels the task.
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                    return .failure(.cancelled)
                }
            }
        }

        /// Each reading is 20 seconds after the last, so the throughput estimate has data at once.
        private static func steppingClock() -> @Sendable () -> TimeInterval {
            let now = Mutex<TimeInterval>(0)
            return {
                now.withLock {
                    $0 += 20
                    return $0
                }
            }
        }
    }

    // MARK: - Fake disks

    private final class PreviewDisks: DiskServicing {
        let disks: [DiskDescription]
        init(_ disks: [DiskDescription]) { self.disks = disks }

        func wholeDisks() -> [DiskDescription] { disks }
        func describe(_ bsd: BSDName) -> DiskDescription? { disks.first { $0.bsdName == bsd.rawValue } }
        func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String]) { ([], []) }
        func unmountAll(_ bsd: BSDName) async throws {}
        func blockMounts(on bsd: BSDName) -> MountBlocking { NoBlock() }
        func eject(_ bsd: BSDName) async throws {}
        func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject { NSObject() }
    }

    private final class NoBlock: MountBlocking {
        func release() {}
    }
#endif
