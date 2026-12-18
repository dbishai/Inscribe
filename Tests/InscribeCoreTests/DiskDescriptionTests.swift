import DiskArbitration
import Foundation
import Testing

@testable import InscribeCore

@Suite("Disk descriptions")
struct DiskDescriptionTests {
    func key(_ k: CFString) -> String { k as String }

    var fullDictionary: [String: Any] {
        [
            key(kDADiskDescriptionMediaBSDNameKey): "disk4",
            key(kDADiskDescriptionMediaWholeKey): kCFBooleanTrue!,
            key(kDADiskDescriptionMediaRemovableKey): kCFBooleanTrue!,
            key(kDADiskDescriptionMediaEjectableKey): kCFBooleanTrue!,
            key(kDADiskDescriptionDeviceInternalKey): kCFBooleanFalse!,
            key(kDADiskDescriptionMediaWritableKey): kCFBooleanTrue!,
            key(kDADiskDescriptionDeviceProtocolKey): "USB",
            key(kDADiskDescriptionDeviceVendorKey): "Acme ",
            key(kDADiskDescriptionDeviceModelKey): " Ultra",
            key(kDADiskDescriptionMediaNameKey): "Acme Ultra Media",
            key(kDADiskDescriptionMediaKindKey): "IOMedia",
            key(kDADiskDescriptionMediaPathKey): "IODeviceTree:/usb@1/disk",
            key(kDADiskDescriptionMediaSizeKey): NSNumber(value: 61_530_439_680 as UInt64),
            key(kDADiskDescriptionMediaBlockSizeKey): NSNumber(value: 512),
            key(kDADiskDescriptionMediaBSDMajorKey): NSNumber(value: 1),
            key(kDADiskDescriptionMediaBSDMinorKey): NSNumber(value: 12),
        ]
    }

    @Test("Reads every field from a Disk Arbitration dictionary")
    func parsesAll() throws {
        let d = try #require(DiskDescription(diskArbitration: fullDictionary))
        #expect(d.bsdName == "disk4")
        #expect(d.isWhole == true)
        #expect(d.isRemovable == true)
        #expect(d.isEjectable == true)
        #expect(d.isInternal == false)
        #expect(d.isWritable == true)
        #expect(d.isNetwork == nil)
        #expect(d.busProtocol == "USB")
        #expect(d.deviceVendor == "Acme")
        #expect(d.deviceModel == "Ultra")
        #expect(d.mediaName == "Acme Ultra Media")
        #expect(d.mediaPath == "IODeviceTree:/usb@1/disk")
        #expect(d.mediaSize == 61_530_439_680)
        #expect(d.blockSize == 512)
        #expect(d.bsdMajor == 1)
        #expect(d.bsdMinor == 12)
        #expect(d.volumeNames.isEmpty)
    }

    @Test("Needs a BSD name")
    func needsName() {
        var dict = fullDictionary
        dict[key(kDADiskDescriptionMediaBSDNameKey)] = nil
        #expect(DiskDescription(diskArbitration: dict) == nil)
        dict[key(kDADiskDescriptionMediaBSDNameKey)] = ""
        #expect(DiskDescription(diskArbitration: dict) == nil)
        dict[key(kDADiskDescriptionMediaBSDNameKey)] = 4
        #expect(DiskDescription(diskArbitration: dict) == nil)
    }

    @Test("Missing flags stay unknown instead of defaulting to safe")
    func missingFlags() throws {
        let d = try #require(DiskDescription(diskArbitration: [key(kDADiskDescriptionMediaBSDNameKey): "disk9"]))
        #expect(d.isWhole == nil)
        #expect(d.isRemovable == nil)
        #expect(d.isEjectable == nil)
        #expect(d.isInternal == nil)
        #expect(d.isWritable == nil)
        #expect(d.mediaSize == 0)
        #expect(d.bsdMajor == nil)
    }

    @Test("Numbers are not mistaken for Booleans, or Booleans for numbers")
    func wrongTypes() throws {
        var dict = fullDictionary
        dict[key(kDADiskDescriptionDeviceInternalKey)] = NSNumber(value: 0)
        dict[key(kDADiskDescriptionMediaRemovableKey)] = "yes"
        dict[key(kDADiskDescriptionMediaSizeKey)] = kCFBooleanTrue!
        dict[key(kDADiskDescriptionDeviceProtocolKey)] = 42
        let d = try #require(DiskDescription(diskArbitration: dict))
        #expect(d.isInternal == nil)
        #expect(d.isRemovable == nil)
        #expect(d.mediaSize == 0)
        #expect(d.busProtocol == nil)
    }

    @Test("Blank strings become nil")
    func blankStrings() throws {
        var dict = fullDictionary
        dict[key(kDADiskDescriptionDeviceVendorKey)] = "   "
        dict[key(kDADiskDescriptionDeviceModelKey)] = ""
        let d = try #require(DiskDescription(diskArbitration: dict))
        #expect(d.deviceVendor == nil)
        #expect(d.deviceModel == nil)
        #expect(d.displayName == "Acme Ultra Media")
    }

    @Test(
        "Display name",
        arguments: [
            ("Acme", "Ultra", nil, "Acme Ultra"),
            ("Acme", "Acme Ultra", nil, "Acme Ultra"),
            ("Zenith", "zenith Traveler", nil, "zenith Traveler"),
            (nil, "Pocket", nil, "Pocket"),
            ("Generic", nil, nil, "Generic"),
            (nil, nil, "Card Reader Media", "Card Reader Media"),
            (nil, nil, nil, "Untitled Drive"),
        ] as [(String?, String?, String?, String)])
    func displayName(vendor: String?, model: String?, media: String?, expected: String) {
        let d = DiskDescription(bsdName: "disk4", deviceVendor: vendor, deviceModel: model, mediaName: media)
        #expect(d.displayName == expected)
    }

    @Test("Identity changes when a different drive takes the same name")
    func identity() {
        let a = usbStick(size: 1000, minor: 4)
        var b = a
        b.volumeNames = ["OTHER"]
        #expect(a.identity == b.identity, "Volume names may change without changing the drive")
        for change in [
            { (d: inout DiskDescription) in d.mediaSize = 2000 },
            { (d: inout DiskDescription) in d.bsdMinor = 5 },
            { (d: inout DiskDescription) in d.bsdMajor = 9 },
            { (d: inout DiskDescription) in d.mediaPath = "elsewhere" },
            { (d: inout DiskDescription) in d.deviceModel = "Other" },
            { (d: inout DiskDescription) in d.deviceVendor = "Other" },
            { (d: inout DiskDescription) in d.bsdName = "disk5" },
        ] {
            var c = a
            change(&c)
            #expect(c.identity != a.identity)
        }
    }
}
