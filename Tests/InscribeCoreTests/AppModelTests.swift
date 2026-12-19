import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import InscribeCore

/// A runner the test controls: it records the request and finishes when told to.
/// Like the real coordinator, it can stop by itself when its task is cancelled.
final class ScriptedRunner: ChangeReporting, @unchecked Sendable {
    let changes = Changes()
    private let lock = NSLock()
    private(set) var requests: [WriteRequest] = []
    private(set) var cancelled = false
    /// When true, cancelling the write task makes it fail with `.cancelled` straight away.
    var finishesWhenCancelled = false
    private var stageSink: (@Sendable (WriteStage) -> Void)?
    private var continuation: CheckedContinuation<Result<WriteOutcome, WriteFailure>, Never>?

    var runner: AppModel.Runner {
        { request, stage in
            await withTaskCancellationHandler {
                await withCheckedContinuation { k in
                    self.lock.withLock {
                        self.requests.append(request)
                        self.stageSink = stage
                        self.continuation = k
                    }
                    self.changes.changed()
                    // Cancelled before the continuation was stored: honour it now.
                    if self.lock.withLock({ self.cancelled && self.finishesWhenCancelled }) {
                        self.finish(.failure(.cancelled))
                    }
                }
            } onCancel: {
                let finish = self.lock.withLock {
                    self.cancelled = true
                    return self.finishesWhenCancelled
                }
                self.changes.changed()
                if finish { self.finish(.failure(.cancelled)) }
            }
        }
    }

    var started: Bool { lock.withLock { continuation != nil } }

    func send(_ stage: WriteStage) { lock.withLock { stageSink }?(stage) }

    func finish(_ result: Result<WriteOutcome, WriteFailure>) {
        let k = lock.withLock { () -> CheckedContinuation<Result<WriteOutcome, WriteFailure>, Never>? in
            defer { continuation = nil }
            return continuation
        }
        changes.changed()
        k?.resume(returning: result)
    }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    private var reads = 0
    private var _onRead: (@Sendable () -> Void)?
    /// Called each time the model asks for the time, before it gets the answer.
    var onRead: (@Sendable () -> Void)? {
        get { lock.withLock { _onRead } }
        set { lock.withLock { _onRead = newValue } }
    }
    var now: TimeInterval {
        onRead?()
        return lock.withLock {
            reads += 1
            return value
        }
    }
    /// How many times the model asked for the time: once per progress update it applied.
    var readCount: Int { lock.withLock { reads } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// An image inspector the test controls: records where it ran, and can hold a file
/// "loading" until a gate opens.
final class ScriptedInspector: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [String: Gate] = [:]
    private(set) var placements: [Placement] = []

    /// Makes reading the file named `name` wait until the returned gate opens.
    func hold(_ name: String) -> Gate {
        let gate = Gate()
        lock.withLock { gates[name] = gate }
        return gate
    }

    var inspector: AppModel.Inspector {
        { url throws(ImageError) in
            let gate = self.lock.withLock {
                self.placements.append(.current)
                return self.gates[url.lastPathComponent]
            }
            gate?.wait()
            return try ImageInspector.inspect(url)
        }
    }
}

@MainActor
@Suite("App model", .timeLimit(.minutes(1)))
struct AppModelTests {
    let dir = TempDir()
    let disks = FakeDiskService(disks: [usbStick("disk4"), usbStick("disk5", model: "Pocket", volumes: [])])
    let scripted = ScriptedRunner()
    let inspector = ScriptedInspector()
    let clock = Clock()
    let defaults: UserDefaults
    let model: AppModel

    init() {
        let suite = "InscribeTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let clock = clock
        model = AppModel(
            disks: disks, runner: scripted.runner, inspector: inspector.inspector, clock: { clock.now },
            defaults: defaults, systemPaths: ["/"]
        )
    }

    @discardableResult
    func chooseISO(_ name: String = "linux.iso", size: Int = 64 * 1024) async -> URL {
        let url = dir.file(name, Fixture.iso(size: size))
        await model.chooseImage(url)
        return url
    }

