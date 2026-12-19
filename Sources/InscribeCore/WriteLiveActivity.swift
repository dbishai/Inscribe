import Foundation
import InscribeActivity
import Observation
import os

#if canImport(ActivityKit)
    // `Activity` isn't Sendable. Each one stays with the presenter's actor and is used by it one
    // call at a time, so treating ActivityKit as pre-concurrency is safe here.
    @preconcurrency import ActivityKit
#endif

/// Shows each write as a Live Activity in the menu bar, so it can be followed with the window
/// out of sight. Does nothing before macOS 27.3, or when Live Activities are turned off.
public final class WriteLiveActivity: Sendable {
    private let presenter: WriteActivityPresenter?
    /// Waits out `endAll`'s time limit, returning early if cancelled. Tests wait on their own terms.
    private let wait: @Sendable (Duration) async -> Void

    public convenience init() {
        self.init(presenter: Self.systemPresenter())
    }

    init(
        presenter: WriteActivityPresenter?,
        wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.presenter = presenter
        self.wait = wait
    }

    private static func systemPresenter() -> WriteActivityPresenter? {
        #if canImport(ActivityKit)
            if #available(macOS 27.3, *) {
                return WriteActivityPresenter(service: SystemLiveActivities())
            }
        #endif
        return nil
    }

    /// Follows the model's writes for as long as the calling task runs.
    ///
    /// Only reading the model happens on the main actor. Talking to ActivityKit, some of whose
    /// calls are synchronous requests to the system, happens on the presenter's own actor.
    public func follow(_ model: AppModel) async {
        await presenter?.follow(model)
    }

    /// Ends every write's Live Activity and starts no more. Live Activities belong to the system,
    /// not the app, so this is called before quitting. Returns after `limit` even if the system
    /// hasn't answered, so quitting never hangs on it.
    public func endAll(waitingAtMost limit: Duration) async {
        guard let presenter else { return }
        let wait = wait
        let resumed = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let resumeOnce: @Sendable () -> Void = {
                let first = resumed.withLock { resumed in
                    defer { resumed = true }
                    return !resumed
                }
                if first { done.resume() }
            }
            let timer = Task {
                await wait(limit)
                resumeOnce()
            }
            // If the time runs out first, the presenter carries on ending activities while the
            // app quits; if the presenter finishes first, the timer has nothing left to do.
            Task {
                await presenter.endAll()
                timer.cancel()
                resumeOnce()
            }
        }
    }
}

// MARK: - What the Live Activity shows

/// What the Live Activity needs from the model at one moment.
struct WriteActivitySnapshot: Equatable, Sendable {
    /// Which write this is, so a new one is never mistaken for the last.
    var write: Int
    var state: WriteActivityState?
    var imageName: String
    var driveName: String
}

extension AppModel {
    /// What the Live Activity shows, or nil when no write is running or showing its result.
    func liveActivityState(now: Date) -> WriteActivityState? {
        switch phase {
        case .idle:
            return nil
        case .running(let stage):
            let end = secondsRemaining.map { now.addingTimeInterval($0) }
            switch stage {
            case .checking, .unmounting:
                return WriteActivityState(step: .preparing)
            case .authorizing:
                return WriteActivityState(step: .waitingForPermission)
            case .hashing(let p):
                return WriteActivityState(step: .checkingImage, fraction: p.fraction, estimatedEnd: end)
            case .writing(let p):
                return WriteActivityState(step: .writing, fraction: p.fraction, estimatedEnd: end)
            case .verifying(let p):
                return WriteActivityState(step: .verifying, fraction: p.fraction, estimatedEnd: end)
            case .ejecting:
                return WriteActivityState(step: .ejecting)
            }
        case .finished(let outcome):
            return WriteActivityState(
                step: .finished, verified: outcome.verified,
                message: outcome.ejectFailure.map { _ in "Eject it in the Finder before removing it." }
            )
        case .failed(let message):
            // A Live Activity's data is limited to 4 KB; the window has the whole message.
            return WriteActivityState(step: .failed, message: String(message.prefix(300)))
        }
    }

    func liveActivitySnapshot(now: Date) -> WriteActivitySnapshot {
        WriteActivitySnapshot(
            write: writeCount,
            state: liveActivityState(now: now),
            imageName: image?.name ?? "",
            driveName: (activeDrive ?? selectedDrive)?.displayName ?? ""
        )
    }
}

// MARK: - Live Activities, as the presenter uses them

