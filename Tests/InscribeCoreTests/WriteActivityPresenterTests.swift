import Foundation
import InscribeActivity
import Testing

@testable import InscribeCore

/// Stands in for ActivityKit: records what the presenter asks of it. Like ActivityKit, it lists
/// every activity not yet removed, this run's included, and an ended one stays listed while
/// it shows its result. A call takes effect, and is recorded, when it returns, so a call that's
/// held shows what would land after it.
final class FakeLiveActivities: LiveActivityService, ChangeReporting, @unchecked Sendable {
    enum Event: Equatable {
        case started(Int, WriteActivityState.Step)
        case updated(Int, WriteActivityState)
        /// Ended, still showing a result.
        case endedShowing(Int, WriteActivityState.Step)
        /// Ended and removed.
        case removed(Int)
    }

    struct Handle: LiveActivityHandle {
        let number: Int
        let service: FakeLiveActivities
        var id: String { "\(number)" }

        nonisolated(nonsending) func update(_ state: WriteActivityState) async {
            await service.holdIfAsked(.update)
            service.record(.updated(number, state))
        }

        nonisolated(nonsending) func end(showing state: WriteActivityState?) async {
            await service.holdIfAsked(.end)
            service.record(state.map { .endedShowing(number, $0.step) } ?? .removed(number))
        }
    }

    let changes = Changes()
    private let lock = NSLock()
    private var log: [Event] = []
    private var started = 0
    private var _enabled = true
    private var _names: [String] = []
    private var listed: [Int] = []
    private var hold: Call?
    private var held: CheckedContinuation<Void, Never>?
    private var refuseRequest = false
    private var _callsQueued = 0

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }
    var events: [Event] { lock.withLock { log } }
    /// The image and drive each activity was started with.
    var names: [String] { lock.withLock { _names } }

    /// Activities a run before this one left behind.
    func leave(_ numbers: Int...) { lock.withLock { listed += numbers } }

    func record(_ event: Event) {
        lock.withLock {
            log.append(event)
            switch event {
            case .started(let n, _): listed.append(n)
            case .removed(let n): listed.removeAll { $0 == n }
            case .updated, .endedShowing: break
            }
        }
        changes.changed()
    }

    /// How many calls the presenter has queued for the system (its `callQueued`).
    var callsQueued: Int { lock.withLock { _callsQueued } }

    func callQueued() {
        lock.withLock { _callsQueued += 1 }
        changes.changed()
    }

    /// The next `request` throws, as when the system refuses to start an activity.
    func refuseNextRequest() { lock.withLock { refuseRequest = true } }

    // MARK: Holding a call, to see what the presenter does meanwhile

    enum Call { case update, end }

    /// The next `end` doesn't return, or take effect, until `release()`.
    func holdNextEnd() { lock.withLock { hold = .end } }
    /// The next `update` doesn't return, or take effect, until `release()`.
    func holdNextUpdate() { lock.withLock { hold = .update } }
    var isHolding: Bool { lock.withLock { held != nil } }

    func release() {
        lock.withLock {
            defer { held = nil }
            return held
        }?.resume()
    }

    fileprivate func holdIfAsked(_ call: Call) async {
        guard lock.withLock({ hold == call }) else { return }
        await withCheckedContinuation { k in
            lock.withLock {
                hold = nil
                held = k
            }
            changes.changed()
        }
    }

    // MARK: LiveActivityService

    var isEnabled: Bool { enabled }

    struct Refused: Error {}

    func request(imageName: String, driveName: String, state: WriteActivityState) throws -> any LiveActivityHandle {
        let refused = lock.withLock {
            defer { refuseRequest = false }
            return refuseRequest
        }
        if refused { throw Refused() }
        let number = lock.withLock {
            started += 1
            _names.append("\(imageName) on \(driveName)")
            return started
        }
        record(.started(number, state.step))
        return Handle(number: number, service: self)
    }

    func existing() -> [any LiveActivityHandle] {
        lock.withLock { listed }.map { Handle(number: $0, service: self) }
    }
}