    func ready() async {
        await chooseISO()
        await model.scanDrives()
        model.selectedDriveID = "disk4"
    }

    func startRunning() async {
        await ready()
        model.startWrite()
        await scripted.until { $0.started }
    }

    /// Starts the watch loop and waits for its first scan.
    func watch() async -> Task<Void, Never> {
        let model = model
        let task = Task { await model.watchDrives() }
        await model.until { !$0.drives.isEmpty }
        return task
    }

    // MARK: Initial state

    @Test("Starts idle with nothing selected and verification on")
    func initial() {
        #expect(model.phase == .idle)
        #expect(model.image == nil)
        #expect(!model.isLoadingImage)
        #expect(model.selectedDriveID == nil)
        #expect(model.verify)
        #expect(!model.canWrite)
        #expect(model.writeBlocker == "Choose an image to write.")
        #expect(model.statusTitle.isEmpty)
        #expect(model.statusDetail.isEmpty)
        #expect(model.progressFraction == nil)
    }

    @Test("The production model starts idle, with the real services and nothing chosen")
    func live() {
        let live = AppModel.live()
        #expect(live.phase == .idle)
        #expect(live.drives.isEmpty, "nothing is listed until the window starts watching")
        #expect(live.image == nil)
    }

    @Test("The default inspector and clock work")
    func defaults() async {
        let plain = AppModel(disks: disks, runner: scripted.runner, defaults: defaults)
        #expect(await plain.chooseImage(dir.file("a.iso", Fixture.iso())))
        #expect(plain.image?.kind == .hybridISO)
    }

    @Test("Remembers the verify setting")
    func verifyPersists() {
        model.verify = false
        let again = AppModel(disks: disks, runner: scripted.runner, defaults: defaults)
        #expect(again.verify == false)
    }

    // MARK: Drives

    @Test("Lists only eligible drives, sorted")
    func listsEligible() async {
        disks.disks.append(DiskDescription(bsdName: "disk0", isInternal: true, mediaSize: 1))
        disks.disks.append(usbStick("disk2"))
        await model.scanDrives()
        #expect(model.drives.map(\.bsdName) == ["disk2", "disk4", "disk5"])
    }

    @Test("Never selects a drive on its own")
    func noAutoSelect() async {
        disks.disks = [usbStick("disk4")]
        await model.scanDrives()
        #expect(!model.drives.isEmpty)
        #expect(model.selectedDriveID == nil)
    }

    @Test("Clears the selection when the selected drive disappears")
    func selectionClearedOnRemoval() async {
        await ready()
        disks.disks = [usbStick("disk5")]
        await model.scanDrives()
        #expect(model.drives.count == 1)
        #expect(model.selectedDriveID == nil)
    }

    @Test("Keeps the selection when other drives come and go")
    func selectionKept() async {
        await ready()
        disks.disks.append(usbStick("disk7"))
        await model.scanDrives()
        #expect(model.drives.count == 3)
        #expect(model.selectedDriveID == "disk4")
    }

    @Test("The disk holding the chosen image is protected")
    func imageDiskProtected() async {
        disks.protected = ["disk0", "disk4"]
        let url = await chooseISO()
        await model.scanDrives()
        #expect(model.drives.map(\.bsdName) == ["disk5"])
        #expect(disks.protectedPaths.last == ["/", url.path])
    }

    @Test("Scans run on the drive scanner's queue, not the main thread or Swift's thread pool")
    func scanPlacement() async {
        await model.scanDrives()
        #expect(disks.placements["list"] == Placement(queue: "Inscribe.DriveScan", isMainThread: false))
        #expect(disks.placements["protected"] == Placement(queue: "Inscribe.DriveScan", isMainThread: false))
    }

