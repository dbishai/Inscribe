#if DEBUG
    import Foundation
    import InscribeCore

    /// Debug builds only, for the UI tests in UITests/ (run by scripts/ui-test.sh).
    ///
    /// When `INSCRIBE_UI_TEST_DRIVE` names a disk, the app lists that disk and nothing else,
    /// presented as a USB stick, and opens it through `authopen` without asking first (the
    /// script attaches it, so it already belongs to the person running the tests). Everything
    /// else is the real app: Disk Arbitration, the write coordinator and its checks, the open
    /// panel and every dialog.
    ///
    /// Only an attached disk image is ever offered, so even a Debug build can't be pointed at
    /// a real drive this way. Release builds don't contain this file's code at all;
    /// scripts/build-app.sh checks.
    enum UITestDrive {
        static let environmentKey = "INSCRIBE_UI_TEST_DRIVE"

        /// True when a UI test runs the app with a test disk.
        static var isActive: Bool { ProcessInfo.processInfo.environment[environmentKey] != nil }

        @MainActor
        static func model() -> AppModel? {
            guard let name = ProcessInfo.processInfo.environment[environmentKey], let bsd = BSDName(name) else {
                return nil
            }
            let disks = OnlyDiskImage(base: DiskArbitrationService(), bsd: bsd.rawValue)
            let coordinator = WriteCoordinator(disks: disks, opener: AuthopenOpener(authorization: .delegated))
            // Start from the defaults ("Verify after writing" on), whatever earlier runs left.
            let suite = "Inscribe.UITests"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            return AppModel(
                disks: disks,
                runner: { request, stage in
                    do throws(WriteFailure) {
                        return .success(try await coordinator.run(request, stage: stage))
                    } catch {
                        return .failure(error)
                    }
                },
                defaults: UserDefaults(suiteName: suite) ?? .standard
            )
        }
    }

    /// Shows one attached disk image as a USB stick, and no other disk at all.
    final class OnlyDiskImage: DiskServicing, @unchecked Sendable {
        let base: DiskArbitrationService
        let bsd: String

        init(base: DiskArbitrationService, bsd: String) {
            self.base = base
            self.bsd = bsd
        }

        /// The test disk as a USB stick; nil for any other disk, and for anything that isn't a
        /// disk image.
        func disguise(_ d: DiskDescription) -> DiskDescription? {
            guard d.bsdName == bsd, d.deviceModel == "Disk Image" else { return nil }
            var d = d
            d.busProtocol = "USB"
            d.isInternal = false
            d.deviceVendor = "Inscribe"
            d.deviceModel = "Test Stick"
            d.mediaPath = "test:\(bsd)"
            return d
        }

        func wholeDisks() -> [DiskDescription] { base.wholeDisks().compactMap(disguise) }
        func describe(_ bsd: BSDName) -> DiskDescription? { base.describe(bsd).flatMap(disguise) }
        func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String]) {
            base.protectedDisks(for: paths)
        }
        func unmountAll(_ bsd: BSDName) async throws { try await base.unmountAll(bsd) }
        func blockMounts(on bsd: BSDName) -> MountBlocking { base.blockMounts(on: bsd) }
        func eject(_ bsd: BSDName) async throws { try await base.eject(bsd) }
        func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject { base.watch(onChange) }
    }
#endif