/// One Live Activity. Its methods run on the caller's actor, which is the presenter's.
protocol LiveActivityHandle {
    /// The system's name for it. Two handles to the same activity share it.
    var id: String { get }
    nonisolated(nonsending) func update(_ state: WriteActivityState) async
    /// Ends it, leaving `state` on show until the person dismisses it, or removing it at once
    /// when `state` is nil.
    nonisolated(nonsending) func end(showing state: WriteActivityState?) async
}

/// Where Live Activities come from: ActivityKit, or a fake in tests.
protocol LiveActivityService {
    var isEnabled: Bool { get }
    func request(imageName: String, driveName: String, state: WriteActivityState) throws -> any LiveActivityHandle
    /// Every write Live Activity the system still has: this run's, including ended ones still
    /// on show, and any from earlier runs.
    func existing() -> [any LiveActivityHandle]
}

// MARK: - Presenter

/// Starts a Live Activity when a write starts, updates it as the write goes on, and ends it
/// with the result. The result stays in the menu bar until the person dismisses it there, clicks
/// Done in the window, or starts another write.
actor WriteActivityPresenter {
    typealias Instant = ContinuousClock.Instant
    /// Runs `action` at `time`. Tests run it themselves, when they choose.
    typealias Schedule = @Sendable (_ time: Instant, _ action: @escaping @Sendable () async -> Void) -> Void

    private let service: any LiveActivityService
    /// Progress arrives many times a second; the system needs far fewer updates than that.
    private let updateInterval: Duration
    private let now: @Sendable () -> Instant
    private let schedule: Schedule
    private let log = Logger(subsystem: "com.davidbishai.Inscribe", category: "LiveActivity")

    /// The write being shown, nil while nothing is.
    private var write: Int?
    /// That write's activity while it runs. Nil if it couldn't start.
    private var current: (any LiveActivityHandle)?
    /// The last write's activity, ended and showing its result.
    private var ended: (any LiveActivityHandle)?
    private var lastSent: (state: WriteActivityState, at: Instant)?
    /// Progress held back by `updateInterval`, sent when the interval is up.
    private var pending: WriteActivityState?
    /// The scheduled send of `pending`, if any. Each gets a new number, so one that was
    /// cancelled does nothing when its time comes.
    private var scheduledFlush: Int?
    private var flushes = 0
    /// Set when quitting: nothing more is started.
    private var isClosed = false
    /// The last call to the system, which the next one waits for (see `call`).
    private var lastCall: Task<Void, Never>?
    /// Told each time a call to the system is queued, so tests can see one waiting its turn.
    private let callQueued: @Sendable () -> Void

    init(
        service: sending any LiveActivityService,
        updateInterval: Duration = .seconds(1),
        now: @escaping @Sendable () -> Instant = { .now },
        schedule: @escaping Schedule = WriteActivityPresenter.afterSleeping,
        callQueued: @escaping @Sendable () -> Void = {}
    ) {
        self.service = service
        self.updateInterval = updateInterval
        self.now = now
        self.schedule = schedule
        self.callQueued = callQueued
    }

    /// Sleeps until `time`, then runs `action`.
    static let afterSleeping: Schedule = { time, action in
        Task {
            try? await Task.sleep(until: time, clock: .continuous)
            await action()
        }
    }

    func follow(_ model: AppModel) async {
        await endLeftovers()
        // Evaluated on the main actor, where the model lives; iterated here, off it. One snapshot
        // at a time: `show` finishes before the next is taken.
        let snapshots = Observations { @MainActor in model.liveActivitySnapshot(now: .now) }
        for await snapshot in snapshots {
            await show(snapshot)
        }
    }

    /// Ends activities left by a run that crashed or was quit: they describe nothing now.
    func endLeftovers() async {
        for leftover in service.existing() {
            await call(.end(leftover, nil))
        }
    }

    func endAll() async {
        isClosed = true
        write = nil
        cancelFlush()
        lastSent = nil
        // The system's list already holds this run's activities, but each is ended only once,
        // and one it hasn't listed yet isn't missed.
        var all = [current, ended].compactMap(\.self)
        current = nil
        ended = nil
        for activity in service.existing() where !all.contains(where: { $0.id == activity.id }) {
            all.append(activity)
        }
        for activity in all {
            await call(.end(activity, nil))
        }
    }

    /// Every `await` here lets `endAll` or a scheduled send run in between, so whatever was
    /// checked before one is checked again after it.
    func show(_ snapshot: WriteActivitySnapshot) async {
        guard !isClosed else { return }
        guard let state = snapshot.state else {
            // Back to the start: the person has seen the result in the window.
            write = nil
            await dismissAll()
            return
        }

        if snapshot.write != write {
            // A new write, even if the return to the start between them was never seen.
            write = snapshot.write
            await dismissAll()
            // Quitting, or a later write, may have come along while the old one was dismissed.
            guard !isClosed, write == snapshot.write, current == nil else { return }
            // A write first seen already over (it failed at once) gets no activity.
            if !state.isFinal { start(snapshot, state) }
            return
        }

        guard let activity = current else { return }
        if state.isFinal {
            cancelFlush()
            current = nil
            ended = activity
            lastSent = nil
            await call(.end(activity, state))
        } else {
            await send(state, to: activity)
        }
    }

    // MARK: Internals

    private func start(_ snapshot: WriteActivitySnapshot, _ state: WriteActivityState) {
        guard service.isEnabled else {
            log.notice("Live Activities are turned off for Inscribe")
            return
        }
        do {
            current = try service.request(imageName: snapshot.imageName, driveName: snapshot.driveName, state: state)
            lastSent = (state, now())
        } catch {
            // The window still shows the write; say why the menu bar doesn't.
            log.error("Couldn’t start a Live Activity: \(error, privacy: .public)")
        }
    }

    /// Sends a new step at once, and progress within a step at most once per `updateInterval`.
    /// Progress held back is sent when the interval is up, so the last of it is never lost.
    private func send(_ state: WriteActivityState, to activity: any LiveActivityHandle) async {
        guard let lastSent, lastSent.state.step == state.step else {
            await deliver(state, to: activity)
            return
        }
        guard state != lastSent.state else {
            cancelFlush()  // Anything held back is older than what's showing.
            return
        }
        let due = lastSent.at.advanced(by: updateInterval)
        if now() >= due {
            await deliver(state, to: activity)
            return
        }
        pending = state
        guard scheduledFlush == nil else { return }
        flushes += 1
        let id = flushes
        scheduledFlush = id
        schedule(due) { await self.sendPending(id) }
    }

    private func sendPending(_ id: Int) async {
        guard scheduledFlush == id else { return }  // Cancelled meanwhile.
        scheduledFlush = nil
        guard let state = pending, let activity = current else { return }
        await deliver(state, to: activity)
    }

    private func deliver(_ state: WriteActivityState, to activity: any LiveActivityHandle) async {
        cancelFlush()
        lastSent = (state, now())
        await call(.update(activity, state))
    }

    private func cancelFlush() {
        scheduledFlush = nil
        pending = nil
    }

    private func dismissAll() async {
        cancelFlush()
        let shown = [current, ended].compactMap(\.self)
        current = nil
        ended = nil
        lastSent = nil
        for activity in shown {
            await call(.end(activity, nil))
        }
    }

    // MARK: Calls to the system

    private enum Call {
        case update(any LiveActivityHandle, WriteActivityState)
        case end(any LiveActivityHandle, WriteActivityState?)
    }

    /// Makes `call` once every call decided before it has returned, then returns when it has.
    ///
    /// The actor is free while ActivityKit works, so without this, calls could overlap and reach
    /// the system in either order: a held-back progress update could land after the next step
    /// or after the result, and when quitting mid-write, the failed result could land after the
    /// removal and stay on show once the app has gone.
    private func call(_ call: Call) async {
        let previous = lastCall
        let next = Task {
            await previous?.value
            await self.perform(call)
        }
        lastCall = next
        callQueued()
        await next.value
    }

    private func perform(_ call: Call) async {
        switch call {
        case .update(let activity, let state): await activity.update(state)
        case .end(let activity, let state): await activity.end(showing: state)
        }
    }
}

// MARK: - ActivityKit

#if canImport(ActivityKit)
    @available(macOS 27.3, *)
    struct SystemLiveActivities: LiveActivityService {
        var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

        func request(imageName: String, driveName: String, state: WriteActivityState) throws
            -> any LiveActivityHandle
        {
            let attributes = WriteActivityAttributes(imageName: imageName, driveName: driveName)
            return SystemLiveActivity(
                try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil))
            )
        }

        func existing() -> [any LiveActivityHandle] {
            Activity<WriteActivityAttributes>.activities.map(SystemLiveActivity.init)
        }
    }

    @available(macOS 27.3, *)
    struct SystemLiveActivity: LiveActivityHandle {
        private let activity: Activity<WriteActivityAttributes>

        init(_ activity: Activity<WriteActivityAttributes>) {
            self.activity = activity
        }

        var id: String { activity.id }

        nonisolated(nonsending) func update(_ state: WriteActivityState) async {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }

        nonisolated(nonsending) func end(showing state: WriteActivityState?) async {
            if let state {
                await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .default)
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
#endif