    @Test("The window stays responsive while a scan is slow")
    func slowScan() async {
        let gate = disks.holdNextScan()
        let model = model
        let scan = Task { await model.scanDrives() }
        // Getting past this needs the main actor while the scan is stuck.
        await disks.until { $0.scanCount == 1 }
        model.checksumText = "still responsive"
        #expect(model.checksumText == "still responsive")
        gate.open()
        await scan.value
        #expect(model.drives.count == 2)
    }

    @Test("Without watching, refresh requests are ignored")
    func refreshWithoutWatching() async {
        // Without the watch loop there is nothing to hand the request to, so it's dropped at once.
        model.refreshDrives()
        await chooseISO()
        #expect(disks.scanCount == 0)
        #expect(model.drives.isEmpty)
    }

    // MARK: Watching

    @Test("Watching scans at once and again when disks change")
    func watching() async {
        let task = await watch()
        #expect(disks.log.filter { $0 == "watch" }.count == 1)
        #expect(model.drives.count == 2)

        disks.disks.append(usbStick("disk6"))
        disks.fireWatchers()
        await model.until { $0.drives.count == 3 }
        #expect(model.drives.count == 3)
        task.cancel()
        await task.value
    }

    @Test("Disk events can arrive from any thread")
    func watchingFromAnotherThread() async {
        let task = await watch()
        disks.disks.append(usbStick("disk6"))
        let disks = disks
        DispatchQueue.global().async { disks.fireWatchers() }
        await model.until { $0.drives.count == 3 }
        #expect(model.drives.count == 3)
        task.cancel()
        await task.value
    }

    /// The launch hang: one scan per disk event, all at once. A burst must collapse.
    @Test("A burst of disk events during a scan becomes one more scan")
    func watchingCoalesces() async {
        let task = await watch()
        let before = disks.scanCount

        // Hold the next scan, then report 100 changes while it is running.
        let gate = disks.holdNextScan()
        disks.fireWatchers()
        await disks.until { $0.scanCount == before + 1 }
        for _ in 0..<100 { disks.fireWatchers() }
        disks.disks.append(usbStick("disk6"))

        // The watch loop needs the main actor to take in the held scan and ask for the next
        // request, and this test keeps it from the wait above until the `await` below. So the
        // whole burst, and the cancellation, are in before the loop looks again: it then makes
        // the one scan the burst asked for, finds the task cancelled, and ends. The count is
        // final once it has.
        task.cancel()
        gate.open()
        await task.value
        #expect(disks.scanCount == before + 2, "one held scan, then one for the whole burst")
        #expect(model.drives.count == 3)
    }

    @Test("Choosing an image rescans, so its disk drops out of the list")
    func watchingRescansForImage() async {
        let task = await watch()
        disks.protected = ["disk0", "disk4"]
        await chooseISO()
        await model.until { $0.drives.map(\.bsdName) == ["disk5"] }
        #expect(model.drives.map(\.bsdName) == ["disk5"])
        task.cancel()
        await task.value
    }

    @Test("Watching stops when its task is cancelled, and can start again")
    func watchingStops() async {
        let first = await watch()
        first.cancel()
        await first.value
        #expect(disks.log.contains("unwatch"))
        #expect(disks.watchers.isEmpty)

        // The loop has ended, so the request is dropped at once.
        let scans = disks.scanCount
        model.refreshDrives()
        #expect(disks.scanCount == scans, "nothing is listening any more")

        disks.disks.append(usbStick("disk6"))
        let second = await watch()
        await model.until { $0.drives.count == 3 }
        #expect(model.drives.count == 3)
        second.cancel()
        await second.value
    }

    @Test("Only one watch loop runs at a time")
    func watchingOnce() async {
        let first = await watch()
        await model.watchDrives()  // Returns at once instead of starting a second loop.
        #expect(disks.log.filter { $0 == "watch" }.count == 1)
        first.cancel()
        await first.value
    }

    // MARK: Image

    @Test("Choosing a good image clears earlier errors")
    func chooseImage() async {
        await model.chooseImage(dir.file("bad.iso", Data()))
        #expect(model.imageError != nil)
        #expect(await model.chooseImage(dir.file("good.iso", Fixture.iso())))
        #expect(model.image?.name == "good.iso")
        #expect(model.imageError == nil)
        #expect(!model.isLoadingImage)
    }

