import CryptoKit
import Foundation
import Testing

@testable import InscribeCore

/// A hasher the test controls: records what it was asked to read, can hold a read until a
/// gate opens, and notices being cancelled. It hashes the real file once released.
final class ScriptedHasher: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    private var gate: Gate?
    private var cancelled: [String] = []

    /// Image file names read, in order.
    var calls: [String] { lock.withLock { names } }
    /// Image file names whose read was cancelled.
    var cancellations: [String] { lock.withLock { cancelled } }

    /// Makes the next read report it is halfway, then wait until the gate opens.
    func holdNext() -> Gate {
        let gate = Gate()
        lock.withLock { self.gate = gate }
        return gate
    }

    var hasher: ImageHasher {
        ImageHasher { image, cancel, progress throws(WriteFailure) in
            let gate = self.lock.withLock {
                self.names.append(image.name)
                defer { self.gate = nil }
                return self.gate
            }
            if let gate {
                progress(WriteProgress(phase: .hashing, completed: image.size / 2, total: image.size))
                gate.wait()
            }
            if cancel.isCancelled {
                self.lock.withLock { self.cancelled.append(image.name) }
                throw .cancelled
            }
            return try ImageHasher.hashFile(image, cancel: cancel, progress: progress)
        }
    }
}

@MainActor
@Suite("Checking a pasted checksum")
struct ChecksumCheckTests {
    let dir = TempDir()
    let disks = FakeDiskService(disks: [usbStick("disk4")])
    let scripted = ScriptedRunner()
    let hashes = ScriptedHasher()

    func makeModel(scriptedHashing: Bool = true) -> AppModel {
        AppModel(
            disks: disks, runner: scripted.runner,
            hasher: scriptedHashing ? hashes.hasher : ImageHasher(),
            defaults: UserDefaults(suiteName: "InscribeTests-\(UUID().uuidString)")!,
            systemPaths: ["/"]
        )
    }

    /// Chooses an image file and a drive. Returns the file's real SHA-256, in hex.
    @discardableResult
    func ready(_ model: AppModel, name: String = "linux.iso", label: String = "EXAMPLE_26_04") async -> String {
        let data = Fixture.iso(label: label)
        await model.chooseImage(dir.file(name, data))
        await model.scanDrives()
        model.selectedDriveID = "disk4"
        return SHA256Checksum(SHA256.hash(data: data)).description
    }

