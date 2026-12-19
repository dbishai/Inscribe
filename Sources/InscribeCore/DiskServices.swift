import DiskArbitration
import Foundation
import IOKit
import Synchronization

public enum DiskServiceError: Error, Equatable, Sendable, LocalizedError {
    case diskNotFound
    case unmountRefused(String)
    case ejectRefused(String)

    public var errorDescription: String? {
        switch self {
        case .diskNotFound: "The drive is no longer connected."
        case .unmountRefused(let why): "The drive couldn’t be unmounted. \(why)"
        case .ejectRefused(let why): "The drive couldn’t be ejected. \(why)"
        }
    }
}

/// Something that stops volumes on one disk from mounting until released.
public protocol MountBlocking: AnyObject, Sendable {
    func release()
}

/// The disk operations Inscribe needs. None of them require root.
public protocol DiskServicing: Sendable {
    /// Every whole disk currently attached, with the names of its volumes.
    func wholeDisks() -> [DiskDescription]
    /// A fresh description of one disk, or nil if it is gone.
    func describe(_ bsd: BSDName) -> DiskDescription?
    /// Physical whole disks holding these paths (startup disk, the image file).
    func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String])
    func unmountAll(_ bsd: BSDName) async throws
    func blockMounts(on bsd: BSDName) -> MountBlocking
    func eject(_ bsd: BSDName) async throws
    /// Calls `onChange` whenever disks appear, disappear or change, on a queue of the
    /// service's choosing. Watching stops when the returned token is released.
    func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject
}

/// Disk Arbitration and IOKit implementation.
public final class DiskArbitrationService: DiskServicing, @unchecked Sendable {
    private let session: DASession
    private let queue = DispatchQueue(label: "Inscribe.DiskArbitration")
    /// Where every watcher's callbacks run, and where a released watcher is cleaned up.
    private let watcherQueue = DispatchQueue(label: "Inscribe.DiskWatcher")
    private let runner: CommandRunning