    @Test("A bad image is rejected with its reason")
    func badImage() async {
        var xz = Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])
        xz.append(Data(count: 100))
        #expect(!(await model.chooseImage(dir.file("a.iso.xz", xz))))
        #expect(model.image == nil)
        #expect(model.imageError?.contains("XZ") == true)
    }

    @Test("The image is read on the image loader's queue, not the main thread or Swift's thread pool")
    func imagePlacement() async {
        await chooseISO()
        #expect(inspector.placements == [Placement(queue: "Inscribe.ImageLoader", isMainThread: false)])
    }

    @Test("While an image is being read, writing waits and the window stays responsive")
    func imageLoading() async {
        await ready()
        let gate = inspector.hold("slow.iso")
        let url = dir.file("slow.iso", Fixture.iso())
        let model = model
        let load = Task { await model.chooseImage(url) }
        await model.until { $0.isLoadingImage }
        #expect(model.writeBlocker == "Opening the image…")
        #expect(!model.canWrite)
        model.startWrite()
        #expect(model.phase == .idle)
        gate.open()
        #expect(await load.value)
        #expect(!model.isLoadingImage)
        #expect(model.image?.name == "slow.iso")
        #expect(model.canWrite)
    }

    @Test("A slow earlier choice doesn't replace a later one")
    func latestImageWins() async {
        let gate = inspector.hold("first.iso")
        let first = dir.file("first.iso", Fixture.iso())
        let second = dir.file("second.iso", Fixture.iso())
        let model = model
        let a = Task { await model.chooseImage(first) }
        await model.until { $0.isLoadingImage }
        let b = Task { await model.chooseImage(second) }
        // The loader reads one file at a time, so the second waits behind the first.
        gate.open()
        #expect(await a.value == false)
        #expect(await b.value == true)
        #expect(model.image?.name == "second.iso")
        #expect(!model.isLoadingImage)
    }

    @Test("Clearing the image while it is being read drops the read")
    func clearWhileLoading() async {
        let gate = inspector.hold("slow.iso")
        let url = dir.file("slow.iso", Fixture.iso())
        let model = model
        let load = Task { await model.chooseImage(url) }
        await model.until { $0.isLoadingImage }
        model.clearImage()
        #expect(!model.isLoadingImage)
        gate.open()
        #expect(await load.value == false)
        #expect(model.image == nil)
    }

    @Test("Clearing the image")
    func clearImage() async {
        await chooseISO()
        model.clearImage()
        #expect(model.image == nil)
    }

    @Test("Shows an inspected image or its error directly")
    func applyImage() {
        let info = ImageInfo(url: URL(fileURLWithPath: "/tmp/x.iso"), size: 1, kind: .hybridISO)
        model.applyImage(.success(info))
        #expect(model.image == info)
        model.applyImage(.failure(.empty))
        #expect(model.image == nil)
        #expect(model.imageError == ImageError.empty.errorDescription)
    }

    // MARK: Write button

    @Test("Write button explains what's missing")
    func blockers() async {
        disks.disks = []
        await chooseISO()
        await model.scanDrives()
        #expect(model.writeBlocker == "Connect a USB drive or memory card.")
        disks.disks = [usbStick("disk4")]
        await model.scanDrives()
        #expect(model.writeBlocker == "Choose a drive.")
        model.selectedDriveID = "disk4"
        #expect(model.writeBlocker == nil)
        #expect(model.canWrite)
    }

    @Test("An image larger than the drive can't be written")
    func tooLarge() async {
        disks.disks = [usbStick("disk4", size: 1000)]
        await chooseISO()
        await model.scanDrives()
        model.selectedDriveID = "disk4"
        #expect(model.writeBlocker?.contains("larger than this drive") == true)
        model.startWrite()
        #expect(model.phase == .idle)
        #expect(scripted.requests.isEmpty)
    }

    @Test("Confirmation names the drive, its size, its volumes and the image")
    func confirmation() async {
        await ready()
        #expect(model.confirmationTitle == "Erase “Acme Ultra”?")
        let message = model.confirmationMessage
        #expect(message.contains(Formatting.bytes(64 * 1024 * 1024)))
        #expect(message.contains("“UNTITLED”"))
        #expect(message.contains("“linux.iso”"))
        #expect(message.contains("can’t be undone"))

        model.selectedDriveID = "disk5"
        #expect(!model.confirmationMessage.contains("including"))
    }

    @Test("Confirmation text is empty without a selection")
    func confirmationEmpty() {
        #expect(model.confirmationTitle.isEmpty)
        #expect(model.confirmationMessage.isEmpty)
    }

    @Test("Lists several volumes naturally")
    func volumeList() {
        #expect(AppModel.list(["“A”", "“B”", "“C”"]) == "“A”, “B”, and “C”")
    }

    // MARK: Running

    @Test("Starting sends exactly the confirmed image and drive")
    func start() async {
        await ready()
        model.verify = false
        model.startWrite()
        #expect(model.isBusy)
        #expect(model.phase == .running(.checking))
        await scripted.until { $0.started }
        let request = scripted.requests.first
        #expect(request?.target.bsdName == "disk4")
        #expect(request?.image.name == "linux.iso")
        #expect(request?.verify == false)
    }

    // MARK: Checksum

    func isoChecksum(size: Int = 64 * 1024) -> String {
        SHA256Checksum(SHA256.hash(data: Fixture.iso(size: size))).description
    }

    @Test("No checksum is optional and doesn't block writing")
    func checksumOptional() async {
        await ready()
        #expect(model.checksumText.isEmpty)
        #expect(model.checksumError == nil)
        #expect(model.expectedChecksum == nil)
        #expect(model.canWrite)
    }

    @Test("A valid checksum is sent with the write and mentioned in the confirmation")
    func checksumSent() async {
        await ready()
        model.checksumText = "  \(isoChecksum().uppercased())\n"
        await model.waitForChecksum()  // Checked against the image as soon as it's entered.
        #expect(model.canWrite)
        #expect(model.confirmationMessage.contains("nothing is erased if it doesn’t match"))
        model.startWrite()
        await scripted.until { $0.started }
        #expect(scripted.requests.first?.expectedChecksum?.description == isoChecksum())
    }

    @Test(
        "An unreadable checksum blocks writing instead of being skipped",
        arguments: [
            "abc123", String(repeating: "g", count: 64), "\(String(repeating: "a", count: 64))  other.iso",
        ])
    func checksumInvalid(_ text: String) async {
        await ready()
        model.checksumText = text
        #expect(model.checksumError != nil)
        #expect(model.writeBlocker == model.checksumError)
        #expect(!model.canWrite)
        model.startWrite()
        #expect(model.phase == .idle)
    }

    @Test("Choosing a different image clears the checksum; the same one keeps it")
    func checksumClearedOnNewImage() async {
        let url = await chooseISO()
        model.checksumText = isoChecksum()
        await model.chooseImage(url)
        #expect(model.checksumText == isoChecksum())
        await model.chooseImage(dir.file("other.iso", Fixture.iso(size: 32 * 1024)))
        #expect(model.checksumText.isEmpty)
        model.checksumText = isoChecksum()
        model.clearImage()
        #expect(model.checksumText.isEmpty)
    }

    @Test("Checking the checksum shows progress; success says it matched")
    func checksumProgressAndResult() async {
        await ready()
        model.checksumText = isoChecksum()
        await model.waitForChecksum()
        model.startWrite()
        await scripted.until { $0.started }
        let p = WriteProgress(phase: .hashing, completed: 32, total: 64)
        scripted.send(.hashing(p))
        await model.until { $0.phase == .running(.hashing(p)) }
        #expect(model.statusTitle == "Checking the image’s checksum…")
        #expect(model.progressFraction == 0.5)
        scripted.finish(.success(WriteOutcome(bytesWritten: 64, verified: true, checksumMatched: true)))
        await model.waitForWrite()
        #expect(model.statusDetail.contains("matched the SHA-256 checksum"))
    }

    @Test("Can't start twice or change inputs while running")
    func busyGuards() async {
        await startRunning()
        model.startWrite()  // Refused at once: a write is running.
        #expect(scripted.requests.count == 1)
        #expect(!(await model.chooseImage(dir.file("other.iso", Fixture.iso()))))
        #expect(model.image?.name == "linux.iso")
        model.clearImage()
        #expect(model.image != nil)
        model.applyImage(.failure(.empty))
        #expect(model.image != nil)
        model.reset()
        #expect(model.isBusy)
        #expect(model.writeBlocker == "A write is in progress.")
    }

    @Test("Drive list doesn't change under a running write")
    func listFrozen() async {
        await ready()
        model.startWrite()
        model.applyDrives([])
        #expect(model.drives.count == 2)
    }

    // MARK: Progress

    @Test("Shows progress, speed and time remaining")
    func progress() async {
        await startRunning()
        scripted.send(.writing(WriteProgress(phase: .writing, completed: 0, total: 1_000_000_000)))
        await model.until { $0.progressFraction != nil }
        clock.advance(2)
        scripted.send(.writing(WriteProgress(phase: .writing, completed: 200_000_000, total: 1_000_000_000)))
        await model.until { $0.secondsRemaining != nil }
        #expect(model.progressFraction == 0.2)
        #expect(model.bytesPerSecond == 100_000_000)
        #expect(model.secondsRemaining == 8)
        #expect(model.statusTitle == "Writing…")
        #expect(model.statusDetail.contains("of"))
        #expect(model.statusDetail.contains("/s"))
    }

    @Test("Speed resets when verification starts")
    func phaseResetsEstimate() async {
        await startRunning()
        scripted.send(.writing(WriteProgress(phase: .writing, completed: 0, total: 100)))
        await model.until { $0.progressFraction != nil }
        clock.advance(1)
        scripted.send(.writing(WriteProgress(phase: .writing, completed: 100, total: 100)))
        await model.until { $0.bytesPerSecond != nil }
        scripted.send(.verifying(WriteProgress(phase: .verifying, completed: 0, total: 100)))
        await model.until { $0.statusTitle == "Verifying…" }
        #expect(model.bytesPerSecond == nil)
    }

    @Test("A flood of progress is coalesced: only the newest update is shown")
    func progressCoalesced() async {
        await startRunning()
        let reads = clock.readCount
        // 10,000 updates arrive before the main actor gets a chance to show any of them.
        for done in 1...10_000 {
            scripted.send(.writing(WriteProgress(phase: .writing, completed: UInt64(done), total: 10_000)))
        }
        let last = WriteStage.writing(WriteProgress(phase: .writing, completed: 10_000, total: 10_000))
        await model.until { $0.phase == .running(last) }
        #expect(model.phase == .running(last))
        #expect(clock.readCount - reads <= 2, "applied \(clock.readCount - reads) updates")
    }

    @Test("Progress from the writer's thread arrives in order")
    func progressFromAnotherThread() async {
        await startRunning()
        // The model reads the clock once for each progress it applies, just before showing it,
        // so this sees every progress shown but the last.
        let shown = Mutex<[UInt64]>([])
        let model = model
        clock.onRead = {
            MainActor.assumeIsolated {
                if case .running(.writing(let p)) = model.phase { shown.withLock { $0.append(p.completed) } }
            }
        }
        let scripted = scripted
        DispatchQueue.global().async {
            for done in 1...500 {
                scripted.send(.writing(WriteProgress(phase: .writing, completed: UInt64(done), total: 500)))
            }
        }
        let last = WriteStage.writing(WriteProgress(phase: .writing, completed: 500, total: 500))
        await model.until { $0.phase == .running(last) }
        clock.onRead = nil
        let all = shown.withLock { $0 } + [500]
        #expect(all == all.sorted() && Set(all).count == all.count, "progress only ever moves forward")
    }

    @Test(
        "Status titles for every stage",
        arguments: [
            (WriteStage.checking, "Checking the drive…"), (.unmounting, "Unmounting the drive…"),
            (.authorizing, "Waiting for permission…"), (.ejecting, "Ejecting…"),
        ])
    func titles(_ stage: WriteStage, _ title: String) async {
        await startRunning()
        scripted.send(stage)
        await model.until { $0.phase == .running(stage) }
        #expect(model.statusTitle == title)
        #expect(model.progressFraction == nil)
        if stage == .authorizing { #expect(model.statusDetail.contains("administrator")) }
    }

    // MARK: Results

    @Test("Success reports the drive and clears the selection")
    func success() async {
        await startRunning()
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: true, ejectFailure: nil)))
        await model.waitForWrite()
        #expect(model.statusTitle == "Done")
        #expect(model.statusDetail.contains("Acme Ultra"))
        #expect(model.statusDetail.contains("verified"))
        #expect(model.statusDetail.contains("remove it now"))
        #expect(model.selectedDriveID == nil)
        #expect(model.image != nil, "The image stays for writing another drive")
    }

    @Test("Success without verification or ejection says so")
    func successNoEject() async {
        await startRunning()
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: false, ejectFailure: "Busy.")))
        await model.waitForWrite()
        #expect(!model.statusDetail.contains("verified"))
        #expect(model.statusDetail.contains("Busy."))
        #expect(model.statusDetail.contains("Eject it in the Finder"))
    }

    @Test("Failure shows the reason; Done returns to idle")
    func failure() async {
        await startRunning()
        scripted.finish(.failure(.targetChanged))
        await model.waitForWrite()
        #expect(model.phase == .failed(WriteFailure.targetChanged.errorDescription!))
        #expect(model.statusTitle == "Couldn’t write the image")
        #expect(model.statusDetail.contains("Nothing was written"))
        model.reset()
        #expect(model.phase == .idle)
        #expect(model.activeDrive == nil)
    }

    @Test("Late progress after completion is ignored")
    func lateProgress() async {
        await startRunning()
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: true, ejectFailure: nil)))
        await model.waitForWrite()
        model.apply(.writing(WriteProgress(phase: .writing, completed: 1, total: 2)))
        // The write's progress stream finished with it, so this goes nowhere.
        scripted.send(.writing(WriteProgress(phase: .writing, completed: 1, total: 2)))
        #expect(model.statusTitle == "Done")
    }

    // MARK: Stopping

    @Test("Stop cancels the write's task")
    func cancel() async {
        await startRunning()
        model.cancelWrite()
        await scripted.until { $0.cancelled }
        #expect(scripted.cancelled)
        #expect(model.isBusy, "it keeps running until the writer reaches a safe point")
        scripted.finish(.failure(.cancelled))
        await model.waitForWrite()
        #expect(model.statusDetail.contains("canceled"))
    }

    @Test("Stopping for quit waits until the write has really stopped")
    func stopWrite() async {
        scripted.finishesWhenCancelled = true
        await startRunning()
        await model.stopWrite()
        #expect(scripted.cancelled)
        #expect(!model.isBusy)
        #expect(model.phase == .failed(WriteFailure.cancelled.errorDescription!))
    }

    @Test("Stop with nothing running does nothing")
    func cancelIdle() async {
        model.cancelWrite()
        await model.stopWrite()
        #expect(model.phase == .idle)
    }

    @Test("After a write, another can start")
    func secondWrite() async {
        await startRunning()
        scripted.finish(.failure(.targetChanged))
        await model.waitForWrite()
        model.reset()
        await model.scanDrives()
        model.selectedDriveID = "disk5"
        model.startWrite()
        await scripted.until { $0.requests.count == 2 }
        #expect(scripted.requests.last?.target.bsdName == "disk5")
    }
}
