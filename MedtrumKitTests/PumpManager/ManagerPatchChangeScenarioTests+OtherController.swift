import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerPatchChangeScenarioTests {
    /// The old patch, released 3 h ago and taken back 2 h ago, another controller found to have commanded it since the
    /// link was lost 30 min ago
    func oldPatchWithAnotherControllerFound() -> MedtrumPumpState {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        state.releasedAt = Date.now.addingTimeInterval(-3 * Self.hour)
        state.releasedAtSequence = 5
        state.controlTakenAt = Date.now.addingTimeInterval(-2 * Self.hour)
        state.controlTakenAtSequence = 8
        state.lastContactAt = Date.now.addingTimeInterval(-30 * Self.minute)
        state.unlinkedSpans = [DateInterval(
            start: Date.now.addingTimeInterval(-30 * Self.minute),
            end: Date.now.addingTimeInterval(-5 * Self.minute)
        )]
        state.otherControllerDetectedAt = Date.now.addingTimeInterval(-5 * Self.minute)
        return state
    }

    /// Another controller found on the old patch: its doses refused, its deactivation, the next patch's priming and
    /// activation not. The session's end clears what was found, a relaunch between keeps it cleared, and the new patch
    /// - not handed off itself - takes a temp basal and a bolus.
    func testAnotherControllerFoundOnTheOldPatchDoesNotOutliveItAndTheNextPatchTakesCommands() throws {
        makeManager(oldPatchWithAnotherControllerFound())
        XCTAssertTrue(isOtherControllerDetected(commandBolus(0.5)))

        XCTAssertEqual(deactivate(), true, "not refused")
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertNil(delegate.savedState?["otherControllerDetectedAt"])
        XCTAssertNil(delegate.savedState?["unlinkedSpans"])

        // Stored: the next run's host has the deactivation's suspend, not only this one's
        hostSuspendedSince = try XCTUnwrap(reports(of: .suspend).first?.startDate)
        try restart(from: delegate.savedState)
        XCTAssertNil(pumpManager.otherControllerDetectedAt)

        pumpManager.state.pumpSN = Data([0x01, 0x02, 0x03, 0x04])
        pumpManager.state.pumpState = .filled
        link.script(CommandType.PRIME, PatchBytes.answer(command: CommandType.PRIME, body: Data()))
        let primed: MedtrumPrimePatchResult? = completion(of: "primePatch") { done in
            self.pumpManager.primePatch(done)
        }
        settle()
        guard case .success? = primed else {
            XCTFail("primed: \(String(describing: primed))")
            return
        }

        XCTAssertEqual(activate(), true)
        XCTAssertNil(pumpManager.state.releasedAt)
        XCTAssertNil(pumpManager.state.controlTakenAt)
        XCTAssertFalse(pumpManager.state.isHandedOff)
        XCTAssertNil(delegate.savedState?["releasedAt"])
        XCTAssertNil(delegate.savedState?["controlTakenAt"])
        link.notify(Self.notification(state: .active, reservoir: 199))
        settle()

        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 1.2,
            sequence: 0,
            patchId: Self.newPatchId,
            start: Self.patchSecond(Date.now)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        link.script(CommandType.SET_BOLUS, Self.bolusAnswer(record: 1, start: Date.now))
        XCTAssertNil(commandBolus(0.5))
        settle()
        XCTAssertEqual(Array(link.writtenCommands.suffix(2)), [CommandType.SET_TEMP_BASAL, CommandType.SET_BOLUS])
        XCTAssertNil(pumpManager.state.lastContactAt, "not looked for: not handed off")
    }

    /// Another controller found on the old patch, forced out: cleared with it, and the hand-off with it
    func testAnotherControllerFoundOnTheOldPatchIsClearedByItsForcedDeactivation() {
        makeManager(oldPatchWithAnotherControllerFound())

        pumpManager.forceDeactivatePatch()
        settle()

        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertNil(delegate.savedState?["otherControllerDetectedAt"])
    }

    /// A patch started in place of one never deactivated - another controller found on it - clears it as its session
    /// starts
    func testAnotherControllerFoundOnAPatchNeverDeactivatedIsClearedAsTheNextOneStarts() {
        let state = oldPatchWithAnotherControllerFound()
        state.pumpState = .primed
        makeManager(state)

        XCTAssertEqual(activate(), true)

        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertFalse(pumpManager.state.isHandedOff)
    }
}