/// Time as the presenter sees it, moved on only by the test, and the sends it has scheduled,
/// run only when the test says. Nothing waits on a real clock.
final class TestTime: @unchecked Sendable {
    typealias Instant = WriteActivityPresenter.Instant

    private let lock = NSLock()
    private var current = ContinuousClock.now
    private var scheduled: [(time: Instant, action: @Sendable () async -> Void)] = []

    var now: Instant { lock.withLock { current } }
    var scheduledTimes: [Instant] { lock.withLock { scheduled.map(\.time) } }

    func advance(by duration: Duration) { lock.withLock { current = current.advanced(by: duration) } }

    func schedule(_ time: Instant, _ action: @escaping @Sendable () async -> Void) {
        lock.withLock { scheduled.append((time, action)) }
    }

    /// Moves time on to each scheduled send in turn, and runs it.
    func runScheduled() async {
        while let next = lock.withLock({ scheduled.isEmpty ? nil : scheduled.removeFirst() }) {
            lock.withLock { current = max(current, next.time) }
            await next.action()
        }
    }
}

/// Stands in for the time limit on quitting: it runs out only when the test says.
final class TestTimer: ChangeReporting, @unchecked Sendable {
    let changes = Changes()
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var _requested: [Duration] = []
    private var _cancelled = false

    /// The limits asked for.
    var requested: [Duration] { lock.withLock { _requested } }
    var wasCancelled: Bool { lock.withLock { _cancelled } }

    func wait(_ limit: Duration) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                let cancelled = lock.withLock {
                    _requested.append(limit)
                    if !_cancelled { waiter = k }
                    return _cancelled
                }
                if cancelled { k.resume() }
                changes.changed()
            }
        } onCancel: {
            lock.withLock {
                _cancelled = true
                defer { waiter = nil }
                return waiter
            }?.resume()
            changes.changed()
        }
    }

    /// Runs the time out.
    func runOut() {
        lock.withLock {
            defer { waiter = nil }
            return waiter
        }?.resume()
    }
}

// A failure here would otherwise wait forever on something that never comes.
@Suite("Write Live Activity presenter", .timeLimit(.minutes(1)))
struct WriteActivityPresenterTests {
    let service = FakeLiveActivities()
    let time = TestTime()
    let interval = Duration.seconds(1)
    let presenter: WriteActivityPresenter

    init() {
        let (time, service) = (time, service)
        presenter = WriteActivityPresenter(
            service: service, updateInterval: interval, now: { time.now }, schedule: time.schedule,
            callQueued: service.callQueued
        )
    }

    func snapshot(_ write: Int, _ state: WriteActivityState?) -> WriteActivitySnapshot {
        WriteActivitySnapshot(write: write, state: state, imageName: "linux.iso", driveName: "Pocket")
    }

    func writing(_ fraction: Double) -> WriteActivityState {
        WriteActivityState(step: .writing, fraction: fraction)
    }

