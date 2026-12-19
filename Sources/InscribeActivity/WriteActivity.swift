import Foundation

#if canImport(ActivityKit)
    import ActivityKit
#endif

/// What a write's Live Activity shows. The app sends a new one as the write goes on.
///
/// Kept free of ActivityKit, so it can be built and tested on systems without Live Activities.
public struct WriteActivityState: Codable, Hashable, Sendable {
    public enum Step: String, Codable, Hashable, Sendable, CaseIterable {
        /// Checking and unmounting the drive.
        case preparing
        /// Waiting for an administrator to allow the write, in Inscribe's window.
        case waitingForPermission
        /// Comparing the image with the checksum that was entered. The drive hasn't been touched.
        case checkingImage
        case writing
        case verifying
        case ejecting
        case finished
        case failed
    }

    public var step: Step
    /// How far the current step has got, from 0 to 1, for the steps that report it.
    public var fraction: Double?
    /// When the current step should end, once there's an estimate.
    public var estimatedEnd: Date?
    /// For `.finished`, whether the written drive was read back and matched the image.
    public var verified: Bool
    /// For `.failed`, what went wrong. For `.finished`, what to do before removing the drive,
    /// when it couldn't be ejected.
    public var message: String?

    public init(
        step: Step, fraction: Double? = nil, estimatedEnd: Date? = nil, verified: Bool = false, message: String? = nil
    ) {
        self.step = step
        self.fraction = fraction
        self.estimatedEnd = estimatedEnd
        self.verified = verified
        self.message = message
    }

    /// True once the write has ended, one way or the other.
    public var isFinal: Bool { step == .finished || step == .failed }

    /// The step, as a short title.
    public var title: String {
        switch step {
        case .preparing: "Preparing"
        case .waitingForPermission: "Waiting for Permission"
        case .checkingImage: "Checking Image"
        case .writing: "Writing"
        case .verifying: "Verifying"
        case .ejecting: "Ejecting"
        case .finished: verified ? "Written and Verified" : "Written"
        case .failed: "Couldn’t Write"
        }
    }

    /// An SF Symbol for the step.
    public var symbolName: String {
        switch step {
        case .preparing: "externaldrive"
        case .waitingForPermission: "lock.fill"
        case .checkingImage: "doc.text.magnifyingglass"
        case .writing: "externaldrive.fill"
        case .verifying: "checkmark.shield"
        case .ejecting: "eject.fill"
        case .finished: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    /// A sentence for steps that need saying more about than their title, or nil.
    public var detail: String? {
        switch step {
        case .waitingForPermission: "Enter an administrator’s name and password in Inscribe."
        case .finished: message ?? "You can remove the drive now."
        case .failed: message
        default: nil
        }
    }
}

#if canImport(ActivityKit)
    /// A write's Live Activity: which image is being written to which drive.
    @available(macOS 27.3, *)
    public struct WriteActivityAttributes: ActivityAttributes {
        public typealias ContentState = WriteActivityState

        public var imageName: String
        public var driveName: String

        public init(imageName: String, driveName: String) {
            self.imageName = imageName
            self.driveName = driveName
        }
    }
#endif
