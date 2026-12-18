import Foundation
import Testing

@testable import InscribeCore

@Suite("Protected disks")
struct ProtectedDisksTests {
    func plist(_ dict: [String: Any]) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    @Test("Internal APFS startup volume protects its container and physical store")
    func apfsInternal() {
        // Shape of `diskutil info -plist /` on this Mac (macOS 27.3).
        let data = plist([
            "DeviceIdentifier": "disk3s1s1", "ParentWholeDisk": "disk3", "APFSContainerReference": "disk3",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]],
        ])
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data) == ["disk3", "disk0"])
    }

    @Test("External APFS startup disk protects the external physical disk")
    func apfsExternal() {
        let data = plist([
            "DeviceIdentifier": "disk8s1s1", "ParentWholeDisk": "disk8", "APFSContainerReference": "disk8",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk6s2"]],
        ])
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data).contains("disk6"))
    }

    @Test("Fusion-style containers protect every physical store")
    func multipleStores() {
        let data = plist([
            "DeviceIdentifier": "disk3s1", "ParentWholeDisk": "disk3",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"], ["APFSPhysicalStore": "disk1s2"]],
        ])
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data) == ["disk3", "disk0", "disk1"])
    }

    @Test("Non-APFS volumes protect their parent disk")
    func hfs() {
        let data = plist(["DeviceIdentifier": "disk5s2", "ParentWholeDisk": "disk5"])
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data) == ["disk5"])
    }

    @Test(
        "Garbage yields nothing", arguments: [Data(), Data("not a plist".utf8), Data("<plist><array/></plist>".utf8)])
    func garbage(_ data: Data) {
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data).isEmpty)
    }

    @Test("Malformed entries are ignored")
    func malformed() {
        let data = plist([
            "ParentWholeDisk": 3, "DeviceIdentifier": "not-a-disk",
            "APFSPhysicalStores": [["Other": "disk1s2"], ["APFSPhysicalStore": 7]],
        ])
        #expect(ProtectedDisks.wholeDisks(fromDiskutilInfo: data).isEmpty)
    }

    struct FakeRunner: CommandRunning {
        var results: [String: CommandResult]
        func run(_ executable: String, _ arguments: [String]) throws -> CommandResult {
            #expect(executable == "/usr/sbin/diskutil")
            #expect(arguments.prefix(2) == ["info", "-plist"])
            guard let result = results[arguments.last!] else { throw POSIXError(.ENOENT) }
            return result
        }
    }

    @Test("Resolving reports paths it can't place")
    func resolve() {
        let runner = FakeRunner(results: [
            "/": CommandResult(
                status: 0,
                stdout: plist(["ParentWholeDisk": "disk3", "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]]])),
            "/Volumes/Stick/a.iso": CommandResult(status: 0, stdout: plist(["ParentWholeDisk": "disk4"])),
            "/failing": CommandResult(status: 1),
        ])
        let result = ProtectedDisks.resolve(
            paths: ["/", "/Volumes/Stick/a.iso", "/failing", "/missing"], runner: runner)
        #expect(result.disks == ["disk3", "disk0", "disk4"])
        #expect(result.unresolved == ["/failing", "/missing"])
    }

    @Test("The real startup volume resolves to at least one disk")
    func realStartupVolume() {
        let result = ProtectedDisks.resolve(paths: ["/"])
        #expect(result.unresolved.isEmpty)
        #expect(!result.disks.isEmpty)
    }

    @Test("ProcessRunner captures the status and standard output")
    func processRunner() throws {
        let result = try ProcessRunner().run("/bin/sh", ["-c", "printf out; printf err >&2; exit 3"])
        #expect(result.status == 3)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "out")
    }

    @Test("ProcessRunner doesn't stall on large output, on either stream")
    func processRunnerLarge() throws {
        let result = try ProcessRunner().run(
            "/bin/sh",
            ["-c", "head -c 1000000 /dev/zero >&2; head -c 1000000 /dev/zero; head -c 1000000 /dev/zero >&2"])
        #expect(result.status == 0)
        #expect(result.stdout.count == 1_000_000)
    }

    /// The launch hang: every thread in Swift's pool was blocked in `run`, each waiting for
    /// a Dispatch thread that could never start. `run` must need no thread but its caller's.
    @Test(
        "ProcessRunner finishes even when every thread in the pool is blocked in it",
        .timeLimit(.minutes(1)))
    func processRunnerNeedsNoOtherThread() async {
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let statuses = await withTaskGroup(of: Int32?.self) { group in
            for _ in 0..<count {
                group.addTask { try? ProcessRunner().run("/bin/sh", ["-c", "echo x; echo y >&2"]).status }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(statuses.count == count)
        #expect(statuses.allSatisfy { $0 == 0 })
    }

    @Test("ProcessRunner reports a missing executable")
    func processRunnerMissing() {
        #expect(throws: (any Error).self) { try ProcessRunner().run("/nonexistent/tool", []) }
    }
}
