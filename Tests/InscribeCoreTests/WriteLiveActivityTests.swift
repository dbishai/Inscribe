import Foundation
import InscribeActivity
import Testing

@testable import InscribeCore

extension AppModelTests {
    /// Sends a stage as the writer would, and returns once the model shows it.
    func sendAndWait(_ stage: WriteStage) async {
        scripted.send(stage)
        await model.until { $0.phase == .running(stage) }
    }

    func writeProgress(_ phase: WritePhase, _ completed: UInt64, of total: UInt64 = 64 * 1024) -> WriteProgress {
        WriteProgress(phase: phase, completed: completed, total: total)
    }

    @Test("No Live Activity while nothing is being written")
    func liveActivityIdle() async {
        await ready()
        #expect(model.liveActivityState(now: .now) == nil)
    }

    @Test("A Live Activity names the image and the drive, and starts by preparing")
    func liveActivityStart() async {
        await startRunning()
        let snapshot = model.liveActivitySnapshot(now: .now)
        #expect(snapshot.state == WriteActivityState(step: .preparing))
        #expect(snapshot.imageName == "linux.iso")
        #expect(snapshot.driveName == "Acme Ultra")
    }

    @Test("Waiting for an administrator says where to go")
    func liveActivityAuthorizing() async {
        await startRunning()
        await sendAndWait(.authorizing)
        let state = model.liveActivityState(now: .now)
        #expect(state?.step == .waitingForPermission)
        #expect(state?.detail?.contains("Inscribe") == true)
    }

    @Test("Writing and verifying show how far they've got, and when they should end")
    func liveActivityProgress() async {
        await startRunning()
        await sendAndWait(.writing(writeProgress(.writing, 16 * 1024)))
        #expect(model.liveActivityState(now: .now) == WriteActivityState(step: .writing, fraction: 0.25))

        clock.advance(1)
        await sendAndWait(.writing(writeProgress(.writing, 32 * 1024)))
        // 16 KiB in the last second, with 32 KiB to go.
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let state = model.liveActivityState(now: now)
        #expect(state?.fraction == 0.5)
        #expect(state?.estimatedEnd == now.addingTimeInterval(2))

        await sendAndWait(.verifying(writeProgress(.verifying, 48 * 1024)))
        #expect(model.liveActivityState(now: now)?.step == .verifying)
    }

    @Test("Checking the image against a checksum is its own step")
    func liveActivityHashing() async {
        await startRunning()
        await sendAndWait(.hashing(writeProgress(.hashing, 8 * 1024)))
        #expect(model.liveActivityState(now: .now)?.step == .checkingImage)
    }

    @Test("A finished write says whether it was verified, and whether the drive can be removed")
    func liveActivityFinished() async {
        await startRunning()
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: true)))
        await model.until { !$0.isBusy }
        var state = model.liveActivityState(now: .now)
        #expect(state == WriteActivityState(step: .finished, verified: true))
        #expect(state?.title == "Written and Verified")
        #expect(state?.detail == "You can remove the drive now.")

        model.reset()
        await startRunning()
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: false, ejectFailure: "Busy.")))
        await model.until { !$0.isBusy }
        state = model.liveActivityState(now: .now)
        #expect(state?.title == "Written")
        #expect(state?.detail == "Eject it in the Finder before removing it.")
    }

    @Test("A failed write says why, briefly, and the Live Activity goes once the person clicks Done")
    func liveActivityFailed() async {
        await startRunning()
        scripted.finish(.failure(.targetDisconnected))
        await model.until { !$0.isBusy }
        let state = model.liveActivityState(now: .now)
        #expect(state?.step == .failed)
        #expect(state?.detail == "The drive was disconnected.")
        #expect(state?.isFinal == true)

        model.reset()
        #expect(model.liveActivityState(now: .now) == nil)
    }

    @Test("Each write is told apart from the last")
    func liveActivityWriteNumber() async {
        await startRunning()
        let first = model.liveActivitySnapshot(now: .now).write
        scripted.finish(.failure(.targetDisconnected))
        await model.until { !$0.isBusy }
        model.reset()
        await startRunning()
        #expect(model.liveActivitySnapshot(now: .now).write != first)
    }

    /// The presenter following the real model, as the app runs it. Only states that stay put are
    /// waited for: the model's changes may be seen together, so a passing one can be missed.
    @Test("Following the model: leftovers go, and each write gets its own activity, ended with its result")
    func liveActivityFollowsModel() async {
        let service = FakeLiveActivities()
        service.leave(9)
        let presenter = WriteActivityPresenter(service: service, schedule: { _, _ in })
        let model = model
        let following = Task { await presenter.follow(model) }
        await service.until { $0.events == [.removed(9)] }

        await startRunning()
        await service.until { $0.events.last == .started(1, .preparing) }
        #expect(service.names == ["linux.iso on Acme Ultra"])
        scripted.finish(.success(WriteOutcome(bytesWritten: 1, verified: true)))
        await service.until { $0.events.last == .endedShowing(1, .finished) }

        model.reset()
        await service.until { $0.events.last == .removed(1) }
        await startRunning()
        await service.until { $0.events.last == .started(2, .preparing) }

        following.cancel()
        await following.value
        await presenter.endAll()
        #expect(service.existing().isEmpty)
    }

    @Test("Long failure messages are cut short, to fit a Live Activity's 4 KB")
    func liveActivityLongFailure() async {
        await startRunning()
        scripted.finish(.failure(.unmount(String(repeating: "x", count: 10_000))))
        await model.until { !$0.isBusy }
        let message = model.liveActivityState(now: .now)?.message ?? ""
        #expect(!message.isEmpty)
        #expect(message.count <= 300)
    }
}

@Suite("Write Live Activity state")
struct WriteActivityStateTests {
    @Test("Every step has a title and a symbol")
    func titlesAndSymbols() {
        for step in WriteActivityState.Step.allCases {
            let state = WriteActivityState(step: step)
            #expect(!state.title.isEmpty)
            #expect(!state.symbolName.isEmpty)
        }
    }

    @Test("Only finishing and failing end a write")
    func finalSteps() {
        let final = WriteActivityState.Step.allCases.filter { WriteActivityState(step: $0).isFinal }
        #expect(final == [.finished, .failed])
    }

    @Test("Survives the trip to the Live Activity and back")
    func codable() throws {
        let state = WriteActivityState(
            step: .writing, fraction: 0.4, estimatedEnd: Date(timeIntervalSinceReferenceDate: 5), message: nil
        )
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(WriteActivityState.self, from: data) == state)
    }
}