    func settle(until condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    let wrong = String(repeating: "ab", count: 32)

    // MARK: Results

    @Test("Pasting the right checksum reads the real image and says it matches; Write becomes available")
    func matches() async {
        let model = makeModel(scriptedHashing: false)
        let hex = await ready(model)
        #expect(model.checksumStatus == .none)
        model.checksumText = hex
        guard case .checking = model.checksumStatus else {
            Issue.record("expected checking, got \(model.checksumStatus)")
            return
        }
        #expect(!model.canWrite)
        await model.waitForChecksum()
        #expect(model.checksumStatus == .matches)
        #expect(model.checksumStatusMessage == "The image matches this checksum.")
        #expect(model.canWrite)
    }

    @Test("Pasting a wrong checksum says it doesn't match, shows the image's own, and blocks Write")
    func doesNotMatch() async throws {
        let model = makeModel(scriptedHashing: false)
        let hex = await ready(model)
        model.checksumText = wrong
        await model.waitForChecksum()
        let actual = try #require(try ChecksumInput.parse(hex, fileName: "linux.iso"))
        #expect(model.checksumStatus == .doesNotMatch(image: actual))
        let message = try #require(model.checksumStatusMessage)
        #expect(message.contains("doesn’t match"))
        #expect(message.contains(actual.abbreviated))
        #expect(model.writeBlocker == message)
        #expect(!model.canWrite)
    }

    @Test("A checksum pasted with its file name, as in a SHA256SUMS line, is checked too")
    func withFileName() async {
        let model = makeModel()
        let hex = await ready(model)
        model.checksumText = "\(hex)  linux.iso"
        await model.waitForChecksum()
        #expect(model.checksumStatus == .matches)
    }

    @Test("VoiceOver hears the result when the check finishes, but not \"checking\"")
    func announcement() async {
        let model = makeModel()
        let hex = await ready(model)
        #expect(model.checksumAnnouncement == nil)
        let gate = hashes.holdNext()
        model.checksumText = hex
        await settle { model.checksumStatus == .checking(0.5) }
        #expect(model.checksumAnnouncement == nil)
        gate.open()
        await model.waitForChecksum()
        #expect(model.checksumAnnouncement == "The image matches this checksum.")
        model.checksumText = wrong
        #expect(model.checksumAnnouncement?.contains("doesn’t match") == true)
        model.checksumText = ""
        #expect(model.checksumAnnouncement == nil)
    }

    // MARK: When it reads

    @Test(
        "Nothing is read until the box holds a valid checksum",
        arguments: ["", "abc", String(repeating: "z", count: 64)])
    func onlyValidChecksums(text: String) async {
        let model = makeModel()
        await ready(model)
        model.checksumText = text
        await model.waitForChecksum()
        #expect(hashes.calls.isEmpty)
        #expect(model.checksumStatus == .none)
        #expect(model.checksumStatusMessage == nil)
    }

    @Test("The image is read once; changing the checksum afterwards just compares again")
    func readsOnce() async {
        let model = makeModel()
        let hex = await ready(model)
        model.checksumText = wrong
        await model.waitForChecksum()
        guard case .doesNotMatch = model.checksumStatus else {
            Issue.record("expected doesNotMatch, got \(model.checksumStatus)")
            return
        }
        model.checksumText = hex
        #expect(model.checksumStatus == .matches)
        model.checksumText = ""
        model.checksumText = hex.uppercased()
        #expect(model.checksumStatus == .matches)
        #expect(hashes.calls == ["linux.iso"])
    }

    @Test("While reading, Write waits and progress is shown")
    func whileChecking() async {
        let model = makeModel()
        let hex = await ready(model)
        let gate = hashes.holdNext()
        model.checksumText = hex
        await settle { model.checksumStatus == .checking(0.5) }
        #expect(model.checksumStatus == .checking(0.5))
        #expect(model.writeBlocker == "Checking the image against the checksum…")
        #expect(model.checksumStatusMessage == "Checking the image against the checksum…")
        // Typing again while it reads doesn't start a second read.
        model.checksumText = wrong
        model.checksumText = hex
        gate.open()
        await model.waitForChecksum()
        #expect(model.checksumStatus == .matches)
        #expect(hashes.calls == ["linux.iso"])
    }

    @Test("Choosing another image stops reading the first, and its result is never shown")
    func anotherImage() async {
        let model = makeModel()
        let firstHex = await ready(model, name: "first.iso", label: "FIRST")
        let gate = hashes.holdNext()
        model.checksumText = firstHex
        await settle { hashes.calls == ["first.iso"] }

        let secondHex = await ready(model, name: "second.iso", label: "SECOND")
        #expect(model.checksumText.isEmpty)  // A checksum belongs to one file.
        #expect(model.checksumStatus == .none)
        model.checksumText = firstHex
        gate.open()
        await settle { hashes.cancellations == ["first.iso"] }
        await model.waitForChecksum()
        #expect(model.checksumStatus != .matches)  // The first file's hash isn't the second's.
        model.checksumText = secondHex
        #expect(model.checksumStatus == .matches)
        #expect(hashes.calls == ["first.iso", "second.iso"])
    }

    @Test("Removing the image stops the read")
    func clearing() async {
        let model = makeModel()
        let hex = await ready(model)
        let gate = hashes.holdNext()
        model.checksumText = hex
        await settle { !hashes.calls.isEmpty }
        model.clearImage()
        #expect(model.checksumStatus == .none)
        gate.open()
        await settle { hashes.cancellations == ["linux.iso"] }
        #expect(hashes.cancellations == ["linux.iso"])
        #expect(model.checksumStatus == .none)
    }

    // MARK: Problems reading

    @Test("A file that can't be opened is reported, and choosing it again tries again")
    func unreadable() async throws {
        let model = makeModel(scriptedHashing: false)
        let hex = await ready(model)
        let path = try #require(model.image?.url.path)
        chmod(path, 0o000)
        model.checksumText = hex
        await model.waitForChecksum()
        #expect(model.checksumStatus == .failed("The file couldn’t be read."))
        #expect(model.checksumStatusMessage == "The image couldn’t be checked. The file couldn’t be read.")
        #expect(model.writeBlocker == model.checksumStatusMessage)

        chmod(path, 0o644)
        await model.chooseImage(URL(fileURLWithPath: path))
        await model.waitForChecksum()
        #expect(model.checksumText == hex)  // Same file: the checksum stays.
        #expect(model.checksumStatus == .matches)
    }

    @Test("A file changed after it was chosen is reported, without claiming anything about writing")
    func changed() async throws {
        let model = makeModel(scriptedHashing: false)
        let hex = await ready(model)
        let url = try #require(model.image?.url)
        try Fixture.iso(label: "CHANGED").write(to: url)  // Same size, new contents and time.
        model.checksumText = hex
        await model.waitForChecksum()
        #expect(model.checksumStatus == .failed("The file changed after you chose it. Choose it again."))
        #expect(model.checksumStatusMessage?.contains("written") == false)
    }

    @Test("Read failures are worded for before anything is written")
    func failureWording() {
        #expect(AppModel.readFailure(.imageUnavailable(.notFound)) == "The file couldn’t be found.")
        #expect(AppModel.readFailure(.imageChanged) == "The file changed after you chose it. Choose it again.")
        #expect(AppModel.readFailure(.targetDisconnected) == WriteFailure.targetDisconnected.errorDescription)
    }

    // MARK: Writing

    @Test("After a match, the write goes ahead with the checksum, which is checked again then")
    func writeAfterMatch() async throws {
        let model = makeModel()
        let hex = await ready(model)
        model.checksumText = hex
        await model.waitForChecksum()
        model.startWrite()
        await settle { scripted.started }
        let request = try #require(scripted.requests.first)
        #expect(request.expectedChecksum?.description == hex)
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: true, checksumMatched: true)))
        await model.waitForWrite()
    }

    @Test("Write does nothing while the checksum is being checked or doesn't match")
    func noWriteUntilChecked() async {
        let model = makeModel()
        let hex = await ready(model)
        let gate = hashes.holdNext()
        model.checksumText = hex
        model.startWrite()
        #expect(!model.isBusy)
        gate.open()
        await model.waitForChecksum()
        model.checksumText = wrong
        model.startWrite()
        #expect(!model.isBusy)
        #expect(scripted.requests.isEmpty)
    }
}