    public init(runner: CommandRunning = ProcessRunner()) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            fatalError("Disk Arbitration is unavailable")
        }
        self.session = session
        self.runner = runner
        DASessionSetDispatchQueue(session, queue)
    }

    deinit { DASessionSetDispatchQueue(session, nil) }

    // MARK: Enumeration

    public func wholeDisks() -> [DiskDescription] {
        var wholes: [String: DiskDescription] = [:]
        var volumes: [String: [String]] = [:]

        for name in Self.allMediaBSDNames() {
            guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name),
                let raw = DADiskCopyDescription(disk) as? [String: Any],
                let description = DiskDescription(diskArbitration: raw)
            else { continue }
            if description.isWhole == true, Self.isPhysicalRoot(name) {
                wholes[name] = description
            }
            if let volume = (raw[kDADiskDescriptionVolumeNameKey as String] as? String)?.nilIfEmpty,
                let root = Self.physicalWholeDisk(of: name)
            {
                volumes[root, default: []].append(volume)
            }
        }
        return wholes.values.map { disk in
            var disk = disk
            disk.volumeNames = (volumes[disk.bsdName] ?? []).sorted()
            return disk
        }
    }

    public func describe(_ bsd: BSDName) -> DiskDescription? {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd.rawValue),
            let raw = DADiskCopyDescription(disk) as? [String: Any],
            var description = DiskDescription(diskArbitration: raw)
        else { return nil }
        description.volumeNames = wholeDisks().first { $0.bsdName == bsd.rawValue }?.volumeNames ?? []
        return description
    }

    public func protectedDisks(for paths: [String]) -> (disks: Set<String>, unresolved: [String]) {
        var disks: Set<String> = []
        var unresolved: [String] = []
        for path in paths {
            // Both lookups below want a volume, not a file inside one (an image in
            // ~/Downloads, say), so first find the volume that holds the path.
            guard let volume = Self.volume(containing: path) else {
                unresolved.append(path)
                continue
            }
            var found: Set<String> = []
            for name in [volume.device, bsdName(ofVolumeAt: volume.mountPoint)].compactMap(\.self) {
                if let root = Self.physicalWholeDisk(of: name) { found.insert(root) }
                if let whole = BSDName.wholeDisk(containing: name) { found.insert(whole.rawValue) }
            }
            // Second, independent opinion: diskutil also reports APFS physical stores.
            let viaDiskutil = ProtectedDisks.resolve(paths: [volume.mountPoint], runner: runner)
            found.formUnion(viaDiskutil.disks)
            if found.isEmpty { unresolved.append(path) }
            disks.formUnion(found)
        }
        return (disks, unresolved)
    }

    /// The mount point of the volume holding `path`, and its device ("disk3s1") when it
    /// is a local disk. Nil if the path doesn't exist.
    static func volume(containing path: String) -> (mountPoint: String, device: String?)? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let mountPoint = withUnsafeBytes(of: &info.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let from = withUnsafeBytes(of: &info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let device = from.hasPrefix("/dev/") ? String(from.dropFirst("/dev/".count)) : nil
        return (mountPoint, device)
    }

    /// The BSD name Disk Arbitration gives the volume mounted at `mountPoint`.
    private func bsdName(ofVolumeAt mountPoint: String) -> String? {
        let url = URL(fileURLWithPath: mountPoint) as CFURL
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url) else { return nil }
        return DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    // MARK: Operations

    public func unmountAll(_ bsd: BSDName) async throws {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd.rawValue) else {
            throw DiskServiceError.diskNotFound
        }
        let options = DADiskUnmountOptions(kDADiskUnmountOptionWhole | kDADiskUnmountOptionForce)
        let failure: String? = await withCheckedContinuation { continuation in
            let box = Unmanaged.passRetained(CallbackBox(continuation)).toOpaque()
            DADiskUnmount(
                disk, options,
                { _, dissenter, context in
                    Unmanaged<CallbackBox>.fromOpaque(context!).takeRetainedValue().resume(dissenter)
                }, box)
        }
        if let failure { throw DiskServiceError.unmountRefused(failure) }
    }

    public func eject(_ bsd: BSDName) async throws {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd.rawValue) else {
            throw DiskServiceError.diskNotFound
        }
        let failure: String? = await withCheckedContinuation { continuation in
            let box = Unmanaged.passRetained(CallbackBox(continuation)).toOpaque()
            DADiskEject(
                disk, DADiskEjectOptions(kDADiskEjectOptionDefault),
                { _, dissenter, context in
                    Unmanaged<CallbackBox>.fromOpaque(context!).takeRetainedValue().resume(dissenter)
                }, box)
        }
        if let failure { throw DiskServiceError.ejectRefused(failure) }
    }

    public func blockMounts(on bsd: BSDName) -> MountBlocking {
        MountBlock(session: session, queue: queue, target: bsd.rawValue)
    }

    // MARK: Watching

    public func watch(_ onChange: @escaping @Sendable () -> Void) -> AnyObject {
        watchDisks { _ in onChange() }
    }

    /// Like `watch`, but says which disk changed and how.
    func watchDisks(_ onEvent: @escaping @Sendable (DiskEvent) -> Void) -> AnyObject {
        DiskWatcher(queue: watcherQueue, onEvent: onEvent)
    }

    /// Returns once the work this service has already queued has run: releasing mount blocks
    /// and watchers, and any callbacks already delivered to them. After that, a released
    /// watcher hears nothing more.
    func drained() async {
        for queue in [queue, watcherQueue] {
            await withCheckedContinuation { done in queue.async { done.resume() } }
        }
    }

    // MARK: IOKit helpers

    static func allMediaBSDNames() -> [String] {
        var iterator: io_iterator_t = 0
        guard
            IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator)
                == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let name = bsdName(of: service) { names.append(name) }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return names
    }

    static func bsdName(of entry: io_registry_entry_t) -> String? {
        IORegistryEntryCreateCFProperty(entry, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    /// The outermost IOMedia above `bsdName` in the I/O Registry: the physical disk that
    /// ultimately holds a partition, an APFS container or a volume.
    public static func physicalWholeDisk(of bsdName: String) -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
        guard service != 0 else { return nil }
        var outermost: String? = bsdName
        var current = service
        while true {
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            guard status == KERN_SUCCESS, parent != 0 else { break }
            if IOObjectConformsTo(parent, "IOMedia") != 0, let name = Self.bsdName(of: parent) {
                outermost = name
            }
            current = parent
        }
        return outermost
    }

    /// True when `bsdName` is not inside another disk (not an APFS container or a disk
    /// image hosted on another disk's partition).
    static func isPhysicalRoot(_ bsdName: String) -> Bool {
        physicalWholeDisk(of: bsdName) == bsdName
    }
}

/// Resumes a continuation once from a Disk Arbitration callback.
private final class CallbackBox: Sendable {
    let continuation: CheckedContinuation<String?, Never>
    init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }

    func resume(_ dissenter: DADissenter?) {
        guard let dissenter else { return continuation.resume(returning: nil) }
        let status = DADissenterGetStatus(dissenter)
        let text = DADissenterGetStatusString(dissenter) as String?
        if let text, !text.isEmpty {
            continuation.resume(returning: text)
        } else if status == DAReturn(kDAReturnBusy) {
            continuation.resume(returning: "An app is using it. Quit apps that are using the drive, then try again.")
        } else {
            continuation.resume(returning: String(format: "Disk Arbitration error 0x%08X.", status))
        }
    }
}

