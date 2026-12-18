import Testing

@testable import InscribeCore

@Suite("Disk policy")
struct DiskPolicyTests {
    let protected: Set<String> = ["disk0"]

    @Test("A USB stick is eligible")
    func usbEligible() {
        #expect(DiskPolicy.reasons(usbStick(), protected: protected).isEmpty)
    }

    @Test("Removable or ejectable is enough, but one is required")
    func removableOrEjectable() {
        var d = usbStick()
        d.isRemovable = false
        d.isEjectable = true
        #expect(DiskPolicy.isEligible(d, protected: protected))
        d.isRemovable = true
        d.isEjectable = false
        #expect(DiskPolicy.isEligible(d, protected: protected))
        d.isRemovable = false
        d.isEjectable = false
        #expect(DiskPolicy.reasons(d, protected: protected) == [.notRemovable])
        d.isRemovable = nil
        d.isEjectable = nil
        #expect(DiskPolicy.reasons(d, protected: protected) == [.notRemovable])
    }

    enum Change: String, CaseIterable, Sendable {
        case partitionName, notWhole, wholeUnknown, internalDisk, internalUnknown, imageProtocol,
            imageProtocolLowercase, imageModel, hdixPath, diskImagePath, virtual, network, readOnly,
            writableUnknown, noMedia, protectedName

        func apply(_ d: inout DiskDescription) {
            switch self {
            case .partitionName: d.bsdName = "disk4s1"
            case .notWhole: d.isWhole = false
            case .wholeUnknown: d.isWhole = nil
            case .internalDisk: d.isInternal = true
            case .internalUnknown: d.isInternal = nil
            case .imageProtocol: d.busProtocol = "Disk Image"
            case .imageProtocolLowercase: d.busProtocol = "disk image"
            case .imageModel: d.deviceModel = "Disk Image"
            case .hdixPath: d.mediaPath = "IOService:/IOHDIXController/IOHDIXHDDrive/x"
            case .diskImagePath: d.mediaPath = "IOService:/AppleDiskImageDevice/x"
            case .virtual: d.busProtocol = "Virtual Interface"
            case .network: d.isNetwork = true
            case .readOnly: d.isWritable = false
            case .writableUnknown: d.isWritable = nil
            case .noMedia: d.mediaSize = 0
            case .protectedName: d.bsdName = "disk0"
            }
        }

        var reason: IneligibilityReason {
            switch self {
            case .partitionName: .invalidName
            case .notWhole, .wholeUnknown: .notWholeDisk
            case .internalDisk: .internalDevice
            case .internalUnknown: .internalUnknown
            case .imageProtocol, .imageProtocolLowercase, .imageModel, .hdixPath, .diskImagePath: .diskImage
            case .virtual: .virtualDevice
            case .network: .networkDevice
            case .readOnly, .writableUnknown: .readOnly
            case .noMedia: .noMedia
            case .protectedName: .protectedDisk
            }
        }
    }

    @Test("Each unsafe property excludes a disk with the right reason", arguments: Change.allCases)
    func exclusions(_ change: Change) {
        var d = usbStick()
        change.apply(&d)
        #expect(DiskPolicy.reasons(d, protected: protected) == [change.reason])
        #expect(!DiskPolicy.isEligible(d, protected: protected))
    }

    @Test(
        "Other protocols are allowed", arguments: ["USB", "Secure Digital", "Thunderbolt", "SATA", "PCI-Express", nil])
    func protocols(_ proto: String?) {
        var d = usbStick()
        d.busProtocol = proto
        #expect(DiskPolicy.isEligible(d, protected: protected))
    }

    @Test("A RAM disk as reported by macOS 27 is excluded")
    func ramDisk() {
        // Values observed from `hdiutil attach -nomount ram://` on macOS 27.3: it claims to be
        // external, removable and ejectable, so only the protocol check keeps it out.
        let d = DiskDescription(
            bsdName: "disk15", isWhole: true, isRemovable: true, isEjectable: true, isInternal: false,
            isWritable: true, busProtocol: "Disk Image", deviceModel: "Disk Image",
            mediaName: "Disk Image", mediaSize: 2 * 1024 * 1024
        )
        #expect(DiskPolicy.reasons(d, protected: protected) == [.diskImage])
    }

    @Test("An internal disk reports every applicable reason")
    func internalDiskReasons() {
        let d = DiskDescription(
            bsdName: "disk0", isWhole: true, isRemovable: false, isEjectable: false, isInternal: true,
            isWritable: true, busProtocol: "Apple Fabric", mediaSize: 1_000_000_000_000
        )
        #expect(DiskPolicy.reasons(d, protected: protected) == [.internalDevice, .notRemovable, .protectedDisk])
    }

    @Test("Protected disks are excluded even when they look removable")
    func externalBootDisk() {
        let d = usbStick("disk6")
        #expect(DiskPolicy.reasons(d, protected: ["disk6"]) == [.protectedDisk])
    }

    @Test("Eligible list filters and sorts by disk number")
    func eligibleList() {
        let disks = [
            usbStick("disk10"), usbStick("disk2"),
            DiskDescription(bsdName: "disk0", isInternal: true, mediaSize: 1),
            usbStick("disk3s1"), usbStick("disk5"),
        ]
        let result = DiskPolicy.eligible(disks, protected: ["disk5"])
        #expect(result.map(\.bsdName) == ["disk2", "disk10"])
    }

    @Test("Every reason has a description")
    func descriptions() {
        let all: [IneligibilityReason] = [
            .invalidName, .notWholeDisk, .internalDevice, .internalUnknown, .notRemovable, .diskImage,
            .virtualDevice, .networkDevice, .readOnly, .noMedia, .protectedDisk,
        ]
        #expect(Set(all.map(\.description)).count == all.count)
        #expect(all.allSatisfy { !$0.description.isEmpty })
    }
}
