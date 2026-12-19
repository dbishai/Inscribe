import Foundation
import Observation

/// Everything the window shows, and the only place writes are started.
@MainActor
@Observable
public final class AppModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case running(WriteStage)
        case finished(WriteOutcome)
        case failed(String)
    }

    /// Runs one write. Cancelling the calling task must stop it; `stage` may be called from any thread.
    public typealias Runner =
        @Sendable (WriteRequest, @escaping @Sendable (WriteStage) -> Void) async -> Result<WriteOutcome, WriteFailure>

    public typealias Inspector = ImageLoader.Inspector

    /// Where checking the entered checksum against the image has got to.
    public enum ChecksumStatus: Equatable, Sendable {
        /// No checksum, or one that can't be read yet (`checksumError` says why).
        case none
        /// Reading the image. The fraction read so far, once known.
        case checking(Double?)
        case matches
        case doesNotMatch(image: SHA256Checksum)
        case failed(String)
    }

    // MARK: State

    public private(set) var image: ImageInfo?
    /// True while a chosen file is being read. Writing waits until it's done.
    public private(set) var isLoadingImage = false
    public private(set) var imageError: String?
    public private(set) var drives: [DiskDescription] = []
    public var selectedDriveID: String?
    /// What the person typed or pasted as the image's expected SHA-256. Optional.
    /// As soon as it holds a valid checksum, the image is read and checked against it.
    public var checksumText = "" {
        didSet { checkChecksum() }
    }
    public var verify: Bool {
        didSet { defaults.set(verify, forKey: Self.verifyKey) }
    }
    public private(set) var phase: Phase = .idle
    public private(set) var bytesPerSecond: Double?
    public private(set) var secondsRemaining: Double?
    /// The drive being written, kept for messages after it disappears from the list.
    public private(set) var activeDrive: DiskDescription?
    /// How many writes have been started, so each can be told apart from the last.
    public private(set) var writeCount = 0

    // MARK: Dependencies

    private let disks: DiskServicing
    private let scanner: DriveScanner
    private let loader: ImageLoader
    private let hasher: ImageHasher
    private let runner: Runner
    private let clock: @Sendable () -> TimeInterval
    private let defaults: UserDefaults
    private let systemPaths: [String]
    private var estimator = ThroughputEstimator()
    private var activity: NSObjectProtocol?
    /// Where `refreshDrives()` sends requests while `watchDrives()` is running.
    private var refreshRequests: AsyncStream<Void>.Continuation?
    /// Counts image choices, so a slow read that finishes after a newer choice is ignored.
    private var imageLoads = 0
    private var writeTask: Task<Void, Never>?
    /// The chosen image's SHA-256 once read, so changing the checksum doesn't read it again.
    private var imageHash: (image: ImageInfo, result: Result<SHA256Checksum, WriteFailure>)?
    private var hashTask: Task<Void, Never>?
    /// Counts reads started, so one that finishes after the image changed is ignored.
    private var hashRuns = 0
    private var hashFraction: Double?

    static let verifyKey = "VerifyAfterWriting"

    public init(
        disks: DiskServicing,
        runner: @escaping Runner,
        inspector: @escaping Inspector = { url throws(ImageError) in try ImageInspector.inspect(url) },
        hasher: ImageHasher = ImageHasher(),
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        defaults: UserDefaults = .standard,
        systemPaths: [String] = ["/", "/System/Volumes/Data"]
    ) {
        self.disks = disks
        scanner = DriveScanner(disks: disks)
        loader = ImageLoader(inspector: inspector)
        self.hasher = hasher
        self.runner = runner
        self.clock = clock
        self.defaults = defaults
        self.systemPaths = systemPaths
        verify = defaults.object(forKey: Self.verifyKey) as? Bool ?? true
    }

    /// The production configuration.
    public static func live() -> AppModel {
        let disks = DiskArbitrationService()
        let coordinator = WriteCoordinator(disks: disks)
        return AppModel(disks: disks) { request, stage in
            do throws(WriteFailure) {
                return .success(try await coordinator.run(request, stage: stage))
            } catch {
                return .failure(error)
            }
        }
    }

    // MARK: Derived state

    public var selectedDrive: DiskDescription? {
        drives.first { $0.id == selectedDriveID }
    }

    public var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    /// Why the Write button is unavailable, or nil when it is available.
    public var writeBlocker: String? {
        if isBusy { return "A write is in progress." }
        if isLoadingImage { return "Opening the image…" }
        guard let image else { return "Choose an image to write." }
        guard let drive = selectedDrive else {
            return drives.isEmpty ? "Connect a USB drive or memory card." : "Choose a drive."
        }
        // A checksum that can't be read must stop the write, not be silently skipped.
        if let error = checksumError { return error }
        switch checksumStatus {
        case .checking: return "Checking the image against the checksum…"
        case .doesNotMatch, .failed: return checksumStatusMessage
        case .none, .matches: break
        }
        if image.size > drive.mediaSize {
            return
                "The image (\(Formatting.bytes(image.size))) is larger than this drive (\(Formatting.bytes(drive.mediaSize)))."
        }
        return nil
    }

    public var canWrite: Bool { writeBlocker == nil }

    /// The checksum to enforce, nil when none was entered.
    public var expectedChecksum: SHA256Checksum? {
        guard let image else { return nil }
        return try? ChecksumInput.parse(checksumText, fileName: image.name)
    }

    /// Why the entered checksum can't be used, or nil when it is empty or valid.
    public var checksumError: String? {
        guard let image else { return nil }
        do throws(ChecksumParseError) {
            _ = try ChecksumInput.parse(checksumText, fileName: image.name)
            return nil
        } catch {
            return error.errorDescription
        }
    }

    public var checksumStatus: ChecksumStatus {
        guard let image, let expected = expectedChecksum else { return .none }
        guard let imageHash, imageHash.image == image else { return .checking(hashFraction) }
        switch imageHash.result {
        case .success(let actual): return actual == expected ? .matches : .doesNotMatch(image: actual)
        case .failure(let error): return .failed(Self.readFailure(error))
        }
    }

    /// What VoiceOver announces when the check finishes: the result only, never "checking".
    /// Spoken only when VoiceOver (or other assistive technology) is on.
    public var checksumAnnouncement: String? {
        switch checksumStatus {
        case .matches, .doesNotMatch, .failed: checksumStatusMessage
        case .none, .checking: nil
        }
    }

    /// Why the image couldn't be read for its checksum, worded for before anything is written.
    static func readFailure(_ error: WriteFailure) -> String {
        switch error {
        case .imageChanged: "The file changed after you chose it. Choose it again."
        case .imageUnavailable(let error): error.errorDescription ?? "The file couldn’t be read."
        default: error.errorDescription ?? "The file couldn’t be read."
        }
    }

    /// What to say under the checksum, or nil when there is nothing to say.
    public var checksumStatusMessage: String? {
        switch checksumStatus {
        case .none: nil
        case .checking: "Checking the image against the checksum…"
        case .matches: "The image matches this checksum."
        case .doesNotMatch(let actual):
            "The image doesn’t match this checksum. Its checksum is \(actual.abbreviated). "
                + "The download may be damaged or incomplete, or the checksum is for a different file."
        case .failed(let message): "The image couldn’t be checked. \(message)"
        }
    }

    public var confirmationTitle: String {
        guard let drive = selectedDrive else { return "" }
        return "Erase “\(drive.displayName)”?"
    }

    public var confirmationMessage: String {
        guard let drive = selectedDrive, let image else { return "" }
        var text = "Everything on this \(Formatting.bytes(drive.mediaSize)) drive"
        if !drive.volumeNames.isEmpty {
            text += ", including \(Self.list(drive.volumeNames.map { "“\($0)”" })),"
        }
        text += " will be permanently erased and replaced with “\(image.name)”. This can’t be undone."
        if expectedChecksum != nil {
            text += " The image’s checksum is checked first, and nothing is erased if it doesn’t match."
        }
        return text
    }

    static func list(_ items: [String]) -> String {
        ListFormatter.localizedString(byJoining: items)
    }

    public var progressFraction: Double? {
        switch phase {
        case .running(.hashing(let p)), .running(.writing(let p)), .running(.verifying(let p)): p.fraction
        default: nil
        }
    }

    public var statusTitle: String {
        switch phase {
        case .idle: ""
        case .running(.checking): "Checking the drive…"
        case .running(.hashing): "Checking the image’s checksum…"
        case .running(.unmounting): "Unmounting the drive…"
        case .running(.authorizing): "Waiting for permission…"
        case .running(.writing): "Writing…"
        case .running(.verifying): "Verifying…"
        case .running(.ejecting): "Ejecting…"
        case .finished: "Done"
        case .failed: "Couldn’t write the image"
        }
    }

    public var statusDetail: String {
        switch phase {
        case .running(.hashing(let p)), .running(.writing(let p)), .running(.verifying(let p)):
            var parts = ["\(Formatting.bytes(p.completed)) of \(Formatting.bytes(p.total))"]
            if let rate = bytesPerSecond { parts.append(Formatting.rate(rate)) }
            parts.append(secondsRemaining.map(Formatting.remaining) ?? "Estimating time remaining…")
            return parts.joined(separator: " — ")
        case .running(.authorizing):
            return "Enter an administrator’s name and password to allow Inscribe to write to the drive."
        case .finished(let outcome):
            let name = activeDrive?.displayName ?? "the drive"
            var text =
                outcome.verified
                ? "The image was written to “\(name)” and verified."
                : "The image was written to “\(name)”."
            if outcome.checksumMatched { text += " It matched the SHA-256 checksum you entered." }
            if let eject = outcome.ejectFailure {
                text += " \(eject) Eject it in the Finder before removing it."
            } else {
                text += " You can remove it now."
            }
            return text
        case .failed(let message):
            return message
        default:
            return ""
        }
    }

    // MARK: Drives

    /// Keeps the drive list current for as long as the calling task runs. The window calls
    /// this from `.task`, so watching stops when the window closes.
    ///
    /// Disk Arbitration reports every attached disk at launch, and more events as volumes
    /// mount. The requests stream keeps only the newest one, so a burst that arrives during a
    /// scan becomes a single follow-up scan. Scans themselves run on `DriveScanner`'s queue.
    public func watchDrives() async {
        guard refreshRequests == nil else { return }
        let (requests, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        refreshRequests = continuation
        let token = disks.watch { continuation.yield() }
        defer {
            refreshRequests = nil
            withExtendedLifetime(token) {}
        }
        continuation.yield()
        for await _ in requests {
            await scanDrives()
        }
    }

    /// Asks for a fresh drive list. Does nothing unless `watchDrives()` is running.
    public func refreshDrives() {
        refreshRequests?.yield()
    }

    /// Scans once and shows the result. `watchDrives()` calls this for every request.
    public func scanDrives() async {
        let found = await scanner.scan(protecting: protectedPaths)
        applyDrives(found)
    }

    /// The startup volume and the chosen image: their disks are never offered.
    var protectedPaths: [String] {
        systemPaths + (image.map { [$0.url.path] } ?? [])
    }

    /// Shows a drive list. `scanDrives()` calls this; previews call it directly.
    public func applyDrives(_ eligible: [DiskDescription]) {
        // Never swap the list under a running write; the coordinator re-checks the drive itself.
        guard !isBusy else { return }
        drives = eligible
        if let id = selectedDriveID, !eligible.contains(where: { $0.id == id }) {
            selectedDriveID = nil
        }
    }

    // MARK: Image

    /// Reads and selects an image. Returns false when it can't be used, or when something
    /// newer (another choice, clearing it, a write) happened while it was being read.
    @discardableResult
    public func chooseImage(_ url: URL) async -> Bool {
        guard !isBusy else { return false }
        imageLoads += 1
        let ticket = imageLoads
        isLoadingImage = true
        let result = await loader.inspect(url)
        guard ticket == imageLoads else { return false }
        isLoadingImage = false
        guard !isBusy else { return false }
        applyImage(result)
        return image != nil
    }

    /// Shows an inspected image, or why it can't be used. `chooseImage(_:)` calls this;
    /// previews call it directly.
    public func applyImage(_ result: Result<ImageInfo, ImageError>) {
        guard !isBusy else { return }
        switch result {
        case .success(let info):
            // A different file, or the same one again after it couldn't be read: read it afresh.
            if info != image || imageHashFailed { forgetImageHash() }
            if info.url != image?.url { checksumText = "" }  // A checksum belongs to one file.
            image = info
            imageError = nil
            checkChecksum()  // The same file chosen again, changed, with its checksum kept.
        case .failure(let error):
            forgetImageHash()
            image = nil
            imageError = error.errorDescription
            checksumText = ""
        }
        refreshDrives()
    }

    public func clearImage() {
        guard !isBusy else { return }
        imageLoads += 1  // Drop a read that is still going.
        isLoadingImage = false
        forgetImageHash()
        image = nil
        imageError = nil
        checksumText = ""
        refreshDrives()
    }

    // MARK: Checksum

    /// Starts reading the image when a valid checksum has been entered and the image hasn't
    /// been read yet. Later changes to the checksum are compared with what was read.
    func checkChecksum() {
        guard let image, expectedChecksum != nil, !isBusy else { return }
        guard imageHash?.image != image, hashTask == nil else { return }

        hashRuns += 1
        let run = hashRuns
        hashFraction = nil
        // Progress arrives for every chunk read; the stream keeps only the newest.
        let (updates, sink) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let hasher = hasher
        hashTask = Task {
            let progress = Task {
                for await fraction in updates where run == self.hashRuns { self.hashFraction = fraction }
            }
            let result = await hasher.digest(of: image) { sink.yield($0.fraction) }
            sink.finish()
            await progress.value
            guard run == hashRuns else { return }  // The image changed meanwhile.
            hashTask = nil
            hashFraction = nil
            if case .failure(.cancelled) = result { return }
            imageHash = (image, result.map(SHA256Checksum.init))
        }
    }

    private var imageHashFailed: Bool {
        if case .failure = imageHash?.result { true } else { false }
    }

    /// Stops any read in progress and forgets what was read: the image is changing.
    private func forgetImageHash() {
        hashRuns += 1
        hashTask?.cancel()
        hashTask = nil
        hashFraction = nil
        imageHash = nil
    }

    /// Returns once the image's checksum, if being read, has been read.
    func waitForChecksum() async {
        await hashTask?.value
    }

    // MARK: Writing

    /// Starts writing. The window must have asked the person to confirm first.
    public func startWrite() {
        guard canWrite, let image, let drive = selectedDrive else { return }
        let request = WriteRequest(
            image: image, target: drive, verify: verify, expectedChecksum: expectedChecksum
        )
        writeCount += 1
        activeDrive = drive
        estimator.reset()
        bytesPerSecond = nil
        secondsRemaining = nil
        phase = .running(.checking)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Writing a disk image"
        )

        // Progress arrives far faster than the window can show it (every chunk, from the
        // coordinator's queue). The stream keeps only the newest, applied in order here.
        let (stages, sink) = AsyncStream.makeStream(of: WriteStage.self, bufferingPolicy: .bufferingNewest(1))
        let runner = runner
        writeTask = Task {
            let progress = Task {
                for await stage in stages { self.apply(stage) }
            }
            let result = await runner(request) { sink.yield($0) }
            sink.finish()
            await progress.value
            self.finish(result)
        }
    }

    /// Asks the running write to stop. It stops at the next safe point and then reports
    /// that it was canceled.
    public func cancelWrite() {
        writeTask?.cancel()
    }

    /// Cancels the running write and returns once it has stopped, with the drive closed and
    /// mounts allowed again. Used when quitting.
    public func stopWrite() async {
        guard let task = writeTask else { return }
        task.cancel()
        await task.value
    }

    /// Returns once the running write, if any, has finished.
    func waitForWrite() async {
        await writeTask?.value
    }

    /// Returns to the start after a write finishes or fails. The image stays selected.
    public func reset() {
        guard !isBusy else { return }
        phase = .idle
        activeDrive = nil
        refreshDrives()
    }

    // MARK: Internals

    func apply(_ stage: WriteStage) {
        guard isBusy else { return }  // A late update after completion.
        switch stage {
        case .hashing(let p), .writing(let p), .verifying(let p):
            if case .running(let current) = phase, !Self.samePhase(current, stage) { estimator.reset() }
            estimator.record(bytes: p.completed, at: clock())
            bytesPerSecond = estimator.bytesPerSecond
            secondsRemaining = estimator.secondsRemaining(total: p.total)
        default:
            break
        }
        phase = .running(stage)
    }

    static func samePhase(_ a: WriteStage, _ b: WriteStage) -> Bool {
        switch (a, b) {
        case (.hashing, .hashing), (.writing, .writing), (.verifying, .verifying): true
        default: false
        }
    }

    func finish(_ result: Result<WriteOutcome, WriteFailure>) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        writeTask = nil
        switch result {
        case .success(let outcome): phase = .finished(outcome)
        case .failure(let error): phase = .failed(error.errorDescription ?? "An unknown error occurred.")
        }
        selectedDriveID = nil
        refreshDrives()
    }
}
