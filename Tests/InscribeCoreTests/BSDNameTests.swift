import Testing

@testable import InscribeCore

@Suite("BSD names")
struct BSDNameTests {
    @Test("Accepts whole-disk names", arguments: ["disk0", "disk1", "disk4", "disk12", "disk99999"])
    func acceptsWholeDisks(_ name: String) throws {
        let bsd = try #require(BSDName(name))
        #expect(bsd.rawValue == name)
        #expect(bsd.blockDevicePath == "/dev/\(name)")
        #expect(bsd.rawDevicePath == "/dev/r\(name)")
    }

    @Test(
        "Rejects anything that isn't a whole-disk name",
        arguments: [
            "", "disk", "disk4s1", "disk4s1s1", "rdisk4", "/dev/disk4", "/dev/rdisk4", "Disk4", "DISK4",
            "disk-1", "disk 4", " disk4", "disk4 ", "disk4\n", "disk01", "disk00", "disk123456",
            "disk4;rm -rf ~", "disk4/../disk0", "disk٤", "disk４", "disk1e3", "disk+4", "disk0x4", "sdcard",
        ])
    func rejectsOthers(_ name: String) {
        #expect(BSDName(name) == nil)
    }

    @Test("Parses the disk number")
    func number() {
        #expect(BSDName("disk0")?.number == 0)
        #expect(BSDName("disk15")?.number == 15)
    }

    @Test("Sorts numerically, not alphabetically")
    func ordering() {
        let names = ["disk10", "disk2", "disk1"].compactMap(BSDName.init).sorted()
        #expect(names.map(\.rawValue) == ["disk1", "disk2", "disk10"])
    }

    @Test(
        "Finds the whole disk containing an identifier",
        arguments: [
            ("disk5s2", "disk5"), ("disk3s1s1", "disk3"), ("disk10s1", "disk10"), ("disk4", "disk4"),
            ("/dev/disk7s1", "disk7"), ("/dev/rdisk7", "disk7"), ("rdisk2s3", "disk2"),
        ])
    func wholeDisk(_ input: String, _ expected: String) {
        #expect(BSDName.wholeDisk(containing: input)?.rawValue == expected)
    }

    @Test(
        "Whole disk lookup rejects non-disk identifiers",
        arguments: [
            "", "disk", "diskX", "disk5x2", "/dev/null", "volume1", "disk01s1", "/Volumes/disk4",
        ])
    func wholeDiskRejects(_ input: String) {
        #expect(BSDName.wholeDisk(containing: input) == nil)
    }
}