/// Refuses every mount on one physical disk while held, so macOS cannot remount the
/// drive halfway through a write.
///
/// `@unchecked` because `DASession` and the context pointer aren't `Sendable`. Both are only
/// touched when registering, and on the session's queue when unregistering.
private final class MountBlock: MountBlocking, @unchecked Sendable {
    private let session: DASession
    private let queue: DispatchQueue
    private let target: UnsafeMutableRawPointer
    private let released = Atomic(false)

    init(session: DASession, queue: DispatchQueue, target: String) {
        self.session = session
        self.queue = queue
        self.target = Unmanaged.passRetained(target as NSString).toOpaque()
        DARegisterDiskMountApprovalCallback(session, nil, MountBlock.approval, self.target)
    }

    static let approval: DADiskMountApprovalCallback = { disk, context in
        let target = Unmanaged<NSString>.fromOpaque(context!).takeUnretainedValue() as String
        guard let name = DADiskGetBSDName(disk).map({ String(cString: $0) }),
            BSDName.wholeDisk(containing: name)?.rawValue == target
                || DiskArbitrationService.physicalWholeDisk(of: name) == target
        else { return nil }
        let dissenter = DADissenterCreate(
            kCFAllocatorDefault, DAReturn(kDAReturnBusy), "Inscribe is writing to this drive." as CFString)
        return Unmanaged.passRetained(dissenter)
    }

    /// Stops blocking mounts. Safe to call more than once and from any thread.
    ///
    /// The approval callback runs on the session's queue and reads `target`, so the callback
    /// is unregistered and `target` freed on that same queue: a callback already running
    /// finishes first, and none can start afterwards.
    func release() {
        guard !released.exchange(true, ordering: .acquiringAndReleasing) else { return }
        // A CF object, safe to use from any thread; Swift just can't see that. Not `self`:
        // this may run from deinit.
        nonisolated(unsafe) let session = session
        let target = UInt(bitPattern: target)
        queue.async {
            let pointer = UnsafeMutableRawPointer(bitPattern: target)!
            let callback = unsafeBitCast(MountBlock.approval, to: UnsafeMutableRawPointer.self)
            DAUnregisterCallback(session, callback, pointer)
            Unmanaged<NSString>.fromOpaque(pointer).release()
        }
    }

    deinit { release() }
}

/// A change Disk Arbitration reported, and the disk it was about.
enum DiskEvent: Equatable, Sendable {
    case appeared(String)
    case disappeared(String)
    case changed(String)
}

/// Watches for disks appearing, disappearing and changing.
private final class DiskWatcher {
    private let session: DASession
    private let queue: DispatchQueue
    private let context: UnsafeMutableRawPointer

    final class Handler: Sendable {
        let onEvent: @Sendable (DiskEvent) -> Void
        init(_ onEvent: @escaping @Sendable (DiskEvent) -> Void) { self.onEvent = onEvent }

        static func report(_ context: UnsafeMutableRawPointer?, _ disk: DADisk, _ event: (String) -> DiskEvent) {
            let name = DADiskGetBSDName(disk).map { String(cString: $0) } ?? ""
            Unmanaged<Handler>.fromOpaque(context!).takeUnretainedValue().onEvent(event(name))
        }
    }

    private static let appeared: DADiskAppearedCallback = { disk, context in
        Handler.report(context, disk, DiskEvent.appeared)
    }
    private static let disappeared: DADiskDisappearedCallback = { disk, context in
        Handler.report(context, disk, DiskEvent.disappeared)
    }
    private static let changed: DADiskDescriptionChangedCallback = { disk, _, context in
        Handler.report(context, disk, DiskEvent.changed)
    }

    init(queue: DispatchQueue, onEvent: @escaping @Sendable (DiskEvent) -> Void) {
        self.queue = queue
        session = DASessionCreate(kCFAllocatorDefault)!
        context = Unmanaged.passRetained(Handler(onEvent)).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, Self.appeared, context)
        DARegisterDiskDisappearedCallback(session, nil, Self.disappeared, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, Self.changed, context)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        // Unregister, then free the handler on the callbacks' queue so that a callback
        // already running finishes before its context goes away.
        for callback in [
            unsafeBitCast(Self.appeared, to: UnsafeMutableRawPointer.self),
            unsafeBitCast(Self.disappeared, to: UnsafeMutableRawPointer.self),
            unsafeBitCast(Self.changed, to: UnsafeMutableRawPointer.self),
        ] {
            DAUnregisterCallback(session, callback, context)
        }
        nonisolated(unsafe) let session = session  // A CF object, safe to use from any thread.
        let context = UInt(bitPattern: context)
        queue.async {
            DASessionSetDispatchQueue(session, nil)
            Unmanaged<Handler>.fromOpaque(UnsafeMutableRawPointer(bitPattern: context)!).release()
        }
    }
}
