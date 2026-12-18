import Foundation

/// Why a disk is not offered as a write target. Ordered from most to least fundamental.
public enum IneligibilityReason: Hashable, Sendable, CustomStringConvertible {
    case invalidName
    case notWholeDisk
    case internalDevice
    case internalUnknown
    case notRemovable
    case diskImage
    case virtualDevice
    case networkDevice
    case readOnly
    case noMedia
    case protectedDisk

    public var description: String {
        switch self {
        case .invalidName: "its name is not a whole-disk identifier"
        case .notWholeDisk: "it is a partition, not a whole disk"
        case .internalDevice: "it is an internal disk"
        case .internalUnknown: "macOS does not report whether it is internal"
        case .notRemovable: "it is neither removable nor ejectable"
        case .diskImage: "it is a disk image"
        case .virtualDevice: "it is a virtual device"
        case .networkDevice: "it is a network device"
        case .readOnly: "it is read-only"
        case .noMedia: "it reports no media"
        case .protectedDisk: "it holds the startup disk or the selected image"
        }
    }
}

/// Decides which disks may be written to. Every rule fails closed: missing information
/// excludes a disk rather than admitting it.
public enum DiskPolicy {
    /// Returns every reason `disk` is not eligible; empty means eligible.
    public static func reasons(_ disk: DiskDescription, protected: Set<String>) -> [IneligibilityReason] {
        var reasons: [IneligibilityReason] = []
        if BSDName(disk.bsdName) == nil { reasons.append(.invalidName) }
        if disk.isWhole != true { reasons.append(.notWholeDisk) }
        switch disk.isInternal {
        case true?: reasons.append(.internalDevice)
        case nil: reasons.append(.internalUnknown)
        case false?: break
        }
        if disk.isRemovable != true && disk.isEjectable != true { reasons.append(.notRemovable) }
        if isDiskImage(disk) { reasons.append(.diskImage) }
        if let proto = disk.busProtocol?.lowercased(), proto.contains("virtual") {
            reasons.append(.virtualDevice)
        }
        if disk.isNetwork == true { reasons.append(.networkDevice) }
        if disk.isWritable != true { reasons.append(.readOnly) }
        if disk.mediaSize == 0 { reasons.append(.noMedia) }
        if protected.contains(disk.bsdName) { reasons.append(.protectedDisk) }
        return reasons
    }

    public static func isEligible(_ disk: DiskDescription, protected: Set<String>) -> Bool {
        reasons(disk, protected: protected).isEmpty
    }

    /// Eligible disks, sorted by BSD number so the list does not reshuffle.
    public static func eligible(_ disks: [DiskDescription], protected: Set<String>) -> [DiskDescription] {
        disks
            .filter { isEligible($0, protected: protected) }
            .sorted { (BSDName($0.bsdName)?.number ?? .max) < (BSDName($1.bsdName)?.number ?? .max) }
    }

    static func isDiskImage(_ disk: DiskDescription) -> Bool {
        if let proto = disk.busProtocol?.lowercased(), proto == "disk image" { return true }
        if disk.deviceModel?.lowercased() == "disk image" { return true }
        if let path = disk.mediaPath {
            // Disk images attach through these drivers in the I/O Registry.
            let markers = ["IOHDIXHDDrive", "AppleDiskImage", "DiskImages"]
            if markers.contains(where: { path.contains($0) }) { return true }
        }
        return false
    }
}