    @Test("A write starts an activity, ends it with its result, and removes it when the person moves on")
    func lifecycle() async {
        await presenter.show(snapshot(0, nil))
        await presenter.show(snapshot(1, WriteActivityState(step: .preparing)))
        await presenter.show(snapshot(1, writing(0.1)))
        await presenter.show(snapshot(1, WriteActivityState(step: .finished, verified: true)))
        await presenter.show(snapshot(1, nil))
        #expect(
            service.events == [
                .started(1, .preparing),
                .updated(1, writing(0.1)),
                .endedShowing(1, .finished),
                .removed(1),
            ]
        )
    }

    @Test("Progress within a step is held back, then the newest sent when the interval is up")
    func throttled() async {
        let started = time.now
        await presenter.show(snapshot(1, writing(0.1)))
        await presenter.show(snapshot(1, writing(0.2)))
        await presenter.show(snapshot(1, writing(0.3)))
        #expect(service.events == [.started(1, .writing)], "too soon after starting")
        #expect(time.scheduledTimes == [started.advanced(by: interval)], "one send, a second after the last")

        // Nothing else arrives (a long flush, say): the newest progress still goes out.
        await time.runScheduled()
        #expect(service.events == [.started(1, .writing), .updated(1, writing(0.3))])
    }

    @Test("Progress is sent at once when the interval is already up")
    func intervalUp() async {
        await presenter.show(snapshot(1, writing(0.1)))
        time.advance(by: interval)
        await presenter.show(snapshot(1, writing(0.2)))
        #expect(service.events == [.started(1, .writing), .updated(1, writing(0.2))])
        #expect(time.scheduledTimes.isEmpty)
    }

    @Test("Unchanged progress isn't sent again")
    func unchanged() async {
        await presenter.show(snapshot(1, writing(0.1)))
        time.advance(by: interval)
        await presenter.show(snapshot(1, writing(0.1)))
        #expect(service.events == [.started(1, .writing)])
    }

    @Test("A new step is sent at once, and replaces progress held back from the last one")
    func newStepAtOnce() async {
        await presenter.show(snapshot(1, writing(0.1)))
        await presenter.show(snapshot(1, writing(0.99)))
        let verifying = WriteActivityState(step: .verifying, fraction: 0)
        await presenter.show(snapshot(1, verifying))
        await time.runScheduled()
        #expect(service.events == [.started(1, .writing), .updated(1, verifying)])
    }

    @Test("A held-back update isn't sent after the write has ended")
    func noUpdateAfterEnd() async {
        await presenter.show(snapshot(1, writing(0.1)))
        await presenter.show(snapshot(1, writing(0.5)))
        await presenter.show(snapshot(1, WriteActivityState(step: .failed, message: "Gone.")))
        await time.runScheduled()
        #expect(service.events == [.started(1, .writing), .endedShowing(1, .failed)])
    }

    @Test("A new write gets its own activity even if the return to the start was never seen")
    func newWriteWithoutIdle() async {
        await presenter.show(snapshot(1, writing(0.5)))
        await presenter.show(snapshot(1, WriteActivityState(step: .finished)))
        await presenter.show(snapshot(2, WriteActivityState(step: .preparing)))
        #expect(
            service.events == [
                .started(1, .writing),
                .endedShowing(1, .finished),
                .removed(1),
                .started(2, .preparing),
            ]
        )
    }

    @Test("A write first seen already over gets no activity")
    func alreadyOver() async {
        await presenter.show(snapshot(1, WriteActivityState(step: .failed, message: "No.")))
        #expect(service.events.isEmpty)
    }

    @Test("Nothing starts while Live Activities are turned off, and asking again waits for the next write")
    func disabled() async {
        service.enabled = false
        await presenter.show(snapshot(1, WriteActivityState(step: .preparing)))
        service.enabled = true
        await presenter.show(snapshot(1, writing(0.5)))
        #expect(service.events.isEmpty)
        await presenter.show(snapshot(2, WriteActivityState(step: .preparing)))
        #expect(service.events == [.started(1, .preparing)])
    }

    @Test("Ending everything removes this run's activities and any left over, and starts no more")
    func endAll() async {
        service.leave(7)
        await presenter.show(snapshot(1, writing(0.5)))
        await presenter.endAll()
        await presenter.show(snapshot(2, WriteActivityState(step: .preparing)))
        #expect(service.events == [.started(1, .writing), .removed(1), .removed(7)])
        #expect(service.existing().isEmpty)
    }

    @Test("A result still on show is removed once when quitting, though the system lists it too")
    func endAllEndsEachOnce() async {
        await presenter.show(snapshot(1, writing(0.5)))
        await presenter.show(snapshot(1, WriteActivityState(step: .finished, verified: true)))
        await presenter.endAll()
        #expect(service.events == [.started(1, .writing), .endedShowing(1, .finished), .removed(1)])
    }

    @Test("Quitting while the last write's activity is being removed starts none for the next")
    func endAllWhileDismissing() async {
        await presenter.show(snapshot(1, writing(0.5)))
        await presenter.show(snapshot(1, WriteActivityState(step: .failed, message: "No.")))
        service.holdNextEnd()
        // The next write begins by removing the last one's result, and the system takes its time.
        let presenter = presenter
        let next = Task { await presenter.show(snapshot(2, WriteActivityState(step: .preparing))) }
        await service.until { $0.isHolding }
        // Quitting stops anything new at once; its own removal waits its turn behind the first.
        let queued = service.callsQueued
        let quitting = Task { await presenter.endAll() }
        await service.until { $0.callsQueued > queued }
        service.release()
        await next.value
        await quitting.value
        #expect(service.events.filter { if case .started(2, _) = $0 { true } else { false } }.isEmpty)
        #expect(service.existing().isEmpty)
    }

    @Test("A call to the system waits for the one before it, so late progress can't land after the result")
    func callsInOrder() async {
        await presenter.show(snapshot(1, writing(0.1)))
        await presenter.show(snapshot(1, writing(0.5)))  // Held back.
        // The held-back progress goes out, and the system takes its time with it.
        service.holdNextUpdate()
        let time = time
        let flush = Task { await time.runScheduled() }
        await service.until { $0.isHolding }
        // Meanwhile the write fails.
        let queued = service.callsQueued
        let presenter = presenter
        let result = Task { await presenter.show(snapshot(1, WriteActivityState(step: .failed, message: "No."))) }
        await service.until { $0.callsQueued > queued }
        #expect(service.events == [.started(1, .writing)], "the result must wait for the progress before it")
        service.release()
        await flush.value
        await result.value
        #expect(service.events == [.started(1, .writing), .updated(1, writing(0.5)), .endedShowing(1, .failed)])
    }

    @Test("A write whose activity the system refused shows nothing, and the next write gets one")
    func refused() async {
        service.refuseNextRequest()
        await presenter.show(snapshot(1, WriteActivityState(step: .preparing)))
        await presenter.show(snapshot(1, writing(0.5)))
        time.advance(by: interval)
        await presenter.show(snapshot(1, writing(0.9)))
        await presenter.show(snapshot(1, WriteActivityState(step: .finished, verified: true)))
        await time.runScheduled()
        #expect(service.events.isEmpty)
        await presenter.show(snapshot(2, WriteActivityState(step: .preparing)))
        #expect(service.events == [.started(1, .preparing)])
    }

    @Test("Quitting returns as soon as the system has answered, without waiting out the limit")
    func endAllReturnsWhenDone() async {
        let timer = TestTimer()
        let liveActivity = WriteLiveActivity(presenter: presenter, wait: timer.wait)
        await presenter.show(snapshot(1, writing(0.5)))
        // The timer never runs out, so returning at all means it didn't wait for it.
        await liveActivity.endAll(waitingAtMost: .seconds(1))
        #expect(service.events == [.started(1, .writing), .removed(1)])
        await timer.until { $0.wasCancelled }
    }

    @Test("Quitting doesn't wait longer than it's allowed for the system")
    func endAllGivesUp() async {
        let timer = TestTimer()
        let liveActivity = WriteLiveActivity(presenter: presenter, wait: timer.wait)
        await presenter.show(snapshot(1, writing(0.5)))
        service.holdNextEnd()
        let quitting = Task { await liveActivity.endAll(waitingAtMost: .seconds(1)) }
        await service.until { $0.isHolding }
        await timer.until { $0.requested == [.seconds(1)] }
        timer.runOut()
        await quitting.value
        #expect(service.isHolding, "returned while the system still hadn't answered")
        service.release()
        await service.until { $0.events.last == .removed(1) }  // The presenter carried on.
    }

    @Test("Before macOS 27.3 there's nothing to end, so quitting doesn't wait at all")
    func endAllWithoutLiveActivities() async {
        let timer = TestTimer()
        await WriteLiveActivity(presenter: nil, wait: timer.wait).endAll(waitingAtMost: .seconds(1))
        #expect(timer.requested.isEmpty)
    }

    @Test("Activities left by an earlier run are removed")
    func leftovers() async {
        service.leave(3, 4)
        await presenter.endLeftovers()
        #expect(service.events == [.removed(3), .removed(4)])
    }
}
